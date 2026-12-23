import AVFoundation
import AVKit
import Flutter
import SwiftUI
import UIKit

class SceneDelegate: FlutterSceneDelegate {
    private var presentChannel: FlutterMethodChannel?
    private var presentRequest: PresentRequest?

    override func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
                        options connectionOptions: UIScene.ConnectionOptions) {
        super.scene(scene, willConnectTo: session, options: connectionOptions)
        registerPresentChannel()
    }

    override func sceneDidBecomeActive(_ scene: UIScene) {
        super.sceneDidBecomeActive(scene)
        registerPresentChannel()
        presentRequest?.playback?.setSceneActive(true)
    }

    override func sceneWillResignActive(_ scene: UIScene) {
        presentRequest?.playback?.setSceneActive(false)
        super.sceneWillResignActive(scene)
    }

    override func sceneDidDisconnect(_ scene: UIScene) {
        if let request = presentRequest {
            presentRequest = nil
            request.validation?.cancel()
            request.playback?.stop()
            request.host?.dismiss(animated: false)
            request.reply(false)
        }
        presentChannel?.setMethodCallHandler(nil)
        presentChannel = nil
        super.sceneDidDisconnect(scene)
    }

    private func registerPresentChannel() {
        guard presentChannel == nil,
              let flutter = window?.rootViewController as? FlutterViewController else { return }
        let channel = FlutterMethodChannel(
            name: "studio.gift/presentation", binaryMessenger: flutter.binaryMessenger)
        channel.setMethodCallHandler { [weak self] call, result in
            guard call.method == "open" else {
                result(FlutterMethodNotImplemented)
                return
            }
            Task { @MainActor in
                guard let self else {
                    result(false)
                    return
                }
                self.openPresent(arguments: call.arguments, result: result)
            }
        }
        presentChannel = channel
    }

    private func openPresent(arguments: Any?, result: @escaping FlutterResult) {
        guard UIDevice.current.userInterfaceIdiom == .pad,
              presentRequest == nil,
              let arguments = arguments as? [String: Any],
              let path = arguments["path"] as? String,
              let name = arguments["firstName"] as? String,
              let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
              ).first else {
            result(false)
            return
        }
        let firstName = presentFirstName(name)
        let request = PresentRequest(result: result)
        presentRequest = request
        request.validation = Task { [weak self, weak request] in
            guard let request else { return }
            do {
                let file = try PresentVideoFile.validate(path, in: support)
                let asset = AVURLAsset(url: file.url, options: [
                    AVURLAssetReferenceRestrictionsKey:
                        NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
                ])
                try await Self.validatePlayableAsset(asset)
                guard try PresentVideoFile.validate(path, in: support) == file,
                      !Task.isCancelled,
                      let self,
                      self.presentRequest === request,
                      let presenter = self.presentingController() else {
                    self?.finishPresent(request, watched: false)
                    return
                }
                request.validation = nil
                let playback = PresentPlayback(asset: asset)
                request.playback = playback
                let host = UIHostingController(rootView: PresentView(
                    firstName: firstName, playback: playback, dismiss: { [weak self, weak request] in
                        guard let request else { return }
                        self?.finishPresent(request, watched: playback.watched)
                    }))
                host.modalPresentationStyle = .fullScreen
                host.isModalInPresentation = true
                request.host = host
                presenter.present(host, animated: true)
                DispatchQueue.main.async { [weak self, weak request, weak host] in
                    guard let request, host?.presentingViewController == nil else { return }
                    self?.finishPresent(request, watched: false)
                }
            } catch {
                self?.finishPresent(request, watched: false)
            }
        }
    }

    private static func validatePlayableAsset(_ asset: AVURLAsset) async throws {
        let deadline = Task {
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                asset.cancelLoading()
            } catch {
                // The asset check completed and cancelled the deadline.
            }
        }
        defer { deadline.cancel() }
        try await withTaskCancellationHandler {
            let playable = try await asset.load(.isPlayable)
            let duration = try await asset.load(.duration)
            let video = try await asset.loadTracks(withMediaType: .video)
            try Task.checkCancellation()
            guard playable, duration.isNumeric, duration.seconds.isFinite,
                  duration.seconds > 0, !video.isEmpty else {
                throw PresentVideoError.unavailable
            }
        } onCancel: {
            asset.cancelLoading()
        }
    }

    private func presentingController() -> UIViewController? {
        guard let window, window.windowScene?.activationState == .foregroundActive,
              var controller = window.rootViewController else { return nil }
        while let presented = controller.presentedViewController {
            controller = presented
        }
        guard controller.viewIfLoaded?.window === window,
              !controller.isBeingDismissed, !controller.isBeingPresented,
              !controller.isMovingFromParent,
              controller.transitionCoordinator == nil else { return nil }
        return controller
    }

    private func finishPresent(_ request: PresentRequest, watched: Bool) {
        guard presentRequest === request, !request.dismissing else { return }
        request.dismissing = true
        request.validation?.cancel()
        request.validation = nil
        request.playback?.stop()
        let finish: () -> Void = { [weak self] in
            if self?.presentRequest === request {
                self?.presentRequest = nil
            }
            request.reply(watched)
        }
        if let host = request.host, host.presentingViewController != nil {
            host.dismiss(animated: true, completion: finish)
        } else {
            finish()
        }
    }
}

