import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UIKit
import WebKit

struct OverlayLayerDefinition {
    static let supportedKinds = ["text", "image", "video", "chat", "counter", "browser"]
    let id: String
    let kind: String
    let bounds: CGRect
    let opacity: CGFloat
    let visible: Bool
    let arguments: [String: Any]

    static func parse(arguments: [String: Any]) throws -> [OverlayLayerDefinition] {
        guard let raw = arguments["layers"] as? [[String: Any]], raw.count <= 8 else {
            throw CaptureFailure.unavailable("Use eight overlay layers or fewer.")
        }
        var ids = Set<String>()
        var counts: [String: Int] = [:]
        return try raw.map { item in
            guard let id = item["id"] as? String, !id.isEmpty, id.utf8.count <= 64,
                  id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-" )).contains($0) }),
                  ids.insert(id).inserted, let kind = item["kind"] as? String,
                  supportedKinds.contains(kind) else {
                throw CaptureFailure.unavailable("Give every overlay a unique identifier and a supported type.")
            }
            counts[kind, default: 0] += 1
            if ["video", "browser"].contains(kind), counts[kind, default: 0] > 1 {
                throw CaptureFailure.unavailable("Use at most one video and one browser overlay.")
            }
            func number(_ key: String, fallback: Double? = nil) throws -> Double {
                if let value = item[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite { return value.doubleValue }
                if let fallback, item[key] == nil { return fallback }
                throw CaptureFailure.unavailable("Choose a valid overlay position, size and opacity.")
            }
            let x = try number("x"), y = try number("y"), w = try number("width"), h = try number("height")
            let alpha = try number("opacity", fallback: 1)
            guard x >= 0, y >= 0, w > 0, h > 0, w <= 1, h <= 1,
                  x + w <= 1.000001, y + h <= 1.000001, (0...1).contains(alpha) else {
                throw CaptureFailure.unavailable("Keep each overlay inside the video frame.")
            }
            return OverlayLayerDefinition(id: id, kind: kind,
                bounds: CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)),
                opacity: CGFloat(alpha), visible: item["visible"] as? Bool ?? true, arguments: item)
        }
    }
}

protocol StreamOverlaySource: AnyObject {
    var kind: String { get }
    func latestImage(at seconds: Double) -> CIImage?
    func setLive(_ live: Bool) async throws
    func stop() async
    func update(arguments: [String: Any]) async throws
    func status() -> [String: Any]
}

extension StreamOverlaySource {
    func update(arguments: [String: Any]) async throws {
        throw CaptureFailure.unavailable("Replace this overlay to change its source.")
    }
}

enum StreamOverlaySourceFactory {
    static func make(_ layer: OverlayLayerDefinition, event: @escaping ([String: Any]) -> Void) async throws -> any StreamOverlaySource {
        switch layer.kind {
        case "video": return try await VideoOverlaySource.make(layer: layer, event: event)
        case "browser": return try await BrowserOverlaySource.make(layer: layer, event: event)
        default: return try await CachedOverlaySource.make(layer: layer, event: event)
        }
    }
}

/// A single bounded cache, shared only through this lock. Raster updates coalesce
/// to at most four per second; chat/counter values must come from explicit input.
private final class CachedOverlaySource: StreamOverlaySource, @unchecked Sendable {
    let kind: String
    private let id: String
    private let lock = NSLock()
    private var cached: CIImage?
    private var phase = "configured"
    private let event: ([String: Any]) -> Void
    @MainActor private var arguments: [String: Any]
    @MainActor private var updateTask: Task<Void, Never>?
    @MainActor private var lastRaster = Date.distantPast
    @MainActor private var disposed = false

