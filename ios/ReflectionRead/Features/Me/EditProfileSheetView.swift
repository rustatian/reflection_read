import ReflectionReadCore
import SwiftUI

struct EditProfileSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let initialDisplayName: String
    let initialHeadline: String
    let initialBio: String
    let initialFocusSkills: [String]
    let onSave: (ValidatedProfileForm) async -> String?

    @State private var displayName: String
    @State private var roleHeadline: String
    @State private var bio: String
    @State private var focusSkills: [String]
    @State private var newSkillText = ""
    @State private var isAddingSkill = false
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(
        displayName: String,
        roleHeadline: String?,
        bio: String?,
        focusSkills: [String],
        onSave: @escaping (ValidatedProfileForm) async -> String?
    ) {
        self.initialDisplayName = displayName
        self.initialHeadline = roleHeadline ?? ""
        self.initialBio = bio ?? ""
        self.initialFocusSkills = focusSkills
        self.onSave = onSave

        _displayName = State(initialValue: displayName)
        _roleHeadline = State(initialValue: roleHeadline ?? "")
        _bio = State(initialValue: bio ?? "")
        _focusSkills = State(initialValue: focusSkills)
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Display name")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)

                        TextField("Your name", text: $displayName)
                            .font(AppTypography.body)
                            .foregroundStyle(palette.textPrimary)
                            .accessibilityLabel("Display name")
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .editorialCard(cornerRadius: 14)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Headline")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)

                        TextField("HR leader · Book lover · Lifelong learner", text: $roleHeadline)
                            .font(AppTypography.body)
                            .foregroundStyle(palette.textPrimary)
                            .accessibilityLabel("Headline")
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .editorialCard(cornerRadius: 14)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("About me")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)

                        TextField("What themes or questions bring you to non-fiction books?", text: $bio, axis: .vertical)
                            .font(AppTypography.body)
                            .foregroundStyle(palette.textPrimary)
                            .accessibilityLabel("About me")
                            .lineLimit(4...8)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .editorialCard(cornerRadius: 14)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("My reading focus")
                            .font(AppTypography.cardTitle)
                            .foregroundStyle(palette.textPrimary)

                        FlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                            ForEach(focusSkills, id: \.self) { skill in
                                RemovableSkillChipView(title: skill) {
                                    focusSkills.removeAll { $0 == skill }
                                }
                            }

                            Button {
                                isAddingSkill.toggle()
                            } label: {
                                Label("Add", systemImage: "plus")
                                    .font(AppTypography.chip)
                                    .foregroundStyle(palette.textPrimary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .frame(minHeight: 36)
                                    .background {
                                        Capsule()
                                            .fill(palette.surface)
                                            .stroke(palette.border, lineWidth: 1)
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }

                        if isAddingSkill {
                            HStack(spacing: 8) {
                                TextField("Leadership, Psychology, Habits...", text: $newSkillText)
                                    .font(AppTypography.subheadline)
                                    .foregroundStyle(palette.textPrimary)
                                    .accessibilityLabel("New reading focus skill")
                                    .submitLabel(.done)
                                    .onSubmit {
                                        appendFocusSkill()
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .editorialCard(cornerRadius: 12)

                                Button("Add") {
                                    appendFocusSkill()
                                }
                                .font(.system(.subheadline, design: .default, weight: .semibold))
                                .foregroundStyle(palette.onAccent)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .background(palette.accentGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if let errorMessage {
                        InlineErrorBannerView(
                            message: errorMessage,
                            style: .error,
                            onDismiss: { self.errorMessage = nil }
                        )
                    }

                    Button {
                        Task {
                            await submit()
                        }
                    } label: {
                        if isSaving {
                            ProgressView()
                                .tint(palette.onAccent)
                                .accessibilityLabel("Saving profile")
                        } else {
                            Text("Save profile")
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(isSaving)
                }
                .padding(20)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("Edit profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func appendFocusSkill() {
        switch ProfileFormValidator.appendFocusSkill(newSkillText, to: focusSkills) {
        case let .success(updated):
            focusSkills = updated
            newSkillText = ""
            isAddingSkill = false
            errorMessage = nil
        case let .failure(error):
            errorMessage = error.localizedDescription
        }
    }

    private func submit() async {
        errorMessage = nil
        let validated: ValidatedProfileForm
        switch ProfileFormValidator.validate(
            displayName: displayName,
            roleHeadline: roleHeadline,
            bio: bio,
            focusSkills: focusSkills
        ) {
        case let .success(form):
            validated = form
        case let .failure(error):
            errorMessage = error.localizedDescription
            return
        }

        isSaving = true
        let saveError = await onSave(validated)
        isSaving = false
        if let saveError {
            errorMessage = saveError
        } else {
            dismiss()
        }
    }
}
