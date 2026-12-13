import AVFoundation
import Foundation

/// Structural validation uses the system media parser. It does not decode every
/// frame or establish timeline accuracy, and never starts an external process.
enum SandboxMediaValidator {
    static func validate(path: String) async throws -> [String: Any] {
        let manager = FileManager.default
        let roots = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { manager.urls(for: $0, in: .userDomainMask).first }
        let file = try safeURL(path: path, allowedRoots: roots)
        let asset = try LocalMP4Asset.open(file)
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard playable, duration.isNumeric, duration.seconds > 0,
              duration.seconds.isFinite, let primary = videoTracks.first else {
            throw CaptureFailure.unavailable("This file does not contain playable video.")
        }
        for track in videoTracks {
            let formats = try await track.load(.formatDescriptions)
            guard !formats.isEmpty,
                  formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 }) else {
                throw CaptureFailure.unavailable("This shared video uses an unsupported video format. H.264 is required.")
            }
        }
        var audioDescriptions: [[String: Any]] = []
        for (index, track) in audioTracks.enumerated() {
            let formats = try await track.load(.formatDescriptions)
            guard !formats.isEmpty,
                  formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kAudioFormatMPEG4AAC }) else {
                throw CaptureFailure.unavailable("This shared video uses an unsupported audio format. AAC is required.")
            }
            guard let description = formats.first,
                  let audio = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  audio.mSampleRate.isFinite, (8000...384000).contains(audio.mSampleRate),
                  abs(audio.mSampleRate.rounded() - audio.mSampleRate) < 0.000001,
                  (1...32).contains(audio.mChannelsPerFrame) else {
                throw CaptureFailure.unavailable("This shared video has invalid audio metadata.")
            }
            audioDescriptions.append(["index": index, "name": "Audio \(index + 1)",
                "role": "unknown", "codec": "aac", "sampleRate": Int(audio.mSampleRate.rounded()),
                "channels": Int(audio.mChannelsPerFrame)])
        }
        let videoRange = try await primary.load(.timeRange)
        guard videoRange.duration.isNumeric, videoRange.duration.seconds.isFinite,
              videoRange.duration.seconds > 0 else {
            throw CaptureFailure.unavailable("This video has invalid picture timing.")
        }
        let size = try await primary.load(.naturalSize)
        let rate = try await primary.load(.nominalFrameRate)
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0, size.width <= 16_384, size.height <= 16_384,
              rate.isFinite, rate >= 0, rate <= 1_000 else {
            throw CaptureFailure.unavailable("This video has invalid picture metadata.")
        }
        // Check sandbox boundaries a second time after asynchronous parsing.
        _ = try safeURL(path: path, allowedRoots: roots)
        return ["playable": true, "durationSeconds": duration.seconds,
                "videoDurationSeconds": videoRange.duration.seconds,
                "width": Int(size.width.rounded()), "height": Int(size.height.rounded()),
                "frameRate": Double(rate), "audioTrackCount": audioTracks.count, "audioTracks": audioDescriptions,
                "videoCodec": "h264", "audioCodec": audioTracks.isEmpty ? NSNull() : ("aac" as Any),
                "validation": "structuralNative", "fullDecodeVerified": false]
    }

    /// Restrict imports to regular files below app Documents/Application Support.
    /// System-level aliases such as /var -> /private/var are resolved at the root;
    /// symlinks inside those app-owned roots are rejected rather than followed.
    static func safeURL(path: String, allowedRoots: [URL]) throws -> URL {
        let requested = try safeItemURL(path: path, allowedRoots: allowedRoots)
        let values = try requested.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0 else {
            throw CaptureFailure.unavailable("This video is missing or empty. Download it again.")
        }
        return requested
    }

    /// Path boundary validation shared by file sharing and media parsing.
    static func safeItemURL(path: String, allowedRoots: [URL]) throws -> URL {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else {
            throw CaptureFailure.unavailable("Choose a video saved inside the app.")
        }
        let requested = URL(fileURLWithPath: path)
        let resolved = requested.resolvingSymlinksInPath()
        let roots = allowedRoots.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        guard let root = roots.first(where: { resolved.path.hasPrefix($0.path + "/") }) else {
            throw CaptureFailure.unavailable("Choose a video saved inside the app.")
        }
        var cursor = requested
        while cursor.path != "/" {
            let values = try cursor.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw CaptureFailure.unavailable("Linked files cannot be used. Import a copy of the video instead.")
            }
            if cursor.resolvingSymlinksInPath().path == root.path { break }
            cursor.deleteLastPathComponent()
        }
        return resolved
    }
}
