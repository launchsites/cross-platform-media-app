import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Lazy, bounded-resolution thumbnail generation. Cached images are disposable;
/// original media is opened read-only and never rewritten.
enum NativeThumbnails {
    static func generate(path: String, timeSeconds: Double = 2, maxWidth: Int = 640,
                         cacheOnly: Bool = false) async throws -> [String: Any]? {
        guard timeSeconds.isFinite, timeSeconds >= 0, (64...1280).contains(maxWidth) else {
            throw CaptureFailure.unavailable("Choose a valid video position and thumbnail size.")
        }
        let manager = FileManager.default
        let roots = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { manager.urls(for: $0, in: .userDomainMask).first }
        let source = try SandboxMediaValidator.safeURL(path: path, allowedRoots: roots)
        let attributes = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let cacheKey = "v2|\(source.path)|\(attributes.fileSize ?? 0)|\(attributes.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(timeSeconds)|\(maxWidth)"
        let digest = SHA256.hash(data: Data(cacheKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MediaThumbnails", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let imageURL = directory.appendingPathComponent(digest + ".jpg")
        let metadataURL = directory.appendingPathComponent(digest + ".json")
        if manager.fileExists(atPath: imageURL.path),
           let data = try? Data(contentsOf: metadataURL),
           let metadata = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           metadata["path"] as? String == imageURL.path,
           let width = metadata["width"] as? Int, (1...maxWidth).contains(width),
           let height = metadata["height"] as? Int, (1...maxWidth).contains(height),
           let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
           CGImageSourceGetCount(source) > 0 {
            return metadata
        }
        if cacheOnly { return nil }
        let asset = try LocalMP4Asset.open(source)
        let duration = try await loadDuration(asset)
        guard duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0 else {
            throw CaptureFailure.unavailable("The video duration could not be read.")
        }
        let time = timeSeconds < duration.seconds ? timeSeconds : 0
        let frame: (image: CGImage, actualTime: CMTime)
        do {
            frame = try await image(asset, at: time, maximumDimension: maxWidth)
        } catch {
            if time == 0 || Task.isCancelled { throw error }
            frame = try await image(asset, at: 0, maximumDimension: maxWidth)
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CaptureFailure.unavailable("The video thumbnail could not be prepared.")
        }
        CGImageDestinationAddImage(destination, frame.image,
            [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw CaptureFailure.unavailable("The video thumbnail could not be saved.")
        }
        try (data as Data).write(to: imageURL, options: .atomic)
        let metadata: [String: Any] = ["path": imageURL.path, "width": frame.image.width,
            "height": frame.image.height, "actualTimeSeconds": frame.actualTime.seconds]
        try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
            .write(to: metadataURL, options: .atomic)
        return metadata
    }

    private static func loadDuration(_ asset: AVURLAsset) async throws -> CMTime {
        let timeout = Task {
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                asset.cancelLoading()
            } catch {
                // Asset metadata already loaded.
            }
        }
        defer { timeout.cancel() }
        return try await asset.load(.duration)
    }

    private static func image(_ asset: AVURLAsset, at seconds: Double,
                              maximumDimension: Int) async throws -> (image: CGImage, actualTime: CMTime) {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: CGFloat(maximumDimension), height: CGFloat(maximumDimension))
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
        let timeout = Task {
            do {
                try await Task.sleep(nanoseconds: 4_000_000_000)
                generator.cancelAllCGImageGeneration()
            } catch {
                // The generator already completed.
            }
        }
        defer { timeout.cancel() }
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 60_000))
    }
}