    @MainActor
    private init(layer: OverlayLayerDefinition, event: @escaping ([String: Any]) -> Void) {
        kind = layer.kind; id = layer.id; arguments = layer.arguments; self.event = event
    }
    @MainActor
    static func make(layer: OverlayLayerDefinition, event: @escaping ([String: Any]) -> Void) throws -> CachedOverlaySource {
        let source = CachedOverlaySource(layer: layer, event: event)
        try source.rasterize()
        return source
    }
    func latestImage(at seconds: Double) -> CIImage? { lock.lock(); defer { lock.unlock() }; return cached }
    func status() -> [String: Any] { lock.lock(); defer { lock.unlock() }; return ["kind": kind, "phase": phase] }
    func setLive(_ live: Bool) async throws {}
    func stop() async { await MainActor.run { self.disposed = true; self.updateTask?.cancel(); self.updateTask = nil; self.store(nil, phase: "stopped") } }
    func update(arguments incoming: [String: Any]) async throws {
        try await MainActor.run {
            guard !self.disposed else { throw CaptureFailure.unavailable("This overlay was removed.") }
            guard ["text", "chat", "counter"].contains(self.kind) else {
                throw CaptureFailure.unavailable("Replace this image overlay to change its source.")
            }
            var merged = self.arguments
            if incoming["text"] != nil { merged.removeValue(forKey: "value"); merged.removeValue(forKey: "messages") }
            if incoming["value"] != nil || incoming["messages"] != nil { merged.removeValue(forKey: "text") }
            for key in ["text", "value", "messages"] where incoming[key] != nil { merged[key] = incoming[key] }
            _ = try OverlayRasterizer.text(arguments: merged, kind: self.kind)
            self.arguments = merged
            if Date().timeIntervalSince(self.lastRaster) >= 0.25 { try self.rasterize(); return }
            guard self.updateTask == nil else { return }
            self.updateTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, !Task.isCancelled, !self.disposed else { return }
                self.updateTask = nil
                do { try self.rasterize() }
                catch { self.store(nil, phase: "failed"); self.event(["type": "streamingOverlaySourceState", "id": self.id,
                    "kind": self.kind, "phase": "failed", "message": "The overlay update could not be displayed. Shorten its content."]) }
            }
        }
    }
    @MainActor
    private func rasterize() throws {
        let image: CIImage?
        if kind == "image" { image = CIImage(cgImage: try OverlayRasterizer.image(arguments: arguments)) }
        else {
            let content = try OverlayRasterizer.text(arguments: arguments, kind: kind)
            image = content.isEmpty ? nil : CIImage(cgImage: try OverlayRasterizer.rasterize(text: content))
        }
        store(image, phase: image == nil ? "waitingForContent" : "rasterAvailable")
        lastRaster = Date()
    }
    private func store(_ image: CIImage?, phase: String) { lock.lock(); cached = image; self.phase = phase; lock.unlock() }
}

enum OverlayRasterizer {
    static func text(arguments: [String: Any], kind: String) throws -> String {
        if ["counter", "chat"].contains(kind), arguments["value"] == nil, arguments["messages"] == nil,
           let supplied = arguments["text"] as? String {
            guard !supplied.isEmpty, supplied.count <= 512, supplied.utf8.count <= 4096 else {
                throw CaptureFailure.unavailable("Shorten the provided overlay display text.")
            }
            return supplied
        }
        switch kind {
        case "counter":
            guard let value = arguments["value"] as? NSNumber,
                  CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite,
                  value.doubleValue >= 0, value.doubleValue <= 9_007_199_254_740_991,
                  floor(value.doubleValue) == value.doubleValue else {
                throw CaptureFailure.unavailable("Provide the actual nonnegative whole-number counter value.")
            }
            let label = arguments["label"] as? String ?? ""
            guard label.count <= 80 else { throw CaptureFailure.unavailable("Shorten the counter label.") }
            return label.isEmpty ? value.stringValue : "\(label): \(value.stringValue)"
        case "chat":
            guard let messages = arguments["messages"] as? [Any], messages.count <= 256 else {
                throw CaptureFailure.unavailable("Provide a bounded list of actual chat messages.")
            }
            let visible = try messages.suffix(3).map { value -> String in
                if let text = value as? String { return String(text.prefix(120)) }
                guard let message = value as? [String: Any], let text = message["text"] as? String else {
                    throw CaptureFailure.unavailable("Each chat message needs its actual text.")
                }
                let author = String((message["author"] as? String ?? "").prefix(40))
                return author.isEmpty ? String(text.prefix(120)) : "\(author): \(text.prefix(120))"
            }
            return visible.joined(separator: "\n")
        default:
            guard let text = arguments["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.count <= 512, text.utf8.count <= 4096 else {
                throw CaptureFailure.unavailable("Enter overlay text with 512 characters or fewer.")
            }
            return text
        }
    }

