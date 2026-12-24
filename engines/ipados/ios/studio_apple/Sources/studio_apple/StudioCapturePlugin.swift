import AVFoundation
import Flutter
import Foundation
import GameController
import Photos
import Darwin
import Security
import UIKit
import UniformTypeIdentifiers

public final class StudioCapturePlugin: NSObject, FlutterPlugin, FlutterStreamHandler, UIDocumentPickerDelegate {
    private var sink: FlutterEventSink?
    private var gamepadInput: StudioGamepadInput?
    private lazy var engine = CaptureEngine { [weak self] event in
        DispatchQueue.main.async { self?.sink?(event) }
    }
    private lazy var folderStore = SecurityScopedFolderStore { [weak self] event in
        DispatchQueue.main.async { self?.sink?(event) }
    }
    private lazy var editingExporter = NativeEditingExporter { [weak self] event in
        DispatchQueue.main.async { self?.sink?(event) }
    }
    private lazy var finishedSplitter = NativeFinishedMediaSplitter { [weak self] event in
        DispatchQueue.main.async { self?.sink?(event) }
    }
    private var recoveryOperationId: String?
    private var recoveryTask: Task<Void, Never>?
    private var validationTasks: [String: Task<Void, Never>] = [:]
    private var thumbnailInFlight = false
    private var folderPickerResult: FlutterResult?
    private var streamDestinationId: String?
    private let streamAuthorization = NativeOAuthSession()
    private var recordingRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Capture", isDirectory: true)
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let plugin = StudioCapturePlugin()
        if UIDevice.current.userInterfaceIdiom == .pad {
            plugin.gamepadInput = StudioGamepadInput(messenger: registrar.messenger())
        }
        let methods = FlutterMethodChannel(name: "media_workspace/apple", binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(plugin, channel: methods)
        FlutterEventChannel(name: "media_workspace/apple/events", binaryMessenger: registrar.messenger())
            .setStreamHandler(plugin)
        registrar.register(PreviewFactory(engine: plugin.engine), withId: "media_workspace/apple/preview")
        NotificationCenter.default.addObserver(plugin, selector: #selector(windowBecameKey(_:)),
            name: UIWindow.didBecomeKeyNotification, object: nil)
        if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .pad {
            registrar.register(GlassNavigationFactory(messenger: registrar.messenger()),
                               withId: GlassNavigationFactory.viewType)
        }
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        // Returning from a secondary window does not activate the app again.
        guard let window = notification.object as? UIWindow,
              window.rootViewController is FlutterViewController else { return }
        engine.recoverPreview()
    }

    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        return nil
    }
    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        sink = nil
        return nil
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        func complete(_ value: Result<Void, Error>) {
            DispatchQueue.main.async {
                switch value {
                case .success: result(nil)
                case .failure(let error): result(FlutterError(code: "capture", message: error.localizedDescription, details: nil))
                }
            }
        }
        switch call.method {
        case "supportsLiquidGlassNavigation":
            if #available(iOS 26.0, *) {
                result(UIDevice.current.userInterfaceIdiom == .pad)
            } else {
                result(false)
            }
        case "requestPermissions":
            engine.requestPermissions { allowed in
                guard allowed else { DispatchQueue.main.async { result(false) }; return }
                self.engine.prepareAudioInputs { prepared in
                    DispatchQueue.main.async {
                        switch prepared {
                        case .success: result(true)
                        case .failure(let error): result(FlutterError(code: "audioSetup", message: error.localizedDescription, details: nil))
                        }
                    }
                }
            }
        case "listSources":
            result(engine.sources(includeTestCameras: args["includeTestCameras"] as? Bool ?? false))
        case "audioRoutes":
            engine.prepareAudioInputs { prepared in
                DispatchQueue.main.async {
                    switch prepared {
                    case .success: result(self.engine.audioRoutes())
                    case .failure(let error): result(FlutterError(code: "audioSetup", message: error.localizedDescription, details: nil))
                    }
                }
            }
        case "nativeLicenses":
            do { result(try Self.nativeLicenses()) }
            catch { result(FlutterError(code: "notices", message: "This build is missing dependency licence notices.", details: nil)) }
        case "authorizeStreamAccount":
            guard let provider = args["provider"] as? String,
                  let url = args["authorizationUrl"] as? String,
                  let scheme = args["callbackScheme"] as? String else {
                result(FlutterError(code: "arguments", message: "Choose a configured streaming account to connect.", details: nil)); return
            }
            streamAuthorization.authorize(provider: provider, url: url, callbackScheme: scheme, result: result)
        case "cancelStreamAuthorization": streamAuthorization.cancel(result: result)
        case "setRecordingQuality":
            guard let quality = args["quality"] as? String else {
                result(FlutterError(code: "arguments", message: "Choose a recording quality.", details: nil)); return
            }
            engine.setRecordingQuality(quality, completion: complete)
        case "setTransferActivity":
            guard let active = args["active"] as? Bool else {
                result(FlutterError(code: "arguments", message: "A transfer activity state is required.", details: nil)); return
            }
            NativeActivity.set("transfer", active: active)
            result(nil)
        case "state": engine.state { state in DispatchQueue.main.async { result(state) } }
        case "configureStream":
            do {
                guard !NativeActivity.activeReasons.contains("streaming") else {
                    throw CaptureFailure.unavailable("Stop streaming before changing your destination.")
                }
                guard let rawID = args["destinationId"] as? String, let id = UUID(uuidString: rawID),
                      let name = args["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      name.utf8.count <= 240,
                      let platform = args["platform"] as? String, ["youtube", "twitch", "custom"].contains(platform),
                      let endpoint = args["endpoint"] as? String, endpoint.utf8.count <= 8192,
                      let components = URLComponents(string: endpoint),
                      ["rtmp", "rtmps"].contains(components.scheme?.lowercased() ?? ""),
                      let host = components.host, !host.isEmpty, !components.path.isEmpty,
                      components.user == nil, components.password == nil, components.fragment == nil else {
                    throw CaptureFailure.unavailable("Choose a valid streaming destination and server.")
                }
                let identifier = id.uuidString.lowercased()
                var key = args["streamKey"] as? String ?? ""
                if key.isEmpty {
                    let previous = try streamDestination(identifier)
                    guard previous["endpoint"] as? String == endpoint else {
                        throw CaptureFailure.unavailable("Enter a new stream key when changing the server.")
                    }
                    key = previous["streamKey"] as? String ?? ""
                }
                guard !key.isEmpty, key.utf8.count <= 4096,
                      !key.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    throw CaptureFailure.unavailable("Enter a valid stream key from your streaming platform.")
                }
                let configuration: [String: Any] = ["schemaVersion": 1, "destinationId": identifier,
                    "name": name, "platform": platform, "endpoint": endpoint, "streamKey": key]
                let data = try JSONSerialization.data(withJSONObject: configuration)
                guard let value = String(data: data, encoding: .utf8) else { throw CaptureFailure.invalidState }
                // Endpoints can also contain authentication tokens. Keep the entire
                // destination in Keychain, not only the separate publish key.
                try SecureStore.write(key: "stream.destination." + identifier, value: value)
                streamDestinationId = identifier
                result(nil)
            } catch {
                result(FlutterError(code: "streamConfiguration", message: "Your streaming destination could not be saved. Check the server and stream key.", details: nil))
            }
        case "restoreStream":
            do {
                guard !NativeActivity.activeReasons.contains("streaming"),
                      let rawID = args["destinationId"] as? String, let id = UUID(uuidString: rawID) else {
                    throw CaptureFailure.invalidState
                }
                let identifier = id.uuidString.lowercased()
                _ = try streamDestination(identifier)
                streamDestinationId = identifier
                result(nil)
            } catch {
                result(FlutterError(code: "streamConfiguration", message: "Add your streaming destination again in Settings.", details: nil))
            }
        case "startStream":
            cancelExportRecovery()
            do {
                guard let id = streamDestinationId else {
                    throw CaptureFailure.unavailable("Choose your streaming destination in Settings first.")
                }
                let destination = try streamDestination(id)
                guard let endpoint = destination["endpoint"] as? String,
                      let key = destination["streamKey"] as? String else { throw CaptureFailure.invalidState }
                engine.startStreaming(endpoint: endpoint, streamKey: key, completion: complete)
            } catch {
                result(FlutterError(code: "streamConfiguration", message: "Add your streaming destination and stream key in Settings.", details: nil))
            }
        case "stopStream": engine.stopStreaming(completion: complete)
        case "streamState": engine.streamState { state in DispatchQueue.main.async { result(state) } }
        case "configureStreamOverlay": engine.configureStreamOverlay(args, completion: complete)
        case "configureStreamOverlays": engine.configureStreamOverlays(args, completion: complete)
        case "updateStreamOverlay": engine.updateStreamOverlay(args, completion: complete)
        case "removeStreamOverlay": engine.removeStreamOverlay(layerId: args["id"] as? String, completion: complete)
        case "folderPick":
            guard folderPickerResult == nil, let presenter = Self.presenter() else {
                result(FlutterError(code: "folder", message: "Finish choosing the current sharing folder first.", details: nil)); return
            }
            folderPickerResult = result
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
            picker.allowsMultipleSelection = false
            picker.delegate = self
            presenter.present(picker, animated: true)
        case "folderDestinations":
            do { result(try folderStore.destinations()) }
            catch { result(FlutterError(code: "folder", message: error.localizedDescription, details: nil)) }
        case "folderList", "folderStat", "folderReadMetadata", "folderUpload", "folderDownload":
            handleFolderOperation(call.method, args: args, result: result)
        case "folderCancel":
            guard let operationId = args["operationId"] as? String else {
                result(FlutterError(code: "arguments", message: "Choose a transfer to cancel.", details: nil)); return
            }
            folderStore.cancel(operationId: operationId)
            result(nil)
        case "splitFinishedMedia":
            let recovery = cancelExportRecovery()
            guard let operationId = args["operationId"] as? String, let uuid = UUID(uuidString: operationId) else {
                result(FlutterError(code: "arguments", message: "A valid video preparation identifier is required.", details: nil)); return
            }
            guard !NativeActivity.activeReasons.contains(where: {
                $0 == "recording" || $0 == "streaming" || $0.hasPrefix("export.") || $0.hasPrefix("split.")
            }) else {
                result(FlutterError(code: "busy", message: "Stop recording and streaming and wait for the current preparation to finish.", details: nil)); return
            }
            let lease = "split." + uuid.uuidString.lowercased()
            NativeActivity.set(lease, active: true)
            Task {
                defer { NativeActivity.set(lease, active: false) }
                do {
                    await recovery?.value
                    let output = try await finishedSplitter.split(arguments: args)
                    DispatchQueue.main.async { result(output) }
                } catch {
                    DispatchQueue.main.async { result(FlutterError(code: "finishedMediaSplit", message: error.localizedDescription, details: nil)) }
                }
            }
        case "cancelFinishedMediaSplit":
            guard let operationId = args["operationId"] as? String else {
                result(FlutterError(code: "arguments", message: "Choose a video preparation to pause.", details: nil)); return
            }
            finishedSplitter.cancel(operationId: operationId); result(nil)
        case "recoverEditingExports":
            guard let operation = args["operationId"] as? String, let uuid = UUID(uuidString: operation),
                  recoveryOperationId == nil,
                  !NativeActivity.activeReasons.contains(where: {
                      $0 == "recording" || $0 == "streaming" || $0.hasPrefix("export.") || $0.hasPrefix("split.")
                  }) else {
                result(FlutterError(code: "busy", message: "Wait for the current media operation before checking saved exports.", details: nil)); return
            }
            let identifier = uuid.uuidString.lowercased()
            recoveryOperationId = identifier
            recoveryTask = Task {
                defer {
                    DispatchQueue.main.async {
                        if self.recoveryOperationId == identifier { self.recoveryOperationId = nil; self.recoveryTask = nil }
                    }
                }
                do {
                    let output = try await editingExporter.recoverInterruptedExports(arguments: args)
                    DispatchQueue.main.async { result(output) }
                } catch {
                    DispatchQueue.main.async { result(FlutterError(code: "exportRecovery", message: error.localizedDescription, details: nil)) }
                }
            }
        case "discardEditingExport":
            let recovery = cancelExportRecovery()
            guard !NativeActivity.activeReasons.contains(where: {
                $0 == "recording" || $0 == "streaming" || $0.hasPrefix("export.") || $0.hasPrefix("split.")
            }) else {
                result(FlutterError(code: "busy", message: "Wait for media preparation before removing its temporary files.", details: nil)); return
            }
            Task {
                do { await recovery?.value; try await editingExporter.discardInterruptedExport(arguments: args); DispatchQueue.main.async { result(nil) } }
                catch { DispatchQueue.main.async { result(FlutterError(code: "exportRecovery", message: error.localizedDescription, details: nil)) } }
            }
        case "renderMoments":
            let recovery = cancelExportRecovery()
            guard !NativeActivity.activeReasons.contains(where: {
                $0 == "recording" || $0 == "streaming" || $0.hasPrefix("export.") || $0.hasPrefix("split.")
            }) else {
                result(FlutterError(code: "busy", message: "Stop recording and streaming and wait for any current export.", details: nil)); return
            }
            let lease = "export." + UUID().uuidString.lowercased()
            NativeActivity.set(lease, active: true)
            Task {
                defer { NativeActivity.set(lease, active: false) }
                do {
                    await recovery?.value
                    let path = try await NativeMomentRenderer().render(args)
                    DispatchQueue.main.async { result(path) }
                } catch {
                    DispatchQueue.main.async { result(FlutterError(code: "export", message: error.localizedDescription, details: nil)) }
                }
            }
        case "prepareEditingExport":
            let recovery = cancelExportRecovery()
            guard let operationId = args["operationId"] as? String, UUID(uuidString: operationId) != nil else {
                result(FlutterError(code: "arguments", message: "A valid export identifier is required.", details: nil)); return
            }
            guard !NativeActivity.activeReasons.contains("recording"),
                  !NativeActivity.activeReasons.contains("streaming"),
                  !NativeActivity.activeReasons.contains(where: { $0.hasPrefix("export.") || $0.hasPrefix("split.") }) else {
                result(FlutterError(code: "export", message: "Stop recording and streaming before preparing an editing export.", details: nil)); return
            }
            NativeActivity.set("export." + operationId, active: true)
            Task {
                defer { NativeActivity.set("export." + operationId, active: false) }
                do {
                    await recovery?.value
                    let output = try await editingExporter.prepare(arguments: args)
                    DispatchQueue.main.async { result(output) }
                } catch {
                    DispatchQueue.main.async { result(FlutterError(code: "export", message: error.localizedDescription, details: nil)) }
                }
            }
        case "cancelEditingExport":
            guard let operationId = args["operationId"] as? String else {
                result(FlutterError(code: "arguments", message: "Choose an export to cancel.", details: nil)); return
            }
            editingExporter.cancel(operationId: operationId)
            result(nil)
        case "configure":
            guard let sourceID = args["sourceId"] as? String,
                  let formatIndex = args["formatIndex"] as? Int,
                  let frameRate = args["frameRate"] as? Double else {
                result(FlutterError(code: "arguments", message: "Choose a supported source and format.", details: nil)); return
            }
            engine.configure(sourceID: sourceID, formatIndex: formatIndex, frameRate: frameRate,
                audioUID: args["audioInputId"] as? String, completion: complete)
        case "startPreview": engine.startPreview(completion: complete)
        case "startRecording":
            cancelExportRecovery()
            guard let raw = args["recordingId"] as? String, let id = UUID(uuidString: raw) else {
                result(FlutterError(code: "arguments", message: "A valid recording identifier is required.", details: nil)); return
            }
            do {
                try FileManager.default.createDirectory(at: recordingRoot, withIntermediateDirectories: true)
                engine.start(directory: recordingRoot.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true),
                    segmentSeconds: args["segmentSeconds"] as? Double ?? 300, completion: complete)
            } catch { complete(.failure(error)) }
        case "stopRecording": engine.stop(completion: complete)
        case "deleteLocalRecording":
            guard !folderStore.hasActiveCopies, !finishedSplitter.hasActiveOperation else {
                result(FlutterError(code: "busy", message: "Wait for the current file copy to stop before deleting local footage.", details: nil)); return
            }
            guard let recordingId = args["recordingId"] as? String else {
                result(FlutterError(code: "arguments", message: "Choose a local recording to delete.", details: nil)); return
            }
            engine.deleteLocalRecording(recordingId, completion: complete)
        case "recentGameFrame":
            guard let raw = args["recordingId"] as? String, let id = UUID(uuidString: raw),
                  let seconds = args["timeSeconds"] as? NSNumber else { result(nil); return }
            engine.recentGameFrame(recordingId: id.uuidString.lowercased(), seconds: seconds.doubleValue) { data in
                DispatchQueue.main.async { result(data.map { FlutterStandardTypedData(bytes: $0) }) }
            }
        case "thumbnail":
            guard let path = args["path"] as? String else {
                result(FlutterError(code: "arguments", message: "Choose a video to preview.", details: nil)); return
            }
            guard !thumbnailInFlight else {
                result(nil)
                return
            }
            thumbnailInFlight = true
            Task {
                do {
                    let metadata = try await NativeThumbnails.generate(path: path,
                        timeSeconds: (args["timeSeconds"] as? NSNumber)?.doubleValue ?? 2,
                        maxWidth: args["maxWidth"] as? Int ?? 640,
                        cacheOnly: args["cacheOnly"] as? Bool ?? false)
                    DispatchQueue.main.async {
                        self.thumbnailInFlight = false
                        result(metadata)
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.thumbnailInFlight = false
                        result(FlutterError(code: "thumbnail", message: "The video preview is unavailable.", details: nil))
                    }
                }
            }
        case "audioSamples":
            guard let path = args["path"] as? String else {
                result(FlutterError(code: "arguments", message: "Choose a video with audio to align.", details: nil)); return
            }
            Task {
                do {
                    let window = try await NativeAudioSamples.load(path: path,
                        startSeconds: (args["startSeconds"] as? NSNumber)?.doubleValue ?? 0,
                        durationSeconds: (args["durationSeconds"] as? NSNumber)?.doubleValue ?? 30,
                        sampleRate: args["sampleRate"] as? Int ?? 8000,
                        audioTrackIndex: args["audioTrackIndex"] as? Int ?? 0)
                    let metadata: [String: Any] = ["samples": FlutterStandardTypedData(float32: window.pcm),
                        "sampleRate": window.sampleRate, "actualStartSeconds": window.actualStartSeconds]
                    DispatchQueue.main.async { result(metadata) }
                } catch {
                    DispatchQueue.main.async { result(FlutterError(code: "audioAnalysis", message: error.localizedDescription, details: nil)) }
                }
            }
        case "validateFile":
            guard let path = args["path"] as? String else {
                result(FlutterError(code: "arguments", message: "Choose a video saved inside the app.", details: nil)); return
            }
            let operationId = args["operationId"] as? String
            if args["operationId"] != nil && (operationId == nil || UUID(uuidString: operationId!) == nil) {
                result(FlutterError(code: "arguments", message: "Choose a valid video-check operation.", details: nil)); return
            }
            if let operationId, validationTasks[operationId] != nil {
                result(FlutterError(code: "arguments", message: "This video check is already running.", details: nil)); return
            }
            let task = Task { @MainActor in
                defer { if let operationId { self.validationTasks.removeValue(forKey: operationId) } }
                do {
                    let metadata = try await SandboxMediaValidator.validate(path: path)
                    result(metadata)
                } catch is CancellationError {
                    result(FlutterError(code: "mediaCancelled", message: "Video check cancelled. The original file was kept.", details: nil))
                } catch {
                    if Task.isCancelled {
                        result(FlutterError(code: "mediaCancelled", message: "Video check cancelled. The original file was kept.", details: nil))
                    } else { result(FlutterError(code: "invalidMedia", message: error.localizedDescription, details: nil)) }
                }
            }
            if let operationId { validationTasks[operationId] = task }
        case "cancelFileValidation":
            guard let operationId = args["operationId"] as? String, UUID(uuidString: operationId) != nil else {
                result(FlutterError(code: "arguments", message: "Choose a valid video-check operation.", details: nil)); return
            }
            validationTasks[operationId]?.cancel()
            result(nil)
        case "recover":
            engine.recover(root: recordingRoot) { recovered in
                DispatchQueue.main.async {
                    switch recovered {
                    case .success(let files): result(files.map(\.path))
                    case .failure(let error): result(FlutterError(code: "recovery", message: error.localizedDescription, details: nil))
                    }
                }
            }
        case "secureRead", "secureWrite", "secureDelete":
            do {
                guard let key = args["key"] as? String, !key.isEmpty, key.utf8.count <= 256 else {
                    throw CaptureFailure.unavailable("A valid credential reference is required.")
                }
                if call.method == "secureRead" { result(try SecureStore.read(key: key)) }
                else if call.method == "secureWrite" {
                    guard let value = args["value"] as? String else { throw CaptureFailure.invalidState }
                    try SecureStore.write(key: key, value: value); result(nil)
                } else { try SecureStore.delete(key: key); result(nil) }
            } catch { result(FlutterError(code: "secureStorage", message: "The credential could not be accessed.", details: nil)) }
        case "saveEditingVideos":
            guard let path = args["path"] as? String else {
                result(FlutterError(code: "photos", message: "Choose an editing export.", details: nil)); return
            }
            Task { @MainActor in
                do {
                    let files = try self.editingExporter.photoVideos(in: path)
                    guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
                        result(FlutterError(code: "photos", message: "Allow Studio to add videos in Settings → Privacy & Security → Photos. Your files are still in Studio.", details: nil)); return
                    }
                    try await PHPhotoLibrary.shared().performChanges {
                        for file in files {
                            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: file, options: nil)
                        }
                    }
                    result(files.count)
                } catch {
                    result(FlutterError(code: "photos", message: "Couldn’t save to Photos. Check free space. Your editing folder is still in Studio.", details: nil))
                }
            }
        case "shareFile":
            guard let path = args["path"] as? String,
                  let presenter = Self.presenter() else {
                result(FlutterError(code: "share", message: "The file cannot be shared right now.", details: nil)); return
            }
            let file: URL
            do { file = try Self.shareableURL(path) }
            catch {
                result(FlutterError(code: "share", message: "Choose an app recording, imported file, or editing export to share.", details: nil)); return
            }
            let controller = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            controller.popoverPresentationController?.sourceView = presenter.view
            controller.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX,
                y: presenter.view.bounds.midY, width: 1, height: 1)
            presenter.present(controller, animated: true) { result(nil) }
        default: result(FlutterMethodNotImplemented)
        }
    }

    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let result = folderPickerResult else { return }
        folderPickerResult = nil
        guard let folder = urls.first else { result(nil); return }
        do { result(try folderStore.makeBookmark(for: folder)) }
        catch { result(FlutterError(code: "folder", message: error.localizedDescription, details: nil)) }
    }

    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let result = folderPickerResult
        folderPickerResult = nil
        result?(nil)
    }

    private func handleFolderOperation(_ method: String, args: [String: Any], result: @escaping FlutterResult) {
        guard let bookmarkId = args["bookmarkId"] as? String else {
            result(FlutterError(code: "arguments", message: "Choose a connected sharing folder.", details: nil)); return
        }
        Task {
            do {
                let output: Any
                switch method {
                case "folderList":
                    output = try await folderStore.list(bookmarkId: bookmarkId, path: args["path"] as? String ?? "")
                case "folderStat":
                    guard let key = args["key"] as? String else { throw CaptureFailure.invalidState }
                    output = try await folderStore.stat(bookmarkId: bookmarkId, key: key,
                        includeHash: args["includeHash"] as? Bool ?? false)
                case "folderReadMetadata":
                    guard let key = args["key"] as? String else { throw CaptureFailure.invalidState }
                    let bytes = try await folderStore.readMetadata(bookmarkId: bookmarkId, key: key,
                        maxBytes: args["maxBytes"] as? Int ?? 1_048_576)
                    output = FlutterStandardTypedData(bytes: bytes)
                default:
                    guard let operationId = args["operationId"] as? String,
                          let localPath = args["localPath"] as? String,
                          let key = args["key"] as? String,
                          let sha256 = args["expectedSha256"] as? String else {
                        throw CaptureFailure.unavailable("The transfer is missing required file information.")
                    }
                    if method == "folderUpload" {
                        output = try await folderStore.uploadFile(operationId: operationId,
                            bookmarkId: bookmarkId, localPath: localPath, key: key,
                            expectedSha256: sha256, bytesPerSecond: args["bytesPerSecond"] as? Int)
                    } else {
                        output = try await folderStore.downloadFile(operationId: operationId,
                            bookmarkId: bookmarkId, key: key, localPath: localPath,
                            expectedSha256: sha256, bytesPerSecond: args["bytesPerSecond"] as? Int)
                    }
                }
                DispatchQueue.main.async { result(output) }
            } catch {
                DispatchQueue.main.async { result(FlutterError(code: "folder", message: error.localizedDescription, details: nil)) }
            }
        }
    }

    @discardableResult
    private func cancelExportRecovery() -> Task<Void, Never>? {
        if let identifier = recoveryOperationId { editingExporter.cancel(operationId: identifier) }
        // Capture starts immediately. Other offline operations await this task so
        // the cancelled recovery has released its journal lock before proceeding.
        return recoveryTask
    }

    private static func presenter() -> UIViewController? {
        var controller = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
        while let next = controller?.presentedViewController { controller = next }
        return controller
    }

    private static func shareableURL(_ path: String) throws -> URL {
        let manager = FileManager.default
        let documents = manager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let file = try SandboxMediaValidator.safeItemURL(path: path, allowedRoots: [documents, support])
        let supportPath = support.resolvingSymlinksInPath().path + "/"
        if file.path.hasPrefix(supportPath) {
            let first = file.path.dropFirst(supportPath.count).split(separator: "/").first?.lowercased() ?? ""
            guard ["capture", "recordings", "imports", "shared-files", "exports", "downloads"].contains(first) else {
                throw CaptureFailure.unavailable("Private application settings cannot be shared as recording files.")
            }
        }
        let values = try file.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        guard values.isDirectory == true || values.isRegularFile == true else { throw CaptureFailure.invalidState }
        if values.isDirectory == true {
            var enumerationError: Error?
            guard let entries = manager.enumerator(at: file, includingPropertiesForKeys: [.isSymbolicLinkKey],
                errorHandler: { _, error in enumerationError = error; return false }) else {
                throw CaptureFailure.invalidState
            }
            var count = 0
            for case let child as URL in entries {
                count += 1
                guard count <= 100_000,
                      try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                    throw CaptureFailure.unavailable("Linked files cannot be shared. Choose an imported copy instead.")
                }
            }
            if let enumerationError { throw enumerationError }
        }
        return file
    }

    private static func nativeLicenses() throws -> [[String: String]] {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let owner = Bundle(for: StudioCapturePlugin.self)
        guard let url = owner.url(forResource: "studio_apple_licenses", withExtension: "bundle")
            ?? Bundle.main.url(forResource: "studio_apple_licenses", withExtension: "bundle"),
              let bundle = Bundle(url: url) else { throw CaptureFailure.invalidState }
        #endif
        var required = [("HaishinKit 2.3.3", "HaishinKit-2.3.3"),
                        ("Logboard 2.6.0", "Logboard-2.6.0"),
                        ("Project source", "Project-GPL-2.0-or-later"),
                        ("Combined release distribution", "GPL-3.0")]
        // A source-only build does not distribute TDLib. A vendor-enabled build
        // retains this documented C ABI symbol; missing real notices then fail
        // visibly instead of silently omitting a linked dependency's licence.
        if let process = dlopen(nil, RTLD_NOW) {
            defer { dlclose(process) }
            if dlsym(process, "td_json_client_create") != nil || dlsym(process, "td_create_client_id") != nil {
                required += [("TDLib 1.8.71", "TDLib-1.8.71"), ("OpenSSL 3.5.10", "OpenSSL-3.5.10")]
            }
        }
        return try required.map { name, file in
            guard let url = bundle.url(forResource: file, withExtension: "txt", subdirectory: "Licenses")
                ?? bundle.url(forResource: file, withExtension: "txt") else { throw CaptureFailure.invalidState }
            return ["name": name, "text": try String(contentsOf: url, encoding: .utf8)]
        }
    }

    private func streamDestination(_ id: String) throws -> [String: Any] {
        guard UUID(uuidString: id) != nil,
              let value = try SecureStore.read(key: "stream.destination." + id.lowercased()),
              let data = value.data(using: .utf8),
              let configuration = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              configuration["schemaVersion"] as? Int == 1,
              configuration["destinationId"] as? String == id.lowercased() else {
            throw CaptureFailure.unavailable("Your streaming destination needs to be added again.")
        }
        return configuration
    }
}