@MainActor
private final class PresentRequest {
    var validation: Task<Void, Never>?
    var playback: PresentPlayback?
    var host: UIViewController?
    var dismissing = false
    private var result: FlutterResult?

    init(result: @escaping FlutterResult) {
        self.result = result
    }

    func reply(_ watched: Bool) {
        let callback = result
        result = nil
        callback?(watched)
    }
}

private enum PresentVideoError: Error {
    case unavailable
}

private struct PresentVideoFile: Equatable {
    let url: URL
    let size: Int
    let modificationDate: Date?

    static func validate(_ path: String, in applicationSupport: URL) throws -> Self {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw PresentVideoError.unavailable
        }

        // Only aliases above Application Support may be resolved. Validate
        // shared-files itself and every following component without links.
        let physicalSupport = applicationSupport.resolvingSymlinksInPath()
        let prefixes = [applicationSupport.path + "/", physicalSupport.path + "/"]
        guard let prefix = prefixes.first(where: { path.hasPrefix($0) }) else {
            throw PresentVideoError.unavailable
        }
        let components = path.dropFirst(prefix.count).split(
            separator: "/", omittingEmptySubsequences: false)
        guard components.count > 1, components.first == "shared-files",
              !components.contains(where: \.isEmpty) else {
            throw PresentVideoError.unavailable
        }

        var candidate = physicalSupport
        for (index, component) in components.enumerated() {
            let isDirectory = index < components.count - 1
            candidate.appendPathComponent(String(component), isDirectory: isDirectory)
            let values = try candidate.resourceValues(forKeys: [
                .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey,
                .fileSizeKey, .contentModificationDateKey,
            ])
            guard values.isSymbolicLink != true else { throw PresentVideoError.unavailable }
            if isDirectory {
                guard values.isDirectory == true else { throw PresentVideoError.unavailable }
            } else {
                guard values.isRegularFile == true, let size = values.fileSize, size > 0,
                      ["mp4", "m4v", "mov"].contains(candidate.pathExtension.lowercased()) else {
                    throw PresentVideoError.unavailable
                }
                let handle = try FileHandle(forReadingFrom: candidate)
                defer { try? handle.close() }
                let header = try handle.read(upToCount: 8) ?? Data()
                guard header.count == 8, header[4..<8].elementsEqual("ftyp".utf8) else {
                    throw PresentVideoError.unavailable
                }
                return Self(url: candidate, size: size,
                            modificationDate: values.contentModificationDate)
            }
        }
        throw PresentVideoError.unavailable
    }
}

