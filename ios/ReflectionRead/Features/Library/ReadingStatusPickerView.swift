import ReflectionReadCore
import SwiftUI

extension ReadingStatusValue {
    var displayTitle: String {
        switch self {
        case .reading, .unspecified: "Reading"
        case .read: "Read"
        case .wantToRead: "Want to read"
        }
    }
}

struct ReadingStatusPickerView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let selection: ReadingStatusValue
    let onSelect: (ReadingStatusValue) -> Void

    private static let options: [ReadingStatusValue] = [.reading, .read, .wantToRead]

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let layout =
            dynamicTypeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))

        layout {
            ForEach(Self.options, id: \.rawValue) { option in
                let isSelected = selection == option
                Button {
                    onSelect(option)
                } label: {
                    Text(option.displayTitle)
                        .font(.system(.footnote, design: .default, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? palette.onAccent : palette.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 44)
                        .background {
                            Capsule()
                                .fill(
                                    isSelected
                                        ? AnyShapeStyle(palette.accentGradient)
                                        : AnyShapeStyle(palette.surfaceSecondary))
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}
