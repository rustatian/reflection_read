import SwiftUI

struct AppPalette: Sendable, Equatable {
    let canvas: Color
    let surface: Color
    let surfaceSecondary: Color
    let border: Color
    let textPrimary: Color
    let textSecondary: Color
    let accent: Color
    let accentText: Color
    let accentSecondary: Color
    let buttonBackground: Color
    let buttonPressed: Color
    let onAccent: Color
    let aiBadgeBackground: Color
    let aiBadgeForeground: Color
    let chipBackground: Color
    let chipForeground: Color
    let voiceWaveform: Color
    let reflectionStay: Color
    let reflectionStayIcon: Color
    let reflectionStuck: Color
    let reflectionStuckIcon: Color
    let reflectionAha: Color
    let reflectionAhaIcon: Color
    let reflectionConnection: Color
    let reflectionConnectionIcon: Color
    let reflectionAction: Color
    let reflectionActionIcon: Color
    let destructive: Color
    let onDestructive: Color

    var accentGradient: LinearGradient {
        LinearGradient(
            colors: [accent, accentSecondary],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static let lightCanvasRGB = RGBColor(r: 0.980, g: 0.969, b: 0.941)
    static let lightSurfaceRGB = RGBColor(r: 1.000, g: 0.996, b: 0.988)
    static let darkCanvasRGB = RGBColor(r: 0.067, g: 0.086, b: 0.082)
    static let darkSurfaceRGB = RGBColor(r: 0.098, g: 0.129, b: 0.122)
    static let lightSurfaceSecondaryRGB = RGBColor(r: 0.949, g: 0.933, b: 0.898)
    static let darkSurfaceSecondaryRGB = RGBColor(r: 0.125, g: 0.165, b: 0.153)
    static let lightReflectionStayRGB = RGBColor(r: 0.918, g: 0.937, b: 0.894)
    static let darkReflectionStayRGB = RGBColor(r: 0.082, g: 0.161, b: 0.141)

    private static let lightBrandAccentRGB = RGBColor(hex: 0x205037)
    private static let lightBrandPressedRGB = RGBColor(hex: 0x103123)
    private static let lightBrandBadge = BookCoverPaletteExtractor.deriveBadgeColors(
        accent: lightBrandAccentRGB,
        surface: lightSurfaceRGB,
        colorScheme: .light
    )

    private static let darkBrandAccentRGB = RGBColor(hex: 0xFFD089)
    private static let darkBrandPressedRGB = RGBColor(hex: 0xE9B46B)
    private static let darkBrandBadge = BookCoverPaletteExtractor.deriveBadgeColors(
        accent: darkBrandAccentRGB,
        surface: darkSurfaceRGB,
        colorScheme: .dark
    )

    static func forColorScheme(_ colorScheme: ColorScheme) -> AppPalette {
        colorScheme == .dark ? .dark : .light
    }

    static func resolved(for colorScheme: ColorScheme, override: AppPalette?) -> AppPalette {
        override ?? forColorScheme(colorScheme)
    }

    func buttonColors(isEnabled: Bool, isPressed: Bool) -> (fill: Color, foreground: Color) {
        guard isEnabled else {
            return (surfaceSecondary, textSecondary)
        }
        return (isPressed ? buttonPressed : buttonBackground, onAccent)
    }

    func applyingCoverAccent(_ accent: BookCoverAccentPalette) -> AppPalette {
        AppPalette(
            canvas: canvas,
            surface: surface,
            surfaceSecondary: surfaceSecondary,
            border: border,
            textPrimary: textPrimary,
            textSecondary: textSecondary,
            accent: accent.accent.color,
            accentText: accent.accentText.color,
            accentSecondary: accent.accent.color,
            buttonBackground: accent.buttonBackground.color,
            buttonPressed: accent.buttonPressed.color,
            onAccent: accent.onAccent.color,
            aiBadgeBackground: accent.aiBadgeBackground.color,
            aiBadgeForeground: accent.aiBadgeForeground.color,
            chipBackground: chipBackground,
            chipForeground: chipForeground,
            voiceWaveform: accent.accentText.color,
            reflectionStay: reflectionStay,
            reflectionStayIcon: reflectionStayIcon,
            reflectionStuck: reflectionStuck,
            reflectionStuckIcon: reflectionStuckIcon,
            reflectionAha: reflectionAha,
            reflectionAhaIcon: reflectionAhaIcon,
            reflectionConnection: reflectionConnection,
            reflectionConnectionIcon: reflectionConnectionIcon,
            reflectionAction: reflectionAction,
            reflectionActionIcon: reflectionActionIcon,
            destructive: destructive,
            onDestructive: onDestructive
        )
    }

    static let light = AppPalette(
        canvas: lightCanvasRGB.color,
        surface: lightSurfaceRGB.color,
        surfaceSecondary: lightSurfaceSecondaryRGB.color,
        border: Color(red: 0.894, green: 0.867, blue: 0.808),
        textPrimary: Color(red: 0.110, green: 0.149, blue: 0.122),
        textSecondary: Color(red: 0.353, green: 0.392, blue: 0.361),
        accent: lightBrandAccentRGB.color,
        accentText: lightBrandAccentRGB.color,
        accentSecondary: lightBrandPressedRGB.color,
        buttonBackground: lightBrandAccentRGB.color,
        buttonPressed: lightBrandPressedRGB.color,
        onAccent: RGBColor(hex: 0xFFFFFF).color,
        aiBadgeBackground: lightBrandBadge.background.color,
        aiBadgeForeground: lightBrandBadge.foreground.color,
        chipBackground: Color(red: 0.925, green: 0.906, blue: 0.855),
        chipForeground: Color(red: 0.180, green: 0.231, blue: 0.196),
        voiceWaveform: lightBrandAccentRGB.color,
        reflectionStay: lightReflectionStayRGB.color,
        reflectionStayIcon: lightBrandAccentRGB.color,
        reflectionStuck: Color(red: 0.969, green: 0.922, blue: 0.867),
        reflectionStuckIcon: Color(red: 0.620, green: 0.282, blue: 0.118),
        reflectionAha: Color(red: 0.976, green: 0.941, blue: 0.839),
        reflectionAhaIcon: Color(red: 0.569, green: 0.388, blue: 0.047),
        reflectionConnection: Color(red: 0.937, green: 0.918, blue: 0.949),
        reflectionConnectionIcon: Color(red: 0.275, green: 0.357, blue: 0.490),
        reflectionAction: Color(red: 0.918, green: 0.937, blue: 0.894),
        reflectionActionIcon: lightBrandAccentRGB.color,
        destructive: Color(red: 0.706, green: 0.235, blue: 0.200),
        onDestructive: Color(red: 0.980, green: 0.969, blue: 0.941)
    )

    static let dark = AppPalette(
        canvas: darkCanvasRGB.color,
        surface: darkSurfaceRGB.color,
        surfaceSecondary: darkSurfaceSecondaryRGB.color,
        border: Color(red: 0.173, green: 0.220, blue: 0.204),
        textPrimary: Color(red: 0.957, green: 0.937, blue: 0.894),
        textSecondary: Color(red: 0.659, green: 0.698, blue: 0.675),
        accent: darkBrandAccentRGB.color,
        accentText: darkBrandAccentRGB.color,
        accentSecondary: darkBrandPressedRGB.color,
        buttonBackground: darkBrandAccentRGB.color,
        buttonPressed: darkBrandPressedRGB.color,
        onAccent: RGBColor(hex: 0x111C17).color,
        aiBadgeBackground: darkBrandBadge.background.color,
        aiBadgeForeground: darkBrandBadge.foreground.color,
        chipBackground: Color(red: 0.141, green: 0.184, blue: 0.173),
        chipForeground: Color(red: 0.843, green: 0.827, blue: 0.780),
        voiceWaveform: darkBrandAccentRGB.color,
        reflectionStay: darkReflectionStayRGB.color,
        reflectionStayIcon: darkBrandAccentRGB.color,
        reflectionStuck: Color(red: 0.165, green: 0.122, blue: 0.098),
        reflectionStuckIcon: Color(red: 0.910, green: 0.580, blue: 0.369),
        reflectionAha: Color(red: 0.173, green: 0.141, blue: 0.086),
        reflectionAhaIcon: Color(red: 0.929, green: 0.725, blue: 0.329),
        reflectionConnection: Color(red: 0.094, green: 0.157, blue: 0.169),
        reflectionConnectionIcon: Color(red: 0.584, green: 0.722, blue: 0.859),
        reflectionAction: Color(red: 0.110, green: 0.137, blue: 0.118),
        reflectionActionIcon: darkBrandAccentRGB.color,
        destructive: Color(red: 0.878, green: 0.424, blue: 0.396),
        onDestructive: Color(red: 0.098, green: 0.063, blue: 0.059)
    )
}

extension EnvironmentValues {
    @Entry var bookPaletteOverride: AppPalette? = nil
}