private func presentFirstName(_ value: String) -> String {
    let safeScalars = value.unicodeScalars.prefix(120).filter { scalar in
        !CharacterSet.controlCharacters.contains(scalar)
    }
    return String(String.UnicodeScalarView(safeScalars))
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

@MainActor
private final class PresentPlayback: ObservableObject {
    enum Phase {
        case wrapped, opening, playing, finished, failed
    }

    @Published private(set) var phase = Phase.wrapped
    @Published private(set) var paused = false
    private let asset: AVURLAsset
    private var itemStatus: NSKeyValueObservation?
    private var reveal: Task<Void, Never>?
    private var stopped = false
    private var reachedEnd = false
    private var sceneActive = true
    let player = AVPlayer()

    init(asset: AVURLAsset) {
        self.asset = asset
        player.allowsExternalPlayback = false
        player.actionAtItemEnd = .pause
    }

    var watched: Bool { reachedEnd && phase != .failed }

    func unwrap(animationDelay: UInt64) {
        guard !stopped, phase == .wrapped || phase == .finished else { return }
        phase = .opening
        reveal = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: animationDelay)
            } catch {
                return
            }
            guard let self, !self.stopped, self.phase == .opening else { return }
            self.playFromBeginning()
        }
    }

    private func playFromBeginning() {
        let item = AVPlayerItem(asset: asset)
        itemStatus = item.observe(\.status, options: [.new]) { [weak self, weak item] _, _ in
            Task { @MainActor in
                if let item, item.status == .failed { self?.failed(item) }
            }
        }
        player.replaceCurrentItem(with: item)
        paused = !sceneActive
        phase = .playing
        if item.status == .failed {
            failed(item)
        } else if sceneActive {
            player.play()
        }
    }

    func ended(_ item: AVPlayerItem) {
        guard !stopped, phase == .playing, player.currentItem === item else { return }
        reachedEnd = true
        clearPlayer()
        phase = .finished
    }

    func failed(_ item: AVPlayerItem) {
        guard !stopped, phase == .playing, player.currentItem === item else { return }
        clearPlayer()
        phase = .failed
    }

    func pause() {
        guard phase == .playing, !stopped else { return }
        player.pause()
        paused = true
    }

    func setSceneActive(_ active: Bool) {
        sceneActive = active
        if !active { pause() }
    }

    func togglePause() {
        guard phase == .playing, !stopped, sceneActive else { return }
        if paused {
            paused = false
            player.play()
        } else {
            pause()
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        reveal?.cancel()
        reveal = nil
        clearPlayer()
    }

    private func clearPlayer() {
        itemStatus = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

private struct PresentView: View {
    let firstName: String
    @ObservedObject var playback: PresentPlayback
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let gold = Color(red: 1, green: 0.85, blue: 0.57)
    private let ivory = Color(red: 1, green: 0.96, blue: 0.88)

    var body: some View {
        ZStack {
            if playback.phase == .playing {
                Color.black.ignoresSafeArea()
                VStack(spacing: 8) {
                    PresentVideoPlayer(player: playback.player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Button(playback.paused ? "Resume" : "Pause", action: playback.togglePause)
                        .buttonStyle(.bordered)
                        .padding(.bottom, 10)
                }.padding(.top, 56)
            } else {
                backdrop
                GeometryReader { geometry in
                    ScrollView {
                        presentCard
                            .frame(maxWidth: 480)
                            .frame(maxWidth: .infinity, minHeight: max(0, geometry.size.height - 88))
                            .padding(.horizontal, 24)
                            .padding(.top, 64)
                            .padding(.bottom, 24)
                    }
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 28))
                    .padding(8)
            }
            .accessibilityLabel("Close present")
            .padding(12)
        }
        .foregroundStyle(ivory)
        .preferredColorScheme(.dark)
        .accessibilityAction(.escape, dismiss)
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { event in
            if let item = event.object as? AVPlayerItem { playback.ended(item) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)) { event in
            if let item = event.object as? AVPlayerItem { playback.failed(item) }
        }
        .onDisappear { playback.stop() }
    }

    private var backdrop: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.03, green: 0.10, blue: 0.17),
                         Color(red: 0.04, green: 0.22, blue: 0.20),
                         Color(red: 0.03, green: 0.07, blue: 0.11)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            Canvas { context, size in
                for point in 0..<84 {
                    let x = size.width * Double((point * 83 + 17) % 251) / 251
                    let y = size.height * Double((point * 47 + 61) % 239) / 239
                    let width = point.isMultiple(of: 7) ? 4.0 : 2.0
                    context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: width, height: width)),
                                 with: .color(ivory.opacity(point.isMultiple(of: 7) ? 0.55 : 0.25)))
                }
            }
            .accessibilityHidden(true)
        }.ignoresSafeArea()
    }

    private var presentCard: some View {
        VStack(spacing: 24) {
            Text(firstName.isEmpty ? "A present for you" : "A present for \(firstName)")
                .font(.largeTitle.weight(.semibold))
                .multilineTextAlignment(.center)
            if playback.phase == .failed {
                Text("This video could not be played.")
                    .multilineTextAlignment(.center)
                Button("Close", action: dismiss)
                    .buttonStyle(.borderedProminent)
                    .tint(gold)
                    .foregroundStyle(.black)
            } else {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.45)) {
                        playback.unwrap(animationDelay: reduceMotion ? 0 : 460_000_000)
                    }
                } label: {
                    VStack(spacing: 22) {
                        Image(systemName: playback.phase == .finished ? "gift" : "gift.fill")
                            .font(.system(size: 112, weight: .regular))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(gold, Color(red: 0.77, green: 0.27, blue: 0.28))
                            .shadow(color: gold.opacity(0.25), radius: 28)
                            .scaleEffect(playback.phase == .opening && !reduceMotion ? 1.15 : 1)
                            .opacity(playback.phase == .opening && !reduceMotion ? 0.2 : 1)
                            .accessibilityHidden(true)
                        Text(playback.phase == .finished ? "Replay" : "Open present")
                            .font(.headline)
                            .padding(.vertical, 12)
                            .padding(.horizontal, 26)
                            .foregroundStyle(.black)
                            .background(ivory, in: Capsule())
                    }
                    .padding(12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(playback.phase == .opening)
                if playback.phase == .finished {
                    Button("Done", action: dismiss).buttonStyle(.bordered)
                }
            }
        }
        .padding(.vertical, 24)
    }
}

private struct PresentVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.videoGravity = .resizeAspect
        controller.showsPlaybackControls = false
        controller.allowsPictureInPicturePlayback = false
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}
}
