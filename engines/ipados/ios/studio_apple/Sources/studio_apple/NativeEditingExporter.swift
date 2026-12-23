import AVFoundation
import CryptoKit
import Foundation
import CoreGraphics

/// Native, foreground editing preparation. Original media is opened read-only.
/// This source requires Xcode/device qualification; Linux cannot verify AVFoundation.
final class NativeEditingExporter {
    private let rootDirectory: URL
    private let event: ([String: Any]) -> Void
    private let lock = NSLock()
    private var operations: [String: ExportControl] = [:]
    private var pendingCancellations: Set<String> = []
    private var progressCounts: [String: (completed: Int, total: Int, current: Int)] = [:]

    init(rootDirectory: URL? = nil, event: @escaping ([String: Any]) -> Void) {
        self.rootDirectory = rootDirectory ?? FileManager.default.urls(for: .documentDirectory,
            in: .userDomainMask)[0].appendingPathComponent("Exports", isDirectory: true)
        self.event = event
    }

    func prepare(arguments: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) {
        Task {
            do { completion(.success(try await prepare(arguments: arguments))) }
            catch { completion(.failure(error)) }
        }
    }

    @discardableResult
    func cancel(operationId: String) -> Bool {
        guard let id = UUID(uuidString: operationId)?.uuidString.lowercased() else { return false }
        lock.lock()
        let control = operations[id]
        if control == nil {
            if pendingCancellations.count >= 64, let oldest = pendingCancellations.first {
                pendingCancellations.remove(oldest)
            }
            pendingCancellations.insert(id)
        }
        lock.unlock()
        return control?.cancel() ?? true
    }

    func recoverInterruptedExports(arguments: [String: Any]) async throws -> [String: Any] {
        let operationId = try identifier(arguments["operationId"])
        let control = try begin(operationId)
        defer { finish(operationId) }
        return try NativeExportRecovery(exportRoot: rootDirectory).report(
            staleAfterSeconds: (arguments["cleanupStaleAfterSeconds"] as? NSNumber)?.doubleValue ?? 604800,
            check: { try control.check() })
    }

    func discardInterruptedExport(arguments: [String: Any]) async throws {
        let operationId = try identifier(arguments["operationId"])
        let exportId = try identifier(arguments["exportId"])
        let control = try begin(operationId)
        defer { finish(operationId) }
        try NativeExportRecovery(exportRoot: rootDirectory).discard(exportId, check: { try control.check() })
    }

