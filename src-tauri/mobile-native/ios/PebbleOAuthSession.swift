import AuthenticationServices
import UIKit

/// App Store Guideline 4.0 compliant in-app OAuth launcher using
/// `ASWebAuthenticationSession`, forwarding the redirect URL directly back
/// into Pebble's Tauri WebView bridge.
@MainActor
public final class PebbleOAuthSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var activeSession: ASWebAuthenticationSession?

    public func start(
        authURLString: String,
        callbackScheme: String = "com.vitta.pebble",
        onComplete: @escaping (Result<URL, Error>) -> Void
    ) {
        guard let url = URL(string: authURLString) else {
            onComplete(.failure(NSError(domain: "PebbleOAuth", code: -1)))
            return
        }
        let session = ASWebAuthenticationSession(
            url: url,
            callbackURLScheme: callbackScheme
        ) { callbackURL, error in
            self.activeSession = nil
            if let error {
                onComplete(.failure(error))
            } else if let callbackURL {
                onComplete(.success(callbackURL))
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        self.activeSession = session
        session.start()
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }
}
