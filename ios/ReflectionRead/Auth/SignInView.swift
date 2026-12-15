import AuthenticationServices
import ReflectionReadCore
import SwiftUI

struct SignInView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let sessionStore: AuthSessionStore
    let googleClientID: String

    @State private var activeProvider: SignInProvider?
    @State private var pendingAppleRawNonce: String?

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let isBusy = activeProvider != nil || sessionStore.isAuthenticating

        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                HStack(spacing: 10) {
                    BrandBookMarkView(size: 24)
                    Text("Reflection Read")
                        .font(AppTypography.brandWordmark)
                        .foregroundStyle(palette.textPrimary)
                }
                .padding(.top, 12)

                VStack(alignment: .leading, spacing: 10) {
                    Text("Read. Reflect.\nApply. Grow.")
                        .font(AppTypography.screenTitle)
                        .foregroundStyle(palette.textPrimary)

                    Text("Books, voice thoughts, and structured reflections to understand yourself better.")
                        .font(AppTypography.body)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.reflectionAha)
                            .stroke(palette.border, lineWidth: 1)
                            .frame(width: 46, height: 64)
                            .overlay {
                                Image(systemName: "text.book.closed")
                                    .foregroundStyle(palette.accent)
                                    .accessibilityHidden(true)
                            }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Give and Take")
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)
                            Text("Adam Grant")
                                .font(AppTypography.footnote)
                                .foregroundStyle(palette.textSecondary)
                            HStack(spacing: 6) {
                                SkillChipView(title: "Leadership")
                                SkillChipView(title: "Collaboration")
                            }
                            .padding(.top, 2)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "leaf")
                                .font(.caption)
                                .foregroundStyle(palette.accent)
                                .accessibilityHidden(true)
                            Text("What stayed with you")
                                .font(.system(.caption, design: .default, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                        }
                        Text(
                            "Capture quick thoughts by voice or text while reading, then turn them into clear actions."
                        )
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(palette.reflectionStay)
                    }
                }
                .padding(18)
                .editorialCard(cornerRadius: 22)

                if let errorMessage = sessionStore.errorMessage {
                    InlineErrorBannerView(
                        message: errorMessage,
                        style: .error,
                        onDismiss: { sessionStore.clearError() }
                    )
                }

                VStack(spacing: 12) {
                    if activeProvider == .apple {
                        ProgressView()
                            .tint(colorScheme == .dark ? .black : .white)
                            .accessibilityLabel("Signing in with Apple")
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 52)
                            .background(colorScheme == .dark ? Color.white : Color.black, in: Capsule())
                    } else {
                        SignInWithAppleButton(
                            .continue, onRequest: configureAppleRequest, onCompletion: handleAppleCompletion
                        )
                        .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
                        .frame(height: 52)
                        .clipShape(.capsule)
                        .disabled(isBusy)
                    }

                    Button {
                        Task {
                            await startGoogleSignIn()
                        }
                    } label: {
                        HStack(spacing: 10) {
                            if activeProvider == .google {
                                ProgressView()
                                    .tint(palette.textPrimary)
                                    .accessibilityLabel("Signing in with Google")
                            } else {
                                Image(systemName: "globe")
                                    .accessibilityHidden(true)
                                Text("Continue with Google")
                            }
                        }
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(isBusy)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        "No passwords stored. Your library stays private on your device, Pro syncs end-to-end encrypted, and optional cloud AI requires your explicit consent."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                    let linksLayout =
                        dynamicTypeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                        : AnyLayout(HStackLayout(spacing: 14))
                    linksLayout {
                        Link("Privacy Policy", destination: GDPRConsentPolicy.privacyPolicyURL)
                            .font(.system(.footnote, design: .default, weight: .semibold))
                            .foregroundStyle(palette.accent)
                            .frame(minHeight: 44, alignment: .leading)

                        if !dynamicTypeSize.isAccessibilitySize {
                            Text("·")
                                .foregroundStyle(palette.textSecondary)
                                .accessibilityHidden(true)
                        }

                        Link("Terms of Use", destination: GDPRConsentPolicy.termsOfUseURL)
                            .font(.system(.footnote, design: .default, weight: .semibold))
                            .foregroundStyle(palette.accent)
                            .frame(minHeight: 44, alignment: .leading)
                    }
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .scrollIndicators(.hidden)
        .background(palette.canvas.ignoresSafeArea())
    }

    private func configureAppleRequest(_ request: ASAuthorizationAppleIDRequest) {
        sessionStore.errorMessage = nil
        do {
            let nonce = try OIDCNonce.generate()
            pendingAppleRawNonce = nonce.rawValue
            request.requestedScopes = [.fullName]
            request.nonce = nonce.sha256Hex
        } catch {
            pendingAppleRawNonce = nil
            sessionStore.reportError(error)
        }
    }

    private func handleAppleCompletion(_ result: Result<ASAuthorization, any Error>) {
        let rawNonce = pendingAppleRawNonce
        pendingAppleRawNonce = nil

        switch result {
        case let .success(authorization):
            guard
                let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                let idTokenData = credential.identityToken,
                let idToken = String(data: idTokenData, encoding: .utf8),
                let authCodeData = credential.authorizationCode,
                let authorizationCode = String(data: authCodeData, encoding: .utf8),
                let rawNonce,
                !idToken.isEmpty,
                !authorizationCode.isEmpty
            else {
                sessionStore.reportError(.unavailable("Apple did not return complete sign-in credentials."))
                return
            }

            let formattedName = credential.fullName
                .map {
                    PersonNameComponentsFormatter().string(from: $0).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            let displayName = formattedName?.isEmpty == true ? nil : formattedName

            let payload = AppleSignInPayload(
                idToken: idToken,
                authorizationCode: authorizationCode,
                rawNonce: rawNonce,
                displayName: displayName
            )
            Task {
                activeProvider = .apple
                defer { activeProvider = nil }
                await sessionStore.signInWithApple(payload)
            }

        case let .failure(error):
            if let authError = error as? ASAuthorizationError, authError.code == .canceled {
                return
            }
            sessionStore.reportError(.unavailable("Sign in with Apple could not be completed."))
        }
    }

    private func startGoogleSignIn() async {
        guard activeProvider == nil, !sessionStore.isAuthenticating else { return }
        sessionStore.errorMessage = nil
        activeProvider = .google
        defer { activeProvider = nil }

        let coordinator = GoogleSignInCoordinator(clientID: googleClientID)
        do {
            let payload = try await coordinator.signIn()
            await sessionStore.signInWithGoogle(payload)
        } catch {
            sessionStore.reportError(error)
        }
    }
}
