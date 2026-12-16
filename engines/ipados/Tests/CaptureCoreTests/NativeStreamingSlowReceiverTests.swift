import AVFoundation
import CryptoKit
import Darwin
import XCTest
@testable import CaptureCore

/// Opt-in generated-only native RTMP workload; no account, capture hardware,
/// recording, Flutter/TDLib, physical-device or external-server qualification.
final class NativeStreamingSlowReceiverTests: XCTestCase {
    private let sourceBytes = 23_642_020
    private let sourceSHA = "6a3842595332527dcf33fe7abc2387287eacfe3459faa10e80f78427344e0751"

    func testBoundedSlowReceiverReconnect() async throws {
        guard ProcessInfo.processInfo.environment["STUDIO_RTMP_STRESS"] == "slow-receiver" else {
            throw XCTSkip("Opt-in production RTMP: coordinated generated loopback fixture required")
        }
        executionTimeAllowance = 140
        let environment = ProcessInfo.processInfo.environment
        let raw = try XCTUnwrap(environment["STUDIO_RTMP_QA_DIRECTORY"])
        let qa = URL(fileURLWithPath: raw, isDirectory: true)
        try require(qa.deletingLastPathComponent().path == "/private/tmp" && qa.lastPathComponent.hasPrefix("studio-rtmp-qa-"), "Refuse unscoped fixture directory")
        let directoryType = try FileManager.default.attributesOfItem(atPath: qa.path)[.type] as? FileAttributeType
        try require(directoryType == .typeDirectory, "Refuse linked or non-directory fixture")
        // Foundation canonicalizes /private/tmp to /tmp even without a user
        // symlink. Keep the exact host-selected physical namespace and lstat
        // its own directory instead of comparing those Foundation spellings.
        let manifest = try readJSON(qa.appendingPathComponent("manifest.json"))
        let runID = try XCTUnwrap(manifest["runId"] as? String)
        let port = try XCTUnwrap(manifest["port"] as? Int)
        try require(UUID(uuidString: runID) != nil && (1024...65535).contains(port), "Invalid generated control identity")
        try require(manifest["kind"] as? String == "generated-native-rtmp-qa" && manifest["schemaVersion"] as? Int == 1, "Unknown generated manifest")
        let source = qa.appendingPathComponent("source.mp4")
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        try require(values.isRegularFile == true && values.isSymbolicLink != true && values.fileSize == sourceBytes, "Generated source differs")
        try require(manifest["sourceBytes"] as? Int == sourceBytes && manifest["sourceSHA256"] as? String == sourceSHA && hash(source) == sourceSHA, "Generated source SHA differs")
        try require(NativeStreaming.isAvailable, "Actual native streaming dependencies unavailable")
        let events = try RTMPFixtureEvents(file: qa.appendingPathComponent("stream-events.jsonl"))
        let footprint = try RTMPFixtureFootprint(file: qa.appendingPathComponent("footprint.jsonl"))
        let native = NativeStreaming { events.record($0) }
        var decoder: AVAssetReader?
        var passed = false
        footprint.start()
        do {
            footprint.phase("baseline")
            try await Task.sleep(nanoseconds: 10_000_000_000)
            try require(footprint.healthy && footprint.maximum < 768 * 1_048_576, "Actual footprint sampling unavailable or baseline exceeds fixture safety bound")
            // This exact trusted fixture simulates camera buffers. It is not an
            // app import: retain the production bounded container/reference
            // restrictions without changing LocalMP4Asset's sandbox boundary.
            try LocalMP4Asset.validateContainer(source)
            let asset = AVURLAsset(url: source, options: LocalMP4Asset.options)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            try require(tracks.count == 1, "Generated source must have one video track")
            let reader = try AVAssetReader(asset: asset)
            decoder = reader
            let output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
            output.alwaysCopiesSampleData = false
            try require(reader.canAdd(output), "Actual fixture video decoder unavailable")
            reader.add(output)
            try require(reader.startReading(), "Actual fixture decoder did not start")
            footprint.phase("initial-connect")
            try await native.start(endpoint: "rtmp://127.0.0.1:\(port)/live", streamKey: "studio_qa_generated",
                width: 1280, height: 720, frameRate: 30, videoBitrate: 12_000_000, audioEnabled: false)
            footprint.phase("streaming")
            let start = DispatchTime.now().uptimeNanoseconds
            var frames = 0
            var pauseRequested: UInt64?
            var replaceRequested: UInt64?
            var confirmedPausedAt: UInt64?
            var reconnectingObserved = false
            while let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
                try Task.checkCancellation()
                let samples = CMSampleBufferGetNumSamples(sample)
                if samples == 0 { continue } // AVFoundation boundary marker, not a decoded frame.
                try require(samples == 1 && CMSampleBufferDataIsReady(sample) && CMSampleBufferGetImageBuffer(sample) != nil,
                    "Expected one actual ready decoded video frame")
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                try require(pts.isNumeric && abs(pts.seconds - Double(frames) / 30) < 1.0 / 60_000, "Generated frame cadence changed")
                let deadline = start + UInt64((pts.seconds * 1e9).rounded())
                let now = DispatchTime.now().uptimeNanoseconds
                try require(now <= deadline || now - deadline <= 5_000_000_000, "Fixture producer lag exceeded 5 seconds")
                if deadline > now { try await Task.sleep(nanoseconds: deadline - now) }
                native.submit(sampleBuffer: sample, mediaType: .video)
                frames += 1
                try require(frames <= 1350, "Generated source has excess frames")
                try require(footprint.maximum < 768 * 1_048_576 && footprint.healthy && events.healthy, "Fixture memory/trace safety bound failed")
                let observed = events.snapshot
                if pauseRequested == nil && observed.firstProgress >= 2 && observed.state == "live" {
                    try request(qa, runID, "pause")
                    pauseRequested = DispatchTime.now().uptimeNanoseconds
                    footprint.phase("receiver-paused")
                }
                if let pausedAt = pauseRequested {
                    let status = try readJSON(qa.appendingPathComponent("receiver-status.json"))
                    try require(status["runId"] as? String == runID, "Foreign receiver status")
                    let phase = status["phase"] as? String ?? ""
                    if phase == "paused" && confirmedPausedAt == nil { confirmedPausedAt = DispatchTime.now().uptimeNanoseconds }
                    if phase == "automatic-resume" {
                        throw RTMPFixtureFailure("Receiver watchdog resumed before a qualifying guard/replacement; pressure stimulus inconclusive")
                    }
                    try require(DispatchTime.now().uptimeNanoseconds - pausedAt < 40_000_000_000 || observed.secondProgress >= 2, "Pressure/reconnect did not complete within bounded source interval")
                    if observed.reconnecting { reconnectingObserved = true }
                    if observed.pressureReason != nil && observed.reconnecting && replaceRequested == nil {
                        try require(confirmedPausedAt != nil && reconnectingObserved && (observed.pressureAt ?? 0) >= confirmedPausedAt!, "Actual pause and later guard/reconnect state required before receiver replacement")
                        try require(["queueLimit", "stalled"].contains(observed.pressureReason!), "Invalid report is not proof of slow-receiver guard")
                        try request(qa, runID, "replace")
                        replaceRequested = DispatchTime.now().uptimeNanoseconds
                        footprint.phase("reconnecting")
                    }
                }
                if let replacedAt = replaceRequested {
                    try require(DispatchTime.now().uptimeNanoseconds - replacedAt < 25_000_000_000 || observed.secondProgress >= 2, "Automatic fresh connection had no byte progress within 25 seconds")
                    if observed.secondProgress >= 2 { footprint.phase("recovered-streaming") }
                }
            }
            try require(reader.status == .completed && frames == 1350, "Source did not fully decode exactly 1350 frames")
            let producerWallSeconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            let observed = events.snapshot
            try require(observed.state == "live", "Fresh receiver was not live at the source boundary")
            try require(pauseRequested != nil && replaceRequested != nil && observed.firstProgress >= 2 && observed.secondProgress >= 2 && observed.reconnecting, "Actual pressure and fresh receiver delivery were not proved")
            footprint.phase("stop")
            await native.stop()
            decoder?.cancelReading()
            let stopped = await native.snapshot()
            try require(stopped["streamState"] as? String == "stopped", "Actual stream stop was not confirmed")
            footprint.phase("cooldown")
            try await Task.sleep(nanoseconds: 10_000_000_000)
            footprint.stop()
            events.close()
            try require(footprint.healthy && events.healthy && footprint.maximum < 768 * 1_048_576, "Final actual footprint/trace safety check failed")
            try require(hash(source) == sourceSHA, "Generated original changed")
            var result: [String: Any] = ["schemaVersion": 1, "mode": "slow-receiver", "executed": true, "passed": true,
                "scope": "Native Simulator RTMP video-only loopback; no recording, whole-app, account or physical-device qualification",
                "sourceBytes": sourceBytes, "sourceSHA256": sourceSHA, "decodedSourceFrames": frames,
                "sourceWallSeconds": producerWallSeconds,
                "firstConnectionProgressReports": observed.firstProgress, "secondConnectionProgressReports": observed.secondProgress,
                "pauseRequestedMonotonicNanoseconds": pauseRequested!,
                "confirmedPausedMonotonicNanoseconds": confirmedPausedAt!,
                "pressureMonotonicNanoseconds": observed.pressureAt!,
                "replaceRequestedMonotonicNanoseconds": replaceRequested!,
                "pressureReason": observed.pressureReason!, "pressureQueuedBytes": observed.pressureQueuedBytes,
                "pressureBytesSent": observed.pressureBytesSent, "maximumObservedQueueBytes": observed.maximumQueue,
                "observedReconnecting": observed.reconnecting, "observedStopped": true,
                "streamDroppedVideoBuffers": stopped["streamDroppedVideoBuffers"] ?? 0]
            for (key, value) in footprint.summary { result[key] = value }
            try writeJSON(result, qa.appendingPathComponent("native-summary.json"))
            passed = true
        } catch {
            decoder?.cancelReading()
            await native.stop()
            footprint.stop(); events.close()
            let body: [String: Any] = ["mode": "slow-receiver", "executed": true, "passed": false,
                "failure": String(describing: error), "footprint": footprint.summary]
            try? writeJSON(body, qa.appendingPathComponent("native-failure.json"))
            throw error
        }
        XCTAssertTrue(passed)
    }

    private func request(_ directory: URL, _ runID: String, _ command: String) throws {
        try writeJSON(["runId": runID, "nonce": UUID().uuidString.lowercased(), "command": command], directory.appendingPathComponent("control.json"))
    }
    private func readJSON(_ url: URL) throws -> [String: Any] {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        try require(values.isRegularFile == true && values.isSymbolicLink != true && (values.fileSize ?? 8193) <= 8192, "Generated control file invalid")
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let bytes = try handle.read(upToCount: 8193) ?? Data()
        try require(bytes.count <= 8192, "Generated control file grew beyond bound")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }
    private func writeJSON(_ value: [String: Any], _ url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        try require(data.count <= 8192, "Generated control output too large")
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let info = try rtmpFixtureTaskInfo()
            try require(max(info.phys_footprint, UInt64(info.ledger_phys_footprint_peak)) < 768 * 1_048_576,
                "Fixture exceeded memory safety bound during source hashing")
            let finished = try autoreleasepool {
                let bytes = try handle.read(upToCount: 1_048_576) ?? Data()
                if bytes.isEmpty { return true }
                hash.update(data: bytes)
                return false
            }
            if finished { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw RTMPFixtureFailure(message) }
    }
}