    func prepare(arguments: [String: Any]) async throws -> [String: Any] {
        let operationId = try identifier(arguments["operationId"])
        let exportId = try identifier(arguments["exportId"])
        guard let rawRecordings = arguments["recordings"] as? [[String: Any]],
              !rawRecordings.isEmpty, rawRecordings.count <= 32 else {
            throw EditingFailure.invalid("Select between one and 32 recordings.")
        }
        let control = try begin(operationId)
        setCounts(operationId, completed: 0, total: rawRecordings.count, current: 0)
        defer { finish(operationId) }
        let manager = FileManager.default
        let roots = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { manager.urls(for: $0, in: .userDomainMask).first }
        let exportRoot = rootDirectory.standardizedFileURL.resolvingSymlinksInPath()
        guard roots.map({ $0.resolvingSymlinksInPath() }).contains(where: {
            exportRoot.path.hasPrefix($0.path + "/")
        }) else { throw EditingFailure.invalid("The editing export folder must be inside the app.") }
        var parent = exportRoot
        var batchDirectory: URL?
        var batchId: String?
        var sessionName: String?
        let folderName: String
        if arguments["batchId"] != nil {
            let batch = try identifier(arguments["batchId"])
            let label = try directoryLabel(arguments["batchName"], fallback: "Editing export")
            let session = try directoryLabel(arguments["sessionName"], fallback: "Session01")
            guard session.range(of: "^Session(0[1-9]|[1-9][0-9])$", options: .regularExpression) != nil else {
                throw EditingFailure.invalid("Choose a session name between Session01 and Session99.")
            }
            parent = exportRoot.appendingPathComponent("\(label)-\(batch.prefix(8))", isDirectory: true)
            batchDirectory = parent; batchId = batch; sessionName = session; folderName = session
        } else {
            let label = try directoryLabel(arguments["folderName"], fallback: "Editing export")
            folderName = "\(label)-\(exportId.prefix(8))"
        }
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        guard parent.resolvingSymlinksInPath().path.hasPrefix(exportRoot.path + "/") || parent.path == exportRoot.path else {
            throw EditingFailure.invalid("The export folder is linked outside the app's export area.")
        }
        let target = parent.appendingPathComponent(folderName, isDirectory: true)
        var recordings: [PreparedRecording] = []
        var identities = Set<String>()
        for (index, value) in rawRecordings.enumerated() {
            setCounts(operationId, completed: 0, total: rawRecordings.count, current: index)
            try control.check()
            let recording = try await inspect(value, roots: roots, operationId: operationId, control: control)
            guard identities.insert(recording.id).inserted else { throw EditingFailure.invalid("The same recording was selected more than once.") }
            recordings.append(recording)
        }
        let origin = recordings.map(\.correctedStart).min()!
        let spans = recordings.map { ($0.correctedStart, $0.correctedStart.addingTimeInterval($0.correctedDuration.seconds)) }
            .sorted { $0.0 < $1.0 }
        var connectedEnd = spans[0].1
        for span in spans.dropFirst() {
            guard span.0 < connectedEnd else { throw EditingFailure.invalid("These recordings do not overlap. Prepare separate exports or adjust their timing.") }
            connectedEnd = max(connectedEnd, span.1)
        }
        var inputs: [[String: Any]] = [], expectedFiles: [String] = []
        for (ordinal, recording) in recordings.enumerated() {
            let base = String(format: "%02d %@", ordinal + 1, safeName(recording.creator))
            expectedFiles.append(base + " Gameplay.mp4")
            for index in recording.audioDescriptions.indices {
                let label = safeName(recording.audioNames[String(index)] ?? "Audio \(index + 1)")
                expectedFiles.append("\(base) \(index + 1) \(label).wav")
            }
            for segment in recording.segments { inputs.append(["path": segment.url.path, "sha256": segment.sha256]) }
        }
        let fingerprint = try nativeExportFingerprint(["pipelineVersion": 3, "target": target.path,
            "recordings": rawRecordings, "inputs": inputs])
        let recovery = try NativeExportRecovery(exportRoot: exportRoot).open(exportId: exportId,
            target: target, fingerprint: fingerprint, inputs: inputs,
            recordingIds: recordings.map(\.id), expectedFiles: expectedFiles, rawRecordings: rawRecordings, check: { try control.check() })
        var published = recovery.published
        defer {
            if !published {
                do { try recovery.mark("interrupted") }
                catch { event(["type": "exportRecoveryWarning", "operationId": operationId,
                    "message": "The export stopped safely, but its recovery status could not be updated. Existing checkpoints were retained."] ) }
            }
            recovery.close()
        }
        if recovery.published {
            setCounts(operationId, completed: recordings.count, total: recordings.count, current: recordings.count - 1)
            emit(operationId, nil, "Recovered completed export", progress: 1)
            var result: [String: Any] = ["directory": target.path, "manifest": try recovery.manifest()]
            if let batchDirectory { result["batchDirectory"] = batchDirectory.path }
            return result
        }
        let stage = recovery.stage
        var estimatedBytes: Int64 = 128 * 1024 * 1024
        for recording in recordings {
            for segment in recording.segments {
                let values = try segment.url.resourceValues(forKeys: [.fileSizeKey])
                estimatedBytes += Int64(values.fileSize ?? 0) * 3
            }
            let frames = (recording.correctedStart.timeIntervalSince(origin) * recording.frameRate).rounded()
            let timelineSeconds = frames / recording.frameRate + recording.correctedDuration.seconds
            for description in recording.audioDescriptions {
                if let audio = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                    let pcmBytes = Int64((timelineSeconds * audio.mSampleRate).rounded()) * Int64(audio.mChannelsPerFrame) * 2
                    guard pcmBytes < Int64(UInt32.max) - 4096 else { throw EditingFailure.invalid("The uncompressed audio exceeds the WAV size limit. Prepare fewer or shorter recordings.") }
                    estimatedBytes += pcmBytes
                }
            }
        }
        if let capacity = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = capacity.volumeAvailableCapacityForImportantUsage, available < estimatedBytes {
            throw EditingFailure.processing("Not enough free space to prepare these recordings. Free space and try again. Originals are safe.")
        }
        var entries: [[String: Any]] = []
        for (ordinal, recording) in recordings.enumerated() {
            setCounts(operationId, completed: ordinal, total: recordings.count, current: ordinal)
            try control.check()
            if let saved = try recovery.checkpoint(ordinal) {
                entries.append(saved)
                setCounts(operationId, completed: ordinal + 1, total: recordings.count, current: ordinal)
                emit(operationId, recording.id, "Recovered recording", progress: 1)
                continue
            }
            let entry = try await prepareRecording(recording, ordinal: ordinal, origin: origin,
                stage: stage, operationId: operationId, control: control)
            try recovery.save(ordinal, entry: entry)
            entries.append(entry)
            setCounts(operationId, completed: ordinal + 1, total: recordings.count, current: ordinal)
            emit(operationId, recording.id, "Recording prepared", progress: 1)
        }
        try control.check()
        // A long render can outlive a file replacement in Files. Match every
        // original to the inspected hash before the export becomes visible.
        emit(operationId, nil, "Checking original recordings", progress: 0)
        try recovery.requireOriginals()
        let manifest: [String: Any] = ["schemaVersion": 1,
            "createdUtc": isoDate(Date()), "timelineOriginUtc": isoDate(origin),
            "alignmentWarning": "Capture clock alignment is approximate. Bounded linear drift can be corrected, but nonlinear residuals require a shared-cue check.",
            "engine": "avfoundation", "exportId": exportId,
            "batchId": batchId.map { $0 as Any } ?? NSNull(), "sessionName": sessionName.map { $0 as Any } ?? NSNull(),
            "folderName": folderName, "recordings": entries]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: stage.appendingPathComponent("Recording Manifest.json"), options: .atomic)
        guard !manager.fileExists(atPath: target.path) else { throw EditingFailure.invalid("The export destination already exists.") }
        try control.check(); try recovery.mark("ready")
        try manager.moveItem(at: stage, to: target)
        try recovery.mark("published"); published = true
        emit(operationId, nil, "Completed", progress: 1)
        var result: [String: Any] = ["directory": target.path, "manifest": manifest]
        if let batchDirectory { result["batchDirectory"] = batchDirectory.path }
        return result
    }

    // Only copy finished gameplay movies named by the export itself. Never
    // include temporary renders, audio stems or unrelated files in Photos.
    func photoVideos(in path: String) throws -> [URL] {
        let folder = try SandboxMediaValidator.safeItemURL(path: path, allowedRoots: [rootDirectory])
        let manager = FileManager.default
        let sessions = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.range(of: "^Session(0[1-9]|[1-9][0-9])$", options: .regularExpression) != nil }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var videos: [URL] = []
        for session in sessions.isEmpty ? [folder] : sessions {
            let manifest = try SandboxMediaValidator.safeURL(
                path: session.appendingPathComponent("Recording Manifest.json").path, allowedRoots: [folder])
            guard let bytes = try manifest.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  bytes <= 16 * 1024 * 1024,
                  let data = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any],
                  data["engine"] as? String == "avfoundation", data["schemaVersion"] as? Int == 1,
                  let rows = data["recordings"] as? [[String: Any]], (1...32).contains(rows.count) else {
                throw EditingFailure.invalid("Prepare the videos again before saving to Photos.")
            }
            for (index, row) in rows.enumerated() {
                guard let name = row["videoFile"] as? String, !name.contains("/"),
                      name.hasPrefix(String(format: "%02d ", index + 1)), name.hasSuffix(" Gameplay.mp4") else {
                    throw EditingFailure.invalid("This editing folder has changed.")
                }
                videos.append(try SandboxMediaValidator.safeURL(
                    path: session.appendingPathComponent(name).path, allowedRoots: [folder]))
            }
        }
        return videos
    }

    private func prepareRecording(_ recording: PreparedRecording, ordinal: Int, origin: Date,
        stage: URL, operationId: String, control: ExportControl) async throws -> [String: Any] {
        let manager = FileManager.default
        let desiredOffset = recording.correctedStart.timeIntervalSince(origin)
        let leadingFrames = Int64((desiredOffset * recording.frameRate).rounded())
        let offset = CMTime(seconds: Double(leadingFrames) / recording.frameRate, preferredTimescale: 6_000_000)
        let timelineDuration = CMTimeAdd(offset, recording.correctedDuration)
        let base = String(format: "%02d %@", ordinal + 1, safeName(recording.creator))
        let videoURL = stage.appendingPathComponent(base + " Gameplay.mp4")
        let composition = try await compose(recording, at: offset)
        var renderedURL: URL?
        let renderVideo = leadingFrames > 0 || recording.correctionApplied
        if !renderVideo {
            try await export(composition, to: videoURL, videoComposition: nil,
                preset: AVAssetExportPresetPassthrough, operationId: operationId,
                recordingId: recording.id, phase: "Joining recording", control: control)
        } else {
            let videoOnly = AVMutableComposition()
            guard let sourceVideo = composition.tracks(withMediaType: .video).first,
                  let videoTrack = videoOnly.addMutableTrack(withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid) else { throw EditingFailure.processing("The gameplay track could not be prepared.") }
            try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: timelineDuration), of: sourceVideo, at: .zero)
            videoTrack.preferredTransform = recording.transform
            let rendered = stage.appendingPathComponent(".rendered-\(ordinal).mp4")
            let instructions = makeVideoComposition(track: videoTrack, recording: recording, offset: offset, total: timelineDuration)
            try await export(videoOnly, to: rendered, videoComposition: instructions,
                preset: AVAssetExportPresetHighestQuality, operationId: operationId,
                recordingId: recording.id, phase: recording.correctionApplied ? "Correcting gameplay clock" : "Aligning gameplay", control: control)
            renderedURL = rendered
            if !recording.correctionApplied {
                let asset = try LocalMP4Asset.open(rendered)
                guard let renderedTrack = try await asset.loadTracks(withMediaType: .video).first,
                      let originalTrack = composition.tracks(withMediaType: .video).first else { throw EditingFailure.processing("The aligned gameplay video could not be read.") }
                composition.removeTrack(originalTrack)
                guard let replacement = composition.addMutableTrack(withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid) else { throw EditingFailure.processing("The aligned gameplay track could not be added.") }
                let range = try await renderedTrack.load(.timeRange)
                try replacement.insertTimeRange(range, of: renderedTrack, at: .zero)
                replacement.preferredTransform = try await renderedTrack.load(.preferredTransform)
                try await export(composition, to: videoURL, videoComposition: nil,
                    preset: AVAssetExportPresetPassthrough, operationId: operationId,
                    recordingId: recording.id, phase: "Saving aligned recording", control: control)
            }
        }
        let audioTracks = composition.tracks(withMediaType: .audio)
        var audioEntries: [[String: Any]] = [], wavFiles: [URL] = []
        for (index, track) in audioTracks.enumerated() {
            let label = safeName(recording.audioNames[String(index)] ?? "Audio \(index + 1)")
            let url = stage.appendingPathComponent("\(base) \(index + 1) \(label).wav")
            let result = try writeWav(composition: composition, track: track,
                description: recording.audioDescriptions[index], duration: timelineDuration,
                destination: url, control: control, progress: { value in
                    self.emit(operationId, recording.id, recording.correctionApplied ? "Correcting \(label) clock" : "Preparing \(label)", progress: value)
                })
            wavFiles.append(url)
            audioEntries.append(["index": index, "name": label, "file": url.lastPathComponent,
                "sha256": try hash(url, control: control), "sampleRate": result.rate, "channels": result.channels,
                "sampleFrames": result.frames, "insertedSilenceFrames": result.silence,
                "trimmedOverlapFrames": result.trimmed, "encoding": "pcm_s16le",
                "timeScale": recording.correctionScale, "timeStretching": recording.correctionApplied,
                "resamplingMethod": recording.correctionApplied ? "avfoundation-varispeed" : "none"])
        }
        if recording.correctionApplied, let rendered = renderedURL {
            try await muxCorrectedAudio(video: rendered, waves: wavFiles, destination: videoURL,
                stage: stage, ordinal: ordinal, duration: timelineDuration,
                operationId: operationId, recordingId: recording.id, control: control)
        }
        if let renderedURL { try manager.removeItem(at: renderedURL) }
        emit(operationId, recording.id, "Verifying files", progress: 0)
        let validation = try await SandboxMediaValidator.validate(path: videoURL.path)
        let outputAsset = try LocalMP4Asset.open(videoURL)
        let outputAudio = try await outputAsset.loadTracks(withMediaType: .audio)
        guard outputAudio.count == recording.audioDescriptions.count,
              let outputDuration = validation["durationSeconds"] as? Double,
              abs(outputDuration - timelineDuration.seconds) <= max(0.1, 2 / recording.frameRate) else {
            throw EditingFailure.processing("The editing export did not preserve its tracks and corrected duration.")
        }
        return ["id": recording.id, "creator": recording.creator,
            "captureStartUtc": isoDate(recording.start), "manualOffsetSeconds": recording.manualOffset,
            "desiredTimelineOffsetSeconds": desiredOffset, "actualTimelineOffsetSeconds": offset.seconds,
            "roundingErrorSeconds": offset.seconds - desiredOffset,
            "timingUncertaintySeconds": recording.uncertainty.map { $0 as Any } ?? NSNull(),
            "measuredClockDriftPpm": recording.driftPpm.map { $0 as Any } ?? NSNull(),
            "clockDriftConfidence": recording.driftConfidence.map { $0 as Any } ?? NSNull(),
            "driftMeasurementIntervalSeconds": recording.driftInterval.map { $0 as Any } ?? NSNull(),
            "clockDriftCorrectionApplied": recording.correctionApplied,
            "clockDriftCorrectionScale": recording.correctionScale, "clockDriftAnchorSeconds": recording.driftAnchor,
            "clockDriftEpochShiftSeconds": (1 - recording.correctionScale) * recording.driftAnchor,
            "alignmentMethod": "capture-utc-manual-and-bounded-linear-clock-correction",
            "videoFile": videoURL.lastPathComponent, "videoSha256": try hash(videoURL, control: control),
            "videoReencodedForPadding": leadingFrames > 0, "videoCadenceNormalizedForPadding": leadingFrames > 0,
            "videoReencodedForClockCorrection": recording.correctionApplied,
            "audioReencodedForClockCorrection": recording.correctionApplied && !audioEntries.isEmpty,
            "durationSeconds": outputDuration, "audioTracks": audioEntries,
            "validation": "structuralNative", "fullDecodeVerified": false,
            "segments": recording.segments.map { ["sequence": $0.sequence, "filename": $0.url.lastPathComponent,
                "sha256": $0.sha256, "durationSeconds": $0.videoRange.duration.seconds] as [String: Any] }]
    }

    private func muxCorrectedAudio(video: URL, waves: [URL], destination: URL, stage: URL,
        ordinal: Int, duration: CMTime, operationId: String, recordingId: String, control: ExportControl) async throws {
        let composition = AVMutableComposition()
        let asset = try LocalMP4Asset.open(video)
        guard let originalVideo = try await asset.loadTracks(withMediaType: .video).first,
              let targetVideo = composition.addMutableTrack(withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { throw EditingFailure.processing("The corrected video track is missing.") }
        let videoRange = try await originalVideo.load(.timeRange)
        guard abs(videoRange.duration.seconds - duration.seconds) <= 0.1 else { throw EditingFailure.processing("The corrected video duration is invalid.") }
        try targetVideo.insertTimeRange(videoRange, of: originalVideo, at: .zero)
        targetVideo.preferredTransform = try await originalVideo.load(.preferredTransform)
        var temporary: [URL] = []
        for (index, wave) in waves.enumerated() {
            try control.check()
            // These WAV/M4A URLs are generated inside this owned staging directory,
            // never supplied by remote metadata. External references stay forbidden.
            let pcm = AVURLAsset(url: wave, options: LocalMP4Asset.options)
            let encoded = stage.appendingPathComponent(".encoded-audio-\(ordinal)-\(index).m4a")
            try await export(pcm, to: encoded, videoComposition: nil, preset: AVAssetExportPresetAppleM4A,
                fileType: .m4a, operationId: operationId, recordingId: recordingId,
                phase: "Encoding corrected audio \(index + 1)", control: control)
            temporary.append(encoded)
            let audio = AVURLAsset(url: encoded, options: LocalMP4Asset.options)
            guard let source = try await audio.loadTracks(withMediaType: .audio).first,
                  let target = composition.addMutableTrack(withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid),
                  let description = try await source.load(.formatDescriptions).first,
                  CMFormatDescriptionGetMediaSubType(description) == kAudioFormatMPEG4AAC else {
                throw EditingFailure.processing("A corrected audio track could not be encoded as AAC.")
            }
            let range = CMTimeRangeGetIntersection(try await source.load(.timeRange),
                otherRange: CMTimeRange(start: .zero, duration: duration))
            guard range.duration > .zero, abs(range.duration.seconds - duration.seconds) <= 0.1 else {
                throw EditingFailure.processing("The corrected AAC track has invalid timing.")
            }
            try target.insertTimeRange(range, of: source, at: range.start)
        }
        try await export(composition, to: destination, videoComposition: nil,
            preset: AVAssetExportPresetPassthrough, operationId: operationId,
            recordingId: recordingId, phase: "Saving corrected recording", control: control)
        for file in temporary { try FileManager.default.removeItem(at: file) }
    }

    private func inspect(_ value: [String: Any], roots: [URL], operationId: String,
        control: ExportControl) async throws -> PreparedRecording {
        let id = try identifier(value["id"])
        guard let creator = value["creatorDisplayName"] as? String, !creator.isEmpty,
              creator.utf8.count <= 512, let startText = value["startUtc"] as? String,
              startText.hasSuffix("Z"), let start = parseDate(startText),
              start.timeIntervalSince1970.isFinite, abs(start.timeIntervalSince1970) <= 253402300800,
              let rawSegments = value["segments"] as? [[String: Any]],
              !rawSegments.isEmpty, rawSegments.count <= 4096 else {
            throw EditingFailure.invalid("The recording metadata is incomplete.")
        }
        let manualOffset = (value["manualOffsetSeconds"] as? NSNumber)?.doubleValue ?? 0
        guard manualOffset.isFinite, abs(manualOffset) <= 86400 else {
            throw EditingFailure.invalid("Choose a timing adjustment within one day.")
        }
        let uncertainty = (value["timingUncertaintySeconds"] as? NSNumber)?.doubleValue
        if let uncertainty, (!uncertainty.isFinite || uncertainty < 0) {
            throw EditingFailure.invalid("The recording clock accuracy is invalid.")
        }
        let driftPpm = (value["measuredClockDriftPpm"] as? NSNumber)?.doubleValue
        let driftConfidence = (value["clockDriftConfidence"] as? NSNumber)?.doubleValue
        let driftInterval = (value["driftMeasurementIntervalSeconds"] as? NSNumber)?.doubleValue
        let applyDrift = value["applyMeasuredClockDrift"] as? Bool ?? true
        let driftAnchor = (value["clockDriftAnchorSeconds"] as? NSNumber)?.doubleValue ?? 0
        guard driftAnchor.isFinite, driftAnchor >= 0, driftAnchor <= 86400 else { throw EditingFailure.invalid("The clock correction anchor is invalid.") }
        if let driftPpm, !driftPpm.isFinite { throw EditingFailure.invalid("Clock drift evidence is invalid.") }
        if let driftConfidence, (!driftConfidence.isFinite || driftConfidence < 0 || driftConfidence > 1) {
            throw EditingFailure.invalid("Clock drift confidence is invalid.")
        }
        if let driftInterval, (!driftInterval.isFinite || driftInterval < 0) {
            throw EditingFailure.invalid("The clock drift measurement interval is invalid.")
        }
        let ordered = try rawSegments.map { raw -> (Int, String) in
            guard let sequence = raw["sequence"] as? Int, let path = raw["path"] as? String,
                  raw["closed"] as? Bool == true else {
                throw EditingFailure.invalid("A recording part is still saving or has invalid metadata.")
            }
            return (sequence, path)
        }.sorted { $0.0 < $1.0 }
        var segments: [PreparedSegment] = []
        var duration = CMTime.zero
        var naturalSize = CGSize.zero
        var transform = CGAffineTransform.identity
        var frameRate: Double = 30
        var audioDescriptions: [CMFormatDescription] = []
        var videoDescription: CMFormatDescription?
        for (index, item) in ordered.enumerated() {
            guard item.0 == index else { throw EditingFailure.invalid("A recording has missing or duplicate parts.") }
            try control.check()
            emit(operationId, id, "Checking part \(index + 1)", progress: Double(index) / Double(ordered.count))
            let url = try SandboxMediaValidator.safeURL(path: item.1, allowedRoots: roots)
            let initial = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            _ = try await SandboxMediaValidator.validate(path: url.path)
            let asset = try LocalMP4Asset.open(url)
            let videos = try await asset.loadTracks(withMediaType: .video)
            let audios = try await asset.loadTracks(withMediaType: .audio)
            guard audios.count <= 8 else { throw EditingFailure.invalid("Prepare at most eight audio tracks per recording.") }
            guard videos.count == 1, let video = videos.first else {
                throw EditingFailure.invalid("A recording part does not contain a single gameplay video.")
            }
            let pictureFormats = try await video.load(.formatDescriptions)
            guard let description = pictureFormats.first else {
                throw EditingFailure.invalid("A recording part does not contain a supported gameplay video format.")
            }
            let range = try await video.load(.timeRange)
            guard range.start.isNumeric, range.duration.isNumeric, range.duration.seconds > 0,
                  range.duration.seconds.isFinite else { throw EditingFailure.invalid("A recording part has invalid timing.") }
            var descriptions: [CMFormatDescription] = []
            for track in audios {
                let audioRange = try await track.load(.timeRange)
                let usable = CMTimeRangeGetIntersection(audioRange, otherRange: range)
                guard audioRange.start.isNumeric, audioRange.duration.isNumeric,
                      audioRange.start.seconds.isFinite, audioRange.duration.seconds.isFinite,
                      audioRange.duration > .zero, usable.duration > .zero else {
                    throw EditingFailure.invalid("An audio track has no usable media in this recording part.")
                }
                try verifyAudioPacket(asset: asset, track: track, range: usable, control: control)
                guard let audioDescription = try await track.load(.formatDescriptions).first else {
                    throw EditingFailure.invalid("An audio track has no supported format.")
                }
                guard let audio = CMAudioFormatDescriptionGetStreamBasicDescription(audioDescription)?.pointee,
                      audio.mSampleRate.isFinite, (8000...96000).contains(audio.mSampleRate),
                      (1...2).contains(audio.mChannelsPerFrame) else {
                    throw EditingFailure.invalid("Editing audio supports mono or stereo tracks at 8–96 kHz.")
                }
                descriptions.append(audioDescription)
            }
            let size = try await video.load(.naturalSize)
            let sourceTransform = try await video.load(.preferredTransform)
            let boundedFormats = pictureFormats.allSatisfy { format in
                let coded = CMVideoFormatDescriptionGetDimensions(format)
                return coded.width > 0 && coded.height > 0 && coded.width <= 4096 && coded.height <= 4096 &&
                    Int64(coded.width) * Int64(coded.height) <= 8_847_360
            }
            let components = [sourceTransform.a, sourceTransform.b, sourceTransform.c,
                sourceTransform.d, sourceTransform.tx, sourceTransform.ty]
            let renderedBounds = CGRect(origin: .zero, size: size).applying(sourceTransform)
            guard boundedFormats, components.allSatisfy({ $0.isFinite }), renderedBounds.width.isFinite,
                  renderedBounds.height.isFinite, renderedBounds.minX.isFinite, renderedBounds.minY.isFinite,
                  renderedBounds.width > 0, renderedBounds.height > 0,
                  renderedBounds.width <= 4096, renderedBounds.height <= 4096,
                  renderedBounds.width * renderedBounds.height <= 8_847_360 else {
                throw EditingFailure.invalid("Editing preparation supports video up to 4K with a valid picture transform. The original is unchanged.")
            }
            if index == 0 {
                naturalSize = size; transform = sourceTransform; videoDescription = description
                audioDescriptions = descriptions
                let nominal = try await video.load(.nominalFrameRate)
                guard nominal.isFinite, nominal >= 1, nominal <= 240 else {
                    throw EditingFailure.invalid("The recording frame rate is unsupported.")
                }
                // Rational rates are retained to microsecond precision by CMTime.
                // This rendering cadence normalizes padded outputs; originals keep native PTS.
                frameRate = Double(nominal)
            } else {
                guard size == naturalSize, sourceTransform == transform,
                      let firstDescription = videoDescription,
                      CMFormatDescriptionEqual(firstDescription, otherFormatDescription: description),
                      descriptions.count == audioDescriptions.count,
                      zip(descriptions, audioDescriptions).allSatisfy({
                        CMFormatDescriptionEqual($0.0, otherFormatDescription: $0.1)
                      }) else {
                    throw EditingFailure.invalid("Recording settings changed between parts. Export these parts separately.")
                }
            }
            let digest = try hash(url, control: control)
            _ = try SandboxMediaValidator.safeURL(path: item.1, allowedRoots: roots)
            let final = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard initial.fileSize == final.fileSize,
                  initial.contentModificationDate == final.contentModificationDate else {
                throw EditingFailure.invalid("A recording part is still changing. Wait for it to finish saving.")
            }
            segments.append(PreparedSegment(url: url, sequence: index, asset: asset,
                video: video, audio: audios, videoRange: range, sha256: digest))
            duration = CMTimeAdd(duration, range.duration)
            guard duration.seconds <= 86400 else { throw EditingFailure.invalid("Prepare recordings shorter than one day in each export.") }
        }
        return PreparedRecording(id: id, creator: creator, start: start, manualOffset: manualOffset,
            uncertainty: uncertainty, driftPpm: driftPpm, driftConfidence: driftConfidence,
            driftInterval: driftInterval, applyDrift: applyDrift, driftAnchor: driftAnchor,
            segments: segments, duration: duration,
            size: naturalSize, transform: transform, frameRate: frameRate,
            audioDescriptions: audioDescriptions, audioNames: value["audioTrackNames"] as? [String: String] ?? [:])
    }

    private func compose(_ recording: PreparedRecording, at offset: CMTime) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid) else { throw EditingFailure.processing("The video composition could not be created.") }
        video.preferredTransform = recording.transform
        var audio: [AVMutableCompositionTrack] = []
        for _ in recording.audioDescriptions {
            guard let target = composition.addMutableTrack(withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { throw EditingFailure.processing("An audio composition could not be created.") }
            audio.append(target)
        }
        guard !recording.correctionApplied || recording.driftAnchor <= recording.duration.seconds else { throw EditingFailure.invalid("The measured clock anchor is outside this recording.") }
        var cursor = CMTime.zero
        for segment in recording.segments {
            try video.insertTimeRange(segment.videoRange, of: segment.video, at: cursor)
            for (index, source) in segment.audio.enumerated() {
                let range = try await source.load(.timeRange)
                let intersection = CMTimeRangeGetIntersection(range, otherRange: segment.videoRange)
                if intersection.duration > .zero {
                    try audio[index].insertTimeRange(intersection, of: source,
                        at: CMTimeAdd(cursor, CMTimeSubtract(intersection.start, segment.videoRange.start)))
                }
            }
            cursor = CMTimeAdd(cursor, segment.videoRange.duration)
        }
        if recording.correctionApplied {
            composition.scaleTimeRange(CMTimeRange(start: .zero, duration: recording.duration), toDuration: recording.correctedDuration)
        }
        if offset > .zero { composition.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: offset)) }
        return composition
    }

    private func makeVideoComposition(track: AVCompositionTrack, recording: PreparedRecording,
        offset: CMTime, total: CMTime) -> AVVideoComposition {
        let composition = AVMutableVideoComposition()
        let bounds = CGRect(origin: .zero, size: recording.size).applying(recording.transform)
        composition.renderSize = CGSize(width: ceil(abs(bounds.width) / 2) * 2,
            height: ceil(abs(bounds.height) / 2) * 2)
        composition.frameDuration = CMTime(seconds: 1 / recording.frameRate, preferredTimescale: 6_000_000)
        let black = AVMutableVideoCompositionInstruction()
        black.timeRange = CMTimeRange(start: .zero, duration: offset)
        black.backgroundColor = CGColor(gray: 0, alpha: 1)
        black.layerInstructions = []
        let picture = AVMutableVideoCompositionInstruction()
        picture.timeRange = CMTimeRange(start: offset, duration: CMTimeSubtract(total, offset))
        picture.backgroundColor = CGColor(gray: 0, alpha: 1)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(recording.transform.concatenating(CGAffineTransform(
            translationX: -bounds.minX, y: -bounds.minY)), at: offset)
        picture.layerInstructions = [layer]
        composition.instructions = offset > .zero ? [black, picture] : [picture]
        return composition
    }

    private func export(_ asset: AVAsset, to destination: URL,
        videoComposition: AVVideoComposition?, preset: String, fileType: AVFileType = .mp4, operationId: String,
        recordingId: String, phase: String, control: ExportControl) async throws {
        try control.check()
        guard let exporter = AVAssetExportSession(asset: asset, presetName: preset),
              exporter.supportedFileTypes.contains(fileType) else {
            throw EditingFailure.processing("This device cannot create the requested editing video.")
        }
        exporter.outputURL = destination
        exporter.outputFileType = fileType
        exporter.videoComposition = videoComposition
        exporter.shouldOptimizeForNetworkUse = true
        defer { control.set(exporter: nil) }
        let progress = Task {
            while !Task.isCancelled {
                self.emit(operationId, recordingId, phase, progress: Double(exporter.progress))
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        defer { progress.cancel() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if !control.start(exporter: exporter, completion: { continuation.resume() }) {
                continuation.resume()
            }
        }
        try control.check()
        guard exporter.status == .completed else {
            throw exporter.error ?? EditingFailure.processing("The editing video could not be saved. Originals are safe.")
        }
        emit(operationId, recordingId, phase, progress: 1)
    }

    private func verifyAudioPacket(asset: AVAsset, track: AVAssetTrack,
        range: CMTimeRange, control: ExportControl) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw EditingFailure.invalid("An audio track cannot be read.") }
        reader.add(output); reader.timeRange = range
        defer { reader.cancelReading(); control.set(reader: nil) }
        guard control.start(reader: reader) else {
            try control.check()
            throw reader.error ?? EditingFailure.invalid("An audio track cannot be read.")
        }
        try control.check()
        guard let sample = output.copyNextSampleBuffer(), CMSampleBufferGetNumSamples(sample) > 0 else {
            throw reader.error ?? EditingFailure.invalid("An audio track contains no actual audio packets.")
        }
    }

    private func writeWav(composition: AVComposition, track: AVCompositionTrack,
        description: CMFormatDescription, duration: CMTime, destination: URL,
        control: ExportControl, progress: (Double) -> Void) throws -> AudioResult {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              asbd.mSampleRate.isFinite, (8000...96000).contains(asbd.mSampleRate),
              (1...2).contains(asbd.mChannelsPerFrame) else {
            throw EditingFailure.invalid("Editing audio currently supports mono or stereo tracks at 8–96 kHz.")
        }
        let rate = asbd.mSampleRate
        let channels = Int(asbd.mChannelsPerFrame)
        let targetFrames = Int64((duration.seconds * rate).rounded())
        let bytesPerFrame = channels * 2
        guard targetFrames > 0, targetFrames < (Int64(UInt32.max) - 4096) / Int64(bytesPerFrame),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate,
                channels: AVAudioChannelCount(channels), interleaved: true) else {
            throw EditingFailure.invalid("The uncompressed audio exceeds the WAV size limit. Prepare a shorter recording.")
        }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        let reader = try AVAssetReader(asset: composition)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
        output.alwaysCopiesSampleData = false
        output.audioTimePitchAlgorithm = .varispeed
        guard reader.canAdd(output) else { throw EditingFailure.processing("The audio track could not be decoded.") }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: .zero, duration: duration)
        defer { control.set(reader: nil) }
        var file: AVAudioFile? = try AVAudioFile(forWriting: destination, settings: settings,
            commonFormat: .pcmFormatInt16, interleaved: true)
        defer { file = nil }
        guard control.start(reader: reader) else {
            try control.check()
            throw reader.error ?? EditingFailure.processing("The audio track could not be read.")
        }
        var cursor: Int64 = 0
        var silence: Int64 = 0
        var trimmed: Int64 = 0
        var decoded: Int64 = 0
        var lastProgress: Int64 = -1
        func writeSilence(_ count: Int64) throws {
            var remaining = count
            while remaining > 0 {
                try control.check()
                let amount = min(remaining, 32768)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(amount)) else {
                    throw EditingFailure.processing("An audio buffer could not be created.")
                }
                buffer.frameLength = AVAudioFrameCount(amount)
                let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                guard let data = list[0].mData else { throw EditingFailure.processing("An audio buffer is unavailable.") }
                memset(data, 0, Int(amount) * bytesPerFrame)
                try file!.write(from: buffer)
                cursor += amount; silence += amount; remaining -= amount
            }
        }
        while reader.status == .reading, cursor < targetFrames {
            try control.check()
            var exhausted = false
            try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { exhausted = true; return }
                let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
                let frameCount = CMSampleBufferGetNumSamples(sample)
                guard timestamp.isNumeric, timestamp.seconds.isFinite,
                      timestamp.seconds >= -1, timestamp.seconds <= duration.seconds + 1, frameCount > 0,
                      let sampleDescription = CMSampleBufferGetFormatDescription(sample),
                      let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(sampleDescription)?.pointee,
                      pcm.mFormatID == kAudioFormatLinearPCM, pcm.mBitsPerChannel == 16,
                      pcm.mChannelsPerFrame == UInt32(channels), abs(pcm.mSampleRate - rate) < 0.001,
                      pcm.mBytesPerFrame == UInt32(bytesPerFrame),
                      (pcm.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0,
                      let block = CMSampleBufferGetDataBuffer(sample),
                      CMBlockBufferGetDataLength(block) >= frameCount * bytesPerFrame else {
                    throw EditingFailure.processing("An audio sample has invalid timing or data.")
                }
                let firstFrame = Int64((timestamp.seconds * rate).rounded())
                if firstFrame > cursor {
                    try writeSilence(min(firstFrame - cursor, targetFrames - cursor))
                }
                let skipped = min(Int64(frameCount), max(0, cursor - firstFrame))
                trimmed += skipped
                var sourceOffset = skipped
                var available = min(Int64(frameCount) - skipped, targetFrames - cursor)
                while available > 0 {
                    try control.check()
                    let amount = min(available, 32768)
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(amount)) else {
                        throw EditingFailure.processing("An audio buffer could not be created.")
                    }
                    buffer.frameLength = AVAudioFrameCount(amount)
                    let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                    guard let pointer = list[0].mData,
                          CMBlockBufferCopyDataBytes(block, atOffset: Int(sourceOffset) * bytesPerFrame,
                            dataLength: Int(amount) * bytesPerFrame, destination: pointer) == kCMBlockBufferNoErr else {
                        throw EditingFailure.processing("The decoded audio could not be copied.")
                    }
                    try file!.write(from: buffer)
                    cursor += amount; decoded += amount; available -= amount; sourceOffset += amount
                }
            }
            if cursor - lastProgress >= Int64(rate / 4) {
                progress(Double(cursor) / Double(targetFrames)); lastProgress = cursor
            }
            if exhausted { break }
        }
        try control.check()
        guard decoded > 0, reader.status != .failed, reader.status != .cancelled else {
            throw reader.error ?? EditingFailure.processing("The audio track contains no usable samples.")
        }
        if reader.status == .reading { reader.cancelReading() }
        if cursor < targetFrames { try writeSilence(targetFrames - cursor) }
        file = nil // flush/close the WAV before validation and hashing
        let verified = try AVAudioFile(forReading: destination)
        guard verified.length == targetFrames else { throw EditingFailure.processing("The exported audio did not pass its sample-count check.") }
        progress(1)
        return AudioResult(rate: rate, channels: channels, frames: targetFrames, silence: silence, trimmed: trimmed)
    }

    private func hash(_ url: URL, control: ExportControl) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while true {
            try control.check()
            let data = try file.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            digest.update(data: data)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private func emit(_ operationId: String, _ recordingId: String?, _ phase: String, progress: Double) {
        var value: [String: Any] = ["type": "exportProgress", "operationId": operationId,
            "phase": phase, "progress": max(0, min(1, progress)), "progressScope": "phase"]
        if let recordingId { value["recordingId"] = recordingId }
        lock.lock(); let counts = progressCounts[operationId]; lock.unlock()
        if let counts {
            value["completedRecordings"] = counts.completed
            value["totalRecordings"] = counts.total
            value["currentRecordingIndex"] = counts.current
        }
        event(value)
    }
    private func begin(_ id: String) throws -> ExportControl {
        lock.lock(); defer { lock.unlock() }
        if pendingCancellations.remove(id) != nil { throw EditingFailure.cancelled }
        guard operations.isEmpty else { throw EditingFailure.invalid("Another editing export is already running.") }
        let control = ExportControl(); operations[id] = control; return control
    }
    private func setCounts(_ id: String, completed: Int, total: Int, current: Int) {
        lock.lock(); defer { lock.unlock() }; progressCounts[id] = (completed, total, current)
    }
    private func finish(_ id: String) {
        lock.lock(); defer { lock.unlock() }; operations.removeValue(forKey: id); progressCounts.removeValue(forKey: id)
    }
}

