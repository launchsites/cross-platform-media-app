import AVFoundation
import CryptoKit
import Foundation

/// Offline, resumable H.264/AAC splitting. Project archives are never byte-split.
/// All output ranges begin at source sync samples and use passthrough encoding;
/// each normal MP4 is fully decoded and hash-verified before publication.
final class NativeFinishedMediaSplitter {
    private let lock = NSLock()
    private var active: [String: SplitControl] = [:]
    private var cancelledBeforeStart: Set<String> = []
    private let event: ([String: Any]) -> Void
    init(event: @escaping ([String: Any]) -> Void) { self.event = event }

    var hasActiveOperation: Bool { lock.lock(); defer { lock.unlock() }; return !active.isEmpty }

    func cancel(operationId: String) {
        guard let id = UUID(uuidString: operationId)?.uuidString.lowercased() else { return }
        lock.lock()
        let control = active[id]
        if control == nil {
            if cancelledBeforeStart.count >= 64 { cancelledBeforeStart.removeAll() }
            cancelledBeforeStart.insert(id)
        }
        lock.unlock()
        control?.cancel()
    }

    func split(arguments: [String: Any]) async throws -> [String: Any] {
        let id = try uuid(arguments["operationId"])
        let exportId = try uuid(arguments["exportId"])
        guard let path = arguments["path"] as? String,
              let rawBytes = arguments["maxBytes"] as? NSNumber else { throw SplitFailure.invalid }
        let maxBytes = rawBytes.int64Value
        let seconds = (arguments["segmentSeconds"] as? NSNumber)?.doubleValue ?? 300
        guard maxBytes >= 1_000_000, maxBytes <= 1_800_000_000,
              rawBytes.doubleValue == Double(maxBytes), seconds.isFinite, seconds >= 1, seconds <= 300 else {
            throw SplitFailure.invalid
        }
        let control = try begin(id)
        defer { finish(id) }
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let jobDirectory = support.appendingPathComponent("FinishedMediaSplits", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        let stage = jobDirectory.appendingPathComponent("parts", isDirectory: true)
        let journalURL = jobDirectory.appendingPathComponent("Job.json")
        let outputRoot = manager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SharedMedia", isDirectory: true)
        let target = outputRoot.appendingPathComponent(exportId, isDirectory: true)
        try manager.createDirectory(at: support, withIntermediateDirectories: true)
        try makeDirectory(jobDirectory, root: support)
        let source = URL(fileURLWithPath: path)
        let asset = try LocalMP4Asset.open(source)
        let validation = try await SandboxMediaValidator.validate(path: source.path)
        let sourceBytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard sourceBytes > 0 else { throw SplitFailure.invalid }
        let digest = try hash(source, control: control) { value in
            self.progress(id, "Checking original", value: value)
        }
        guard try source.resourceValues(forKeys: [.fileSizeKey]).fileSize == sourceBytes else { throw SplitFailure.changed }
        if let expected = arguments["expectedSha256"] as? String, expected.lowercased() != digest {
            throw SplitFailure.changed
        }
        let duration = try await asset.load(.duration)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        guard videos.count == 1, let video = videos.first, audios.count <= 8,
              duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0,
              duration.seconds <= 86_400 else { throw SplitFailure.unsupported }
        // Sharing an original that already fits never changes its bytes/container.
        if sourceBytes <= maxBytes {
            var part = validation
            part["index"] = 0; part["file"] = source.lastPathComponent
            part["path"] = source.path; part["bytes"] = sourceBytes; part["sha256"] = digest
            part["startSeconds"] = 0; part["endSeconds"] = duration.seconds
            return ["directory": source.deletingLastPathComponent().path, "preservedOriginal": true,
                "parts": [part], "manifest": ["schemaVersion": 1, "kind": "finishedMediaOriginal",
                    "id": exportId, "originalSha256": digest, "originalBytes": sourceBytes,
                    "fullDecodeVerified": false, "validation": "structuralNative"]]
        }
        // Bound decoder surfaces before any full decode; naturalSize alone can
        // differ from coded dimensions in a movie's track metadata.
        let descriptions = try await video.load(.formatDescriptions)
        guard !descriptions.isEmpty, descriptions.allSatisfy({ description in
            let size = CMVideoFormatDescriptionGetDimensions(description)
            return size.width > 0 && size.height > 0 && size.width <= 4096 && size.height <= 4096 &&
                Int64(size.width) * Int64(size.height) <= 8_847_360
        }) else { throw SplitFailure.unsupported }
        let videoRange = try await video.load(.timeRange)
        guard abs(videoRange.start.seconds) <= 0.000001 else { throw SplitFailure.unsupported }
        let allTracks = [video] + audios
        var journal: SplitJournal
        if manager.fileExists(atPath: journalURL.path) {
            _ = try SandboxMediaValidator.safeURL(path: journalURL.path, allowedRoots: [jobDirectory])
            guard let size = try journalURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= 4_194_304 else { throw SplitFailure.invalid }
            let bytes = try Data(contentsOf: journalURL)
            guard bytes.count == size else { throw SplitFailure.changed }
            journal = try JSONDecoder().decode(SplitJournal.self, from: bytes)
            guard journal.schemaVersion == 1, journal.operationId == id, journal.exportId == exportId,
                  journal.sourceSha256 == digest, journal.sourceBytes == sourceBytes,
                  journal.maxBytes == maxBytes, journal.segmentSeconds == seconds,
                  journal.audioTrackCount == audios.count, journal.sourceName == source.lastPathComponent,
                  abs(journal.duration - duration.seconds) < 0.000001 else { throw SplitFailure.changed }
        } else {
            guard !manager.fileExists(atPath: target.path) else { throw SplitFailure.conflict }
            try makeDirectory(stage, root: support)
            let groups = try await index(asset: asset, video: video, audio: audios,
                duration: duration, sourceBytes: sourceBytes, operationId: id, control: control)
            let plan = try plan(groups: groups, duration: duration, maxBytes: maxBytes, seconds: seconds)
            journal = SplitJournal(schemaVersion: 1, operationId: id, exportId: exportId,
                sourceSha256: digest, sourceBytes: sourceBytes, sourceName: source.lastPathComponent,
                maxBytes: maxBytes, segmentSeconds: seconds, duration: duration.seconds,
                audioTrackCount: audios.count, ranges: plan, completed: [], published: false)
            try save(journal, to: journalURL)
        }
        try validateJournal(journal)
        if journal.published {
            return try await publishedResult(target: target, journal: journal, control: control)
        }
        // A crash can occur after atomic directory publication but before journal update.
        if manager.fileExists(atPath: target.path) {
            let result = try await publishedResult(target: target, journal: journal, control: control)
            journal.published = true; try save(journal, to: journalURL)
            return result
        }
        try makeDirectory(stage, root: support)
        if let capacity = try stage.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage {
            let existing = journal.completed.reduce(Int64(0)) { $0 + $1.bytes }
            let needed = max(0, Int64(sourceBytes) - existing) + maxBytes + CapturePolicy.finalizationReserveBytes
            guard capacity > needed else { throw SplitFailure.storage }
        }
        let base = safeName(source.deletingPathExtension().lastPathComponent)
        var position = 0
        while position < journal.ranges.count {
            try control.check()
            let range = journal.ranges[position]
            let filename = String(format: "%@_Part%03d.mp4", base, position + 1)
            let output = stage.appendingPathComponent(filename)
            if let completed = journal.completed.first(where: { $0.index == position }) {
                guard completed.file == filename, completed.bytes <= maxBytes,
                      manager.fileExists(atPath: output.path),
                      try hash(output, control: control) == completed.sha256 else { throw SplitFailure.changed }
                _ = try await SandboxMediaValidator.validate(path: output.path)
                position += 1
                continue
            }
            let partial = stage.appendingPathComponent(".\(filename).pending.mp4")
            // Only our exact, never-published processing output is replaced on retry.
            if manager.fileExists(atPath: partial.path) { try manager.removeItem(at: partial) }
            if manager.fileExists(atPath: output.path) {
                // Export completed before its journal commit. Verify rather than overwrite.
                let verified = try await inspectPart(output, expectedRange: range, audioCount: audios.count,
                    operationId: id, index: position, control: control)
                guard verified.bytes <= maxBytes else { throw SplitFailure.changed }
                journal.completed.append(verified); try save(journal, to: journalURL)
                position += 1; continue
            }
            let composition = try await compose(tracks: allTracks, range: range.timeRange)
            try await export(composition, destination: partial, operationId: id,
                index: position, control: control)
            let bytes = Int64(try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            if bytes > maxBytes {
                // Actual muxed bytes are authoritative. Retry this range at an earlier
                // keyframe; previously completed parts and originals are untouched.
                let sync = try await syncTimes(asset: asset, video: video, duration: duration,
                    control: control, operationId: id)
                let midpoint = (range.start.seconds + range.end.seconds) / 2
                let candidates = sync.filter { $0 > range.start && $0 < range.end }
                guard let cut = candidates.min(by: { abs($0.seconds - midpoint) < abs($1.seconds - midpoint) }),
                      journal.ranges.count < 4096 else { throw SplitFailure.gopTooLarge }
                try manager.removeItem(at: partial)
                journal.ranges.replaceSubrange(position...position, with: [
                    SplitRange(start: range.start, end: cut), SplitRange(start: cut, end: range.end)])
                try save(journal, to: journalURL)
                continue
            }
            let verified = try await inspectPart(partial, expectedRange: range, audioCount: audios.count,
                operationId: id, index: position, control: control)
            guard verified.bytes > 0, verified.bytes <= maxBytes else { throw SplitFailure.gopTooLarge }
            try manager.moveItem(at: partial, to: output)
            journal.completed.append(SplitPart(index: position, file: filename, bytes: verified.bytes,
                sha256: verified.sha256, start: range.start.seconds, end: range.end.seconds,
                videoDurationSeconds: verified.videoDurationSeconds, audioTrackCount: verified.audioTrackCount,
                decodedVideoFrames: verified.decodedVideoFrames, decodedAudioSamples: verified.decodedAudioSamples))
            try save(journal, to: journalURL)
            position += 1
        }
        // A source edited/replaced during preparation must never be published as
        // the original hash. This second bounded read also rechecks the sandbox.
        _ = try LocalMP4Asset.open(source)
        guard try hash(source, control: control) == digest,
              try source.resourceValues(forKeys: [.fileSizeKey]).fileSize == sourceBytes else { throw SplitFailure.changed }
        let manifest = manifest(journal)
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .prettyPrinted])
            .write(to: stage.appendingPathComponent("Shared Media Manifest.json"), options: .atomic)
        try control.check()
        try makeDirectory(outputRoot, root: manager.urls(for: .documentDirectory, in: .userDomainMask)[0])
        guard !manager.fileExists(atPath: target.path) else { throw SplitFailure.conflict }
        try manager.moveItem(at: stage, to: target)
        journal.published = true; try save(journal, to: journalURL)
        progress(id, "Completed", value: 1)
        _ = validation // Source structural validation is required before packet indexing.
        return try await publishedResult(target: target, journal: journal, control: control)
    }