private struct RTMPFixtureFailure: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

private struct RTMPFixtureObservation {
    let state: String
    let firstProgress: Int
    let secondProgress: Int
    let reconnecting: Bool
    let pressureReason: String?
    let pressureAt: UInt64?
    let pressureQueuedBytes: Int
    let pressureBytesSent: Int
    let maximumQueue: Int
}

private final class RTMPFixtureEvents: @unchecked Sendable {
    private let lock = NSLock()
    private let file: FileHandle
    private var state = "initial"
    private var epoch = 0
    private var previous: Int?
    private var first = 0, second = 0
    private var reconnecting = false
    private var pressureReason: String?
    private var pressureAt: UInt64?
    private var pressureQueued = 0, pressureSent = 0, maximumQueue = 0
    private var failed = false, closed = false
    init(file url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw RTMPFixtureFailure("Generated event trace could not be created")
        }
        file = try FileHandle(forWritingTo: url)
    }
    func record(_ event: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let type = event["type"] as? String ?? ""
        var row: [String: Any] = ["elapsedMonotonicNanoseconds": now, "type": type]
        if type == "streamingState", let next = event["streamState"] as? String {
            if next == "live" && state != "live" { epoch += 1; previous = nil }
            if next == "reconnecting" { reconnecting = true }
            state = next; row["state"] = next; row["liveEra"] = epoch
        }
        if type == "streamingHealth", let bytes = event["bytesSent"] as? Int,
           let queued = event["queuedBytes"] as? Int {
            if bytes < 0 || queued < 0 { failed = true; return }
            maximumQueue = max(maximumQueue, queued)
            if state == "live", let previous, bytes > previous {
                if epoch == 1 { first += 1 }
                if epoch >= 2 { second += 1 }
            }
            previous = bytes
            row["bytesSent"] = bytes; row["queuedBytes"] = queued
            row["bytesPerSecond"] = event["bytesPerSecond"] as? Int ?? 0
            row["liveEra"] = epoch
        }
        if type == "streamingBackpressure" {
            guard let reason = event["reason"] as? String,
                  ["queueLimit", "stalled", "invalidReport"].contains(reason),
                  let queued = event["queuedBytes"] as? Int, let sent = event["bytesSent"] as? Int else {
                failed = true; return
            }
            if pressureReason == nil {
                pressureReason = reason; pressureAt = now
                pressureQueued = queued; pressureSent = sent
            }
            row["reason"] = reason; row["queuedBytes"] = queued; row["bytesSent"] = sent
            maximumQueue = max(maximumQueue, queued)
        }
        // Deliberately whitelist numeric/state diagnostics. Do not serialize
        // raw upstream events, endpoint strings, keys or protocol payloads.
        do {
            var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            data.append(10); try file.write(contentsOf: data)
        } catch { failed = true }
    }
    var snapshot: RTMPFixtureObservation {
        lock.lock(); defer { lock.unlock() }
        return RTMPFixtureObservation(state: state, firstProgress: first, secondProgress: second,
            reconnecting: reconnecting, pressureReason: pressureReason, pressureAt: pressureAt,
            pressureQueuedBytes: pressureQueued, pressureBytesSent: pressureSent, maximumQueue: maximumQueue)
    }
    var healthy: Bool { lock.lock(); defer { lock.unlock() }; return !failed }
    func close() {
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        do { try file.synchronize(); try file.close() } catch { failed = true }
        closed = true
    }
}

