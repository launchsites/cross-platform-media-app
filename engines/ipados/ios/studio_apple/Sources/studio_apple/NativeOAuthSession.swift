import AuthenticationServices
import Flutter
import Foundation
import UIKit

/// Authentication uses the system browser, with no embedded credential web view.
final class NativeOAuthSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = NativeOAuthSession()
    private var session: ASWebAuthenticationSession?
    private var completion: FlutterResult?
    private var window: UIWindow?
    private var generation: UInt64 = 0

    func authorize(provider: String, url: String, callbackScheme: String,
                   result: @escaping FlutterResult) {
        DispatchQueue.main.async {
            guard self.session == nil else {
                result(FlutterError(code: "authorizationBusy", message: "Finish the current account sign-in first.", details: nil)); return
            }
            let expectedHost = provider == "youtube" ? "accounts.google.com" : provider == "twitch" ? "id.twitch.tv" : ""
            guard let target = URL(string: url), target.scheme == "https", target.host == expectedHost,
                  !expectedHost.isEmpty, target.user == nil, target.password == nil,
                  callbackScheme.range(of: "^[A-Za-z][A-Za-z0-9+.-]{2,180}$", options: .regularExpression) != nil,
                  let components = URLComponents(url: target, resolvingAgainstBaseURL: false),
                  let redirect = components.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                  URL(string: redirect)?.scheme == callbackScheme,
                  let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .filter({ $0.activationState == .foregroundActive }).flatMap(\.windows).first(where: \.isKeyWindow) else {
                result(FlutterError(code: "authorizationConfiguration", message: "The account callback is not configured for this build.", details: nil)); return
            }
            let declared = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
            guard declared.contains(where: { ($0["CFBundleURLSchemes"] as? [String] ?? []).contains(callbackScheme) }) else {
                result(FlutterError(code: "authorizationConfiguration", message: "Register this account callback scheme before building the app.", details: nil)); return
            }
            self.generation &+= 1
            let token = self.generation
            self.window = window
            self.completion = result
            let session = ASWebAuthenticationSession(url: target, callbackURLScheme: callbackScheme) { [weak self] callback, _ in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, let finish = self.completion else { return }
                    self.completion = nil; self.session = nil; self.window = nil
                    if let callback { finish(callback.absoluteString) }
                    else { finish(FlutterError(code: "authorizationCancelled", message: "Account sign-in was cancelled.", details: nil)) }
                }
            }
            self.session = session
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            if !session.start() {
                self.completion = nil; self.session = nil; self.window = nil
                result(FlutterError(code: "authorizationUnavailable", message: "The system browser could not start account sign-in.", details: nil))
            }
        }
    }

    func cancel(result: @escaping FlutterResult) {
        DispatchQueue.main.async {
            // A cancelled session may deliver its callback after a replacement
            // session starts; that callback must never consume the new result.
            self.generation &+= 1
            let pending = self.completion
            self.completion = nil
            self.session?.cancel(); self.session = nil; self.window = nil
            pending?(FlutterError(code: "authorizationCancelled", message: "Account sign-in was cancelled.", details: nil))
            result(nil)
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // Retained only while the foreground window's authentication is active.
        window ?? ASPresentationAnchor()
    }
}