    @MainActor
    static func rasterize(text: String) throws -> CGImage {
        let shadow = NSShadow(); shadow.shadowColor = UIColor.black.withAlphaComponent(0.8)
        shadow.shadowOffset = CGSize(width: 0, height: 2); shadow.shadowBlurRadius = 4
        let string = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 48, weight: .semibold),
            .foregroundColor: UIColor.white, .shadow: shadow])
        let measured = string.boundingRect(with: CGSize(width: 1600, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        guard measured.width.isFinite, measured.height.isFinite, measured.height <= 1000 else {
            throw CaptureFailure.unavailable("This text is too long for an overlay. Shorten it or use fewer lines.")
        }
        let size = CGSize(width: min(1632, max(32, ceil(measured.width) + 24)), height: min(1024, max(32, ceil(measured.height) + 24)))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            string.draw(with: CGRect(x: 12, y: 12, width: size.width - 24, height: size.height - 24),
                options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
        guard let raster = image.cgImage else { throw CaptureFailure.unavailable("The overlay text could not be prepared.") }
        return raster
    }

    static func image(arguments: [String: Any]) throws -> CGImage {
        guard let path = arguments["imagePath"] as? String else { throw CaptureFailure.unavailable("Choose an image saved inside the app.") }
        let roots = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { FileManager.default.urls(for: $0, in: .userDomainMask).first }
        let file = try SandboxMediaValidator.safeURL(path: path, allowedRoots: roots)
        let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0, bytes <= 20_000_000, let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight as String] as? NSNumber else {
            throw CaptureFailure.unavailable("Choose a supported image smaller than 20 MB.")
        }
        let w = width.doubleValue, h = height.doubleValue
        guard w.isFinite, h.isFinite, w > 0, h > 0, w <= 8192, h <= 8192, w * h <= 16_777_216 else {
            throw CaptureFailure.unavailable("Choose an image with 16 megapixels or fewer.")
        }
        let options: [String: Any] = [kCGImageSourceCreateThumbnailFromImageAlways as String: true,
            kCGImageSourceCreateThumbnailWithTransform as String: true,
            kCGImageSourceThumbnailMaxPixelSize as String: 2048, kCGImageSourceShouldCacheImmediately as String: true]
        guard let raster = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CaptureFailure.unavailable("This overlay image could not be opened.")
        }
        _ = try SandboxMediaValidator.safeURL(path: path, allowedRoots: roots)
        return raster
    }
}

/// Local video uses AVAssetReader's VIDEO track only. No AVPlayer, audio track,
/// audio output, or extra capture session exists in this source.
private final class VideoOverlaySource: StreamOverlaySource, @unchecked Sendable {
    let kind = "video"
    private let id: String
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let start: CMTime
    private let duration: Double
    private let transform: CGAffineTransform
    private let looping: Bool
    private let event: ([String: Any]) -> Void
    private let worker = DispatchQueue(label: "media.stream.overlay-video", qos: .utility)
    private let lock = NSLock()
    private var live = false
    private var busy = false
    private var requested = 0.0
    private var cached: CIImage?
    private var phase = "prepared"
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var next: CMSampleBuffer?
    private var readerPosition = -Double.infinity
    private var epoch = 0
    private var disposed = false