private final class ExportControl {
    private let lock = NSLock()
    private var cancelled = false
    private var exporter: AVAssetExportSession?
    private var reader: AVAssetReader?
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw EditingFailure.cancelled }
    }
    @discardableResult func cancel() -> Bool {
        lock.lock(); cancelled = true; let exporter = self.exporter; let reader = self.reader; lock.unlock()
        exporter?.cancelExport(); reader?.cancelReading(); return true
    }
    func start(exporter: AVAssetExportSession, completion: @escaping () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return false }
        self.exporter = exporter
        exporter.exportAsynchronously(completionHandler: completion)
        return true
    }
    func start(reader: AVAssetReader) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return false }
        self.reader = reader
        return reader.startReading()
    }
    func set(exporter: AVAssetExportSession?) {
        lock.lock(); self.exporter = exporter; let cancel = cancelled; lock.unlock()
        if cancel { exporter?.cancelExport() }
    }
    func set(reader: AVAssetReader?) {
        lock.lock(); self.reader = reader; let cancel = cancelled; lock.unlock()
        if cancel { reader?.cancelReading() }
    }
}
private struct PreparedSegment {
    let url: URL; let sequence: Int; let asset: AVURLAsset
    let video: AVAssetTrack; let audio: [AVAssetTrack]
    let videoRange: CMTimeRange; let sha256: String
}
private struct PreparedRecording {
    let id: String; let creator: String; let start: Date; let manualOffset: Double
    let uncertainty: Double?; let driftPpm: Double?; let driftConfidence: Double?; let driftInterval: Double?
    let applyDrift: Bool; let driftAnchor: Double
    let segments: [PreparedSegment]; let duration: CMTime
    let size: CGSize; let transform: CGAffineTransform; let frameRate: Double
    let audioDescriptions: [CMFormatDescription]; let audioNames: [String: String]
    var adjustedStart: Date { start.addingTimeInterval(manualOffset) }
    var correctionApplied: Bool {
        guard applyDrift, let ppm = driftPpm, let confidence = driftConfidence, let interval = driftInterval else { return false }
        return ppm != 0 && abs(ppm) <= 500 && confidence >= 0.8 && interval >= 60
    }
    var correctionScale: Double { correctionApplied ? 1 / (1 - driftPpm! / 1_000_000) : 1 }
    var correctedStart: Date { adjustedStart.addingTimeInterval((1 - correctionScale) * driftAnchor) }
    var correctedDuration: CMTime { CMTime(seconds: duration.seconds * correctionScale, preferredTimescale: 6_000_000) }
}
private struct AudioResult {
    let rate: Double; let channels: Int; let frames: Int64; let silence: Int64; let trimmed: Int64
}
private enum EditingFailure: LocalizedError {
    case invalid(String), processing(String), cancelled
    var errorDescription: String? {
        switch self {
        case .invalid(let text), .processing(let text): return text
        case .cancelled: return "Editing export cancelled. Original recordings are safe."
        }
    }
}
private func identifier(_ raw: Any?) throws -> String {
    guard let text = raw as? String, let uuid = UUID(uuidString: text) else {
        throw EditingFailure.invalid("The export has an invalid identifier.")
    }
    return uuid.uuidString.lowercased()
}
private func parseDate(_ text: String) -> Date? {
    let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = format.date(from: text) { return date }
    format.formatOptions = [.withInternetDateTime]; return format.date(from: text)
}
private func isoDate(_ date: Date) -> String {
    let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return format.string(from: date)
}
private func safeName(_ source: String) -> String {
    let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
    let sanitized = source.unicodeScalars.map { forbidden.contains($0) ? "_" : String($0) }.joined()
        .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    var result = sanitized.isEmpty ? "Recording" : String(sanitized.prefix(70))
    while result.utf8.count > 80 { result.removeLast() }
    return result
}

private func directoryLabel(_ raw: Any?, fallback: String) throws -> String {
    guard raw == nil || raw is String else { throw EditingFailure.invalid("Choose a valid export folder name.") }
    let value = raw as? String ?? fallback
    let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
    guard !value.isEmpty, value.utf8.count <= 120, value != ".", value != "..",
          !value.hasPrefix("."), !value.contains(".."),
          value == value.trimmingCharacters(in: .whitespacesAndNewlines),
          !value.unicodeScalars.contains(where: forbidden.contains) else {
        throw EditingFailure.invalid("Use a short export folder name without path characters.")
    }
    return value
}
