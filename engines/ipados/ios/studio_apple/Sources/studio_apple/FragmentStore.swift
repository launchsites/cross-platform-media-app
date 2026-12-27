import AVFoundation
import Foundation
import Darwin

/// AVAssetWriter emits short, keyframe-aligned fragments from ONE continuous encoder.
/// This store only rotates closed fragments; it never restarts AVCaptureSession or encoding.
/// Fragment sources and journals remain on disk even if standard-MP4 conversion fails.
final class FragmentStore: NSObject, AVAssetWriterDelegate {
    private let io = DispatchQueue(label: "media.capture.fragment-files")
    private let directory: URL
    private let duration: Double
    private let event: ([String: Any]) -> Void
    private let requiresAudio: Bool
    private let finalizer: SegmentFinalizer
    private var initialization: Data?
    private var handle: FileHandle?
    private var partialURL: URL?
    private var sequence = 0
    private var bytes: Int64 = 0
    private var start: Double?
    private var end: Double = 0
    private var presentationOrigin: CMTime?
    private var sourceStart: Double = 0
    private var sourceAudioStart: Double?
    private var previousFragment: (data: Data, videoStart: Double, audioStart: Double?)?
    private var failed = false

    init(directory: URL, duration: Double, requiresAudio: Bool, event: @escaping ([String: Any]) -> Void) {
        self.directory = directory
        self.duration = duration
        self.requiresAudio = requiresAudio
        self.event = event
        self.finalizer = SegmentFinalizer.shared
        super.init()
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data,
                     segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        io.sync {
            guard !failed else { return }
            do {
                if segmentType == .initialization {
                    guard data.count <= CapturePolicy.maximumInitializationBytes else {
                        throw CaptureFailure.writer("The encoder initialization exceeded the safe memory limit; existing footage was kept")
                    }
                    initialization = data
                    try data.write(to: directory.appendingPathComponent("initialization.mp4"), options: .atomic)
                    return
                }
                guard data.count <= CapturePolicy.maximumFragmentBytes else {
                    throw CaptureFailure.writer("An encoder fragment exceeded the safe memory limit; existing footage was kept")
                }
                guard let initialization else { throw CaptureFailure.writer("Missing initialization segment") }
                let reports = segmentReport?.trackReports ?? []
                guard let video = reports.first(where: { $0.mediaType == .video }) else {
                    throw CaptureFailure.writer("No video timing report in the completed fragment")
                }
                // A final flush can contain only delayed AAC packets. Keep those
                // bytes with the current part without inventing another video
                // interval or dropping the encoder's audio tail.
                if video.firstVideoSampleInformation == nil,
                   !video.duration.isNumeric || video.duration == .zero {
                    guard handle != nil else {
                        throw CaptureFailure.writer("A completed fragment has no video samples")
                    }
                    try appendFragment(data)
                    return
                }
                if requiresAudio, !reports.contains(where: { $0.mediaType == .audio && $0.duration > .zero }) {
                    throw CaptureFailure.writer("No HDMI audio arrived in the completed fragment")
                }
                guard video.earliestPresentationTimeStamp.isNumeric, video.duration.isNumeric else {
                    throw CaptureFailure.writer("Invalid media timestamps")
                }
                // HLS reports include the encoder's initial presentation offset.
                // Subtract it in rational CMTime before converting to seconds;
                // subtracting rounded Doubles can miss an exact rotation edge.
                if presentationOrigin == nil { presentationOrigin = video.earliestPresentationTimeStamp }
                let relativeStart = CMTimeSubtract(video.earliestPresentationTimeStamp, presentationOrigin!)
                let fragmentStart = relativeStart.seconds
                let fragmentEnd = CMTimeAdd(relativeStart, video.duration).seconds
                let audioStart = reports.first(where: { $0.mediaType == .audio })
                    .flatMap { $0.earliestPresentationTimeStamp.isNumeric
                        ? $0.earliestPresentationTimeStamp.seconds : nil }
                guard fragmentStart.isFinite, fragmentEnd.isFinite, fragmentEnd > fragmentStart else {
                    throw CaptureFailure.writer("Invalid media timestamps")
                }
                if handle != nil, CapturePolicy.shouldRotate(
                    elapsed: fragmentStart - (start ?? fragmentStart), bytes: bytes,
                    nextFragmentBytes: Int64(data.count), segmentSeconds: duration) {
                    // AAC packets straddle video edges. A bounded lookahead
                    // fragment completes the previous part's audio, while its
                    // extra video is excluded by the finalizer's exact range.
                    try appendFragment(data)
                    try closeCurrent()
                }
                if handle == nil {
                    sequence += 1
                    let url = directory.appendingPathComponent(String(format: "Part%03d.fragmented.mp4.partial", sequence))
                    // Unique recording directories prevent overwriting another recording.
                    guard !FileManager.default.fileExists(atPath: url.path) else {
                        throw CaptureFailure.writer("A recording segment already exists")
                    }
                    guard FileManager.default.createFile(atPath: url.path, contents: initialization) else {
                        throw CaptureFailure.storage
                    }
                    partialURL = url
                    handle = try FileHandle(forWritingTo: url)
                    try handle?.seekToEnd()
                    bytes = Int64(initialization.count)
                    start = fragmentStart
                    sourceStart = previousFragment?.videoStart ?? fragmentStart
                    sourceAudioStart = previousFragment?.audioStart ?? audioStart
                    if let previousFragment {
                        // Decoder preroll must precede the requested cut. Without
                        // it each independent AAC open reapplies priming inside
                        // the visible part and loses real audio samples.
                        try handle?.write(contentsOf: previousFragment.data)
                        bytes += Int64(previousFragment.data.count)
                    }
                }
                end = fragmentEnd
                try appendFragment(data)
                previousFragment = (data, fragmentStart, audioStart)
            } catch {
                failed = true
                event(["type": "captureFailure", "message": error.localizedDescription])
            }
        }
    }