    private init(layer: OverlayLayerDefinition, asset: AVURLAsset, track: AVAssetTrack,
                 range: CMTimeRange, transform: CGAffineTransform, event: @escaping ([String: Any]) -> Void) {
        id = layer.id; self.asset = asset; self.track = track; start = range.start; duration = range.duration.seconds
        self.transform = transform; looping = layer.arguments["loop"] as? Bool ?? false; self.event = event
    }
    static func make(layer: OverlayLayerDefinition, event: @escaping ([String: Any]) -> Void) async throws -> VideoOverlaySource {
        guard let path = layer.arguments["videoPath"] as? String else { throw CaptureFailure.unavailable("Choose a local MP4 overlay video.") }
        let roots = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { FileManager.default.urls(for: $0, in: .userDomainMask).first }
        let file = try SandboxMediaValidator.safeURL(path: path, allowedRoots: roots)
        let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes <= 512_000_000 else { throw CaptureFailure.unavailable("Choose an overlay video smaller than 512 MB.") }
        let asset = try LocalMP4Asset.open(file)
        guard let track = (try await asset.loadTracks(withMediaType: .video)).first else {
            throw CaptureFailure.unavailable("This overlay file has no video.")
        }
        let range = try await track.load(.timeRange), size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let formats = try await track.load(.formatDescriptions)
        guard !formats.isEmpty, formats.allSatisfy({ description in
            let coded = CMVideoFormatDescriptionGetDimensions(description)
            return coded.width > 0 && coded.height > 0 && coded.width <= 1920 && coded.height <= 1920 &&
                Int64(coded.width) * Int64(coded.height) <= 2_073_600
        }) else { throw CaptureFailure.unavailable("Choose a video whose coded frames are 1080p or smaller.") }
        guard range.start.isNumeric, range.duration.isNumeric, range.duration.seconds.isFinite, range.duration.seconds > 0,
              size.width > 0, size.height > 0, size.width <= 1920, size.height <= 1920,
              size.width * size.height <= 2_073_600 else { throw CaptureFailure.unavailable("Choose a 1080p or smaller overlay video.") }
        let source = VideoOverlaySource(layer: layer, asset: asset, track: track, range: range, transform: transform, event: event)
        try await source.preload()
        return source
    }
    private func preload() async throws {
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            worker.async {
                do {
                    try self.openReader(at: 0)
                    guard let sample = self.output?.copyNextSampleBuffer(), let pixels = CMSampleBufferGetImageBuffer(sample) else {
                        throw CaptureFailure.unavailable("This overlay video could not be decoded.")
                    }
                    self.lock.lock(); self.cached = CIImage(cvPixelBuffer: pixels).transformed(by: self.transform); self.lock.unlock()
                    self.reader?.cancelReading(); self.reader = nil; self.output = nil
                    completion.resume()
                } catch { completion.resume(throwing: error) }
            }
        }
    }
    func setLive(_ live: Bool) async throws {
        guard setActive(live) else { throw CaptureFailure.unavailable("This video overlay was removed.") }
        if !live { worker.async { self.reader?.cancelReading(); self.reader = nil; self.output = nil; self.next = nil } }
    }
    private func setActive(_ value: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if value, disposed { return false }
        epoch += 1; live = value; requested = 0; cached = nil; phase = value ? "decoding" : "stopped"
        return true
    }
    private func markDisposed() { lock.lock(); disposed = true; lock.unlock() }
    func stop() async { markDisposed(); try? await setLive(false) }
    func status() -> [String: Any] { lock.lock(); defer { lock.unlock() }; return ["kind": kind, "phase": phase, "loop": looping, "audioEnabled": false] }
    func latestImage(at seconds: Double) -> CIImage? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        lock.lock()
        guard live else { lock.unlock(); return nil }
        if !looping, seconds >= duration { phase = "completed"; lock.unlock(); return nil }
        let target = looping ? seconds.truncatingRemainder(dividingBy: duration) : seconds
        if looping, target < requested { cached = nil; epoch += 1 }
        requested = target
        let image = cached, launch = !busy
        busy = true
        lock.unlock()
        if launch { worker.async { self.decodeLatest() } }
        return image
    }
    private func decodeLatest() {
        lock.lock(); let target = requested, active = live, token = epoch; lock.unlock()
        defer { lock.lock(); busy = false; lock.unlock() }
        guard active else { return }
        do {
            if reader == nil || target < readerPosition || target - readerPosition > 1 {
                try openReader(at: target)
            }
            for _ in 0..<6 {
                let sample: CMSampleBuffer?
                if let queued = next { sample = queued; next = nil } else { sample = output?.copyNextSampleBuffer() }
                guard let sample else {
                    if reader?.status == .failed { throw CaptureFailure.unavailable("The overlay video decoder stopped.") }
                    break
                }
                let position = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), start).seconds
                guard position.isFinite, let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
                if position > target, readerPosition.isFinite { next = sample; break }
                readerPosition = position
                let image = CIImage(cvPixelBuffer: pixels).transformed(by: transform)
                lock.lock(); if live, epoch == token { cached = image; phase = "frameAvailable" }; lock.unlock()
            }
        } catch {
            reader?.cancelReading(); reader = nil; output = nil; next = nil
            lock.lock()
            guard epoch == token else { lock.unlock(); return }
            live = false; cached = nil; phase = "failed"; lock.unlock()
            event(["type": "streamingOverlaySourceState", "id": id, "kind": kind, "phase": "failed",
                   "message": "The video overlay could not continue. Other stream layers can continue."])
        }
    }
    private func openReader(at seconds: Double) throws {
        reader?.cancelReading(); next = nil
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw CaptureFailure.unavailable("The overlay video format cannot be decoded.") }
        reader.add(output)
        let offset = CMTime(seconds: max(0, seconds), preferredTimescale: 60_000)
        reader.timeRange = CMTimeRange(start: CMTimeAdd(start, offset),
            duration: CMTime(seconds: max(0.001, duration - seconds), preferredTimescale: 60_000))
        guard reader.startReading() else { throw CaptureFailure.unavailable("The overlay video could not be opened.") }
        self.reader = reader; self.output = output; readerPosition = -Double.infinity
    }
}

