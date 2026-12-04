import SwiftUI

struct AppPalette: Sendable, Equatable {
    let canvas: Color
    let surface: Color
    let surfaceSecondary: Color
    let border: Color
    let textPrimary: Color
    let textSecondary: Color
    let accent: Color
    let accentSecondary: Color
    let onAccent: Color
    let chipBackground: Color
    let chipForeground: Color
    let voiceAccent: Color
    let voiceWaveform: Color
    let reflectionStay: Color
    let reflectionStuck: Color
    let reflectionStuckIcon: Color
    let reflectionAha: Color
    let reflectionAhaIcon: Color
    let reflectionConnection: Color
    let reflectionConnectionIcon: Color
    let reflectionAction: Color
    let destructive: Color
    let onDestructive: Color

    var accentGradient: LinearGradient {
        LinearGradient(
            colors: [accent, accentSecondary],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func forColorScheme(_ colorScheme: ColorScheme) -> AppPalette {
        colorScheme == .dark ? .dark : .light
    }

    static let light = AppPalette(
        canvas: Color(red: 0.980, green: 0.969, blue: 0.941),
        surface: Color(red: 1.000, green: 0.996, blue: 0.988),
        surfaceSecondary: Color(red: 0.949, green: 0.933, blue: 0.898),
        border: Color(red: 0.894, green: 0.867, blue: 0.808),
        textPrimary: Color(red: 0.110, green: 0.149, blue: 0.122),
        textSecondary: Color(red: 0.353, green: 0.392, blue: 0.361),
        accent: Color(red: 0.165, green: 0.306, blue: 0.212),
        accentSecondary: Color(red: 0.220, green: 0.388, blue: 0.275),
        onAccent: Color(red: 0.980, green: 0.969, blue: 0.941),
        chipBackground: Color(red: 0.925, green: 0.906, blue: 0.855),
        chipForeground: Color(red: 0.180, green: 0.231, blue: 0.196),
        voiceAccent: Color(red: 0.165, green: 0.306, blue: 0.212),
        voiceWaveform: Color(red: 0.165, green: 0.306, blue: 0.212),
        reflectionStay: Color(red: 0.918, green: 0.937, blue: 0.894),
        reflectionStuck: Color(red: 0.969, green: 0.922, blue: 0.867),
        reflectionStuckIcon: Color(red: 0.620, green: 0.282, blue: 0.118),
        reflectionAha: Color(red: 0.976, green: 0.941, blue: 0.839),
        reflectionAhaIcon: Color(red: 0.569, green: 0.388, blue: 0.047),
        reflectionConnection: Color(red: 0.937, green: 0.918, blue: 0.949),
        reflectionConnectionIcon: Color(red: 0.275, green: 0.357, blue: 0.490),
        reflectionAction: Color(red: 0.918, green: 0.937, blue: 0.894),
        destructive: Color(red: 0.706, green: 0.235, blue: 0.200),
        onDestructive: Color(red: 0.980, green: 0.969, blue: 0.941)
    )

    static let dark = AppPalette(
        canvas: Color(red: 0.067, green: 0.086, blue: 0.082),
        surface: Color(red: 0.098, green: 0.129, blue: 0.122),
        surfaceSecondary: Color(red: 0.125, green: 0.165, blue: 0.153),
        border: Color(red: 0.173, green: 0.220, blue: 0.204),
        textPrimary: Color(red: 0.957, green: 0.937, blue: 0.894),
        textSecondary: Color(red: 0.659, green: 0.698, blue: 0.675),
        accent: Color(red: 0.875, green: 0.678, blue: 0.420),
        accentSecondary: Color(red: 0.788, green: 0.549, blue: 0.278),
        onAccent: Color(red: 0.098, green: 0.082, blue: 0.055),
        chipBackground: Color(red: 0.141, green: 0.184, blue: 0.173),
        chipForeground: Color(red: 0.843, green: 0.827, blue: 0.780),
        voiceAccent: Color(red: 0.118, green: 0.337, blue: 0.282),
        voiceWaveform: Color(red: 0.451, green: 0.780, blue: 0.678),
        reflectionStay: Color(red: 0.082, green: 0.161, blue: 0.141),
        reflectionStuck: Color(red: 0.165, green: 0.122, blue: 0.098),
        reflectionStuckIcon: Color(red: 0.910, green: 0.580, blue: 0.369),
        reflectionAha: Color(red: 0.173, green: 0.141, blue: 0.086),
        reflectionAhaIcon: Color(red: 0.929, green: 0.725, blue: 0.329),
        reflectionConnection: Color(red: 0.094, green: 0.157, blue: 0.169),
        reflectionConnectionIcon: Color(red: 0.584, green: 0.722, blue: 0.859),
        reflectionAction: Color(red: 0.110, green: 0.137, blue: 0.118),
        destructive: Color(red: 0.878, green: 0.424, blue: 0.396),
        onDestructive: Color(red: 0.098, green: 0.063, blue: 0.059)
    )
}