    private func appendFragment(_ data: Data) throws {
        try handle?.write(contentsOf: data)
        try handle?.synchronize()
        bytes += Int64(data.count)
        // The journal commits only after the fragment is flushed. Recovery
        // truncates any bytes beyond this boundary before parsing a partial.
        try writeJournal()
        if bytes >= CapturePolicy.maximumSegmentBytes {
            throw CaptureFailure.writer("A media fragment exceeded the safe segment size")
        }
    }

    static func isPreparing(recordingId: String) -> Bool {
        FragmentPreparationTracker.busy(recordingId.lowercased())
    }

    @discardableResult
    func finish() -> Int {
        io.sync {
            do { try closeCurrent(finalPart: true) }
            catch { event(["type": "captureFailure", "message": error.localizedDescription]) }
            return sequence
        }
    }

    private func writeJournal(finalPart: Bool = false) throws {
        guard let partialURL, let start else { return }
        var body: [String: Any] = ["schemaVersion": 1, "sequence": sequence,
            "file": partialURL.lastPathComponent, "committedBytes": bytes,
            "startSeconds": start, "endSeconds": end, "requiresAudio": requiresAudio,
            "sourceStartSeconds": sourceStart]
        body["finalPart"] = finalPart
        if let sourceAudioStart { body["sourceAudioStartSeconds"] = sourceAudioStart }
        try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            .write(to: partialURL.appendingPathExtension("json"), options: .atomic)
    }

