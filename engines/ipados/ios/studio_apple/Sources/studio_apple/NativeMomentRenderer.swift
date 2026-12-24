import AVFoundation
import Foundation

/// Synchronized exports share one edit window. Independent exports keep
/// each clip's own timing. Only the first (game mix) audio track is used.
struct NativeMomentRenderer {
    private let mediaRoots: [URL]
    private let exportRoot: URL

    init(documents: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0],
         support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
        mediaRoots = [documents, support]
        exportRoot = documents.appendingPathComponent("Exports", isDirectory: true)
    }

    private struct Slice {
        let url: URL?
        let offset: CMTime
        let duration: CMTime
    }

    private struct Lane {
        let slices: [Slice]
        let label: String
        let durationUs: Int64
    }

    private func parse(_ arguments: [String: Any]) throws -> [Lane] {
        let independent = arguments["independent"] as? Bool == true
        if independent && arguments["voices"] != nil {
            throw CaptureFailure.unavailable("Choose a synchronized export to include shared voices.")
        }
        let limit = independent ? 256 : 32
        guard let rows = arguments["lanes"] as? [[String: Any]], (1...limit).contains(rows.count) else {
            throw CaptureFailure.unavailable(independent ? "Choose up to 256 videos." : "Choose up to 32 viewpoints.")
        }
        var reference: Int64?
        var sliceCount = 0
        var durationUs: Int64 = 0
        return try rows.enumerated().map { index, row in
            guard let slices = row["slices"] as? [[String: Any]], (1...4096).contains(slices.count) else {
                throw CaptureFailure.unavailable("Choose fewer clips for this export.")
            }
            sliceCount += slices.count
            if independent && sliceCount > 16_384 {
                throw CaptureFailure.unavailable("Choose fewer clips for this export.")
            }
            var total: Int64 = 0
            let lane: [Slice] = try slices.map { item in
                guard let offset = item["offsetUs"] as? Int64, (0...86_400_000_000).contains(offset),
                      let duration = item["durationUs"] as? Int64, (1...86_400_000_000).contains(duration),
                      let path = item["path"], path is NSNull || path is String else {
                    throw CaptureFailure.unavailable("The clip timing is incomplete.")
                }
                total += duration
                var url: URL?
                if let path = path as? String {
                    let file = try SandboxMediaValidator.safeURL(path: path, allowedRoots: mediaRoots)
                    guard ["mp4", "mov", "m4v"].contains(file.pathExtension.lowercased()) else {
                        throw CaptureFailure.unavailable("Choose a downloaded video.")
                    }
                    url = file
                }
                return Slice(url: url, offset: CMTime(value: offset, timescale: 1_000_000),
                             duration: CMTime(value: duration, timescale: 1_000_000))
            }
            guard (33_334...86_400_000_000).contains(total) else {
                throw CaptureFailure.unavailable("Choose clips between one video frame and 24 hours.")
            }
            durationUs += total
            if independent {
                guard durationUs <= 172_800_000_000 else {
                    throw CaptureFailure.unavailable("Choose up to 48 hours of video at a time.")
                }
            } else if let reference, reference != total {
                throw CaptureFailure.unavailable("Every viewpoint needs the same clip length.")
            }
            reference = total
            var label = String(format: "Player %02d", index + 1)
            if independent {
                label = "Clip " + String(index + 1)
                if let name = row["name"] as? String, name.utf8.count <= 80,
                   !name.isEmpty, name.unicodeScalars.allSatisfy({
                       CharacterSet.alphanumerics.contains($0) || " _-".unicodeScalars.contains($0)
                   }), name.rangeOfCharacter(from: .alphanumerics) != nil {
                    label = name.trimmingCharacters(in: .whitespaces)
                }
            }
            return Lane(slices: lane, label: label, durationUs: total)
        }
    }

    func render(_ arguments: [String: Any]) async throws -> String {
        let lanes = try parse(arguments)
        let fm = FileManager.default
        try fm.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        let root = try SandboxMediaValidator.safeItemURL(path: exportRoot.path, allowedRoots: mediaRoots)
        let id = UUID().uuidString
        let stage = root.appendingPathComponent(".moments-" + id, isDirectory: true)
        let final = root.appendingPathComponent("Highlights-" + String(id.prefix(8)), isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let silence = stage.appendingPathComponent("silence.caf")
        let longest = lanes.map(\.durationUs).max() ?? 0
        try Self.writeSilence(to: silence, duration: CMTime(value: longest, timescale: 1_000_000))
        let blank = AVURLAsset(url: silence, options: LocalMP4Asset.options)
        // Photos accepts up to 32 entries per manifest, or numbered Session
        // folders containing such manifests. Keep all batches in one staging
        // folder so a failed export cannot publish a partially finished set.
        for start in stride(from: 0, to: lanes.count, by: 32) {
            let folder = lanes.count <= 32 ? stage : stage.appendingPathComponent(
                String(format: "Session%02d", start / 32 + 1), isDirectory: true)
            if lanes.count > 32 {
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            }
            var manifest: [[String: String]] = []
            for index in start..<min(start + 32, lanes.count) {
                try Task.checkCancellation()
                let lane = lanes[index]
                let name = String(format: "%02d ", index - start + 1) + lane.label + " Gameplay.mp4"
                try await renderLane(lane.slices, silence: blank, output: folder.appendingPathComponent(name))
                manifest.append(["videoFile": name])
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "schemaVersion": 1, "engine": "avfoundation", "recordings": manifest
            ])
            try data.write(to: folder.appendingPathComponent("Recording Manifest.json"), options: .atomic)
        }
        if let raw = arguments["voices"] {
            guard let voices = raw as? [[String: Any]], voices.count <= 4096 else {
                throw CaptureFailure.unavailable("Choose fewer voice clips.")
            }
            if !voices.isEmpty {
                let total = lanes[0].durationUs
                try writeDialogue(voices, duration: total, to: stage.appendingPathComponent("Voices.m4a"))
            }
        }
        try fm.removeItem(at: silence)
        try fm.moveItem(at: stage, to: final)
        return final.path
    }

    /// The bot already mixes, normalizes and pads each 48 kHz mono take.
    /// Assemble the chosen ranges once, independently of each game mix.
    private func writeDialogue(_ slices: [[String: Any]], duration: Int64, to url: URL) throws {
        let root = mediaRoots[0].appendingPathComponent("Discord Voice", isDirectory: true)
        let failure = CaptureFailure.unavailable("A saved voice clip is unavailable. Check its original recording.")
        let format: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000]
        let out = try AVAudioFile(forWriting: url, settings: format)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: 48_000),
              let samples = buffer.floatChannelData else { throw failure }
        var position: Int64 = 0
        func frames(_ us: Int64) -> Int64 { (us * 48 + 500) / 1000 }
        for slice in slices {
            guard let path = slice["path"], let offset = slice["offsetUs"] as? Int64,
                  (0...86_400_000_000).contains(offset), let length = slice["durationUs"] as? Int64,
                  length > 0, length <= duration - position else { throw failure }
            var remaining = frames(position + length) - frames(position)
            var input: AVAudioFile?
            if let text = path as? String {
                let file = try SandboxMediaValidator.safeURL(path: text, allowedRoots: mediaRoots)
                let parent = file.deletingLastPathComponent()
                let documents = mediaRoots[0].resolvingSymlinksInPath()
                if file.path.hasPrefix(documents.path + "/") {
                    guard file.lastPathComponent == "Voices.wav",
                          parent.deletingLastPathComponent().path == root.resolvingSymlinksInPath().path,
                          parent.lastPathComponent.range(of: "^Game-[a-zA-Z0-9_-]{1,128}-[a-zA-Z0-9_-]{1,32}$",
                                                          options: .regularExpression) != nil else { throw failure }
                } else {
                    // Only the dedicated validated downloads layout. A recovery
                    // copy may have the generated Restored-UUID- prefix.
                    let cache = mediaRoots[1].resolvingSymlinksInPath().appendingPathComponent("shared-files")
                    let workspace = parent.deletingLastPathComponent()
                    guard workspace.deletingLastPathComponent().path == cache.path,
                          UUID(uuidString: workspace.lastPathComponent) != nil,
                          parent.lastPathComponent.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                          file.lastPathComponent.range(of: "^(Restored-[a-fA-F0-9-]{36}-)?Voices[.]wav$",
                                                       options: .regularExpression) != nil else { throw failure }
                }
                let reader = try AVAudioFile(forReading: file)
                guard reader.processingFormat == out.processingFormat,
                      reader.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
                      reader.fileFormat.streamDescription.pointee.mBitsPerChannel == 16,
                      frames(offset) + remaining <= reader.length + 1 else { throw failure }
                reader.framePosition = frames(offset)
                input = reader
            } else if !(path is NSNull) { throw failure }
            while remaining > 0 {
                try Task.checkCancellation()
                let count = AVAudioFrameCount(min(remaining, Int64(buffer.frameCapacity)))
                if let input {
                    try input.read(into: buffer, frameCount: count)
                    if buffer.frameLength < count {
                        guard remaining == Int64(count) && buffer.frameLength + 1 == count else { throw failure }
                        samples[0][Int(buffer.frameLength)] = 0
                    }
                } else {
                    samples[0].update(repeating: 0, count: Int(count))
                }
                buffer.frameLength = count
                try out.write(from: buffer)
                remaining -= Int64(count)
            }
            position += length
        }
        guard position == duration else { throw failure }
    }

    private static func writeSilence(to url: URL, duration: CMTime) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000),
              let samples = buffer.floatChannelData else {
            throw CaptureFailure.unavailable("Couldn’t prepare silent audio.")
        }
        buffer.frameLength = 48_000
        for channel in 0..<2 { samples[channel].update(repeating: 0, count: 48_000) }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        for _ in 0..<min(30, Int(ceil(duration.seconds))) {
            try file.write(from: buffer)
        }
    }

    private func renderLane(_ lane: [Slice], silence: AVURLAsset, output: URL) async throws {
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let silentTrack = try await silence.loadTracks(withMediaType: .audio).first else {
            throw CaptureFailure.unavailable("Couldn’t prepare this viewpoint.")
        }

        var instructions: [AVMutableVideoCompositionInstruction] = []
        var cursor = CMTime.zero
        var frameRate = 30
        let canvas = CGSize(width: 1920, height: 1080)
        var hasPicture = false
        var hasAudio = false
        for slice in lane {
            try Task.checkCancellation()
            let end = cursor + slice.duration
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, end: end)
            instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
            instruction.layerInstructions = []
            if let url = slice.url {
                let source = try LocalMP4Asset.open(url)
                guard let picture = try await source.loadTracks(withMediaType: .video).first else {
                    throw CaptureFailure.unavailable("A clip has no picture. Download that recording again.")
                }
                let available = try await picture.load(.timeRange)
                let start = available.start + slice.offset
                let length = min(slice.duration, available.end - start)
                guard length.isNumeric, length > .zero, (slice.duration - length).seconds <= 0.05 else {
                    throw CaptureFailure.unavailable("A clip extends beyond the available recording.")
                }
                let range = CMTimeRange(start: start, duration: length)
                try video.insertTimeRange(range, of: picture, at: cursor)
                let size = try await picture.load(.naturalSize)
                let rotation = try await picture.load(.preferredTransform)
                let bounds = CGRect(origin: .zero, size: size).applying(rotation)
                let coded = try await picture.load(.formatDescriptions)
                guard !coded.isEmpty, coded.allSatisfy({ description in
                    let dimensions = CMVideoFormatDescriptionGetDimensions(description)
                    return (1...4096).contains(dimensions.width) && (1...4096).contains(dimensions.height)
                        && Int64(dimensions.width) * Int64(dimensions.height) <= 8_847_360
                }), bounds.width >= 1, bounds.height >= 1, bounds.width <= 4096, bounds.height <= 4096,
                      bounds.width * bounds.height <= 8_847_360, bounds.minX.isFinite, bounds.minY.isFinite,
                      [rotation.a, rotation.b, rotation.c, rotation.d, rotation.tx, rotation.ty]
                          .allSatisfy({ $0.isFinite && abs($0) <= 8192 }) else {
                    throw CaptureFailure.unavailable("This video has an invalid picture size.")
                }
                let scale = min(canvas.width / bounds.width, canvas.height / bounds.height)
                let transform = rotation.concatenating(CGAffineTransform(scaleX: scale, y: scale))
                    .concatenating(CGAffineTransform(translationX: canvas.width / 2 - bounds.midX * scale,
                                                    y: canvas.height / 2 - bounds.midY * scale))
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
                layer.setTransform(transform, at: cursor)
                instruction.layerInstructions = [layer]
                hasPicture = true
                if try await picture.load(.nominalFrameRate) >= 50 { frameRate = 60 }
                if let audio = try await source.loadTracks(withMediaType: .audio).first {
                    let overlap = CMTimeRangeGetIntersection(range, otherRange: try await audio.load(.timeRange))
                    if overlap.isValid && !overlap.isEmpty {
                        try sound.insertTimeRange(overlap, of: audio, at: cursor + (overlap.start - start))
                        hasAudio = true
                    }
                }
            }
            instructions.append(instruction)
            cursor = end
        }
        guard hasPicture else { throw CaptureFailure.unavailable("A viewpoint has no footage for these clips.") }
        // A silent bed anchors both ends even when an entire clip has no sound.
        guard let bed = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw CaptureFailure.unavailable("Couldn’t prepare the audio timeline.")
        }
        // Reuse unscaled samples. Time stretching a short silent track can
        // leave the audio render shorter than a long or mostly empty lane.
        let block = try await silentTrack.load(.timeRange)
        guard block.duration.isNumeric, block.duration >= CMTime(value: 1, timescale: 2) else {
            throw CaptureFailure.unavailable("Couldn’t prepare silent audio.")
        }
        var position = CMTime.zero
        while position < cursor {
            try Task.checkCancellation()
            let length = min(block.duration, cursor - position)
            try bed.insertTimeRange(CMTimeRange(start: block.start, duration: length),
                                    of: silentTrack, at: position)
            position = position + length
        }
        if !hasAudio { composition.removeTrack(sound) }
        if video.timeRange.end < cursor {
            video.insertEmptyTimeRange(CMTimeRange(start: video.timeRange.end, end: cursor))
        }
        let plan = AVMutableVideoComposition()
        plan.renderSize = canvas
        plan.frameDuration = CMTime(value: 1, timescale: Int32(frameRate))
        plan.instructions = instructions
        guard let writer = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality),
              writer.supportedFileTypes.contains(.mp4) else {
            throw CaptureFailure.unavailable("This device cannot export the selected clips.")
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = (hasAudio ? [sound, bed] : [bed]).map { track in
            let input = AVMutableAudioMixInputParameters(track: track)
            input.setVolume(1, at: .zero)
            return input
        }
        writer.timeRange = CMTimeRange(start: .zero, duration: cursor)
        writer.audioMix = mix
        writer.videoComposition = plan
        writer.outputURL = output
        writer.outputFileType = .mp4
        writer.shouldOptimizeForNetworkUse = true
        await writer.export()
        guard writer.status == .completed else {
            throw writer.error ?? CaptureFailure.unavailable("The clips couldn’t be saved.")
        }
        let check = try LocalMP4Asset.open(output)
        let picture = try await check.loadTracks(withMediaType: .video).first?.load(.timeRange)
        let audio = try await check.loadTracks(withMediaType: .audio).first?.load(.timeRange)
        guard [picture, audio].allSatisfy({ range in
            guard let range else { return false }
            return abs(range.start.seconds) < 0.06 && abs(range.end.seconds - cursor.seconds) < 0.06
                && abs(range.duration.seconds - cursor.seconds) < 0.06
        }) else {
            #if DEBUG
            print("Highlight expected seconds", cursor.seconds, "picture", picture as Any, "audio", audio as Any)
            #endif
            throw CaptureFailure.unavailable("This export did not preserve clip timing. The originals are safe.")
        }
    }
}