    private func index(asset: AVAsset, video: AVAssetTrack, audio: [AVAssetTrack], duration: CMTime,
                       sourceBytes: Int, operationId: String, control: SplitControl) async throws -> [SplitGOP] {
        let sync = try await syncTimes(asset: asset, video: video, duration: duration,
            control: control, operationId: operationId)
        var groups = sync.map { SplitGOP(start: $0, bytes: 0) }
        var packets = 0
        var payload: Int64 = 0
        for (trackIndex, track) in ([video] + audio).enumerated() {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw SplitFailure.unsupported }
            reader.add(output); try control.start(reader: reader)
            defer { reader.cancelReading(); control.reader(nil) }
            while let sample = output.copyNextSampleBuffer() {
                try control.check()
                // AVAssetReader may batch compressed packets, including packets
                // on opposite sides of a GOP boundary. Account for each packet's
                // own timing and byte size rather than the whole buffer at its first PTS.
                let count = CMSampleBufferGetNumSamples(sample)
                // Reader boundary/flush markers contain no packets and may have invalid PTS.
                if count == 0 { continue }
                guard count > 0, count <= 2_000_000 - packets else { throw SplitFailure.unsupported }
                for sampleIndex in 0..<count {
                    try control.check(); packets += 1
                    let pts = try sampleTime(sample, at: sampleIndex)
                    let bytes = CMSampleBufferGetSampleSize(sample, at: sampleIndex)
                    let next = payload.addingReportingOverflow(Int64(bytes))
                    guard !next.overflow, next.partialValue <= Int64(sourceBytes) * 2 + 67_108_864 else { throw SplitFailure.invalid }
                    payload = next.partialValue
                    let index = bucket(pts, in: sync)
                    groups[index].bytes += Int64(bytes)
                    if packets % 240 == 0 { progress(operationId, "Inspecting media track \(trackIndex + 1)",
                        value: min(1, max(0, pts.seconds / duration.seconds))) }
                }
            }
            try control.check()
            guard reader.status == .completed else { throw reader.error ?? SplitFailure.decode }
        }
        return groups
    }

    private func syncTimes(asset: AVAsset, video: AVAssetTrack, duration: CMTime,
                           control: SplitControl, operationId: String) async throws -> [CMTime] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw SplitFailure.unsupported }
        reader.add(output); try control.start(reader: reader)
        defer { reader.cancelReading(); control.reader(nil) }
        var result: [CMTime] = [.zero]
        var packets = 0
        while let sample = output.copyNextSampleBuffer() {
            try control.check()
            let count = CMSampleBufferGetNumSamples(sample)
            if count == 0 { continue }
            guard count > 0, count <= 2_000_000 - packets else { throw SplitFailure.unsupported }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
            guard attachments == nil || attachments?.count == count else { throw SplitFailure.invalid }
            for sampleIndex in 0..<count {
                try control.check(); packets += 1
                let time = try sampleTime(sample, at: sampleIndex)
                let notSync = attachments?[sampleIndex][kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false
                if packets == 1, notSync || abs(time.seconds) > 0.000001 { throw SplitFailure.unsupported }
                if !notSync, time > .zero, time < duration {
                    guard result.count < 100_000 else { throw SplitFailure.unsupported }
                    result.append(time)
                }
                if packets % 240 == 0 { progress(operationId, "Finding playable boundaries", value: min(1, max(0, time.seconds / duration.seconds))) }
            }
        }
        try control.check()
        guard reader.status == .completed else { throw reader.error ?? SplitFailure.decode }
        result.sort { $0 < $1 }
        var unique: [CMTime] = []
        for point in result where unique.last.map({ CMTimeCompare($0, point) != 0 }) ?? true { unique.append(point) }
        guard unique.count <= 100_000 else { throw SplitFailure.unsupported }
        return unique
    }

    private func sampleTime(_ sample: CMSampleBuffer, at index: Int) throws -> CMTime {
        // A movie edit can shift a sync frame by its composition offset.
        // AVAssetExportSession takes the edited presentation timeline.
        if index == 0, CMSampleBufferGetNumSamples(sample) == 1 {
            let output = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            guard output.isNumeric, output.seconds.isFinite else { throw SplitFailure.invalid }
            return output
        }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &timing) == noErr,
              timing.presentationTimeStamp.isNumeric,
              timing.presentationTimeStamp.seconds.isFinite else { throw SplitFailure.invalid }
        return timing.presentationTimeStamp
    }

    private func plan(groups: [SplitGOP], duration: CMTime, maxBytes: Int64, seconds: Double) throws -> [SplitRange] {
        let budget = maxBytes - max(262_144, maxBytes / 10)
        var start = CMTime.zero
        var bytes: Int64 = 0
        var result: [SplitRange] = []
        for (index, group) in groups.enumerated() {
            guard group.bytes < budget else { throw SplitFailure.gopTooLarge }
            if index > 0, (bytes + group.bytes >= budget || group.start.seconds - start.seconds >= seconds) {
                result.append(SplitRange(start: start, end: group.start)); start = group.start; bytes = 0
            }
            bytes += group.bytes
        }
        result.append(SplitRange(start: start, end: duration))
        guard result.count <= 4096 else { throw SplitFailure.unsupported }
        return result
    }

    private func compose(tracks: [AVAssetTrack], range: CMTimeRange) async throws -> AVMutableComposition {
        let result = AVMutableComposition()
        for track in tracks {
            let original = try await track.load(.timeRange)
            let intersection = CMTimeRangeGetIntersection(original, otherRange: range)
            guard intersection.duration > .zero,
                  let target = result.addMutableTrack(withMediaType: track.mediaType,
                    preferredTrackID: kCMPersistentTrackID_Invalid) else { throw SplitFailure.unsupported }
            try target.insertTimeRange(intersection, of: track, at: CMTimeSubtract(intersection.start, range.start))
            target.preferredTransform = try await track.load(.preferredTransform)
        }
        return result
    }

    private func export(_ asset: AVAsset, destination: URL, operationId: String,
                        index: Int, control: SplitControl) async throws {
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              exporter.supportedFileTypes.contains(.mp4) else { throw SplitFailure.unsupported }
        exporter.outputURL = destination; exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        let monitoring = Task {
            while !Task.isCancelled {
                self.progress(operationId, "Preparing part \(index + 1)", value: Double(exporter.progress))
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        defer { monitoring.cancel(); control.exporter(nil) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            control.start(exporter: exporter) { continuation.resume() }
        }
        try control.check()
        guard exporter.status == .completed else { throw exporter.error ?? SplitFailure.decode }
    }

    private func inspectPart(_ file: URL, expectedRange: SplitRange, audioCount: Int,
                             operationId: String, index: Int, control: SplitControl) async throws -> SplitPart {
        let metadata = try await SandboxMediaValidator.validate(path: file.path)
        guard metadata["audioTrackCount"] as? Int == audioCount,
              let duration = metadata["durationSeconds"] as? Double,
              abs(duration - expectedRange.timeRange.duration.seconds) < 0.25,
              let videoDuration = metadata["videoDurationSeconds"] as? Double else { throw SplitFailure.decode }
        let asset = try LocalMP4Asset.open(file)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        var videoFrames = 0
        var audioFrames: [Int] = []
        for (trackIndex, track) in (video + audio).enumerated() {
            try control.check()
            let reader = try AVAssetReader(asset: asset)
            let output: AVAssetReaderOutput
            if track.mediaType == .video {
                output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
            } else {
                output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: 1,
                    AVSampleRateKey: 48_000, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
            }
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw SplitFailure.decode }
            reader.add(output); try control.start(reader: reader)
            var count = 0
            var previousPTS = CMTime.invalid
            while let sample = output.copyNextSampleBuffer() {
                try control.check()
                if CMSampleBufferGetNumSamples(sample) == 0 { continue }
                guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) > 0 else { throw SplitFailure.decode }
                if track.mediaType == .video {
                    guard CMSampleBufferGetImageBuffer(sample) != nil else { throw SplitFailure.decode }
                    count += 1
                } else { count += CMSampleBufferGetNumSamples(sample) }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                guard pts.isNumeric, pts.seconds.isFinite,
                      !previousPTS.isNumeric || pts >= previousPTS else { throw SplitFailure.decode }
                previousPTS = pts
                if count % 60 == 0 { progress(operationId,
                    "Verifying part \(index + 1), track \(trackIndex + 1)", value: min(1, max(0, pts.seconds / duration))) }
            }
            control.reader(nil)
            try control.check()
            guard reader.status == .completed, count > 0 else { throw reader.error ?? SplitFailure.decode }
            if track.mediaType == .video { videoFrames += count } else { audioFrames.append(count) }
        }
        let bytes = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let digest = try hash(file, control: control) { value in
            self.progress(operationId, "Checking part \(index + 1) integrity", value: value)
        }
        return SplitPart(index: index, file: file.lastPathComponent, bytes: bytes, sha256: digest,
            start: expectedRange.start.seconds, end: expectedRange.end.seconds,
            videoDurationSeconds: videoDuration, audioTrackCount: audioCount,
            decodedVideoFrames: videoFrames, decodedAudioSamples: audioFrames)
    }

    private func publishedResult(target: URL, journal: SplitJournal, control: SplitControl) async throws -> [String: Any] {
        guard journal.completed.count == journal.ranges.count else { throw SplitFailure.changed }
        var parts: [[String: Any]] = []
        for part in journal.completed.sorted(by: { $0.index < $1.index }) {
            let file = target.appendingPathComponent(part.file)
            _ = try LocalMP4Asset.open(file)
            let bytes = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            guard bytes == part.bytes, bytes > 0, bytes <= journal.maxBytes,
                  try hash(file, control: control) == part.sha256 else { throw SplitFailure.changed }
            _ = try await SandboxMediaValidator.validate(path: file.path)
            var value = part.metadata; value["path"] = file.path; parts.append(value)
        }
        return ["directory": target.path, "manifest": manifest(journal), "parts": parts, "preservedOriginal": false]
    }

    private func validateJournal(_ journal: SplitJournal) throws {
        guard !journal.ranges.isEmpty, journal.ranges.count <= 4096,
              journal.completed.count <= journal.ranges.count,
              journal.audioTrackCount >= 0, journal.audioTrackCount <= 8,
              journal.duration.isFinite, journal.duration > 0,
              journal.ranges.first?.start == .zero else { throw SplitFailure.changed }
        var previous = CMTime.zero
        for range in journal.ranges {
            guard range.startScale > 0, range.endScale > 0, range.start == previous,
                  range.end > range.start, range.end.seconds <= journal.duration + 0.000001 else { throw SplitFailure.changed }
            previous = range.end
        }
        guard abs(previous.seconds - journal.duration) < 0.000001,
              journal.completed.map(\.index).sorted() == Array(0..<journal.completed.count),
              Set(journal.completed.map(\.file)).count == journal.completed.count else { throw SplitFailure.changed }
        for part in journal.completed {
            guard part.index >= 0, part.index < journal.ranges.count,
                  part.file == URL(fileURLWithPath: part.file).lastPathComponent,
                  !part.file.contains("\\"), !part.file.hasPrefix("."), part.file.hasSuffix(".mp4"),
                  part.bytes > 0, part.bytes <= journal.maxBytes,
                  part.sha256.count == 64, part.sha256.allSatisfy({ $0.isHexDigit }),
                  part.decodedVideoFrames > 0, part.decodedVideoFrames <= 2_000_000,
                  part.audioTrackCount == journal.audioTrackCount,
                  part.start.isFinite, part.end.isFinite, part.videoDurationSeconds.isFinite,
                  part.videoDurationSeconds > 0,
                  part.decodedAudioSamples.count == journal.audioTrackCount,
                  part.decodedAudioSamples.allSatisfy({ $0 > 0 }) else { throw SplitFailure.changed }
            let range = journal.ranges[part.index]
            let expectedName = String(format: "%@_Part%03d.mp4", safeName(URL(fileURLWithPath: journal.sourceName).deletingPathExtension().lastPathComponent), part.index + 1)
            guard abs(part.start - range.start.seconds) < 0.000001,
                  abs(part.end - range.end.seconds) < 0.000001, part.file == expectedName,
                  abs(part.videoDurationSeconds - range.timeRange.duration.seconds) < 0.25 else { throw SplitFailure.changed }
        }
    }

    private func manifest(_ journal: SplitJournal) -> [String: Any] {
        ["schemaVersion": 1, "kind": "finishedMediaParts", "id": journal.exportId,
         "originalFilename": journal.sourceName, "originalSha256": journal.sourceSha256,
         "originalBytes": journal.sourceBytes, "durationSeconds": journal.duration,
         "videoCodec": "h264", "audioCodec": journal.audioTrackCount > 0 ? ("aac" as Any) : NSNull(),
         "videoReencoded": false, "fullDecodeVerified": true, "audioBoundaryContinuityVerified": false,
         "parts": journal.completed.sorted(by: { $0.index < $1.index }).map(\.metadata)]
    }

    private func save(_ journal: SplitJournal, to file: URL) throws {
        if FileManager.default.fileExists(atPath: file.path) {
            _ = try SandboxMediaValidator.safeURL(path: file.path, allowedRoots: [file.deletingLastPathComponent()])
        }
        try JSONEncoder().encode(journal).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
    }
    /// Check every existing component before creating children. Files-visible
    /// directories cannot redirect processing through a symlink outside sandbox.
    private func makeDirectory(_ directory: URL, root: URL) throws {
        let canonical = root.standardizedFileURL.resolvingSymlinksInPath()
        let path = directory.standardizedFileURL.resolvingSymlinksInPath()
        guard path.path.hasPrefix(canonical.path + "/") else { throw SplitFailure.invalid }
        let relative = directory.standardizedFileURL.pathComponents.suffix(
            directory.standardizedFileURL.pathComponents.count - root.standardizedFileURL.pathComponents.count)
        var cursor = root
        for component in relative {
            guard component != ".", component != ".." else { throw SplitFailure.invalid }
            cursor.appendPathComponent(component, isDirectory: true)
            if !FileManager.default.fileExists(atPath: cursor.path) {
                try FileManager.default.createDirectory(at: cursor, withIntermediateDirectories: false)
            }
            let values = try cursor.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else { throw SplitFailure.invalid }
        }
    }

    private func progress(_ id: String, _ phase: String, value: Double) {
        event(["type": "finishedMediaSplitProgress", "operationId": id, "phase": phase,
               "progress": min(1, max(0, value)), "progressScope": "phase"])
    }
    private func hash(_ file: URL, control: SplitControl, progress: (Double) -> Void = { _ in }) throws -> String {
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        let length = try handle.seekToEnd(); try handle.seek(toOffset: 0)
        var bytes: UInt64 = 0; var sha = SHA256()
        while true {
            try control.check(); let data = try handle.read(upToCount: 1_048_576) ?? Data()
            if data.isEmpty { break }; bytes += UInt64(data.count); sha.update(data: data)
            if length > 0 { progress(Double(bytes) / Double(length)) }
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private func begin(_ id: String) throws -> SplitControl {
        lock.lock(); defer { lock.unlock() }
        if cancelledBeforeStart.remove(id) != nil { throw SplitFailure.cancelled }
        guard active.isEmpty else { throw SplitFailure.busy }
        let result = SplitControl(); active[id] = result; return result
    }
    private func finish(_ id: String) { lock.lock(); active.removeValue(forKey: id); lock.unlock() }
    private func uuid(_ value: Any?) throws -> String {
        guard let text = value as? String, let id = UUID(uuidString: text) else { throw SplitFailure.invalid }
        return id.uuidString.lowercased()
    }
    private func bucket(_ point: CMTime, in sorted: [CMTime]) -> Int {
        var low = 0, high = sorted.count
        while low < high { let middle = (low + high) / 2; if sorted[middle] <= point { low = middle + 1 } else { high = middle } }
        return max(0, low - 1)
    }
    private func safeName(_ value: String) -> String {
        let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
        var result = value.unicodeScalars.map { forbidden.contains($0) ? "_" : String($0) }.joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if result.isEmpty { result = "Finished video" }
        while result.utf8.count > 90 { result.removeLast() }
        return result
    }
}

private struct SplitGOP { let start: CMTime; var bytes: Int64 }
private struct SplitRange: Codable {
    let startValue: Int64; let startScale: Int32; let endValue: Int64; let endScale: Int32
    init(start: CMTime, end: CMTime) { startValue = start.value; startScale = start.timescale; endValue = end.value; endScale = end.timescale }
    var start: CMTime { CMTime(value: startValue, timescale: startScale) }
    var end: CMTime { CMTime(value: endValue, timescale: endScale) }
    var timeRange: CMTimeRange { CMTimeRange(start: start, end: end) }
}
private struct SplitPart: Codable {
    let index: Int; let file: String; let bytes: Int64; let sha256: String
    let start: Double; let end: Double; let videoDurationSeconds: Double; let audioTrackCount: Int
    let decodedVideoFrames: Int; let decodedAudioSamples: [Int]
    var metadata: [String: Any] { ["index": index, "file": file, "bytes": bytes, "sha256": sha256,
        "startSeconds": start, "endSeconds": end, "videoDurationSeconds": videoDurationSeconds,
        "audioTrackCount": audioTrackCount, "decodedVideoFrames": decodedVideoFrames,
        "decodedAudioSamples": decodedAudioSamples, "fullDecodeVerified": true] }
}
private struct SplitJournal: Codable {
    let schemaVersion: Int; let operationId: String; let exportId: String; let sourceSha256: String
    let sourceBytes: Int; let sourceName: String; let maxBytes: Int64; let segmentSeconds: Double
    let duration: Double; let audioTrackCount: Int
    var ranges: [SplitRange]; var completed: [SplitPart]; var published: Bool
}
private final class SplitControl {
    private let lock = NSLock(); private var cancelled = false
    private var currentReader: AVAssetReader?; private var currentExporter: AVAssetExportSession?
    func check() throws { lock.lock(); let value = cancelled; lock.unlock(); if value { throw SplitFailure.cancelled } }
    func cancel() { lock.lock(); cancelled = true; let r = currentReader; let e = currentExporter; lock.unlock(); r?.cancelReading(); e?.cancelExport() }
    func reader(_ value: AVAssetReader?) { lock.lock(); currentReader = value; lock.unlock() }
    func exporter(_ value: AVAssetExportSession?) { lock.lock(); currentExporter = value; lock.unlock() }
    func start(reader: AVAssetReader) throws {
        lock.lock(); defer { lock.unlock() }; guard !cancelled else { throw SplitFailure.cancelled }
        currentReader = reader; guard reader.startReading() else { throw reader.error ?? SplitFailure.decode }
    }
    func start(exporter: AVAssetExportSession, completion: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { completion(); return }
        currentExporter = exporter; exporter.exportAsynchronously(completionHandler: completion)
    }
}
private enum SplitFailure: LocalizedError {
    case invalid, unsupported, changed, conflict, storage, gopTooLarge, cancelled, busy, decode
    var errorDescription: String? {
        switch self {
        case .invalid: return "Choose a completed self-contained H.264/AAC MP4 video and a valid file-size limit."
        case .unsupported: return "This video cannot be split without changing its format. Export a standard H.264/AAC video from your editor. The original is unchanged."
        case .changed: return "The original or a saved part changed. Start a new preparation; your original video was kept."
        case .conflict: return "The prepared-video folder already exists. Choose a new preparation."
        case .storage: return "There is not enough free space to prepare playable parts. Free space and try again."
        case .gopTooLarge: return "This video cannot fit within the sharing limit without changing quality. Export a smaller video from your editor. The original is unchanged."
        case .cancelled: return "Video preparation paused. Completed parts and the original video were kept."
        case .busy: return "Another video is already being prepared. Wait for it to finish."
        case .decode: return "A prepared video did not pass full playback decoding. The original was kept."
        }
    }
}
