import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Metal
import UIKit

/// A streaming-only image transform. Capture and local recording retain their
/// original buffers. Instances are configured once, then owned by the transport
/// actor; the unchecked conformance does not permit concurrent render calls.
final class StreamOverlayCompositor: @unchecked Sendable {
    private struct Layer {
        let definition: OverlayLayerDefinition
        let source: any StreamOverlaySource
    }
    private let stateLock = NSRecursiveLock()
    private var layers: [Layer]
    private let event: ([String: Any]) -> Void
    private var sourceFailures: Set<String> = []
    var kind: String { locked { layers.count == 1 ? layers[0].definition.kind : "multiple" } }
    var layerCount: Int { locked { layers.count } }
    var kinds: [String] { locked { layers.map { $0.definition.kind } } }
    var visibleLayerCount: Int { locked { layers.filter { $0.definition.visible }.count } }
    var sourceStates: [[String: Any]] {
        let state = locked { (layers, sourceFailures) }
        return state.0.map { layer in
            var result = layer.source.status(); result["id"] = layer.definition.id; result["visible"] = layer.definition.visible
            if state.1.contains(layer.definition.id) { result["phase"] = "failed" }
            return result
        }
    }
    private let context: CIContext
    private let colorSpace: CGColorSpace
    private var pool: CVPixelBufferPool?
    private var poolSize: CGSize = .zero
    private var outputFormat: CMVideoFormatDescription?
    private var streamOrigin: CMTime?
    private var live = false
    private var lifecycleGeneration = 0
    private var lifecycleTask: Task<Void, Never>?
    private var disposed = false
    private var dropCount = 0
    private var dropReason = ""
    var droppedFrames: Int { locked { dropCount } }
    var lastDropReason: String { locked { dropReason } }

    private func locked<T>(_ action: () -> T) -> T { stateLock.lock(); defer { stateLock.unlock() }; return action() }
    private init(layers: [Layer], device: MTLDevice, colorSpace: CGColorSpace, event: @escaping ([String: Any]) -> Void) {
        self.layers = layers; self.colorSpace = colorSpace; self.event = event
        context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    }

    /// Legacy single-layer contract. New callers provide an ordered layers list.
    static func make(arguments: [String: Any], event: @escaping ([String: Any]) -> Void = { _ in }) async throws -> StreamOverlayCompositor {
        var single = arguments
        if single["id"] == nil { single["id"] = "default" }
        return try await makeLayers(arguments: ["layers": [single]], event: event)
    }

