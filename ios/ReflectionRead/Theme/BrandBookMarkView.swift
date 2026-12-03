import SwiftUI

struct BrandBookMarkView: View {
    @Environment(\.colorScheme) private var colorScheme
    var size: CGFloat = 24

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        Image(systemName: "book")
            .font(.system(size: size, weight: .regular))
            .foregroundStyle(palette.accent)
            .accessibilityHidden(true)
    }
}