private final class StudioGamepadInput: NSObject {
    private enum Input: String, CaseIterable {
        case left, right, up, down, accept, back, nextTab, previousTab
    }

    // Match the profile, so additional controller models can work without
    // maintaining a list of vendor-specific product categories.
    private final class Binding {
        let gamepad: GCExtendedGamepad
        var stick: Input?
        var pressed: Set<Input> = []

        init(_ gamepad: GCExtendedGamepad) {
            self.gamepad = gamepad
            // Treat any stick already outside the release zone as held.
            stick = StudioGamepadInput.direction(gamepad.leftThumbstick, threshold: 0.35)
            pressed = sample()
        }

        func sample() -> Set<Input> {
            let thumbstick = gamepad.leftThumbstick
            if StudioGamepadInput.direction(thumbstick, threshold: 0.35) == nil {
                stick = nil
            } else if stick == nil {
                stick = StudioGamepadInput.direction(thumbstick, threshold: 0.65)
            }
            var current: Set<Input> = []
            if let stick { current.insert(stick) }
            if let dpad = StudioGamepadInput.direction(gamepad.dpad, threshold: 0.5) {
                current.insert(dpad)
            }
            if gamepad.buttonA.isPressed { current.insert(.accept) }
            if gamepad.buttonB.isPressed { current.insert(.back) }
            if gamepad.leftShoulder.isPressed { current.insert(.previousTab) }
            if gamepad.rightShoulder.isPressed { current.insert(.nextTab) }
            return current
        }
    }

