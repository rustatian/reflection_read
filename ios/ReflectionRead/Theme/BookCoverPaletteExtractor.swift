import CoreGraphics
import Foundation
import SwiftUI

struct RGBColor: Sendable, Equatable {
    let r: Double
    let g: Double
    let b: Double

    init(r: Double, g: Double, b: Double) {
        self.r = min(1.0, max(0.0, r))
        self.g = min(1.0, max(0.0, g))
        self.b = min(1.0, max(0.0, b))
    }

    init(hex: UInt32) {
        self.init(
            r: Double((hex >> 16) & 0xFF) / 255.0,
            g: Double((hex >> 8) & 0xFF) / 255.0,
            b: Double(hex & 0xFF) / 255.0
        )
    }

    var roundedTo8Bit: RGBColor {
        RGBColor(
            r: (r * 255.0).rounded() / 255.0,
            g: (g * 255.0).rounded() / 255.0,
            b: (b * 255.0).rounded() / 255.0
        )
    }

    var color: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }
}

struct BookCoverAccentPalette: Sendable, Equatable {
    let accent: RGBColor
    let accentText: RGBColor
    let buttonBackground: RGBColor
    let buttonPressed: RGBColor
    let onAccent: RGBColor
    let aiBadgeBackground: RGBColor
    let aiBadgeForeground: RGBColor
}

enum BookCoverPaletteExtractor: Sendable {
    static let sampleWidth = 80
    static let sampleHeight = 112
    static let minimumAlpha = 160
    static let minimumChroma = 32
    static let minimumMaxChannel = 60
    static let maximumMinChannel = 222
    static let minimumCoverageFraction = 0.008
    static let minimumAccentContrast = 3.0
    static let minimumTextAccentContrast = 4.5
    static let minimumButtonContrast = 4.7
    static let minimumBadgeContrast = 4.5

    static let lightBadgeMixAmount = 0.12
    static let darkBadgeMixAmount = 0.18

    private static let black = RGBColor(hex: 0x000000)
    private static let white = RGBColor(hex: 0xFFFFFF)
    private static let darkOnAccent = RGBColor(hex: 0x111C17)
    private static let darkBaseWhiteMix = 0.31
    private static let buttonPressedShift = 0.16
    private static let contrastSearchIterations = 24

    private struct Bucket {
        var count = 0
        var chromaSum = 0
        var sumR = 0
        var sumG = 0
        var sumB = 0
    }

    static func extractBaseRGB(from image: CGImage) -> RGBColor? {
        let totalPixels = sampleWidth * sampleHeight
        var pixels = [UInt8](repeating: 0, count: totalPixels * 4)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }

        return pixels.withUnsafeMutableBytes { buffer -> RGBColor? in
            guard let baseAddress = buffer.baseAddress,
                let context = CGContext(
                    data: baseAddress,
                    width: sampleWidth,
                    height: sampleHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: sampleWidth * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                )
            else {
                return nil
            }

            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))

            var buckets: [Int: Bucket] = [:]
            for index in 0..<totalPixels {
                let offset = index * 4
                let alpha = Int(buffer[offset + 3])
                guard alpha >= minimumAlpha else { continue }

                let alphaScale = 255.0 / Double(alpha)
                let r = min(255, Int((Double(buffer[offset]) * alphaScale).rounded()))
                let g = min(255, Int((Double(buffer[offset + 1]) * alphaScale).rounded()))
                let b = min(255, Int((Double(buffer[offset + 2]) * alphaScale).rounded()))

                let hi = max(r, g, b)
                let lo = min(r, g, b)
                let chroma = hi - lo
                guard chroma >= minimumChroma, hi >= minimumMaxChannel, lo <= maximumMinChannel else {
                    continue
                }

                let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
                var bucket = buckets[key] ?? Bucket()
                bucket.count += 1
                bucket.chromaSum += chroma
                bucket.sumR += r
                bucket.sumG += g
                bucket.sumB += b
                buckets[key] = bucket
            }

            guard
                let winner = buckets.max(by: { lhs, rhs in
                    if lhs.value.chromaSum != rhs.value.chromaSum {
                        return lhs.value.chromaSum < rhs.value.chromaSum
                    }
                    return lhs.key > rhs.key
                })?.value,
                Double(winner.count) / Double(totalPixels) >= minimumCoverageFraction
            else {
                return nil
            }

            let count = Double(winner.count)
            return RGBColor(
                r: Double(winner.sumR) / count / 255.0,
                g: Double(winner.sumG) / count / 255.0,
                b: Double(winner.sumB) / count / 255.0
            )
        }
    }

    // WCAG 2.1 relative luminance and contrast ratio: https://www.w3.org/TR/WCAG21/#dfn-contrast-ratio
    static func contrastRatio(_ a: RGBColor, _ b: RGBColor) -> Double {
        let l1 = relativeLuminance(of: a)
        let l2 = relativeLuminance(of: b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    static func mix(_ a: RGBColor, _ b: RGBColor, amount: Double) -> RGBColor {
        let t = min(1.0, max(0.0, amount))
        return RGBColor(
            r: a.r * (1.0 - t) + b.r * t,
            g: a.g * (1.0 - t) + b.g * t,
            b: a.b * (1.0 - t) + b.b * t
        )
    }

    static func adjustedForContrast(
        _ base: RGBColor,
        against background: RGBColor,
        toward target: RGBColor,
        minimumContrast: Double
    ) -> RGBColor {
        adjustedForContrast(base, against: [background], toward: target, minimumContrast: minimumContrast)
    }

    static func adjustedForContrast(
        _ base: RGBColor,
        against backgrounds: [RGBColor],
        toward target: RGBColor,
        minimumContrast: Double
    ) -> RGBColor {
        let roundedBase = base.roundedTo8Bit
        let roundedBackgrounds = backgrounds.map(\.roundedTo8Bit)
        if roundedBackgrounds.allSatisfy({ contrastRatio(roundedBase, $0) >= minimumContrast }) {
            return roundedBase
        }
        var low = 0.0
        var high = 1.0
        for _ in 0..<contrastSearchIterations {
            let mid = (low + high) * 0.5
            let candidate = mix(base, target, amount: mid).roundedTo8Bit
            if roundedBackgrounds.allSatisfy({ contrastRatio(candidate, $0) >= minimumContrast }) {
                high = mid
            } else {
                low = mid
            }
        }
        return mix(base, target, amount: high).roundedTo8Bit
    }

    static func deriveBadgeColors(
        accent: RGBColor,
        surface: RGBColor,
        colorScheme: ColorScheme
    ) -> (background: RGBColor, foreground: RGBColor) {
        let isDark = colorScheme == .dark
        let badgeMixAmount = isDark ? darkBadgeMixAmount : lightBadgeMixAmount
        let shiftTarget = isDark ? white : black
        let background = mix(surface.roundedTo8Bit, accent, amount: badgeMixAmount).roundedTo8Bit
        let foreground = adjustedForContrast(
            accent,
            against: background,
            toward: shiftTarget,
            minimumContrast: minimumBadgeContrast
        )
        return (background: background, foreground: foreground)
    }

    static func deriveAccentPalette(
        from baseRGB: RGBColor,
        colorScheme: ColorScheme,
        canvas: RGBColor,
        surface: RGBColor,
        surfaceSecondary: RGBColor,
        reflectionStay: RGBColor
    ) -> BookCoverAccentPalette {
        let isDark = colorScheme == .dark
        let base = isDark ? mix(baseRGB, white, amount: darkBaseWhiteMix) : baseRGB
        let onAccent = isDark ? darkOnAccent : white
        let shiftTarget = isDark ? white : black
        let roundedSurface = surface.roundedTo8Bit
        let neutralBackgrounds = [
            canvas.roundedTo8Bit,
            roundedSurface,
            surfaceSecondary.roundedTo8Bit,
            reflectionStay.roundedTo8Bit,
        ]

        let accent = adjustedForContrast(
            base,
            against: canvas.roundedTo8Bit,
            toward: shiftTarget,
            minimumContrast: minimumAccentContrast
        )
        let accentText = adjustedForContrast(
            accent,
            against: neutralBackgrounds,
            toward: shiftTarget,
            minimumContrast: minimumTextAccentContrast
        )
        let buttonBackground = adjustedForContrast(
            accent,
            against: onAccent,
            toward: shiftTarget,
            minimumContrast: minimumButtonContrast
        )
        let buttonPressed = mix(buttonBackground, shiftTarget, amount: buttonPressedShift).roundedTo8Bit
        let badge = deriveBadgeColors(accent: accent, surface: roundedSurface, colorScheme: colorScheme)
        return BookCoverAccentPalette(
            accent: accent,
            accentText: accentText,
            buttonBackground: buttonBackground,
            buttonPressed: buttonPressed,
            onAccent: onAccent,
            aiBadgeBackground: badge.background,
            aiBadgeForeground: badge.foreground
        )
    }

    static func extractPalette(from image: CGImage, colorScheme: ColorScheme) -> AppPalette? {
        guard let baseRGB = extractBaseRGB(from: image) else {
            return nil
        }
        let basePalette = AppPalette.forColorScheme(colorScheme)
        let canvas = colorScheme == .dark ? AppPalette.darkCanvasRGB : AppPalette.lightCanvasRGB
        let surface = colorScheme == .dark ? AppPalette.darkSurfaceRGB : AppPalette.lightSurfaceRGB
        let surfaceSecondary =
            colorScheme == .dark ? AppPalette.darkSurfaceSecondaryRGB : AppPalette.lightSurfaceSecondaryRGB
        let reflectionStay =
            colorScheme == .dark ? AppPalette.darkReflectionStayRGB : AppPalette.lightReflectionStayRGB
        let accentPalette = deriveAccentPalette(
            from: baseRGB,
            colorScheme: colorScheme,
            canvas: canvas,
            surface: surface,
            surfaceSecondary: surfaceSecondary,
            reflectionStay: reflectionStay
        )
        return basePalette.applyingCoverAccent(accentPalette)
    }

    private static func relativeLuminance(of color: RGBColor) -> Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(color.r) + 0.7152 * linearize(color.g) + 0.0722 * linearize(color.b)
    }
}