private final class RTMPFixtureFootprint: @unchecked Sendable {
    private let queue = DispatchQueue(label: "test.rtmp.actual-footprint")
    private let lock = NSLock()
    private let handle: FileHandle
    private let started = DispatchTime.now().uptimeNanoseconds
    private var timer: DispatchSourceTimer?
    private var phaseName = "initial"
    private var sampleCount = 0, sampleFailures = 0, traceFailures = 0
    private var maximumBytes: UInt64 = 0
    init(file: URL) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw RTMPFixtureFailure("Generated footprint trace unavailable")
        }
        handle = try FileHandle(forWritingTo: file)
    }
    deinit { stop(); try? handle.close() }
    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.sample() }
        self.timer = timer; timer.resume()
    }
    func phase(_ name: String) {
        lock.lock()
        let changed = phaseName != name
        phaseName = name
        lock.unlock()
        if changed { sample() }
    }
    func stop() {
        timer?.cancel(); timer = nil; queue.sync {}
        lock.lock(); defer { lock.unlock() }
        do { try handle.synchronize() } catch { traceFailures += 1 }
    }
    var maximum: UInt64 { lock.lock(); defer { lock.unlock() }; return maximumBytes }
    var healthy: Bool { lock.lock(); defer { lock.unlock() }; return sampleCount > 0 && sampleFailures == 0 && traceFailures == 0 }
    var summary: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return ["maximumFootprintBytes": maximumBytes, "footprintSamples": sampleCount,
            "samplingFailures": sampleFailures, "traceFailures": traceFailures,
            "footprintSampleIntervalMilliseconds": 250, "footprintProcessPid": getpid()]
    }
    private func sample() {
        let info: task_vm_info_data_t
        do { info = try rtmpFixtureTaskInfo() }
        catch { lock.lock(); sampleFailures += 1; lock.unlock(); return }
        lock.lock(); defer { lock.unlock() }
        sampleCount += 1
        maximumBytes = max(maximumBytes, max(info.phys_footprint, UInt64(info.ledger_phys_footprint_peak)))
        let row: [String: Any] = ["elapsedNanoseconds": DispatchTime.now().uptimeNanoseconds - started,
            "phase": phaseName, "physFootprintBytes": info.phys_footprint,
            "kernelLifetimePeakBytes": info.ledger_phys_footprint_peak, "residentBytes": info.resident_size,
            "compressedBytes": info.compressed]
        do {
            var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            data.append(10); try handle.write(contentsOf: data)
        } catch { traceFailures += 1 }
    }
}

private func rtmpFixtureTaskInfo() throws -> task_vm_info_data_t {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard status == KERN_SUCCESS, info.phys_footprint > 0, info.ledger_phys_footprint_peak > 0 else {
        throw RTMPFixtureFailure("Actual task footprint unavailable or invalid")
    }
    return info
}