    static func makeLayers(arguments: [String: Any], event: @escaping ([String: Any]) -> Void) async throws -> StreamOverlayCompositor {
        let definitions = try OverlayLayerDefinition.parse(arguments: arguments)
        guard let device = MTLCreateSystemDefaultDevice(), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw CaptureFailure.unavailable("Stream overlays need Metal rendering, which is unavailable on this device.")
        }
        var prepared: [Layer] = []
        do {
            for definition in definitions {
                let source = try await StreamOverlaySourceFactory.make(definition, event: event)
                prepared.append(Layer(definition: definition, source: source))
            }
        } catch {
            for layer in prepared { await layer.source.stop() }
            throw error
        }
        return StreamOverlayCompositor(layers: prepared, device: device, colorSpace: colorSpace, event: event)
    }

    /// Source lifecycle commands form one serial async chain. New intent
    /// invalidates queued stale activation, but no old cleanup can run after a
    /// newer activation and close its WebKit/decoder resources.
    func setLive(_ value: Bool) async throws {
        let job = enqueueLifecycle(value: value)
        await job.value
    }
    func shutdown() async { await enqueueLifecycle(value: false, final: true).value }
    func update(arguments: [String: Any]) async throws {
        guard let id = arguments["id"] as? String,
              let layer = locked({ disposed ? nil : layers.first(where: { $0.definition.id == id }) }) else {
            throw CaptureFailure.unavailable("This overlay layer is no longer available.")
        }
        try await layer.source.update(arguments: arguments)
    }
    func removeLayer(id: String) async { await enqueueLifecycle(value: nil, removing: id).value }

    private func enqueueLifecycle(value: Bool?, final: Bool = false, removing id: String? = nil) -> Task<Void, Never> {
        locked {
            if disposed { return lifecycleTask ?? Task {} }
            var removed: Layer?
            if let id {
                guard let index = layers.firstIndex(where: { $0.definition.id == id }) else { return Task {} }
                removed = layers.remove(at: index); sourceFailures.remove(id)
            }
            lifecycleGeneration += 1
            let token = lifecycleGeneration
            if let value { live = value; streamOrigin = nil; sourceFailures.removeAll() }
            if final { live = false; disposed = true }
            let requested = live, pending = layers, previous = lifecycleTask
            let removedSource = removed?.source
            let job = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                // Removed/finalized sources are never reused and always close,
                // even if a later command superseded their enclosing operation.
                await removedSource?.stop()
                if final { for layer in pending { await layer.source.stop() }; return }
                for layer in pending {
                    guard self.locked({ self.lifecycleGeneration == token && !self.disposed }) else { return }
                    do {
                        try await layer.source.setLive(requested && layer.definition.visible)
                    } catch {
                        guard self.locked({ self.lifecycleGeneration == token && !self.disposed }) else { return }
                        self.locked { _ = self.sourceFailures.insert(layer.definition.id) }
                        self.event(["type": "streamingOverlaySourceState", "id": layer.definition.id, "kind": layer.definition.kind,
                            "phase": "failed", "message": "An overlay could not start. Other layers and the livestream can continue."])
                    }
                    // The next lifecycle job applies the latest intent. Never
                    // stop this source here: doing so could undo a newer start.
                    guard self.locked({ self.lifecycleGeneration == token && !self.disposed }) else { return }
                }
            }
            lifecycleTask = job
            return job
        }
    }

    /// Called only at an explicit new-stream boundary, after the old transport
    /// closed. A deliberate source-format change may create one fresh pool;
    /// alternating unexpected frame dimensions never create per-frame pools.
    func resetForNewStream() {
        stateLock.lock(); defer { stateLock.unlock() }
        pool = nil
        poolSize = .zero
        outputFormat = nil
        streamOrigin = nil
        dropCount = 0
        dropReason = ""
    }

    /// Runs only on StreamingTransport. A nil result is a dropped STREAM frame,
    /// never a request to stop or mutate local recording. The capture producer
    /// never waits for this Metal/Core Image work.
    func render(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        stateLock.lock(); defer { stateLock.unlock() }
        return autoreleasepool {
            guard CMSampleBufferGetNumSamples(sample) == 1,
                  let source = CMSampleBufferGetImageBuffer(sample) else { return drop("unsupportedFrame") }
            let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
            guard width > 0, height > 0, width <= 1920, height <= 1080 else {
                return drop("unsupportedDimensions")
            }
            let size = CGSize(width: CGFloat(width), height: CGFloat(height))
            if pool == nil {
                guard createPool(size: size) else { return drop("poolUnavailable") }
            }
            // A source-format change needs explicit reconfiguration. Repeatedly
            // allocating new pools on alternating formats would defeat the bound.
            guard size == poolSize, let pool else { return drop("sourceFormatChanged") }
            var target: CVPixelBuffer?
            let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 3] as CFDictionary
            let allocation = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &target)
            guard allocation == kCVReturnSuccess, let target else {
                return drop(allocation == kCVReturnWouldExceedAllocationThreshold ? "poolPressure" : "poolAllocationFailed")
            }
            CVBufferSetAttachment(target, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
            CVBufferSetAttachment(target, kCVImageBufferColorPrimariesKey,
                kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(target, kCVImageBufferTransferFunctionKey,
                kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            let frame = CGRect(origin: .zero, size: size)
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard pts.isNumeric else { return drop("invalidTiming") }
            if streamOrigin == nil { streamOrigin = pts }
            let elapsed = CMTimeSubtract(pts, streamOrigin ?? pts).seconds
            var output = CIImage(cvPixelBuffer: source)
            for layer in layers where layer.definition.visible {
                guard let image = layer.source.latestImage(at: max(0, elapsed)),
                      !image.extent.isEmpty, !image.extent.isInfinite else { continue }
                let normalized = layer.definition.bounds
                let box = CGRect(x: normalized.minX * size.width,
                    y: (1 - normalized.minY - normalized.height) * size.height,
                    width: normalized.width * size.width, height: normalized.height * size.height)
                let scale = min(box.width / image.extent.width, box.height / image.extent.height)
                guard scale.isFinite, scale > 0 else { continue }
                let translucent = image.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: layer.definition.opacity)])
                let scaled = translucent.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let positioned = scaled.transformed(by: CGAffineTransform(
                    translationX: box.minX + (box.width - scaled.extent.width) / 2 - scaled.extent.minX,
                    y: box.minY + (box.height - scaled.extent.height) / 2 - scaled.extent.minY))
                output = positioned.composited(over: output)
            }
            output = output.cropped(to: frame)
            context.render(output, to: target, bounds: frame, colorSpace: colorSpace)
            if outputFormat == nil {
                var description: CMVideoFormatDescription?
                guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                    imageBuffer: target, formatDescriptionOut: &description) == noErr else {
                    return drop("formatDescriptionFailed")
                }
                outputFormat = description
            }
            guard let outputFormat else { return drop("formatDescriptionFailed") }
            var timing = CMSampleTimingInfo(duration: .invalid,
                presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
            guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr,
                  timing.presentationTimeStamp.isNumeric else { return drop("invalidTiming") }
            var result: CMSampleBuffer?
            guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                imageBuffer: target, formatDescription: outputFormat, sampleTiming: &timing,
                sampleBufferOut: &result) == noErr else { return drop("sampleCreationFailed") }
            return result
        }
    }

    private func createPool(size: CGSize) -> Bool {
        var created: CVPixelBufferPool?
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let status = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created)
        guard status == kCVReturnSuccess, let created else { return false }
        pool = created
        poolSize = size
        outputFormat = nil
        return true
    }

    private func drop(_ reason: String) -> CMSampleBuffer? {
        dropCount += 1
        dropReason = reason
        return nil
    }
}
