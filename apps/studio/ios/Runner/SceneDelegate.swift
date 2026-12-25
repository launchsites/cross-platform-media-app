import AVFoundation
import AVKit
import CryptoKit
import Flutter
import SwiftUI
import UIKit

class SceneDelegate: FlutterSceneDelegate {
    private var scrubChannel: FlutterMethodChannel?
    private let scrubSource = ScrubSource()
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
        scrubChannel?.setMethodCallHandler(nil)
        scrubChannel = nil
        scrubSource.reset()
        presentChannel?.setMethodCallHandler(nil)
        presentChannel = nil
        super.sceneDidDisconnect(scene)
    }

    private func registerPresentChannel() {
        guard presentChannel == nil,
              let flutter = window?.rootViewController as? FlutterViewController else { return }
        let scrub = FlutterMethodChannel(name: "studio.scrub/frames", binaryMessenger: flutter.binaryMessenger)
        scrub.setMethodCallHandler { [weak self] call, result in
            guard let self else { result(nil); return }
            if call.method == "close" {
                self.scrubSource.reset()
                result(nil)
            } else if call.method == "frame", let args = call.arguments as? [String: Any],
                      let path = args["path"] as? String, let second = args["second"] as? Int,
                      (0..<600).contains(second) {
                self.scrubSource.frame(path, second, result)
            } else {
                result(FlutterMethodNotImplemented)
            }
        }
        scrubChannel = scrub
        let channel = FlutterMethodChannel(
            name: "studio.gift/presentation", binaryMessenger: flutter.binaryMessenger)
        channel.setMethodCallHandler { [weak self] call, result in
            if call.method == "digest", let path = call.arguments as? String {
                DispatchQueue.global(qos: .userInitiated).async {
                    let digest = try? PresentVideoFile.digest(path)
                    DispatchQueue.main.async { result(digest) }
                }
                return
            }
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

    static func digest(_ path: String) throws -> String {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: false)
        let file = try validate(path, in: support)
        let handle = try FileHandle(forReadingFrom: file.url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 512 * 1024), !data.isEmpty {
            hash.update(data: data)
        }
        guard try validate(path, in: support) == file else { throw PresentVideoError.unavailable }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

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

    func restart() {
        guard phase == .playing, !stopped, sceneActive else { return }
        clearPlayer()
        playFromBeginning()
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

private struct RibbonPresent: View {
    let size: CGFloat
    let gold: Color
    let opening: Bool
    let unwrap: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @GestureState private var pull: CGFloat = 0
    private var lift: CGFloat { reduced ? 0 : pull }
    private var distance: CGFloat { max(36, size * 0.28) }

    private var tug: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($pull) { value, progress, _ in
                progress = min(1, max(0, -value.translation.height / distance))
            }
            .onEnded { value in
                if -value.translation.height >= distance { unwrap() }
            }
    }

    private func spark(_ index: Int) -> some View {
        let angle = Double(index) * .pi / 7
        let radius = size * (opening ? (index.isMultiple(of: 2) ? 0.82 : 0.58) : 0.12)
        return Image(systemName: "sparkle")
            .font(.system(size: size * (index.isMultiple(of: 3) ? 0.11 : 0.065)))
            .foregroundStyle(index.isMultiple(of: 2) ? gold : Color.white)
            .rotationEffect(.degrees(opening ? 120 : 0))
            .scaleEffect(opening ? 1 : 0.01)
            .offset(x: radius * CGFloat(cos(angle)), y: radius * CGFloat(sin(angle)) * 0.65 - size * 0.12)
            .opacity(opening ? 0 : 1)
            .animation(.easeIn(duration: 0.42).delay(Double(index % 4) * 0.023), value: opening)
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [gold.opacity(0.78), gold.opacity(0)], center: .center,
                                     startRadius: 0, endRadius: size * 0.67))
                .frame(width: size * 1.35, height: size * 1.35)
                .opacity(opening ? 1 : 0.16 + Double(pull) * 0.64)
            RoundedRectangle(cornerRadius: size * 0.055)
                .fill(LinearGradient(colors: [Color(red: 0.92, green: 0.2, blue: 0.23), Color(red: 0.58, green: 0.035, blue: 0.10)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: size * 0.88, height: size * 0.63)
                .overlay { Rectangle().fill(gold.gradient).frame(width: size * 0.135) }
                .offset(y: size * 0.155)
            ZStack {
                ForEach([-1.0, 1.0], id: \.self) { side in
                    Capsule().stroke(gold.gradient, lineWidth: size * 0.047)
                        .frame(width: size * 0.34, height: size * 0.156)
                        .scaleEffect(x: 1 - lift * 0.18, y: 1 + lift * 0.28)
                        .rotationEffect(.degrees(side * (-31 - Double(lift) * 14)))
                        .offset(x: side * size * 0.15, y: -size * 0.16)
                }
                RoundedRectangle(cornerRadius: size * 0.036)
                    .fill(Color(red: 0.94, green: 0.22, blue: 0.24).gradient)
                    .frame(width: size, height: size * 0.18)
                    .overlay { Rectangle().fill(gold.gradient).frame(width: size * 0.135) }
                    .shadow(color: .black.opacity(0.20), radius: 4, y: 5)
            }
            .rotationEffect(.degrees(opening && !reduced ? -24 : -Double(lift) * 5))
            .offset(y: -size * (opening && !reduced ? 0.76 : 0.15 + lift * 0.18))
            .opacity(opening ? 0 : 1)
            if !reduced {
                ForEach(0..<14, id: \.self) { index in
                    spark(index)
                }
            }
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.23), radius: 22, y: 14)
        .contentShape(Rectangle())
        .highPriorityGesture(tug)
        .animation(reduced || pull > 0 ? nil : (opening ? .easeOut(duration: 0.52) : .spring(response: 0.32, dampingFraction: 0.68)), value: pull)
        .accessibilityHidden(true)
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
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) { playbackControls }
                        VStack(spacing: 8) { playbackControls }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .padding(.bottom, 10)
                }.padding(.top, 56)
            } else {
                backdrop
                GeometryReader { geometry in
                    ScrollView {
                        presentCard(size: min(270, max(124, min(geometry.size.width, geometry.size.height) * 0.32)))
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

    @ViewBuilder private var playbackControls: some View {
        Button(action: playback.togglePause) {
            Label(playback.paused ? "Resume" : "Pause", systemImage: playback.paused ? "play.fill" : "pause.fill")
        }
        Button(action: playback.restart) {
            Label("Play from beginning", systemImage: "backward.end.fill")
        }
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

    private func unwrap() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.52)) {
            playback.unwrap(animationDelay: reduceMotion ? 0 : 560_000_000)
        }
    }

    private func presentCard(size: CGFloat) -> some View {
        VStack(spacing: 24) {
            Text(firstName.isEmpty ? "Merry Christmas!" : "Merry Christmas, \(firstName)!")
                .font(.system(size: min(54, size * 0.21), weight: .semibold, design: .serif))
                .multilineTextAlignment(.center)
            if playback.phase == .failed {
                Text("This video could not be played.")
                    .multilineTextAlignment(.center)
                Button("Close", action: dismiss)
                    .buttonStyle(.borderedProminent)
                    .tint(gold)
                    .foregroundStyle(.black)
            } else {
                Button(action: unwrap) {
                    VStack(spacing: 24) {
                        RibbonPresent(size: size, gold: gold, opening: playback.phase == .opening, unwrap: unwrap)
                        Text(playback.phase == .finished ? "Watch again" : "Pull the bow up or tap")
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
                .accessibilityLabel(playback.phase == .finished ? "Watch again" : "Unwrap your present")
                .accessibilityHint("Plays your Christmas video")
                .accessibilityIdentifier("gift.unwrap")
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

/// Only one small frame is in flight. Reuse the movie index across samples.
private final class ScrubSource {
    private let queue = DispatchQueue(label: "studio.scrub.frames", qos: .utility)
    private var source: URL?
    private var generator: AVAssetImageGenerator?

    func reset() {
        queue.async {
            self.generator = nil
            self.source = nil
        }
    }

    func frame(_ path: String, _ second: Int, _ reply: @escaping FlutterResult) {
        queue.async {
            let data = autoreleasepool { self.read(path, second) }
            DispatchQueue.main.async {
                reply(data.map { FlutterStandardTypedData(bytes: $0) })
            }
        }
    }

    private func read(_ path: String, _ second: Int) -> Data? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
        guard url.path.hasPrefix(home.path + "/"),
              ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
            return nil
        }
        if source != url || second == 0 {
            let asset = AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
            ])
            let reader = AVAssetImageGenerator(asset: asset)
            reader.maximumSize = CGSize(width: 192, height: 108)
            reader.appliesPreferredTrackTransform = true
            reader.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 4)
            reader.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)
            generator = reader
            source = url
        }
        let target = CMTime(value: Int64(second), timescale: 1)
        guard let image = try? generator?.copyCGImage(at: target, actualTime: nil) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.62)
    }
}