enum OverlayBrowserPolicy {
    static func validateURL(_ raw: String) throws -> (url: URL, origin: String) {
        guard raw.utf8.count <= 8192, let parts = URLComponents(string: raw),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.port == nil || (1...65535).contains(parts.port ?? 0), let url = parts.url else {
            throw CaptureFailure.unavailable("Choose an explicit HTTPS browser overlay page.")
        }
        return (url, "https://\(host.lowercased()):\(parts.port ?? 443)")
    }
    static func allowsNavigation(target: URL, mainFrame: Bool, hasTargetFrame: Bool,
                                 approvedOrigin: String, download: Bool) -> Bool {
        guard hasTargetFrame, !download,
              let valid = try? validateURL(target.absoluteString) else { return false }
        return !mainFrame || valid.origin == approvedOrigin
    }
}

/// A visible, noninteractive in-app web preview is mounted only while publishing.
/// Latest actual snapshots are cached under a lock; no per-video-frame WebKit call.
private final class BrowserOverlaySource: NSObject, StreamOverlaySource, @unchecked Sendable, WKNavigationDelegate, WKUIDelegate {
    let kind = "browser"
    private let id: String
    private let url: URL
    private let origin: String
    private let event: ([String: Any]) -> Void
    private let lock = NSLock()
    private var cached: CIImage?
    private var phase = "configured"
    private var snapshots = 0
    @MainActor private var webView: WKWebView?
    @MainActor private var host: UIView?
    @MainActor private var snapshotTask: Task<Void, Never>?
    @MainActor private var loaded = false
    @MainActor private var generation = 0
    @MainActor private var disposed = false

    private init(id: String, url: URL, origin: String, event: @escaping ([String: Any]) -> Void) {
        self.id = id; self.url = url; self.origin = origin; self.event = event; super.init()
    }
    @MainActor
    static func make(layer: OverlayLayerDefinition, event: @escaping ([String: Any]) -> Void) throws -> BrowserOverlaySource {
        guard let raw = layer.arguments["url"] as? String else {
            throw CaptureFailure.unavailable("Choose an explicit HTTPS browser overlay page.")
        }
        let approved = try OverlayBrowserPolicy.validateURL(raw)
        return BrowserOverlaySource(id: layer.id, url: approved.url, origin: approved.origin, event: event)
    }
    func latestImage(at seconds: Double) -> CIImage? { lock.lock(); defer { lock.unlock() }; return cached }
    func status() -> [String: Any] { lock.lock(); defer { lock.unlock() }; return ["kind": kind, "phase": phase, "snapshots": snapshots] }
    func setLive(_ live: Bool) async throws {
        try await MainActor.run {
            if live {
                guard !self.disposed else { throw CaptureFailure.unavailable("This browser overlay was removed.") }
                try self.mount()
            } else { self.unmount() }
        }
    }
    func stop() async { await MainActor.run { self.disposed = true; self.unmount() } }
    private func store(_ image: CIImage?, phase: String) { lock.lock(); cached = image; self.phase = phase; if image != nil { snapshots += 1 }; lock.unlock() }

