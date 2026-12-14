import GoogleSignIn
import ReflectionReadCore
import UIKit

@MainActor
struct GoogleSignInCoordinator {
    let clientID: String

    func signIn() async throws(AuthError) -> GoogleSignInPayload {
        let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientID.isEmpty else {
            throw .missingGoogleClientID
        }

        guard let presenter = Self.topViewController() else {
            throw .unavailable("Could not find an active window for Google Sign-In.")
        }

        let nonce = try OIDCNonce.generate()
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: trimmedClientID)

        do {
            let result = try await GIDSignIn.sharedInstance.signIn(
                withPresenting: presenter,
                hint: nil,
                additionalScopes: nil,
                nonce: nonce.sha256Hex
            )
            guard let idToken = result.user.idToken?.tokenString, !idToken.isEmpty else {
                throw AuthError.unavailable("Google did not return an ID token.")
            }
            return GoogleSignInPayload(idToken: idToken, rawNonce: nonce.rawValue)
        } catch let authError as AuthError {
            throw authError
        } catch let nsError as NSError
            where nsError.domain == kGIDSignInErrorDomain && nsError.code == GIDSignInError.canceled.rawValue
        {
            throw .cancelled
        } catch {
            throw .unavailable("Sign in with Google could not be completed.")
        }
    }

    private static func topViewController() -> UIViewController? {
        let activeScene =
            UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

        guard
            var controller = activeScene?.windows.first(where: \.isKeyWindow)?.rootViewController
                ?? activeScene?.windows.first?.rootViewController
        else {
            return nil
        }

        while let presented = controller.presentedViewController {
            controller = presented
        }
        return controller
    }
}