    private func closeCurrent(finalPart: Bool = false) throws {
        guard let handle, let partialURL, let start else { return }
        try handle.synchronize()
        if finalPart { try writeJournal(finalPart: true) }
        try handle.close()
        self.handle = nil
        let closed = partialURL.deletingPathExtension()
        try FileManager.default.moveItem(at: partialURL, to: closed)
        let journal = partialURL.appendingPathExtension("json")
        let closedJournal = closed.appendingPathExtension("json")
        if FileManager.default.fileExists(atPath: journal.path) {
            try FileManager.default.moveItem(at: journal, to: closedJournal)
        }
        let currentSequence = sequence
        let currentEnd = end
        let currentSourceStart = sourceStart
        let currentAudioStart = sourceAudioStart
        event(["type": "segmentClosed", "recordingId": directory.lastPathComponent.lowercased(), "path": closed.path, "sequence": sequence,
               "startSeconds": start, "endSeconds": end, "bytes": bytes,
               "shareable": false])
        let recordingId = directory.lastPathComponent.lowercased()
        FragmentPreparationTracker.begin(recordingId)
        Task { await finalizer.enqueue(source: closed, sequence: currentSequence,
            start: start, end: currentEnd, sourceStart: currentSourceStart,
            audioStart: currentAudioStart, finalPart: finalPart, requiresAudio: requiresAudio, event: event,
            onComplete: { FragmentPreparationTracker.end(recordingId) }) }
        self.partialURL = nil
        self.start = nil
        bytes = 0
    }

    // Old journals did not identify the stop edge. Only use the final capture
    // timestamp as evidence, never infer finality from a missing neighbour.
    private static func legacyFinalPart(directory: URL, end: Double) -> Bool {
        guard let manifest = try? readJournal(directory.appendingPathComponent("CaptureManifest.json")),
              let length = manifest["durationSeconds"] as? Double,
              let id = manifest["recordingId"] as? String,
              id.lowercased() == directory.lastPathComponent.lowercased() else { return false }
        return abs(length - end) < 0.05
    }

    // A USB audio callback and AAC encoder may stop just before the last video
    // frame. Some USB devices leave up to 500 ms of video after the last
    // AAC sample. Preserve the whole picture and the exact audio timestamps
    // rather than stretching the audio. Only a confirmed stop can have this
    // short silent tail. Never relax joins or start times.
    static func coversAudio(start: Double, end: Double, expected: Double, finalPart: Bool,
                            exported: Bool = false, firstPart: Bool = false) -> Bool {
        let precision = 2.0 / 48_000
        // AVAssetExportPresetPassthrough can round an AAC edit down by one
        // 600 Hz movie tick. Allow that only on a validated source's export.
        let rounding = exported ? 1.0 / 600 + precision : precision
        let allowance = finalPart ? min(0.500, expected * 0.1) + rounding : rounding
        // USB audio can begin a few milliseconds after the first picture.
        // Keep the original time offset. Later joins still require full coverage.
        let lead = firstPart ? min(0.005, expected * 0.1) : precision
        return start.isFinite && end.isFinite && expected.isFinite && expected > 0 &&
            start <= lead && end > start && end >= expected - allowance
    }

    static func prepareRecovered(directory: URL, event: @escaping ([String: Any]) -> Void) {
        Task {
            do {
                let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                for source in files where source.lastPathComponent.hasSuffix(".fragmented.mp4") {
                    do {
                    let journal = try readJournal(source.appendingPathExtension("json"))
                    guard journal["schemaVersion"] as? Int == 1,
                          let sequence = journal["sequence"] as? Int, sequence > 0,
                          let start = journal["startSeconds"] as? Double,
                          let end = journal["endSeconds"] as? Double,
                          start.isFinite, end.isFinite, end > start else { continue }
                    guard let sourceStart = journal["sourceStartSeconds"] as? Double,
                          sourceStart.isFinite, sourceStart <= start else {
                        throw CaptureFailure.writer("The fragment timing needs manual recovery; original footage was kept")
                    }
                    let recordingId = directory.lastPathComponent.lowercased()
                    FragmentPreparationTracker.begin(recordingId)
                    await SegmentFinalizer.shared.enqueue(source: source, sequence: sequence, start: start, end: end,
                        sourceStart: sourceStart, audioStart: journal["sourceAudioStartSeconds"] as? Double,
                        finalPart: journal["finalPart"] as? Bool ??
                            legacyFinalPart(directory: directory, end: end),
                        requiresAudio: journal["requiresAudio"] as? Bool ?? true, event: event,
                        onComplete: { FragmentPreparationTracker.end(recordingId) })
                    } catch { event(["type": "segmentNeedsRecovery", "path": source.path,
                                     "message": error.localizedDescription, "shareable": false]) }
                }
            } catch { event(["type": "segmentNeedsRecovery", "message": error.localizedDescription, "shareable": false]) }
        }
    }