    private let channel: FlutterMethodChannel
    private var bindings: [ObjectIdentifier: Binding] = [:]

    private var isForeground: Bool {
        UIApplication.shared.applicationState == .active &&
            UIApplication.shared.connectedScenes.contains { $0.activationState == .foregroundActive }
    }

    init(messenger: FlutterBinaryMessenger) {
        channel = FlutterMethodChannel(name: "media_workspace/controller", binaryMessenger: messenger)
        super.init()
        let center = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification] {
            center.addObserver(self, selector: #selector(activate), name: name, object: nil)
        }
        for name in [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification] {
            center.addObserver(self, selector: #selector(deactivate), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(connect(_:)), name: .GCControllerDidConnect, object: nil)
        center.addObserver(self, selector: #selector(disconnect(_:)), name: .GCControllerDidDisconnect, object: nil)
        activate()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        deactivate()
    }

    @objc private func activate() {
        guard isForeground else { return }
        GCController.controllers().forEach(attach)
    }

    @objc private func deactivate() {
        for binding in bindings.values {
            binding.gamepad.valueChangedHandler = nil
        }
        bindings.removeAll()
    }

    @objc private func connect(_ notification: Notification) {
        guard isForeground, let controller = notification.object as? GCController else { return }
        attach(controller)
    }

    @objc private func disconnect(_ notification: Notification) {
        guard let controller = notification.object as? GCController else { return }
        bindings.removeValue(forKey: ObjectIdentifier(controller))?.gamepad.valueChangedHandler = nil
    }

    private func attach(_ controller: GCController) {
        let id = ObjectIdentifier(controller)
        guard bindings[id] == nil, !controller.isSnapshot,
              let gamepad = controller.extendedGamepad else { return }
        let binding = Binding(gamepad)
        bindings[id] = binding
        // Main is Game Controller's default callback queue. Keep UIKit focus,
        // input edges and Flutter delivery serialized on that queue.
        controller.handlerQueue = .main
        gamepad.valueChangedHandler = { [weak self, weak binding] _, _ in
            guard let self, let binding, self.bindings[id] === binding, self.isForeground else { return }
            let current = binding.sample()
            let newlyPressed = current.subtracting(binding.pressed)
            binding.pressed = current
            for input in Input.allCases where newlyPressed.contains(input) {
                self.channel.invokeMethod("input", arguments: input.rawValue)
            }
        }
    }

    private static func direction(_ pad: GCControllerDirectionPad, threshold: Float) -> Input? {
        let x = pad.xAxis.value
        let y = pad.yAxis.value
        guard max(abs(x), abs(y)) >= threshold else { return nil }
        if abs(x) >= abs(y) { return x < 0 ? .left : .right }
        return y < 0 ? .down : .up
    }
}

private final class PreviewFactory: NSObject, FlutterPlatformViewFactory {
    let engine: CaptureEngine
    init(engine: CaptureEngine) { self.engine = engine; super.init() }
    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol { FlutterStandardMessageCodec.sharedInstance() }
    func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
        CapturePreview(frame: frame, session: engine.session)
    }
}

private final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    func connect(to session: AVCaptureSession) {
        guard let layer = layer as? AVCaptureVideoPreviewLayer else { return }
        layer.videoGravity = .resizeAspect
        layer.session = session
        NotificationCenter.default.addObserver(self, selector: #selector(sessionDidStart(_:)),
            name: AVCaptureSession.didStartRunningNotification, object: session)
        applyExternalVideoGeometry()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { applyExternalVideoGeometry() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyExternalVideoGeometry()
    }

    @objc private func sessionDidStart(_ notification: Notification) {
        // The session can replace the preview connection on source changes.
        DispatchQueue.main.async { [weak self] in self?.applyExternalVideoGeometry() }
    }

    private func applyExternalVideoGeometry() {
        guard let connection = (layer as? AVCaptureVideoPreviewLayer)?.connection,
              connection.inputPorts.contains(where: { $0.sourceDeviceType == .external }) else { return }
        // A capture card supplies an already oriented HDMI image. Only affect
        // the preview connection, leaving the video data output untouched.
        if connection.videoRotationAngle != 0, connection.isVideoRotationAngleSupported(0) {
            connection.videoRotationAngle = 0
        }
        if connection.isVideoMirroringSupported {
            if connection.automaticallyAdjustsVideoMirroring { connection.automaticallyAdjustsVideoMirroring = false }
            if connection.isVideoMirrored { connection.isVideoMirrored = false }
        }
    }
}
private final class CapturePreview: NSObject, FlutterPlatformView {
    private let preview: PreviewView
    init(frame: CGRect, session: AVCaptureSession) {
        preview = PreviewView(frame: frame)
        super.init()
        preview.connect(to: session)
        preview.accessibilityLabel = "Live video preview"
    }
    func view() -> UIView { preview }
}

@available(iOS 26.0, *)
private final class GlassNavigationFactory: NSObject, FlutterPlatformViewFactory {
    static let viewType = "media_workspace/apple/liquid-glass-navigation"
    private let messenger: FlutterBinaryMessenger

    init(messenger: FlutterBinaryMessenger) {
        self.messenger = messenger
        super.init()
    }

    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        FlutterStandardMessageCodec.sharedInstance()
    }

    func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
                arguments args: Any?) -> FlutterPlatformView {
        let channel = FlutterMethodChannel(name: "\(Self.viewType)/\(viewId)", binaryMessenger: messenger)
        return GlassNavigationPlatformView(frame: frame, channel: channel, arguments: args)
    }
}

