import CoreImage
import CoreMedia
import Foundation
import ImageIO

/// Owned by the capture queue. Only one read-only pixel buffer can be held by
/// the worker. Missing previews are preferable to holding up the writer.
final class RecentGameFrames {
    private let owner: DispatchQueue
    private let worker: DispatchQueue
    private var busy = false
    private var generation: UInt64 = 0
    private var nextSeconds = 0.0
    private var frames: [(seconds: Double, jpeg: Data)] = []

    init(owner: DispatchQueue,
         worker: DispatchQueue = DispatchQueue(label: "media.highlight.frames", qos: .utility)) {
        self.owner = owner
        self.worker = worker
    }

    func reset() {
        generation &+= 1
        frames.removeAll()
        nextSeconds = 0
        // Keep busy until a pending render has released its buffer.
    }

    func offer(_ sample: CMSampleBuffer) {
        guard !busy else { return }
        let seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard seconds.isFinite, seconds >= nextSeconds else { return }
        nextSeconds = seconds + 5
        guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
              let pixel = CMSampleBufferGetImageBuffer(sample) else { return }
        busy = true
        let current = generation
        worker.async { [weak self, owner] in
            let jpeg = autoreleasepool { Self.render(pixel) }
            owner.async { [weak self] in
                guard let self else { return }
                self.busy = false
                guard current == self.generation, let jpeg, jpeg.count <= 48 * 1024 else { return }
                if self.frames.count == 64 { self.frames.removeFirst() }
                self.frames.append((seconds, jpeg))
            }
        }
    }

    func nearest(seconds: Double) -> Data? {
        guard seconds.isFinite, seconds >= 0,
              let frame = frames.min(by: { abs($0.seconds - seconds) < abs($1.seconds - seconds) }),
              abs(frame.seconds - seconds) <= 5 else { return nil }
        return frame.jpeg
    }

    private static func render(_ pixel: CVPixelBuffer) -> Data? {
        let image = CIImage(cvPixelBuffer: pixel)
        let longest = max(image.extent.width, image.extent.height)
        guard longest.isFinite, longest > 0, let color = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let scale = min(1, 256 / longest)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.cacheIntermediates: false, .priorityRequestLow: true, .useSoftwareRenderer: true])
        return context.jpegRepresentation(of: small, colorSpace: color, options: [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.72
        ])
    }
}