    /// Recovery operates only on trusted, app-owned directories. Caller passes the
    /// recording directory, never a remote filename. Originals are never removed.
    static func recover(directory: URL, event: (([String: Any]) -> Void)? = nil) throws -> [URL] {
        let files = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil)
        var recovered: [URL] = []
        for journal in files where journal.lastPathComponent.hasSuffix(".partial.json") {
            do {
                let body = try readJournal(journal)
                guard body["schemaVersion"] as? Int == 1,
                      let filename = body["file"] as? String,
                      filename == journal.deletingPathExtension().lastPathComponent,
                      filename.hasSuffix(".fragmented.mp4.partial"),
                      !filename.contains("\\"),
                      let length = body["committedBytes"] as? Int64, length > 0 else { continue }
                let source = directory.appendingPathComponent(filename)
                let output = source.deletingPathExtension()
                let closedJournal = output.appendingPathExtension("json")
                let hasPartial = FileManager.default.fileExists(atPath: source.path)
                if FileManager.default.fileExists(atPath: output.path) {
                    // Closing moves the flushed media before its journal. A crash
                    // between those moves leaves the committed data at output.
                    // Finish the journal rename only for that exact state and
                    // never alter or replace an existing closed file.
                    guard !hasPartial, !FileManager.default.fileExists(atPath: closedJournal.path) else { continue }
                    let values = try output.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true,
                          let size = values.fileSize, Int64(size) == length else {
                        throw CaptureFailure.writer("The closed fragment differs from its recovery journal; original footage was kept")
                    }
                    try FileManager.default.moveItem(at: journal, to: closedJournal)
                    recovered.append(output)
                    continue
                }
                guard hasPartial else { continue }
                let descriptor = open(source.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
                guard descriptor >= 0 else { throw CaptureFailure.writer("Unable to open the saved fragment safely") }
                let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                var info = stat()
                guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
                    throw CaptureFailure.writer("The saved fragment is unsafe to repair; original footage was kept")
                }
                let actual = try file.seekToEnd()
                guard actual >= UInt64(length) else { try file.close(); continue }
                try file.truncate(atOffset: UInt64(length))
                try file.synchronize()
                try file.close()
                try FileManager.default.moveItem(at: source, to: output)
                try FileManager.default.moveItem(at: journal, to: closedJournal)
                recovered.append(output)
            } catch { event?(["type": "segmentNeedsRecovery", "recordingId": directory.lastPathComponent.lowercased(),
                              "path": journal.path, "message": error.localizedDescription, "shareable": false]) }
        }
        return recovered
    }

    /// Bound allocation before parsing Files-visible recovery metadata. Read no
    /// more than limit+1 even if the file grows after its initial size check.
    private static func readJournal(_ url: URL) throws -> [String: Any] {
        let limit = CapturePolicy.maximumFragmentJournalBytes
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= limit else {
            throw CaptureFailure.writer("The fragment recovery journal is unsafe or too large; original footage was kept")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= Int64(limit) else {
            throw CaptureFailure.writer("The fragment recovery journal changed; original footage was kept")
        }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count == Int(info.st_size), data.count <= limit,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CaptureFailure.writer("The fragment recovery journal is invalid; original footage was kept")
        }
        return body
    }
}

