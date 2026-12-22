import SwiftUI

struct EditorialCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    var cornerRadius: CGFloat = 18
    var backgroundOverride: Color?

    func body(content: Content) -> some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                shape
                    .fill(backgroundOverride ?? palette.surface)
                    .stroke(palette.border, lineWidth: 1)
            }
            .clipShape(shape)
    }
}

extension View {
    func editorialCard(cornerRadius: CGFloat = 18, background: Color? = nil) -> some View {
        modifier(EditorialCardModifier(cornerRadius: cornerRadius, backgroundOverride: background))
    }
}