    @MainActor
    private func mount() throws {
        guard webView == nil else { return }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive }).flatMap(\.windows).first(where: \.isKeyWindow) else {
            throw CaptureFailure.unavailable("Keep the app visible to use the browser overlay.")
        }
        generation += 1; loaded = false
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsInlineMediaPlayback = false
        let script = """
        (() => { const deny=()=>Promise.reject(new Error('Media playback is disabled in this overlay'));
        for(const key of ['AudioContext','webkitAudioContext']) { try { Object.defineProperty(window,key,{value:undefined,writable:false,configurable:false}); } catch(_){} }
        try { Object.defineProperty(HTMLMediaElement.prototype,'play',{value:deny,writable:false,configurable:false}); } catch(_){}
        try { if(navigator.mediaDevices) Object.defineProperty(navigator.mediaDevices,'getUserMedia',{value:deny,writable:false,configurable:false}); } catch(_){}
        })();
        """
        configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 576), configuration: configuration)
        view.isInspectable = false; view.navigationDelegate = self; view.uiDelegate = self
        view.isUserInteractionEnabled = false; view.accessibilityElementsHidden = true; view.scrollView.isScrollEnabled = false
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        view.isOpaque = false; view.backgroundColor = .clear
        let host = UIView(); host.translatesAutoresizingMaskIntoConstraints = false
        host.backgroundColor = .secondarySystemBackground; host.layer.cornerRadius = 8; host.clipsToBounds = true
        let label = UILabel(frame: CGRect(x: 8, y: 0, width: 248, height: 24))
        label.text = "Browser overlay preview"; label.font = .preferredFont(forTextStyle: .caption1)
        host.addSubview(label)
        view.transform = CGAffineTransform(scaleX: 0.25, y: 0.25)
        view.center = CGPoint(x: 128, y: 96)
        host.addSubview(view); window.addSubview(host)
        NSLayoutConstraint.activate([host.leadingAnchor.constraint(equalTo: window.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            host.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 16),
            host.widthAnchor.constraint(equalToConstant: 256), host.heightAnchor.constraint(equalToConstant: 168)])
        self.host = host; webView = view; store(nil, phase: "loading")
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
        let token = generation
        snapshotTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled, self.generation == token, let current = self.webView else { break }
                guard self.loaded else { continue }
                do {
                    let snapshot = WKSnapshotConfiguration(); snapshot.rect = CGRect(x: 0, y: 0, width: 1024, height: 576)
                    let screenScale = max(1, current.window?.screen.scale ?? UIScreen.main.scale)
                    snapshot.snapshotWidth = NSNumber(value: Double(1024 / screenScale))
                    let image = try await current.takeSnapshot(configuration: snapshot)
                    guard self.generation == token, !Task.isCancelled else { break }
                    guard let pixels = image.cgImage, pixels.width > 0, pixels.height > 0,
                          pixels.width <= 1024, pixels.height <= 576 else { self.failed(); continue }
                    // Request width accounts for display scale; the retained
                    // raster is strictly capped at 1024×576 pixels.
                    let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = false
                    let normalized = UIGraphicsImageRenderer(size: CGSize(width: 1024, height: 576), format: format).image { _ in
                        image.draw(in: CGRect(x: 0, y: 0, width: 1024, height: 576))
                    }
                    if let raster = normalized.cgImage { self.store(CIImage(cgImage: raster), phase: "snapshotAvailable") }
                    else { self.failed() }
                } catch { if self.generation == token { self.failed() } }
            }
        }
    }
    @MainActor
    private func unmount() {
        generation += 1; snapshotTask?.cancel(); snapshotTask = nil; loaded = false
        webView?.stopLoading(); webView?.navigationDelegate = nil; webView?.uiDelegate = nil
        webView?.loadHTMLString("", baseURL: nil)
        webView?.removeFromSuperview(); webView = nil; host?.removeFromSuperview(); host = nil
        store(nil, phase: "stopped")
    }
    @MainActor
    private func failed() {
        unmount()
        store(nil, phase: "failed")
        event(["type": "streamingOverlaySourceState", "id": id, "kind": kind, "phase": "failed",
            "message": "The browser overlay could not be loaded or captured. Check its page before trying again."])
    }
    @MainActor
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { if self.webView === webView { loaded = true } }
    @MainActor
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { if self.webView === webView { failed() } }
    @MainActor
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { if self.webView === webView { failed() } }
    @MainActor
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { if self.webView === webView { failed() } }
    @MainActor
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let target = action.request.url else { decisionHandler(.cancel); return }
        decisionHandler(OverlayBrowserPolicy.allowsNavigation(target: target,
            mainFrame: action.targetFrame?.isMainFrame == true, hasTargetFrame: action.targetFrame != nil,
            approvedOrigin: origin, download: action.shouldPerformDownload) ? .allow : .cancel)
    }
    @MainActor
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let mime = response.response.mimeType?.lowercased() ?? ""
        if let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            decisionHandler(.cancel)
            if response.isForMainFrame { failed() }
            return
        }
        guard response.canShowMIMEType, !mime.hasPrefix("video/"), !mime.hasPrefix("audio/"),
              let target = response.response.url,
              OverlayBrowserPolicy.allowsNavigation(target: target, mainFrame: response.isForMainFrame,
                  hasTargetFrame: true, approvedOrigin: origin, download: false) else { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }
    @MainActor
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    @MainActor
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    @MainActor
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) { completionHandler() }
    @MainActor
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) { completionHandler(false) }
    @MainActor
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) { completionHandler(nil) }
}