/// Serial remux queue. Normal MP4 publication follows successful AVFoundation
/// validation; fMP4 intermediates never enter an automatic upload queue.
private actor SegmentFinalizer {
    struct Job {
        let source: URL; let sequence: Int; let start: Double; let end: Double
        let sourceStart: Double; let audioStart: Double?; let finalPart: Bool
        let requiresAudio: Bool; let event: ([String: Any]) -> Void; let onComplete: () -> Void
    }
    static let shared = SegmentFinalizer()
    private var pending: [Job] = []
    private var running = false
    private var queued: Set<String> = []
    func enqueue(source: URL, sequence: Int, start: Double, end: Double,
                 sourceStart: Double, audioStart: Double?, finalPart: Bool, requiresAudio: Bool,
                 event: @escaping ([String: Any]) -> Void, onComplete: @escaping () -> Void) async {
        guard queued.insert(source.path).inserted else { onComplete(); return }
        pending.append(Job(source: source, sequence: sequence, start: start, end: end,
                           sourceStart: sourceStart, audioStart: audioStart, finalPart: finalPart,
                           requiresAudio: requiresAudio, event: event, onComplete: onComplete))
        guard !running else { return }
        running = true
        while !pending.isEmpty {
            let job = pending.removeFirst()
            do {
                let result = try await remux(job)
                job.event(["type": "segmentReady", "recordingId": job.source.deletingLastPathComponent().lastPathComponent.lowercased(), "path": result.path, "sequence": job.sequence,
                    "startSeconds": job.start, "endSeconds": job.end, "shareable": true])
            } catch {
                job.event(["type": "segmentNeedsRecovery", "recordingId": job.source.deletingLastPathComponent().lastPathComponent.lowercased(), "path": job.source.path,
                    "sequence": job.sequence, "message": error.localizedDescription, "shareable": false])
            }
            queued.remove(job.source.path)
            job.onComplete()
        }
        running = false
    }

    private func remux(_ job: Job) async throws -> URL {
        let output = job.source.deletingPathExtension().deletingPathExtension().appendingPathExtension("mp4")
        if FileManager.default.fileExists(atPath: output.path) {
            try await validate(output: output, job: job)
            return output
        }
        let asset = try LocalMP4Asset.open(job.source)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard !tracks.isEmpty else { throw CaptureFailure.writer("The saved segment has no video") }
        let composition = AVMutableComposition()
        let allTracks = try await asset.load(.tracks)
        if job.requiresAudio, !allTracks.contains(where: { $0.mediaType == .audio }) {
            throw CaptureFailure.writer("The saved segment has no audio")
        }
        // Map track origins into the same capture timeline, preserving their
        // actual offset instead of independently aligning their first samples.
        // AVFoundation exposes each independently opened HLS fragment file on a
        // local presentation timeline. The journal's start is a global capture
        // position, so using it as an asset offset trims later parts a second
        // time (or requests a range beyond the end of the file).
        let videoOrigin = try await tracks[0].load(.timeRange).start
        let origin = CMTimeAdd(videoOrigin,
            CMTime(seconds: job.start - job.sourceStart, preferredTimescale: 6_000_000))
        let range = CMTimeRange(start: origin,
            duration: CMTime(seconds: job.end - job.start, preferredTimescale: 60_000))
        for track in allTracks {
            guard let target = composition.addMutableTrack(withMediaType: track.mediaType,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            let sourceRange = try await track.load(.timeRange)
            let offset: CMTime
            if track.mediaType == .audio {
                guard let audioStart = job.audioStart, audioStart.isFinite else {
                    throw CaptureFailure.writer("The saved audio timing needs recovery")
                }
                offset = CMTime(seconds: audioStart - job.sourceStart, preferredTimescale: 6_000_000)
            } else { offset = .zero }
            let mappedRange = CMTimeRange(start: CMTimeAdd(sourceRange.start, offset),
                duration: sourceRange.duration)
            let intersection = CMTimeRangeGetIntersection(range, otherRange: mappedRange)
            if track.mediaType == .audio, job.requiresAudio,
               !FragmentStore.coversAudio(start: CMTimeSubtract(intersection.start, origin).seconds,
                    end: CMTimeSubtract(intersection.end, origin).seconds,
                    expected: range.duration.seconds, finalPart: job.finalPart,
                    firstPart: job.sequence == 1 && job.start == 0) {
                throw CaptureFailure.writer("The saved audio has not reached the video boundary; original footage was kept")
            }
            if intersection.duration > .zero {
                let localRange = CMTimeRange(start: CMTimeSubtract(intersection.start, offset),
                    duration: intersection.duration)
                try target.insertTimeRange(localRange, of: track,
                    at: CMTimeSubtract(intersection.start, origin))
            }
        }
        guard let exporter = AVAssetExportSession(asset: composition,
            presetName: AVAssetExportPresetPassthrough) else {
            throw CaptureFailure.writer("MP4 conversion is not supported on this device")
        }
        let partial = output.deletingPathExtension().appendingPathExtension("pending-\(UUID().uuidString).mp4")
        guard !FileManager.default.fileExists(atPath: output.path),
              !FileManager.default.fileExists(atPath: partial.path) else {
            throw CaptureFailure.writer("An export already exists; originals were preserved")
        }
        exporter.outputURL = partial
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed else {
            throw exporter.error ?? CaptureFailure.writer("MP4 conversion did not complete")
        }
        try await validate(output: partial, job: job)
        try FileManager.default.moveItem(at: partial, to: output)
        return output
    }
    private func validate(output: URL, job: Job) async throws {
        let finished = try LocalMP4Asset.open(output)
        let playable = try await finished.load(.isPlayable)
        let video = try await finished.loadTracks(withMediaType: .video)
        let finishedDuration = try await finished.load(.duration)
        let actual = finishedDuration.seconds
        let finishedAudio = try await finished.loadTracks(withMediaType: .audio)
        if job.requiresAudio, finishedAudio.isEmpty {
            throw CaptureFailure.writer("The completed MP4 has no audio")
        }
        if job.requiresAudio {
            let expected = job.end - job.start
            for track in finishedAudio {
                let range = try await track.load(.timeRange)
                guard range.start.seconds.isFinite, range.duration.seconds.isFinite,
                      FragmentStore.coversAudio(start: range.start.seconds, end: range.end.seconds,
                          expected: expected, finalPart: job.finalPart, exported: true,
                          firstPart: job.sequence == 1 && job.start == 0) else {
                    throw CaptureFailure.writer("The completed MP4 has an incomplete audio timeline; original footage was kept")
                }
            }
        }
        guard playable, !video.isEmpty, actual.isFinite, actual > 0,
              abs(actual - (job.end - job.start)) < 0.25 else {
            throw CaptureFailure.writer("The MP4 did not pass duration and playback validation")
        }
    }

}


/// Registers synchronously before the async remux actor receives a job. Explicit
/// deletion cannot race the gap between closed-file publication and actor enqueue.
private enum FragmentPreparationTracker {
    static let lock = NSLock()
    static var counts: [String: Int] = [:]
    static func begin(_ id: String) {
        lock.lock(); counts[id, default: 0] += 1
        NativeActivity.set("prepare." + id, active: true)
        lock.unlock()
    }
    static func end(_ id: String) {
        lock.lock()
        let remaining = max(0, (counts[id] ?? 1) - 1)
        if remaining == 0 { counts.removeValue(forKey: id) } else { counts[id] = remaining }
        // Keep count mutation and lease update ordered across completion/enqueue.
        NativeActivity.set("prepare." + id, active: remaining > 0)
        lock.unlock()
    }
    static func busy(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return (counts[id] ?? 0) > 0
    }
}