@available(iOS 26.0, *)
private final class GlassNavigationPlatformView: NSObject, FlutterPlatformView {
    private let navigation: GlassNavigationView
    private let channel: FlutterMethodChannel

    init(frame: CGRect, channel: FlutterMethodChannel, arguments: Any?) {
        self.channel = channel
        navigation = GlassNavigationView(frame: frame)
        super.init()
        _ = navigation.configure(arguments)
        navigation.isUserInteractionEnabled = false
        navigation.accessibilityElementsHidden = true
        navigation.onSelection = { [weak channel] index in
            channel?.invokeMethod("select", arguments: index)
        }
        channel.setMethodCallHandler { [weak self] call, result in
            guard let self, call.method == "configure" else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard navigation.configure(call.arguments) else {
                result(FlutterError(code: "navigation", message: "Invalid tab configuration.", details: nil))
                return
            }
            navigation.isUserInteractionEnabled = true
            navigation.accessibilityElementsHidden = false
            result(nil)
        }
    }

    deinit { channel.setMethodCallHandler(nil) }

    func view() -> UIView { navigation }
}

@available(iOS 26.0, *)
private final class GlassNavigationView: UIView, UITabBarDelegate {
    private let bar = UITabBar()
    var onSelection: ((Int) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let tabs = [
            ("Record", "record.circle"),
            ("Gallery", "play.rectangle"),
            ("Settings", "gearshape"),
        ]
        bar.items = tabs.enumerated().map { index, tab in
            let item = UITabBarItem(title: tab.0, image: UIImage(systemName: tab.1),
                                    selectedImage: UIImage(systemName: tab.1 + ".fill"))
            item.tag = index
            item.accessibilityIdentifier = "studio.navigation." + tab.0.lowercased()
            return item
        }
        bar.delegate = self
        // Confine the stacked phone-style tab layout to this floating iPad dock.
        bar.traitOverrides.horizontalSizeClass = .compact
        bar.traitOverrides.verticalSizeClass = .regular
        addSubview(bar)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Keep UIKit's glass, touch handling and selection animation together.
        // Preserve room for every label in narrow split-screen windows.
        let scale = min(1.38, max(1, bounds.width / 360))
        bar.bounds = CGRect(origin: .zero, size: CGSize(width: bounds.width / scale, height: bounds.height / scale))
        bar.center = CGPoint(x: bounds.midX, y: bounds.midY)
        bar.transform = CGAffineTransform(scaleX: scale, y: scale)
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ arguments: Any?) -> Bool {
        guard let arguments = arguments as? [String: Any],
              let selected = arguments["selectedIndex"] as? Int,
              let items = bar.items, items.indices.contains(selected),
              let dark = arguments["dark"] as? Bool else { return false }
        overrideUserInterfaceStyle = dark ? .dark : .light
        bar.tintColor = dark ? UIColor(red: 0.345, green: 0.906, blue: 0.878, alpha: 1) : nil
        bar.selectedItem = items[selected]
        return true
    }

    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        onSelection?(item.tag)
    }
}

private enum SecureStore {
    // Stable internal service name deliberately independent of the display brand.
    static let service = "media.workspace.credentials.v1"
    static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: key,
         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    }
    static func read(key: String) throws -> String? {
        var request = query(key)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw CaptureFailure.invalidState }
        return String(data: data, encoding: .utf8)
    }
    static func write(key: String, value: String) throws {
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var request = query(key)
            request[kSecValueData as String] = data
            guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else { throw CaptureFailure.invalidState }
        } else if status != errSecSuccess { throw CaptureFailure.invalidState }
    }
    static func delete(key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CaptureFailure.invalidState }
    }
}
