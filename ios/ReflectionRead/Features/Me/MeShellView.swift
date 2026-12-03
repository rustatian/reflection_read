import ReflectionReadCore
import SwiftUI

struct MeShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    let profile: ReaderProfile
    let sessionStore: AuthSessionStore
    @Binding var themeMode: AppThemeMode

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("My Reader Profile")
                        .font(AppTypography.screenTitle)
                        .foregroundStyle(palette.textPrimary)
                        .padding(.top, 12)

                    VStack(spacing: 12) {
                        Circle()
                            .fill(palette.surfaceSecondary)
                            .stroke(palette.accent, lineWidth: 2)
                            .frame(width: 84, height: 84)
                            .overlay {
                                Text(initials(for: profile.displayName))
                                    .font(AppTypography.sectionTitle)
                                    .foregroundStyle(palette.accent)
                            }
                            .accessibilityHidden(true)

                        Text(profile.displayName)
                            .font(AppTypography.sectionTitle)
                            .foregroundStyle(palette.textPrimary)

                        if let headline = profile.roleHeadline, !headline.isEmpty {
                            Text(headline)
                                .font(AppTypography.footnote)
                                .foregroundStyle(palette.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)

                    if let bio = profile.bio, !bio.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("About me")
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)

                            Text(bio)
                                .font(AppTypography.subheadline)
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .editorialCard(cornerRadius: 20)
                    }

                    if !profile.focusSkills.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("My reading focus")
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)

                            ScrollView(.horizontal) {
                                HStack(spacing: 8) {
                                    ForEach(profile.focusSkills) { skill in
                                        SkillChipView(title: skill.name)
                                    }
                                }
                            }
                            .scrollIndicators(.hidden)
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Appearance")
                            .font(AppTypography.cardTitle)
                            .foregroundStyle(palette.textPrimary)

                        Picker("Appearance", selection: $themeMode) {
                            ForEach(AppThemeMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(18)
                    .editorialCard(cornerRadius: 20)

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Privacy & GDPR")
                            .font(AppTypography.cardTitle)
                            .foregroundStyle(palette.textPrimary)

                        HStack {
                            Text("AI processing consent")
                                .font(AppTypography.subheadline)
                                .foregroundStyle(palette.textPrimary)
                            Spacer()
                            Text(profile.hasAIConsent ? "Allowed" : "Not granted")
                                .font(.system(.footnote, design: .default, weight: .semibold))
                                .foregroundStyle(profile.hasAIConsent ? palette.accent : palette.textSecondary)
                        }

                        if !profile.hasAIConsent {
                            Button("Review AI consent") {
                                sessionStore.presentAIConsent()
                            }
                            .buttonStyle(PrimaryButtonStyle())
                        }

                        Link("Privacy Policy", destination: GDPRConsentPolicy.privacyPolicyURL)
                            .font(.system(.subheadline, design: .default, weight: .semibold))
                            .foregroundStyle(palette.accent)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .editorialCard(cornerRadius: 20)

                    Button {
                        Task {
                            await sessionStore.signOut()
                        }
                    } label: {
                        if sessionStore.isSigningOut {
                            ProgressView()
                                .tint(palette.textPrimary)
                        } else {
                            Text("Sign out")
                        }
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(sessionStore.isSigningOut)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .toolbarVisibility(.hidden, for: .navigationBar)
        }
    }

    private func initials(for name: String) -> String {
        let parts = name.split(separator: " ")
        let letters = parts.prefix(2).compactMap(\.first)
        return letters.isEmpty ? "R" : String(letters).uppercased()
    }
}
