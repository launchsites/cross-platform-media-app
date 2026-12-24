import AVFoundation
import Foundation
import UIKit
import UniformTypeIdentifiers
import VideoToolbox

/// One serial queue owns session configuration, writer state, and sample delivery.
/// UI and Flutter never manipulate capture objects or select fallback devices.
public final class CaptureEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate {
    public let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "media.capture.pipeline", qos: .userInitiated)
    private let emitToClient: ([String: Any]) -> Void
    private let utcFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private var notifications: [NSObjectProtocol] = []
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var device: AVCaptureDevice?
    private var selectedAudioUID: String?
    private var selectedAudioInputName: String?
    private var audioSessionPrepared = false
    private lazy var audioMeter = NativeAudioMeter { [weak self] message in
        self?.emit(["type": "warning", "message": message])
    }
    private var hasAudio = false
    private var width = 1920
    private var height = 1080
    private var fps = 30.0
    private var inputFrameDuration = CMTime(value: 1, timescale: 30)
    private var recordingQuality: RecordingQuality = .high
    private var recordingVideoBitrate: Int {
        CapturePolicy.videoBitrate(quality: recordingQuality, width: width, height: height, frameRate: fps)
    }
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var fragments: FragmentStore?
    private var originPTS: CMTime?
    private var lastVideoPTS: CMTime?
    private var lastWrittenVideoPTS: CMTime?
    private var lastWrittenVideoDuration: CMTime = .zero
    private var lastVideoArrival: UInt64?
    private var lastAudioArrival: UInt64?
    private var previewRequested = false
    private var previewRecoveryGeneration = 0
    private var unavailableAudioRouteUID: String?
    private func signalIsRecent(_ timestamp: UInt64?) -> Bool {
        guard let timestamp else { return false }
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= timestamp && now - timestamp <= 2_000_000_000
    }
    private var lastAudioPTS: CMTime?
    private var lastVideoDuration: CMTime = .zero
    private var captureUTC: Date?
    private var durationSeconds: Double {
        guard let originPTS, let lastWrittenVideoPTS else { return 0 }
        let seconds = CMTimeAdd(CMTimeSubtract(lastWrittenVideoPTS, originPTS), lastWrittenVideoDuration).seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }
    private var streamingEngine: NativeStreaming!
    private var streamingRequested = false
    private var streamingPhase = "stopped"
    private var streamCongestion: Double?
    private var streamBytesPerSecond: Double?
    private var streamCommandGeneration = 0
    private var streamCaptureDroppedFrames = 0
    private lazy var recentFrames = RecentGameFrames(owner: queue)
    private var recording = false
    private var finishing = false
    private var droppedFrames = 0
    private var writerBackpressure = 0
    private var recordingDirectory: URL?
    private var lastAvailableBytes: Int64?
    private var storageTimer: DispatchSourceTimer?

    public init(event: @escaping ([String: Any]) -> Void) {
        emitToClient = event
        super.init()
        session.usesApplicationAudioSession = true
        session.automaticallyConfiguresApplicationAudioSession = false
        streamingEngine = NativeStreaming { [weak self] in self?.handleStreamingEvent($0) }
        let center = NotificationCenter.default
        notifications.append(center.addObserver(forName: AVCaptureDevice.wasConnectedNotification,
            object: nil, queue: nil) { [weak self] _ in self?.emit(["type": "sourcesChanged"]) })
        notifications.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil, queue: nil) { [weak self] note in
                guard let self else { return }
                self.queue.async {
                    if let removed = note.object as? AVCaptureDevice,
                       removed.uniqueID == self.device?.uniqueID {
                        self.interrupt("Your capture card disconnected. Completed footage has been kept.")
                    }
                    self.emit(["type": "sourcesChanged"])
                }
            })
        notifications.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    self.emit(["type": "audioRoutesChanged", "routes": self.audioRoutes()])
                    if let uid = self.selectedAudioUID, self.recording || self.streamingRequested,
                       !AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.uid == uid }) {
                        self.interrupt("Your selected audio input disconnected. Completed footage has been kept.")
                    }
                }
            })
        let interruptions: [(Notification.Name, AnyObject?)] = [
            (AVCaptureSession.wasInterruptedNotification, session),
            (AVCaptureSession.runtimeErrorNotification, session),
            (AVAudioSession.interruptionNotification, nil),
            (AVAudioSession.mediaServicesWereResetNotification, nil),
            (UIApplication.didEnterBackgroundNotification, nil),
        ]
        for (name, sender) in interruptions {
            notifications.append(center.addObserver(forName: name, object: sender, queue: nil) { [weak self] note in
                if name == AVAudioSession.interruptionNotification,
                   note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.ended.rawValue {
                    self?.recoverPreview()
                    return
                }
                self?.queue.async { [weak self] in
                    self?.interrupt("Recording was interrupted. Keep the app open while recording and sharing.")
                }
            })
        }
        notifications.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
            object: session, queue: nil) { [weak self] _ in self?.recoverPreview() })
        notifications.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: nil) { [weak self] _ in self?.recoverPreview() })
        notifications.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    let state = ProcessInfo.processInfo.thermalState
                    self.emit(["type": "thermalState", "value": state.rawValue])
                    if state == .critical { self.interrupt("Your iPad needs to cool down. Completed footage has been kept.") }
                }
            })
    }

    deinit {
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        storageTimer?.cancel()
    }

    public func requestPermissions(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { camera in
            AVCaptureDevice.requestAccess(for: .audio) { audio in completion(camera && audio) }
        }
    }

    private func activateCaptureAudioSession(_ audio: AVAudioSession) throws {
        try audio.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker])
        try audio.setPreferredSampleRate(48_000)
        try audio.setActive(true)
    }

    /// Explicit setup/permission flow prepares input discovery before a USB UID
    /// is chosen. Activation alone does not add a microphone capture input.
    public func prepareAudioInputs(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            do {
                guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                    throw CaptureFailure.permission
                }
                let audio = AVAudioSession.sharedInstance()
                let categoryReady = audio.category == .playAndRecord && audio.mode == .videoRecording
                if self.recording || self.finishing || self.streamingRequested {
                    guard categoryReady else {
                        throw CaptureFailure.unavailable("Your audio setup changed. Stop recording and choose your audio input again.")
                    }
                    completion(.success(())); return
                }
                if self.audioSessionPrepared && categoryReady { completion(.success(())); return }
                try self.activateCaptureAudioSession(audio)
                self.audioSessionPrepared = true
                completion(.success(()))
            } catch let failure as CaptureFailure { completion(.failure(failure)) }
            catch {
                let technical = error as NSError
                self.emit(["type": "audioSetupFailure", "domain": technical.domain, "code": technical.code])
                completion(.failure(CaptureFailure.unavailable("Audio inputs could not be prepared. Reconnect your capture card and try again.")))
            }
        }
    }

    public func sources(includeTestCameras: Bool) -> [[String: Any]] {
        var types: [AVCaptureDevice.DeviceType] = [.external]
        if includeTestCameras { types.append(.builtInWideAngleCamera) }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video,
            position: .unspecified).devices.map { device in
                ["id": device.uniqueID, "name": device.localizedName,
                 "kind": device.deviceType == .external ? "captureCard" : "testCamera",
                 "formats": device.formats.enumerated().compactMap { index, format -> [String: Any]? in
                     let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                     // Never advertise unimplemented HDR/high-resolution paths as usable presets.
                     guard size.width > 0, size.height > 0, size.width <= 1920, size.height <= 1080 else { return nil }
                     let ranges = format.videoSupportedFrameRateRanges.map {
                         (min: $0.minFrameDuration, max: $0.maxFrameDuration)
                     }
                     let rates = CapturePolicy.gameplayFrameRates.filter {
                         CapturePolicy.supportedFrameDuration(for: $0, ranges: ranges) != nil
                     }
                     guard !rates.isEmpty else { return nil }
                     return ["index": index, "width": Int(size.width), "height": Int(size.height),
                             "frameRates": rates, "validated": false]
                 }]
            }
    }

    public func audioRoutes() -> [[String: Any]] {
        (AVAudioSession.sharedInstance().availableInputs ?? []).map {
            ["id": $0.uid, "name": $0.portName, "portType": $0.portType.rawValue,
             "external": $0.portType == .usbAudio]
        }
    }

    public func state(completion: @escaping ([String: Any]) -> Void) {
        queue.async {
            let capacityURL = self.recordingDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.lastAvailableBytes = (try? capacityURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
            completion(["recording": self.recording, "finishing": self.finishing,
                        "recordingId": ((self.recording || self.finishing ? self.recordingDirectory?.lastPathComponent.lowercased() : nil) as Any?) ?? NSNull(),
                        "videoSignalReady": self.device != nil && self.signalIsRecent(self.lastVideoArrival),
                        "audioEnabled": self.hasAudio,
                        "audioSignalReady": self.hasAudio && self.signalIsRecent(self.lastAudioArrival),
                        "selectedAudioInputName": (self.selectedAudioInputName as Any?) ?? NSNull(),
                        "selectedSourceId": (self.device?.uniqueID as Any?) ?? NSNull(),
                        // Configured advertisement, not measured delivered cadence.
                        "configuredInputFrameRate": self.device == nil ? NSNull() : NSNumber(value: 1 / self.inputFrameDuration.seconds),
                        "configuredInputFrameDurationValue": self.device == nil ? NSNull() : NSNumber(value: self.inputFrameDuration.value),
                        "configuredInputFrameDurationTimescale": self.device == nil ? NSNull() : NSNumber(value: self.inputFrameDuration.timescale),
                        "droppedFrames": self.droppedFrames,
                        "writerBackpressure": self.writerBackpressure,
                        "durationSeconds": self.durationSeconds,
                        "streamingSupported": NativeStreaming.isAvailable,
                        "streaming": self.streamingPhase == "live",
                        "streamingActive": self.streamingRequested,
                        "streamPhase": self.streamingPhase,
                        "physicalValidationComplete": false,
                        "availableBytes": (self.lastAvailableBytes as Any?) ?? NSNull(),
                        "thermalState": ProcessInfo.processInfo.thermalState.rawValue,
                        "activeOperations": NativeActivity.activeReasons,
                        "hardwareEncoderVerified": false,
                        "recordingQuality": self.recordingQuality.rawValue,
                        "targetVideoBitrate": self.recordingVideoBitrate])
        }
    }

    public func setRecordingQuality(_ value: String, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            guard !self.recording, !self.finishing, !self.streamingRequested else {
                completion(.failure(CaptureFailure.unavailable("Stop recording and streaming before changing recording quality."))); return
            }
            guard let quality = RecordingQuality(rawValue: value) else {
                completion(.failure(CaptureFailure.unavailable("Choose Standard, High, or Best available quality."))); return
            }
            self.recordingQuality = quality
            completion(.success(()))
        }
    }

    public func configure(sourceID: String, formatIndex: Int, frameRate: Double,
                          audioUID: String?, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            do {
                guard !self.recording, !self.finishing, !self.streamingRequested else { throw CaptureFailure.invalidState }
                guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                    throw CaptureFailure.permission
                }
                let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera],
                    mediaType: .video, position: .unspecified).devices
                guard let device = devices.first(where: { $0.uniqueID == sourceID }) else {
                    throw CaptureFailure.unavailable("Your selected video source is unavailable. Choose a replacement.")
                }
                guard device.formats.indices.contains(formatIndex) else {
                    throw CaptureFailure.unavailable("That capture format is no longer available.")
                }
                let format = device.formats[formatIndex]
                let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let ranges = format.videoSupportedFrameRateRanges.map {
                    (min: $0.minFrameDuration, max: $0.maxFrameDuration)
                }
                guard size.width > 0, size.height > 0, size.width <= 1920, size.height <= 1080,
                      let frameDuration = CapturePolicy.supportedFrameDuration(for: frameRate, ranges: ranges)
                else { throw CaptureFailure.unavailable("Choose a supported 1080p or lower format at 30 or 60 FPS.") }
                if device.deviceType == .external, audioUID == nil {
                    throw CaptureFailure.unavailable("Select and test the capture card's USB audio input before recording.")
                }
                let audioSession = AVAudioSession.sharedInstance()
                try self.activateCaptureAudioSession(audioSession)
                var chosenAudioInputName: String?
                if let audioUID {
                    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                        throw CaptureFailure.permission
                    }
                    guard let port = audioSession.availableInputs?.first(where: { $0.uid == audioUID }),
                          device.deviceType != .external || port.portType == .usbAudio else {
                        throw CaptureFailure.unavailable("The selected capture-card audio input is unavailable.")
                    }
                    try audioSession.setPreferredInput(port)
                    chosenAudioInputName = port.portName
                }
                if self.session.isRunning { self.session.stopRunning() }
                self.session.beginConfiguration()
                // All throwing configuration work must end the transaction even on failure.
                defer { self.session.commitConfiguration() }
                self.device = nil
                self.previewRequested = false
                self.previewRecoveryGeneration += 1
                self.lastVideoArrival = nil
                self.lastAudioArrival = nil
                self.selectedAudioUID = nil
                self.selectedAudioInputName = nil
                self.audioMeter.reset()
                self.session.inputs.forEach { self.session.removeInput($0) }
                self.session.outputs.forEach { self.session.removeOutput($0) }
                self.session.sessionPreset = .inputPriority
                let video = try AVCaptureDeviceInput(device: device)
                guard self.session.canAddInput(video) else {
                    throw CaptureFailure.unavailable("This video input cannot be opened.")
                }
                self.session.addInput(video)
                try device.lockForConfiguration()
                device.activeFormat = format
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
                device.unlockForConfiguration()
                self.videoOutput.alwaysDiscardsLateVideoFrames = true
                // Reset prior-device settings before attachment. The supported
                // uncompressed formats depend on the newly selected activeFormat.
                self.videoOutput.videoSettings = nil
                self.videoOutput.setSampleBufferDelegate(self, queue: self.queue)
                guard self.session.canAddOutput(self.videoOutput) else {
                    throw CaptureFailure.unavailable("Video capture output is unavailable.")
                }
                self.session.addOutput(self.videoOutput)
                guard let pixelFormat = CapturePolicy.capturePixelFormat(
                    supported: self.videoOutput.availableVideoPixelFormatTypes) else {
                    throw CaptureFailure.unavailable("This source does not provide a supported uncompressed video format.")
                }
                self.videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
                self.hasAudio = false
                if audioUID != nil {
                    guard let audioDevice = AVCaptureDevice.default(for: .audio) else {
                        throw CaptureFailure.unavailable("No compatible audio capture device is available.")
                    }
                    let audio = try AVCaptureDeviceInput(device: audioDevice)
                    guard self.session.canAddInput(audio), self.session.canAddOutput(self.audioOutput) else {
                        throw CaptureFailure.unavailable("This capture card's HDMI audio cannot be opened.")
                    }
                    self.session.addInput(audio)
                    self.audioOutput.setSampleBufferDelegate(self, queue: self.queue)
                    self.session.addOutput(self.audioOutput)
                    self.hasAudio = true
                }
                self.device = device
                self.selectedAudioUID = audioUID
                self.selectedAudioInputName = chosenAudioInputName
                self.audioSessionPrepared = true
                self.width = Int(size.width)
                self.height = Int(size.height)
                self.fps = frameRate
                self.inputFrameDuration = frameDuration
                self.emit(["type": "configured", "sourceId": device.uniqueID,
                           "width": self.width, "height": self.height, "frameRate": frameRate,
                           "configuredInputFrameRate": 1 / frameDuration.seconds,
                           "configuredInputFrameDurationValue": frameDuration.value,
                           "configuredInputFrameDurationTimescale": frameDuration.timescale,
                           "audioEnabled": self.hasAudio,
                           "selectedAudioInputName": (self.selectedAudioInputName as Any?) ?? NSNull(),
                           "physicalValidationComplete": false])
                completion(.success(()))
            } catch { completion(.failure(error)) }
        }
    }

    public func startPreview(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            guard self.device != nil else {
                completion(.failure(CaptureFailure.unavailable("Choose your video source first."))); return
            }
            self.previewRequested = true
            if !self.session.isRunning { self.session.startRunning() }
            completion(.success(()))
        }
    }

    func recoverPreview() {
        queue.async {
            guard self.previewRequested, !self.recording, !self.finishing, !self.streamingRequested else { return }
            self.previewRecoveryGeneration += 1
            let generation = self.previewRecoveryGeneration
            // Let AVFoundation resume on its own. Always recheck on the capture
            // queue before recovering a preview that is still stalled.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(2500)) { [weak self] in
                guard let self, UIApplication.shared.applicationState == .active else { return }
                self.queue.async {
                    guard generation == self.previewRecoveryGeneration,
                          self.previewRequested, let device = self.device, device.isConnected,
                          !self.recording, !self.finishing, !self.streamingRequested else { return }
                    let restoredAudioRoute = self.restorePreviewAudioRoute(for: device)
                    guard !self.session.isInterrupted else { return }
                    if self.session.isRunning {
                        guard restoredAudioRoute || !self.signalIsRecent(self.lastVideoArrival) else { return }
                        self.session.stopRunning()
                    }
                    self.lastVideoArrival = nil
                    self.lastAudioArrival = nil
                    self.audioMeter.reset()
                    self.session.startRunning()
                }
            }
        }
    }

    private func restorePreviewAudioRoute(for device: AVCaptureDevice) -> Bool {
        guard let uid = selectedAudioUID else { return false }
        let audio = AVAudioSession.sharedInstance()
        if audioSessionPrepared, audio.category == .playAndRecord, audio.mode == .videoRecording,
           signalIsRecent(lastAudioArrival) { return false }
        audioSessionPrepared = false
        do {
            // A secondary playback window can change or deactivate the shared
            // session. Reapply only the selected input, which samples also check.
            try activateCaptureAudioSession(audio)
            guard let port = audio.availableInputs?.first(where: { $0.uid == uid }),
                  device.deviceType != .external || port.portType == .usbAudio else { return false }
            try audio.setPreferredInput(port)
            audioSessionPrepared = true
            return true
        } catch {
            let technical = error as NSError
            emit(["type": "audioSetupFailure", "domain": technical.domain, "code": technical.code])
            return false
        }
    }

    public func start(directory: URL, segmentSeconds: Double,
                      completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            do {
                guard !self.recording, !self.finishing, self.device != nil else { throw CaptureFailure.invalidState }
                guard !NativeActivity.activeReasons.contains(where: { $0.hasPrefix("export.") || $0.hasPrefix("split.") }) else {
                    throw CaptureFailure.unavailable("Wait for video preparation to finish before recording.")
                }
                guard self.signalIsRecent(self.lastVideoArrival) else {
                    throw CaptureFailure.unavailable("No video is arriving from your selected source. Check the capture card and HDMI connection, then test the preview.")
                }
                guard !self.hasAudio || self.signalIsRecent(self.lastAudioArrival) else {
                    throw CaptureFailure.unavailable("No audio is arriving from your selected input. Test the HDMI audio connection before recording.")
                }
                guard CapturePolicy.validate(segmentSeconds: segmentSeconds) else {
                    throw CaptureFailure.unavailable("Segment duration must be between 10 seconds and 5 minutes.")
                }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                self.recordingDirectory = directory
                try self.ensureStorage()
                if let uid = self.selectedAudioUID,
                   !AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.uid == uid }) {
                    throw CaptureFailure.unavailable("The selected audio input is not the active input. Test audio again.")
                }
                let writer = CaptureWriterConfiguration.makeWriter()
                let fragments = FragmentStore(directory: directory, duration: segmentSeconds, requiresAudio: self.hasAudio) { [weak self] data in
                    self?.emit(data)
                    if data["type"] as? String == "captureFailure" {
                        self?.queue.async { [weak self] in self?.interrupt("The recording could not continue. Completed footage has been kept.") }
                    }
                }
                writer.delegate = fragments
                let videoSettings = try CaptureWriterConfiguration.videoSettings(width: self.width,
                    height: self.height, frameRate: self.fps, bitrate: self.recordingVideoBitrate)
                guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
                    throw CaptureFailure.unavailable("This device cannot encode the selected recording quality.")
                }
                let video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                video.expectsMediaDataInRealTime = true
                guard writer.canAdd(video) else { throw CaptureFailure.writer("Video encoding is unavailable") }
                writer.add(video)
                self.videoInput = video
                self.audioInput = nil
                if self.hasAudio {
                    let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: CaptureWriterConfiguration.audioSettings())
                    audio.expectsMediaDataInRealTime = true
                    guard writer.canAdd(audio) else { throw CaptureFailure.writer("AAC audio encoding is unavailable") }
                    writer.add(audio)
                    self.audioInput = audio
                }
                self.writer = writer
                self.fragments = fragments
                self.originPTS = nil
                self.lastVideoPTS = nil
                self.lastWrittenVideoPTS = nil
                self.lastWrittenVideoDuration = .zero
                self.lastAudioPTS = nil
                self.lastVideoDuration = .zero
                self.captureUTC = nil
                self.droppedFrames = 0
                self.writerBackpressure = 0
                self.recentFrames.reset()
                self.recording = true
                if !self.session.isRunning { self.session.startRunning() }
                self.startStorageMonitor()
                NativeActivity.set("recording", active: true)
                self.emit(["type": "state", "recording": true])
                completion(.success(()))
            } catch { completion(.failure(error)) }
        }
    }

    func recentGameFrame(recordingId: String, seconds: Double, completion: @escaping (Data?) -> Void) {
        queue.async {
            guard self.recording, self.recordingDirectory?.lastPathComponent == recordingId else {
                completion(nil)
                return
            }
            completion(self.recentFrames.nearest(seconds: seconds))
        }
    }

    public func stop(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async { self.finish(completion: completion) }
    }

    public func startStreaming(endpoint: String, streamKey: String, videoBitrate: Int = 6_000_000,
                               completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            guard !NativeActivity.activeReasons.contains(where: { $0.hasPrefix("export.") || $0.hasPrefix("split.") }) else {
                completion(.failure(CaptureFailure.unavailable("Wait for video preparation to finish before streaming."))); return
            }
            guard NativeStreaming.isAvailable else {
                completion(.failure(CaptureFailure.unavailable("The native streaming dependency is missing from this build."))); return
            }
            guard self.device != nil, !self.finishing, !self.streamingRequested else {
                completion(.failure(CaptureFailure.unavailable("Choose and test your source before starting a livestream."))); return
            }
            guard self.signalIsRecent(self.lastVideoArrival) else {
                completion(.failure(CaptureFailure.unavailable("No video is arriving from your source. Check the connection and test the preview first."))); return
            }
            guard !self.hasAudio || self.signalIsRecent(self.lastAudioArrival) else {
                completion(.failure(CaptureFailure.unavailable("No audio is arriving from the selected input. Test your HDMI audio before going live."))); return
            }
            guard ProcessInfo.processInfo.thermalState != .critical else {
                completion(.failure(CaptureFailure.unavailable("Let your iPad cool down before starting a livestream."))); return
            }
            if let uid = self.selectedAudioUID,
               !AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.uid == uid }) {
                completion(.failure(CaptureFailure.unavailable("Your selected audio input is unavailable. Choose it again."))); return
            }
            self.streamCommandGeneration += 1
            let token = self.streamCommandGeneration
            self.streamingRequested = true
            self.streamingPhase = "connecting"
            self.streamCongestion = nil
            self.streamCaptureDroppedFrames = 0
            self.streamBytesPerSecond = nil
            NativeActivity.set("streaming", active: true)
            if !self.session.isRunning { self.session.startRunning() }
            let live = CapturePolicy.liveSize(width: self.width, height: self.height)
            let width = live.width, height = live.height, frameRate = self.fps, audio = self.hasAudio
            Task {
                do {
                    try await self.streamingEngine.start(endpoint: endpoint, streamKey: streamKey,
                        width: width, height: height, frameRate: frameRate,
                        videoBitrate: videoBitrate, audioEnabled: audio)
                    self.queue.async {
                        guard token == self.streamCommandGeneration else {
                            completion(.failure(CancellationError())); return
                        }
                        completion(.success(()))
                    }
                } catch {
                    self.queue.async {
                        if token == self.streamCommandGeneration {
                            self.streamingRequested = false
                            self.streamingPhase = "failed"
                            NativeActivity.set("streaming", active: false)
                        }
                        // Keep transport details and credential-bearing server responses private.
                        completion(.failure(CaptureFailure.unavailable("The livestream did not connect. Check your destination and stream key. Local recording can continue.")))
                    }
                }
            }
        }
    }

    public func stopStreaming(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            self.streamCommandGeneration += 1
            let token = self.streamCommandGeneration
            self.streamingRequested = false
            self.streamingPhase = "stopping"
            Task {
                await self.streamingEngine.stop()
                self.queue.async {
                    if token == self.streamCommandGeneration {
                        self.streamingPhase = "stopped"
                        NativeActivity.set("streaming", active: false)
                    }
                    completion(.success(()))
                }
            }
        }
    }

    public func configureStreamOverlay(_ arguments: [String: Any], completion: @escaping (Result<Void, Error>) -> Void) {
        Task {
            do { try await streamingEngine.configureOverlay(arguments: arguments); completion(.success(())) }
            catch { completion(.failure(error)) }
        }
    }

    public func configureStreamOverlays(_ arguments: [String: Any], completion: @escaping (Result<Void, Error>) -> Void) {
        Task {
            do { try await streamingEngine.configureOverlays(arguments: arguments); completion(.success(())) }
            catch { completion(.failure(error)) }
        }
    }

    public func updateStreamOverlay(_ arguments: [String: Any], completion: @escaping (Result<Void, Error>) -> Void) {
        Task {
            do { try await streamingEngine.updateOverlay(arguments: arguments); completion(.success(())) }
            catch { completion(.failure(error)) }
        }
    }

    public func removeStreamOverlay(layerId: String? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
        Task { await streamingEngine.removeOverlay(layerId: layerId); completion(.success(())) }
    }

    public func streamState(completion: @escaping ([String: Any]) -> Void) {
        queue.async {
            let base = self.canonicalStreamState()
            Task {
                var result = base
                let native = await self.streamingEngine.snapshot()
                for (key, value) in native { result[key] = value }
                result["skippedFrames"] = (base["skippedFrames"] as? Int ?? 0) + (native["streamDroppedVideoBuffers"] as? Int ?? 0) + (native["streamOverlayDroppedFrames"] as? Int ?? 0)
                completion(result)
            }
        }
    }

    private func canonicalStreamState() -> [String: Any] {
        ["type": "streamState", "active": streamingRequested,
         "phase": streamingPhase, "streamingSupported": NativeStreaming.isAvailable,
         "skippedFrames": streamCaptureDroppedFrames,
         "congestion": (streamCongestion as Any?) ?? NSNull(),
         "bytesPerSecond": (streamBytesPerSecond as Any?) ?? NSNull(),
         "physicalValidationComplete": false, "streamTitleSupported": false]
    }

    private func handleStreamingEvent(_ event: [String: Any]) {
        queue.async {
            let type = event["type"] as? String
            if type == "streamingState" {
                self.streamingPhase = event["streamState"] as? String ?? "stopped"
                self.streamingRequested = ["connecting", "reconnecting", "live"].contains(self.streamingPhase)
                NativeActivity.set("streaming", active: self.streamingRequested)
            } else if type == "streamingHealth" {
                // A binary congestion indication comes from a real upstream bandwidth event.
                self.streamCongestion = event["health"] as? String == "unstable" ? 1 : 0
                self.streamBytesPerSecond = (event["bytesPerSecond"] as? NSNumber)?.doubleValue
            } else if type == "streamingFailure" {
                self.streamingRequested = false
                self.streamingPhase = "failed"
                NativeActivity.set("streaming", active: false)
                self.emit(["type": "warning", "message": event["message"] as? String ?? "The livestream stopped. Local recording can continue."])
            }
            var canonical = self.canonicalStreamState()
            if type == "streamingHealth", let queued = event["queuedBytes"] {
                canonical["queuedBytes"] = queued
            }
            if let message = event["message"] { canonical["message"] = message }
            self.emit(canonical)
        }
    }

    /// Called only after the app has obtained explicit user confirmation. This
    /// method cannot target a remote location or any arbitrary caller-supplied path.
    public func deleteLocalRecording(_ rawId: String, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            do {
                guard let uuid = UUID(uuidString: rawId) else {
                    throw CaptureFailure.unavailable("Choose a valid local recording to delete.")
                }
                let id = uuid.uuidString.lowercased()
                let activities = NativeActivity.activeReasons
                guard !self.recording, !self.finishing, !self.streamingRequested,
                      !activities.contains(where: { $0.hasPrefix("export.") || $0.hasPrefix("split.") }),
                      !activities.contains("transfer"), !FragmentStore.isPreparing(recordingId: id) else {
                    throw CaptureFailure.unavailable("Wait for recording, saving, transfers, and exports to finish before deleting local footage.")
                }
                let manager = FileManager.default
                let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                let root = support.appendingPathComponent("Capture", isDirectory: true)
                guard manager.fileExists(atPath: root.path) else { completion(.success(())); return }
                _ = try SandboxMediaValidator.safeItemURL(path: root.path, allowedRoots: [support])
                var targets: [URL] = []
                // Older native builds emitted upper-case UUID folder names.
                for component in Set([id, uuid.uuidString]) {
                    let folder = root.appendingPathComponent(component, isDirectory: true)
                    guard manager.fileExists(atPath: folder.path) else { continue }
                    let safe = try SandboxMediaValidator.safeItemURL(path: folder.path, allowedRoots: [root])
                    guard try safe.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                        throw CaptureFailure.unavailable("The local recording folder is invalid. Your files were kept.")
                    }
                    let children = try manager.contentsOfDirectory(at: safe,
                        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    for child in children {
                        let values = try child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                        guard values.isSymbolicLink != true, values.isRegularFile == true,
                              ["mp4", "json", "partial"].contains(child.pathExtension.lowercased()) else {
                            throw CaptureFailure.unavailable("This recording folder contains unexpected items. Your files were kept.")
                        }
                    }
                    targets.append(safe)
                }
                // All candidates pass preflight before any requested artifact is removed.
                for folder in targets where manager.fileExists(atPath: folder.path) { try manager.removeItem(at: folder) }
                if self.recordingDirectory?.lastPathComponent.lowercased() == id {
                    self.recordingDirectory = nil
                    self.fragments = nil
                    self.originPTS = nil
                    self.lastVideoPTS = nil
                    self.captureUTC = nil
                }
                completion(.success(()))
            } catch { completion(.failure(error)) }
        }
    }

    public func recover(root: URL, completion: @escaping (Result<[URL], Error>) -> Void) {
        queue.async {
            do {
                guard !self.recording, !self.finishing else { throw CaptureFailure.invalidState }
                guard FileManager.default.fileExists(atPath: root.path) else { completion(.success([])); return }
                let directories = try FileManager.default.contentsOfDirectory(at: root,
                    includingPropertiesForKeys: [.isDirectoryKey])
                    .filter { UUID(uuidString: $0.lastPathComponent) != nil }
                var files: [URL] = []
                for directory in directories {
                    do {
                        guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
                        files.append(contentsOf: try FragmentStore.recover(directory: directory) { [weak self] in self?.emit($0) })
                        FragmentStore.prepareRecovered(directory: directory) { [weak self] in self?.emit($0) }
                    } catch {
                        self.emit(["type": "segmentNeedsRecovery", "recordingId": directory.lastPathComponent.lowercased(),
                            "message": error.localizedDescription, "shareable": false])
                    }
                }
                completion(.success(files))
            } catch { completion(.failure(error)) }
        }
    }

    private func interrupt(_ message: String) {
        lastVideoArrival = nil
        lastAudioArrival = nil
        audioSessionPrepared = false
        audioMeter.reset()
        // Lifecycle notifications also arrive before a source is configured or
        // any capture has started. Invalidate preview readiness above, but do
        // not claim a recording or livestream was interrupted while idle.
        guard recording || streamingRequested else { return }
        emit(["type": "interruption", "message": message])
        if streamingRequested { stopStreaming { _ in } }
        if recording { finish { [weak self] result in
            if case .failure(let error) = result { self?.emit(["type": "captureFailure", "message": error.localizedDescription]) }
        } }
    }

    private func finish(completion: @escaping (Result<Void, Error>) -> Void) {
        guard recording, let writer else { completion(.failure(CaptureFailure.invalidState)); return }
        recording = false
        recentFrames.reset()
        finishing = true
        storageTimer?.cancel()
        storageTimer = nil
        guard writer.status == .writing else {
            writer.cancelWriting()
            NativeActivity.set("recording", active: false)
            let expectedSegmentCount = fragments?.finish() ?? 0
            emitFinalized(expectedSegmentCount: expectedSegmentCount, successful: false)
            finishing = false
            self.writer = nil
            completion(.failure(CaptureFailure.writer("No usable video samples were captured")))
            return
        }
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        writer.finishWriting { [weak self] in
            guard let self else { return }
            self.queue.async {
                let expectedSegmentCount = self.fragments?.finish() ?? 0
                self.emitFinalized(expectedSegmentCount: expectedSegmentCount, successful: writer.status == .completed)
                do { try self.writeCaptureManifest() }
                catch { self.emit(["type": "captureFailure", "message": "Recording metadata could not be finalized. Source footage has been kept."]) }
                self.finishing = false
                NativeActivity.set("recording", active: false)
                self.writer = nil
                self.emit(["type": "state", "recording": false,
                    "message": "Recording stopped. Keep Studio open while your video is saved."])
                if writer.status == .completed { completion(.success(())) }
                else { completion(.failure(writer.error ?? CaptureFailure.writer("Recording finalization failed"))) }
            }
        }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        let mediaType: AVMediaType = output === videoOutput ? .video : .audio
        // Reusing an output across source changes must not admit a callback
        // queued by its previous connection/device into the new recording.
        guard let current = output.connection(with: mediaType), current === connection else { return }
        if mediaType == .audio, self.hasAudio, let uid = selectedAudioUID,
           !AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.uid == uid }) {
            if unavailableAudioRouteUID != uid {
                unavailableAudioRouteUID = uid
                interrupt("Your selected audio input disconnected. Completed footage has been kept.")
            }
            return
        }
        if mediaType == .audio { unavailableAudioRouteUID = nil }
        if CMSampleBufferDataIsReady(sampleBuffer) {
            if mediaType == .video, CMSampleBufferGetImageBuffer(sampleBuffer) != nil {
                lastVideoArrival = DispatchTime.now().uptimeNanoseconds
            } else if mediaType == .audio, CMSampleBufferGetNumSamples(sampleBuffer) > 0 {
                lastAudioArrival = DispatchTime.now().uptimeNanoseconds
                if hasAudio, selectedAudioUID != nil, let level = audioMeter.process(sampleBuffer) {
                    let name = selectedAudioInputName ?? "Selected audio"
                    emit(["type": "audioMeters", "selectedAudioInputName": name,
                        "levels": [["slot": "game", "rms": level.rms, "peak": level.peak,
                                    "inputPeak": level.peak, "label": name]]])
                }
            }
        }
        streamingEngine.submit(sampleBuffer: sampleBuffer, mediaType: mediaType)
        guard recording, let writer, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric else { return }
        let video = output === videoOutput
        if originPTS == nil {
            // Recording starts on the first ACTUAL video sample, not the button press.
            guard video else { return }
            guard writer.startWriting() else { interrupt("The video encoder could not start."); return }
            originPTS = pts
            writer.startSession(atSourceTime: .zero)
            let nowHost = CMClockGetTime(CMClockGetHostTimeClock())
            // Capture clock and host clock may be different; CMSyncConvertTime supplies mapping.
            let hostPTS = session.synchronizationClock.map {
                CMSyncConvertTime(pts, from: $0, to: CMClockGetHostTimeClock())
            } ?? pts
            let age = CMTimeSubtract(nowHost, hostPTS).seconds
            let utc = Date().addingTimeInterval(age.isFinite ? -age : 0)
            captureUTC = utc
            do { try writeCaptureManifest() }
            catch { interrupt("Recording metadata could not be saved. Completed footage has been kept."); return }
            emit(["type": "captureStarted", "recordingId": recordingDirectory?.lastPathComponent.lowercased() ?? "", "sourcePTSValue": pts.value,
                "sourcePTSTimescale": pts.timescale,
                "hostPTSValue": hostPTS.value, "hostPTSTimescale": hostPTS.timescale,
                "startUTC": utcFormatter.string(from: utc),
                "timingConfidence": "deviceClockOnly", "uncertaintyMilliseconds": NSNull()])
        }
        guard let originPTS, pts >= originPTS else { return }
        let previous = video ? lastVideoPTS : lastAudioPTS
        if let previous, pts <= previous {
            interrupt("The capture device returned invalid timing. Completed footage has been kept."); return
        }
        if video {
            lastVideoPTS = pts
            let duration = CMSampleBufferGetDuration(sampleBuffer)
            lastVideoDuration = duration.isNumeric && duration > .zero ? duration : inputFrameDuration
        } else { lastAudioPTS = pts }
        guard let input = video ? videoInput : audioInput else { return }
        guard input.isReadyForMoreMediaData else {
            writerBackpressure += 1
            if writerBackpressure == 1 || writerBackpressure % 30 == 0 {
                emit(["type": "performanceWarning", "droppedFrames": droppedFrames,
                    "writerBackpressure": writerBackpressure,
                    "message": "Your iPad cannot keep up with this quality. Try 30 FPS for the next recording."])
            }
            return
        }
        do {
            let normalized = try CaptureTimestampNormalizer.copy(sampleBuffer, origin: originPTS)
            if input.append(normalized) {
                if video {
                    lastWrittenVideoPTS = pts
                    lastWrittenVideoDuration = lastVideoDuration
                    recentFrames.offer(normalized)
                }
            } else {
                interrupt("The media encoder could not continue. Completed footage has been kept.")
            }
        } catch {
            interrupt("The capture timestamps could not be saved safely. Completed footage has been kept.")
        }
    }

    public func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard recording || streamingRequested else { return }
        if streamingRequested { streamCaptureDroppedFrames += 1 }
        if recording { droppedFrames += 1 }
        emit(["type": "performanceWarning", "droppedFrames": droppedFrames,
              "writerBackpressure": writerBackpressure])
    }

    private func emitFinalized(expectedSegmentCount: Int, successful: Bool) {
        emit(["type": "recordingFinalized", "recordingId": recordingDirectory?.lastPathComponent.lowercased() ?? "",
              "expectedSegmentCount": expectedSegmentCount,
              "endUTC": (captureUTC.map { utcFormatter.string(from: $0.addingTimeInterval(durationSeconds)) } as Any?) ?? NSNull(),
              "successful": successful && expectedSegmentCount > 0,
              "droppedFrames": droppedFrames, "writerBackpressure": writerBackpressure])
    }

    private func writeCaptureManifest() throws {
        guard let directory = recordingDirectory, let captureUTC, let originPTS else { return }
        let body: [String: Any] = ["schemaVersion": 1, "recordingId": directory.lastPathComponent.lowercased(),
            "deviceSourceId": device?.uniqueID ?? "", "width": width, "height": height,
            "frameRate": fps, "videoCodec": "h264",
            "recordingQuality": recordingQuality.rawValue, "targetVideoBitrate": recordingVideoBitrate, "audioCodec": hasAudio ? ("aac" as Any) : NSNull(),
            "audioInputId": (selectedAudioUID as Any?) ?? NSNull(),
            "startUTC": utcFormatter.string(from: captureUTC),
            "endUTC": utcFormatter.string(from: captureUTC.addingTimeInterval(durationSeconds)),
            "sourcePTSValue": originPTS.value, "sourcePTSTimescale": originPTS.timescale,
            "timingConfidence": "deviceClockOnly", "durationSeconds": durationSeconds,
            "droppedFrames": droppedFrames, "writerBackpressure": writerBackpressure]
        try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            .write(to: directory.appendingPathComponent("CaptureManifest.json"), options: .atomic)
    }

    private func startStorageMonitor() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 5)
        timer.setEventHandler { [weak self] in
            do { try self?.ensureStorage() }
            catch { self?.interrupt(error.localizedDescription) }
        }
        storageTimer = timer
        timer.resume()
    }

    private func ensureStorage() throws {
        guard let directory = recordingDirectory else { throw CaptureFailure.storage }
        let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values.volumeAvailableCapacityForImportantUsage,
              available > CapturePolicy.finalizationReserveBytes else { throw CaptureFailure.storage }
        lastAvailableBytes = available
        emit(["type": "storage", "availableBytes": available])
    }

    private func emit(_ event: [String: Any]) { emitToClient(event) }
}
