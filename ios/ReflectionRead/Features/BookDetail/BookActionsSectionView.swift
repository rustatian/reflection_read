import ReflectionReadCore
import SwiftUI

struct BookActionsSectionView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let actions: [LocalReflectionAction]
    let isReadOnly: Bool
    let canSuggestPossibilities: Bool
    let onToggle: (LocalReflectionAction) -> Void
    let onConfirm: (LocalReflectionAction) -> Void
    let onEdit: (LocalReflectionAction) -> Void
    let onDelete: (LocalReflectionAction) -> Void
    let onAddAction: () -> Void
    let onShowPossibilities: () -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        var confirmedActions: [LocalReflectionAction] = []
        var reviewActions: [LocalReflectionAction] = []
        for action in actions {
            switch action.confirmationState {
            case .confirmed:
                confirmedActions.append(action)
            case .needsReview:
                reviewActions.append(action)
            }
        }

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "target")
                    .font(.headline)
                    .foregroundStyle(palette.reflectionActionIcon)
                    .accessibilityHidden(true)

                Text("From reflection to action")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            if !confirmedActions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("My actions")
                        .font(.system(.footnote, design: .default, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)

                    ForEach(confirmedActions, id: \.id) { action in
                        BookActionRowView(
                            text: action.text,
                            isCompleted: action.isCompleted,
                            isReadOnly: isReadOnly,
                            onToggle: { onToggle(action) },
                            onEdit: { onEdit(action) },
                            onDelete: { onDelete(action) }
                        )
                    }
                }
            }

            if !reviewActions.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Review previous suggestions")
                        .font(.system(.footnote, design: .default, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)

                    ForEach(reviewActions, id: \.id) { action in
                        LegacyActionReviewRowView(
                            text: action.text,
                            isReadOnly: isReadOnly,
                            onConfirm: { onConfirm(action) },
                            onEdit: { onEdit(action) },
                            onRemove: { onDelete(action) }
                        )
                    }
                }
            }

            if !isReadOnly {
                VStack(spacing: 6) {
                    Button(action: onAddAction) {
                        Label("Add my action item", systemImage: "plus")
                    }
                    .buttonStyle(PrimaryButtonStyle())

                    if canSuggestPossibilities {
                        Button(action: onShowPossibilities) {
                            Label("Show me some possibilities", systemImage: "sparkles")
                                .font(.system(.subheadline, design: .default, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18, background: palette.reflectionAction)
    }
}
