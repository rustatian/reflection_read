import CoreGraphics
import Foundation
import SwiftUI
import Synchronization
import Testing

@testable import ReflectionRead

private extension RGBColor {
    var hexString: String {
        let red = Int((r * 255.0).rounded())
        let green = Int((g * 255.0).rounded())
        let blue = Int((b * 255.0).rounded())
        return String(format: "#%02X%02X%02X", red, green, blue)
    }
}

struct BookCoverPaletteExtractorTests {
    private struct ReferenceCase: Sendable, CustomTestStringConvertible {
        let name: String
        let baseHex: UInt32
        let colorScheme: ColorScheme
        let expectedAccent: UInt32
        let expectedAccentText: UInt32
        let expectedButton: UInt32
        let expectedPressed: UInt32
        let expectedOnAccent: UInt32
        let expectedBadgeBackground: UInt32
        let expectedBadgeForeground: UInt32

        var testDescription: String { "\(name) (\(colorScheme == .dark ? "dark" : "light"))" }
    }

    private struct FilterCase: Sendable, CustomTestStringConvertible {
        let name: String
        let rgba: (UInt8, UInt8, UInt8, UInt8)
        let expectedHex: String?

        var testDescription: String { name }
    }

    private static let referenceCases: [ReferenceCase] = [
        ReferenceCase(
            name: "Culture Code",
            baseHex: 0x157A79,
            colorScheme: .light,
            expectedAccent: 0x157A79,
            expectedAccentText: 0x157878,
            expectedButton: 0x157A79,
            expectedPressed: 0x126666,
            expectedOnAccent: 0xFFFFFF,
            expectedBadgeBackground: 0xE3EEEC,
            expectedBadgeForeground: 0x157776
        ),
        ReferenceCase(
            name: "Culture Code",
            baseHex: 0x157A79,
            colorScheme: .dark,
            expectedAccent: 0x5EA3A3,
            expectedAccentText: 0x5EA3A3,
            expectedButton: 0x5EA3A3,
            expectedPressed: 0x78B2B2,
            expectedOnAccent: 0x111C17,
            expectedBadgeBackground: 0x253837,
            expectedBadgeForeground: 0x66A7A7
        ),
        // Binary search stops at #D93321 (4.72 contrast vs white) instead of spec example #D83221 (4.77).
        ReferenceCase(
            name: "Give and Take",
            baseHex: 0xF53925,
            colorScheme: .light,
            expectedAccent: 0xF53925,
            expectedAccentText: 0xCB2F1F,
            expectedButton: 0xD93321,
            expectedPressed: 0xB62B1C,
            expectedOnAccent: 0xFFFFFF,
            expectedBadgeBackground: 0xFEE6E2,
            expectedBadgeForeground: 0xC92F1E
        ),
        ReferenceCase(
            name: "Give and Take",
            baseHex: 0xF53925,
            colorScheme: .dark,
            expectedAccent: 0xF87669,
            expectedAccentText: 0xF87669,
            expectedButton: 0xF87669,
            expectedPressed: 0xF98C81,
            expectedOnAccent: 0x111C17,
            expectedBadgeBackground: 0x41302C,
            expectedBadgeForeground: 0xF87669
        ),
        ReferenceCase(
            name: "Deep Work",
            baseHex: 0x2952C1,
            colorScheme: .light,
            expectedAccent: 0x2952C1,
            expectedAccentText: 0x2952C1,
            expectedButton: 0x2952C1,
            expectedPressed: 0x2245A2,
            expectedOnAccent: 0xFFFFFF,
            expectedBadgeBackground: 0xE5E9F5,
            expectedBadgeForeground: 0x2952C1
        ),
        ReferenceCase(
            name: "Deep Work",
            baseHex: 0x2952C1,
            colorScheme: .dark,
            expectedAccent: 0x6B88D4,
            expectedAccentText: 0x708CD5,
            expectedButton: 0x6B88D4,
            expectedPressed: 0x839BDB,
            expectedOnAccent: 0x111C17,
            expectedBadgeBackground: 0x283440,
            expectedBadgeForeground: 0x8099DA
        ),
    ]

    private static let skipFilterCases: [FilterCase] = [
        FilterCase(name: "transparent border pixel (alpha 159)", rgba: (120, 20, 20, 159), expectedHex: nil),
        FilterCase(name: "gray pixel (chroma 31)", rgba: (131, 100, 100, 255), expectedHex: nil),
        FilterCase(name: "dark pixel (max channel 59)", rgba: (59, 10, 10, 255), expectedHex: nil),
        FilterCase(name: "near-white pixel (min channel 223)", rgba: (255, 223, 223, 255), expectedHex: nil),
    ]

    private static let acceptFilterCases: [FilterCase] = [
        FilterCase(name: "minimum chroma (32)", rgba: (132, 100, 100, 255), expectedHex: "#846464"),
        FilterCase(name: "minimum max channel (60)", rgba: (60, 10, 10, 255), expectedHex: "#3C0A0A"),
        FilterCase(name: "maximum min channel (222)", rgba: (255, 222, 222, 255), expectedHex: "#FFDEDE"),
    ]

    @Test func brandLightTokensMatchSpecification() throws {
        let light = AppPalette.light
        #expect(rgb(from: light.accent).hexString == "#205037")
        #expect(rgb(from: light.accentText).hexString == "#205037")
        #expect(rgb(from: light.buttonBackground).hexString == "#205037")
        #expect(rgb(from: light.buttonPressed).hexString == "#103123")
        #expect(rgb(from: light.onAccent).hexString == "#FFFFFF")
        #expect(rgb(from: light.voiceWaveform).hexString == "#205037")
        #expect(rgb(from: light.reflectionStayIcon).hexString == "#205037")
        #expect(rgb(from: light.reflectionActionIcon).hexString == "#205037")
        #expect(rgb(from: light.aiBadgeBackground).hexString == "#E4E9E4")
        #expect(rgb(from: light.aiBadgeForeground).hexString == "#205037")
        try expectRoundedContrast(
            accent: rgb(from: light.accent),
            accentText: rgb(from: light.accentText),
            buttonBackground: rgb(from: light.buttonBackground),
            buttonPressed: rgb(from: light.buttonPressed),
            onAccent: rgb(from: light.onAccent),
            badgeBackground: rgb(from: light.aiBadgeBackground),
            badgeForeground: rgb(from: light.aiBadgeForeground),
            canvas: AppPalette.lightCanvasRGB,
            surface: AppPalette.lightSurfaceRGB,
            surfaceSecondary: AppPalette.lightSurfaceSecondaryRGB,
            reflectionStay: AppPalette.lightReflectionStayRGB
        )
    }

    @Test func brandDarkTokensMatchSpecification() throws {
        let dark = AppPalette.dark
        #expect(rgb(from: dark.accent).hexString == "#FFD089")
        #expect(rgb(from: dark.accentText).hexString == "#FFD089")
        #expect(rgb(from: dark.accentSecondary).hexString == "#E9B46B")
        #expect(rgb(from: dark.buttonBackground).hexString == "#FFD089")
        #expect(rgb(from: dark.buttonPressed).hexString == "#E9B46B")
        #expect(rgb(from: dark.onAccent).hexString == "#111C17")
        #expect(rgb(from: dark.voiceWaveform).hexString == "#FFD089")
        #expect(rgb(from: dark.reflectionStayIcon).hexString == "#FFD089")
        #expect(rgb(from: dark.reflectionActionIcon).hexString == "#FFD089")
        // Green channel: 33 * 0.82 + 208 * 0.18 = 64.5; Swift .rounded() rounds half away from zero to 65 (0x41).
        #expect(rgb(from: dark.aiBadgeBackground).hexString == "#424132")
        #expect(rgb(from: dark.aiBadgeForeground).hexString == "#FFD089")
        try expectRoundedContrast(
            accent: rgb(from: dark.accent),
            accentText: rgb(from: dark.accentText),
            buttonBackground: rgb(from: dark.buttonBackground),
            buttonPressed: rgb(from: dark.buttonPressed),
            onAccent: rgb(from: dark.onAccent),
            badgeBackground: rgb(from: dark.aiBadgeBackground),
            badgeForeground: rgb(from: dark.aiBadgeForeground),
            canvas: AppPalette.darkCanvasRGB,
            surface: AppPalette.darkSurfaceRGB,
            surfaceSecondary: AppPalette.darkSurfaceSecondaryRGB,
            reflectionStay: AppPalette.darkReflectionStayRGB
        )
    }

    @Test func rgbColorClampsAndFormatsUppercaseHex() {
        let clamped = RGBColor(r: -0.5, g: 1.5, b: 0xAB / 255.0)
        #expect(clamped.r == 0.0)
        #expect(clamped.g == 1.0)
        #expect(clamped.hexString == "#00FFAB")
    }

    @Test(arguments: Self.skipFilterCases)
    private func extractBaseRGBSkipsFilteredPixels(_ testCase: FilterCase) throws {
        let image = try makeTestImage { _ in testCase.rgba }
        #expect(BookCoverPaletteExtractor.extractBaseRGB(from: image) == nil)
    }

    @Test(arguments: Self.acceptFilterCases)
    private func extractBaseRGBAcceptsBoundaryFilterPixels(_ testCase: FilterCase) throws {
        let image = try makeTestImage { _ in testCase.rgba }
        let extracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: image))
        #expect(extracted.hexString == testCase.expectedHex)
    }

    @Test func extractBaseRGBReturnsNilBelowMinimumCoverage() throws {
        // 0.8% of 8,960 pixels is 71.68, so 71 pixels must return nil.
        let image = try makeTestImage { index in
            index < 71 ? (245, 57, 37, 255) : (240, 240, 240, 255)
        }
        #expect(BookCoverPaletteExtractor.extractBaseRGB(from: image) == nil)
    }

    @Test func extractBaseRGBSucceedsAtMinimumCoverageThreshold() throws {
        // 72 / 8,960 = 0.0080357... >= 0.008.
        let image = try makeTestImage { index in
            index < 72 ? (245, 57, 37, 255) : (240, 240, 240, 255)
        }
        let extracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: image))
        #expect(extracted.hexString == "#F53925")
    }

    @Test func extractBaseRGBAveragesSimilarColorsInSameBucket() throws {
        // Both shades map to 5-bit bucket (30, 7, 4); combined count 72 reaches minimum coverage.
        let image = try makeTestImage { index in
            if index < 36 {
                return (240, 56, 32, 255)
            }
            if index < 72 {
                return (246, 58, 36, 255)
            }
            return (240, 240, 240, 255)
        }
        let extracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: image))
        #expect(extracted.hexString == "#F33922")
    }

    @Test func extractBaseRGBUnpremultipliesOpaqueEnoughPixels() throws {
        // Alpha 160 passes minimumAlpha (160). Premultiplied (128, 32, 32) -> (204, 51, 51).
        let exactImage = try makeTestImage { _ in (128, 32, 32, 160) }
        let exactExtracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: exactImage))
        #expect(exactExtracted.hexString == "#CC3333")

        // Fractional unpremultiply (129, 33, 33, 160) -> (205.59, 52.59, 52.59) -> rounded (206, 53, 53).
        let fractionalImage = try makeTestImage { _ in (129, 33, 33, 160) }
        let fractionalExtracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: fractionalImage))
        #expect(fractionalExtracted.hexString == "#CE3535")
    }

    @Test func extractBaseRGBHandlesNonSRGBAndAlternativePixelLayouts() throws {
        // Display P3 (200, 50, 50) converts to about sRGB (0.855, 0.093, 0.157); raw bytes are (0.784, 0.196, 0.196).
        let p3Space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let p3Image = try makeTestImage(colorSpace: p3Space) { _ in (200, 50, 50, 255) }
        let p3Extracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: p3Image))
        #expect(p3Extracted.r > 0.83 && p3Extracted.r < 0.88)
        #expect(p3Extracted.g > 0.06 && p3Extracted.g < 0.13)
        #expect(p3Extracted.b > 0.12 && p3Extracted.b < 0.18)

        let grayImage = try makeGrayscaleImage(level: 128)
        #expect(BookCoverPaletteExtractor.extractBaseRGB(from: grayImage) == nil)

        let straightInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        let straightImage = try makeTestImage(bitmapInfo: straightInfo) { _ in (204, 51, 51, 160) }
        let straightExtracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: straightImage))
        #expect(straightExtracted.hexString == "#CC3333")

        let bgraLittleInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        let bgraLittleImage = try makeTestImage(bitmapInfo: bgraLittleInfo) { _ in (51, 102, 204, 255) }
        let bgraExtracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: bgraLittleImage))
        #expect(bgraExtracted.hexString == "#CC6633")
    }

    @Test func extractBaseRGBHandlesOneByOneAndAllZeroAlphaImages() throws {
        let singlePixel = try makeTestImage(width: 1, height: 1) { _ in (21, 122, 121, 255) }
        let singleExtracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: singlePixel))
        #expect(singleExtracted.hexString == "#157A79")

        let transparent = try makeTestImage { _ in (255, 0, 0, 0) }
        #expect(BookCoverPaletteExtractor.extractBaseRGB(from: transparent) == nil)
    }

    @Test func adjustedForContrastTerminatesForUnachievableTarget() {
        let white = RGBColor(hex: 0xFFFFFF)
        let result = BookCoverPaletteExtractor.adjustedForContrast(
            white,
            against: white,
            toward: white,
            minimumContrast: 4.5
        )
        #expect(result.r.isFinite && result.g.isFinite && result.b.isFinite)
        #expect(result.hexString == "#FFFFFF")
    }

    @Test func extractBaseRGBPicksHighestChromaSumBucket() throws {
        // 100 pixels of high chroma (255, 0, 0) -> chromaSum 25,500 beats
        // 200 pixels of low chroma (140, 100, 100) -> chromaSum 8,000.
        let image = try makeTestImage { index in
            if index < 100 {
                return (255, 0, 0, 255)
            }
            if index < 300 {
                return (140, 100, 100, 255)
            }
            return (250, 250, 250, 255)
        }
        let extracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: image))
        #expect(extracted.hexString == "#FF0000")
    }

    @Test func extractBaseRGBBreaksChromaSumTieBySmallerBucketKey() throws {
        // Pure green (0, 255, 0) has key (0<<10)|(31<<5)|0 = 992;
        // pure blue (0, 0, 255) has key 31. Both have chroma 255 and count 200.
        let image = try makeTestImage { index in
            if index < 200 {
                return (0, 255, 0, 255)
            }
            if index < 400 {
                return (0, 0, 255, 255)
            }
            return (255, 255, 255, 255)
        }
        let extracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: image))
        #expect(extracted.hexString == "#0000FF")
    }

    @Test(arguments: Self.referenceCases)
    private func deriveAccentPaletteMatchesPage15Reference(_ testCase: ReferenceCase) throws {
        let canvas = testCase.colorScheme == .dark ? AppPalette.darkCanvasRGB : AppPalette.lightCanvasRGB
        let surface = testCase.colorScheme == .dark ? AppPalette.darkSurfaceRGB : AppPalette.lightSurfaceRGB
        let surfaceSecondary =
            testCase.colorScheme == .dark ? AppPalette.darkSurfaceSecondaryRGB : AppPalette.lightSurfaceSecondaryRGB
        let reflectionStay =
            testCase.colorScheme == .dark ? AppPalette.darkReflectionStayRGB : AppPalette.lightReflectionStayRGB
        let derived = BookCoverPaletteExtractor.deriveAccentPalette(
            from: RGBColor(hex: testCase.baseHex),
            colorScheme: testCase.colorScheme,
            canvas: canvas,
            surface: surface,
            surfaceSecondary: surfaceSecondary,
            reflectionStay: reflectionStay
        )

        #expect(derived.accent.hexString == RGBColor(hex: testCase.expectedAccent).hexString)
        #expect(derived.accentText.hexString == RGBColor(hex: testCase.expectedAccentText).hexString)
        #expect(derived.buttonBackground.hexString == RGBColor(hex: testCase.expectedButton).hexString)
        #expect(derived.buttonPressed.hexString == RGBColor(hex: testCase.expectedPressed).hexString)
        #expect(derived.onAccent.hexString == RGBColor(hex: testCase.expectedOnAccent).hexString)
        #expect(derived.aiBadgeBackground.hexString == RGBColor(hex: testCase.expectedBadgeBackground).hexString)
        #expect(derived.aiBadgeForeground.hexString == RGBColor(hex: testCase.expectedBadgeForeground).hexString)

        try expectRoundedContrast(
            accent: derived.accent,
            accentText: derived.accentText,
            buttonBackground: derived.buttonBackground,
            buttonPressed: derived.buttonPressed,
            onAccent: derived.onAccent,
            badgeBackground: derived.aiBadgeBackground,
            badgeForeground: derived.aiBadgeForeground,
            canvas: canvas,
            surface: surface,
            surfaceSecondary: surfaceSecondary,
            reflectionStay: reflectionStay
        )
    }

    @Test func brightYellowCoverDarkensToMeetLightModeContrast() throws {
        let image = try makeTestImage { _ in (255, 230, 0, 255) }
        let palette = try #require(BookCoverPaletteExtractor.extractPalette(from: image, colorScheme: .light))
        let accent = rgb(from: palette.accent)
        let accentText = rgb(from: palette.accentText)
        let onAccent = rgb(from: palette.onAccent)

        #expect(onAccent.hexString == "#FFFFFF")
        #expect(accent.hexString == "#A09000")
        #expect(accentText.hexString == "#796C00")
        try expectRoundedContrast(
            accent: accent,
            accentText: accentText,
            buttonBackground: rgb(from: palette.buttonBackground),
            buttonPressed: rgb(from: palette.buttonPressed),
            onAccent: onAccent,
            badgeBackground: rgb(from: palette.aiBadgeBackground),
            badgeForeground: rgb(from: palette.aiBadgeForeground),
            canvas: AppPalette.lightCanvasRGB,
            surface: AppPalette.lightSurfaceRGB,
            surfaceSecondary: AppPalette.lightSurfaceSecondaryRGB,
            reflectionStay: AppPalette.lightReflectionStayRGB
        )
    }

    @Test func darkModeBrightensVeryDarkCoverBeyondDarkBase() throws {
        let baseRGB = RGBColor(hex: 0x3C0000)
        let darkBase = BookCoverPaletteExtractor.mix(baseRGB, RGBColor(hex: 0xFFFFFF), amount: 0.31)
        let derived = BookCoverPaletteExtractor.deriveAccentPalette(
            from: baseRGB,
            colorScheme: .dark,
            canvas: AppPalette.darkCanvasRGB,
            surface: AppPalette.darkSurfaceRGB,
            surfaceSecondary: AppPalette.darkSurfaceSecondaryRGB,
            reflectionStay: AppPalette.darkReflectionStayRGB
        )
        let black = RGBColor(hex: 0x000000)

        #expect(derived.onAccent.hexString == "#111C17")
        try expectRoundedContrast(
            accent: derived.accent,
            accentText: derived.accentText,
            buttonBackground: derived.buttonBackground,
            buttonPressed: derived.buttonPressed,
            onAccent: derived.onAccent,
            badgeBackground: derived.aiBadgeBackground,
            badgeForeground: derived.aiBadgeForeground,
            canvas: AppPalette.darkCanvasRGB,
            surface: AppPalette.darkSurfaceRGB,
            surfaceSecondary: AppPalette.darkSurfaceSecondaryRGB,
            reflectionStay: AppPalette.darkReflectionStayRGB
        )
        #expect(
            BookCoverPaletteExtractor.contrastRatio(derived.buttonBackground, black)
                > BookCoverPaletteExtractor.contrastRatio(darkBase, black)
        )

        let purpleDerived = BookCoverPaletteExtractor.deriveAccentPalette(
            from: RGBColor(hex: 0x400060),
            colorScheme: .dark,
            canvas: AppPalette.darkCanvasRGB,
            surface: AppPalette.darkSurfaceRGB,
            surfaceSecondary: AppPalette.darkSurfaceSecondaryRGB,
            reflectionStay: AppPalette.darkReflectionStayRGB
        )
        try expectRoundedContrast(
            accent: purpleDerived.accent,
            accentText: purpleDerived.accentText,
            buttonBackground: purpleDerived.buttonBackground,
            buttonPressed: purpleDerived.buttonPressed,
            onAccent: purpleDerived.onAccent,
            badgeBackground: purpleDerived.aiBadgeBackground,
            badgeForeground: purpleDerived.aiBadgeForeground,
            canvas: AppPalette.darkCanvasRGB,
            surface: AppPalette.darkSurfaceRGB,
            surfaceSecondary: AppPalette.darkSurfaceSecondaryRGB,
            reflectionStay: AppPalette.darkReflectionStayRGB
        )
    }

    @Test func extractPaletteSupportsColorfulDarkModeCover() throws {
        let image = try makeTestImage { _ in (21, 122, 121, 255) }
        let palette = try #require(BookCoverPaletteExtractor.extractPalette(from: image, colorScheme: .dark))
        #expect(rgb(from: palette.accent).hexString == "#5EA3A3")
        #expect(rgb(from: palette.aiBadgeBackground).hexString == "#253837")
        #expect(rgb(from: palette.aiBadgeForeground).hexString == "#66A7A7")
        try expectRoundedContrast(
            accent: rgb(from: palette.accent),
            accentText: rgb(from: palette.accentText),
            buttonBackground: rgb(from: palette.buttonBackground),
            buttonPressed: rgb(from: palette.buttonPressed),
            onAccent: rgb(from: palette.onAccent),
            badgeBackground: rgb(from: palette.aiBadgeBackground),
            badgeForeground: rgb(from: palette.aiBadgeForeground),
            canvas: AppPalette.darkCanvasRGB,
            surface: AppPalette.darkSurfaceRGB,
            surfaceSecondary: AppPalette.darkSurfaceSecondaryRGB,
            reflectionStay: AppPalette.darkReflectionStayRGB
        )
    }

    @Test func extractBaseRGBResamplesLargerImage() throws {
        let width = 240
        let height = 336
        let third = height / 3
        let image = try makeTestImage(width: width, height: height) { index in
            let row = index / width
            return (row >= third && row < third * 2) ? (21, 122, 121, 255) : (250, 250, 250, 255)
        }
        let extracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: image))
        #expect(extracted.hexString == "#157A79")
    }

    @Test func extractPaletteReturnsNilForGrayscaleCover() throws {
        let image = try makeTestImage { _ in (128, 128, 128, 255) }
        #expect(BookCoverPaletteExtractor.extractPalette(from: image, colorScheme: .light) == nil)
        #expect(BookCoverPaletteExtractor.extractPalette(from: image, colorScheme: .dark) == nil)
    }

    @Test(arguments: [ColorScheme.light, ColorScheme.dark])
    func applyingCoverAccentPreservesNeutralAndCategoryTokens(_ colorScheme: ColorScheme) {
        let base = AppPalette.forColorScheme(colorScheme)
        let canvas = colorScheme == .dark ? AppPalette.darkCanvasRGB : AppPalette.lightCanvasRGB
        let surface = colorScheme == .dark ? AppPalette.darkSurfaceRGB : AppPalette.lightSurfaceRGB
        let surfaceSecondary =
            colorScheme == .dark ? AppPalette.darkSurfaceSecondaryRGB : AppPalette.lightSurfaceSecondaryRGB
        let reflectionStay =
            colorScheme == .dark ? AppPalette.darkReflectionStayRGB : AppPalette.lightReflectionStayRGB
        let accent = BookCoverPaletteExtractor.deriveAccentPalette(
            from: RGBColor(hex: 0xF53925),
            colorScheme: colorScheme,
            canvas: canvas,
            surface: surface,
            surfaceSecondary: surfaceSecondary,
            reflectionStay: reflectionStay
        )
        let updated = base.applyingCoverAccent(accent)

        // Replaced tokens
        #expect(updated.accent == accent.accent.color)
        #expect(updated.accentText == accent.accentText.color)
        #expect(updated.accentSecondary == accent.accent.color)
        #expect(updated.buttonBackground == accent.buttonBackground.color)
        #expect(updated.buttonPressed == accent.buttonPressed.color)
        #expect(updated.onAccent == accent.onAccent.color)
        #expect(updated.aiBadgeBackground == accent.aiBadgeBackground.color)
        #expect(updated.aiBadgeForeground == accent.aiBadgeForeground.color)
        #expect(updated.voiceWaveform == accent.accentText.color)

        // Preserved neutral and category tokens
        #expect(updated.canvas == base.canvas)
        #expect(updated.surface == base.surface)
        #expect(updated.surfaceSecondary == base.surfaceSecondary)
        #expect(updated.border == base.border)
        #expect(updated.textPrimary == base.textPrimary)
        #expect(updated.textSecondary == base.textSecondary)
        #expect(updated.chipBackground == base.chipBackground)
        #expect(updated.chipForeground == base.chipForeground)
        #expect(updated.reflectionStay == base.reflectionStay)
        #expect(updated.reflectionStayIcon == base.reflectionStayIcon)
        #expect(updated.reflectionStuck == base.reflectionStuck)
        #expect(updated.reflectionStuckIcon == base.reflectionStuckIcon)
        #expect(updated.reflectionAha == base.reflectionAha)
        #expect(updated.reflectionAhaIcon == base.reflectionAhaIcon)
        #expect(updated.reflectionConnection == base.reflectionConnection)
        #expect(updated.reflectionConnectionIcon == base.reflectionConnectionIcon)
        #expect(updated.reflectionAction == base.reflectionAction)
        #expect(updated.reflectionActionIcon == base.reflectionActionIcon)
        #expect(updated.destructive == base.destructive)
        #expect(updated.onDestructive == base.onDestructive)
    }

    @Test func resolvedReturnsOverrideOrBrandPaletteAndLogicScopesBySchemeAndRequest() throws {
        #expect(EnvironmentValues().bookPaletteOverride == nil)
        #expect(AppPalette.resolved(for: .light, override: nil) == .light)
        #expect(AppPalette.resolved(for: .dark, override: nil) == .dark)

        let remoteURL = try #require(URL(string: "https://covers.example.com/book.jpg"))
        let otherRemoteURL = try #require(URL(string: "https://covers.example.com/other.jpg"))
        let source = LoadedCoverSource.remote(url: remoteURL)
        let localSource = LoadedCoverSource.local(path: "/tmp/book.jpg")
        let overrideAccent = BookCoverPaletteExtractor.deriveAccentPalette(
            from: RGBColor(hex: 0x2952C1),
            colorScheme: .light,
            canvas: AppPalette.lightCanvasRGB,
            surface: AppPalette.lightSurfaceRGB,
            surfaceSecondary: AppPalette.lightSurfaceSecondaryRGB,
            reflectionStay: AppPalette.lightReflectionStayRGB
        )
        let customLight = AppPalette.light.applyingCoverAccent(overrideAccent)
        let resolvedLight = ResolvedCoverPaletteState(
            bookID: "book-1",
            source: source,
            coverVersionKey: "remote:https://covers.example.com/book.jpg",
            colorScheme: .light,
            entry: .resolved(customLight)
        )
        let fallbackState = ResolvedCoverPaletteState(
            bookID: "book-1",
            source: source,
            coverVersionKey: "remote:https://covers.example.com/book.jpg",
            colorScheme: .light,
            entry: .fallbackToBrand
        )

        #expect(AppPalette.resolved(for: .light, override: customLight) == customLight)
        #expect(
            BookCoverPaletteLogic.paletteOverride(
                from: resolvedLight,
                bookID: "book-1",
                source: source,
                colorScheme: .light
            ) == customLight
        )
        #expect(
            BookCoverPaletteLogic.paletteOverride(
                from: resolvedLight,
                bookID: "book-1",
                source: source,
                colorScheme: .dark
            ) == nil
        )
        #expect(
            BookCoverPaletteLogic.paletteOverride(
                from: resolvedLight,
                bookID: "other-book",
                source: source,
                colorScheme: .light
            ) == nil
        )
        #expect(
            BookCoverPaletteLogic.paletteOverride(
                from: resolvedLight,
                bookID: "book-1",
                source: localSource,
                colorScheme: .light
            ) == nil
        )
        #expect(
            BookCoverPaletteLogic.paletteOverride(
                from: resolvedLight,
                bookID: "book-1",
                source: nil,
                colorScheme: .light
            ) == nil
        )
        #expect(
            BookCoverPaletteLogic.paletteOverride(
                from: fallbackState,
                bookID: "book-1",
                source: source,
                colorScheme: .light
            ) == nil
        )

        let request = BookCoverRequest(localPath: "", encryptedBlobID: "   ", remoteURL: remoteURL)
        let equivalentRequest = BookCoverRequest(localPath: nil, encryptedBlobID: nil, remoteURL: remoteURL)
        #expect(request == equivalentRequest)
        let loaded = LoadedBookCover(
            bookID: "book-1",
            request: request,
            source: source,
            image: UIImage(),
            loadedVersionKey: "remote:https://covers.example.com/book.jpg",
            loadedGeneration: nil
        )
        #expect(BookCoverPaletteLogic.activeCover(loaded, bookID: "book-1", request: equivalentRequest) != nil)
        #expect(
            BookCoverPaletteLogic.activeCover(
                loaded,
                bookID: "book-1",
                request: BookCoverRequest(localPath: nil, encryptedBlobID: nil, remoteURL: otherRemoteURL)
            ) == nil
        )
        #expect(
            BookCoverPaletteLogic.activeCover(
                loaded,
                bookID: "book-1",
                request: BookCoverRequest(localPath: "/tmp/new.jpg", encryptedBlobID: nil, remoteURL: remoteURL)
            ) == nil
        )
        #expect(
            BookCoverPaletteLogic.activeCover(
                loaded,
                bookID: "book-1",
                request: BookCoverRequest(localPath: nil, encryptedBlobID: "blob-new", remoteURL: remoteURL)
            ) == nil
        )
        #expect(BookCoverPaletteLogic.activeCover(loaded, bookID: "book-2", request: request) == nil)
    }

    @Test func paletteLogicHandlesCacheHitsMissingFilesStaleInputsAndGenerationDrop() async throws {
        let cache = BookCoverPaletteCache()
        let image = try makeTestImage { _ in (21, 122, 121, 255) }
        let remoteURL = try #require(URL(string: "https://covers.example.com/cover.jpg"))
        let missingLocalPath = "/tmp/definitely-missing-cover-\(UUID().uuidString).jpg"

        #expect(
            await BookCoverPaletteLogic.resolvePalette(
                bookID: "b1",
                source: .inline,
                cgImage: image,
                colorScheme: .light,
                cache: cache
            ) == .unavailable
        )
        #expect(
            await BookCoverPaletteLogic.resolvePalette(
                bookID: "b1",
                source: .none,
                cgImage: image,
                colorScheme: .light,
                cache: cache
            ) == .unavailable
        )
        #expect(cache.entry(bookID: "b1", coverVersionKey: "inline", colorScheme: .light) == nil)
        #expect(cache.entry(bookID: "b1", coverVersionKey: "none", colorScheme: .light) == nil)

        // Missing local and blank-blob encrypted sources return .unavailable without calling extract.
        let missingExtractCalls = Mutex(0)
        #expect(
            await BookCoverPaletteLogic.resolvePalette(
                bookID: "missing",
                source: .local(path: missingLocalPath),
                cgImage: image,
                colorScheme: .light,
                cache: cache,
                extract: { _, _ in
                    missingExtractCalls.withLock { $0 += 1 }
                    return AppPalette.light
                }
            ) == .unavailable
        )
        #expect(
            await BookCoverPaletteLogic.resolvePalette(
                bookID: "missing-blob",
                source: .encryptedBlob(blobID: "   ", localPath: missingLocalPath),
                cgImage: image,
                colorScheme: .light,
                cache: cache,
                extract: { _, _ in
                    missingExtractCalls.withLock { $0 += 1 }
                    return AppPalette.light
                }
            ) == .unavailable
        )
        #expect(
            await BookCoverPaletteLogic.resolvePalette(
                bookID: "empty-local-nil",
                source: .local(path: ""),
                cgImage: image,
                colorScheme: .light,
                cache: cache,
                loadedVersionKey: nil,
                extract: { _, _ in
                    missingExtractCalls.withLock { $0 += 1 }
                    return AppPalette.light
                }
            ) == .unavailable
        )
        #expect(
            await BookCoverPaletteLogic.resolvePalette(
                bookID: "empty-local-none",
                source: .local(path: ""),
                cgImage: image,
                colorScheme: .light,
                cache: cache,
                loadedVersionKey: "none",
                extract: { _, _ in
                    missingExtractCalls.withLock { $0 += 1 }
                    return AppPalette.light
                }
            ) == .unavailable
        )
        #expect(
            await BookCoverPaletteLogic.resolvePalette(
                bookID: "empty-blob-none",
                source: .encryptedBlob(blobID: "   ", localPath: ""),
                cgImage: image,
                colorScheme: .light,
                cache: cache,
                loadedVersionKey: "none",
                extract: { _, _ in
                    missingExtractCalls.withLock { $0 += 1 }
                    return AppPalette.light
                }
            ) == .unavailable
        )
        #expect(
            await BookCoverPaletteLogic.resolvePalette(
                bookID: "missing-stamped-blob",
                source: .encryptedBlob(blobID: "blob-missing", localPath: missingLocalPath),
                cgImage: image,
                colorScheme: .light,
                cache: cache,
                loadedVersionKey: "blob:blob-missing",
                extract: { _, _ in
                    missingExtractCalls.withLock { $0 += 1 }
                    return AppPalette.light
                }
            ) == .unavailable
        )
        #expect(missingExtractCalls.withLock { $0 } == 0)

        // Cache miss stores .resolved(palette) and subsequent cache hit reuses it with cgImage == nil.
        let resolvedOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "cached",
            source: .remote(url: remoteURL),
            cgImage: image,
            colorScheme: .light,
            cache: cache,
            extract: { _, _ in AppPalette.light }
        )
        guard case let .resolved(resolvedState) = resolvedOutcome else {
            Issue.record("Expected resolved palette outcome, got \(resolvedOutcome)")
            return
        }
        #expect(resolvedState.entry == .resolved(AppPalette.light))
        #expect(
            cache.entry(
                bookID: "cached",
                coverVersionKey: "remote:https://covers.example.com/cover.jpg",
                colorScheme: .light
            ) == .resolved(AppPalette.light)
        )

        let cacheHitExtractCalls = Mutex(0)
        let cacheHitOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "cached",
            source: .remote(url: remoteURL),
            cgImage: nil,
            colorScheme: .light,
            cache: cache,
            extract: { _, _ in
                cacheHitExtractCalls.withLock { $0 += 1 }
                return AppPalette.dark
            }
        )
        #expect(cacheHitOutcome == .resolved(resolvedState))
        #expect(cacheHitExtractCalls.withLock { $0 } == 0)

        // Fallback to brand entry returns nil override.
        let fallbackOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "mono",
            source: .remote(url: remoteURL),
            cgImage: image,
            colorScheme: .light,
            cache: cache,
            extract: { _, _ in nil }
        )
        guard case let .resolved(fallbackState) = fallbackOutcome else {
            Issue.record("Expected fallback resolved outcome, got \(fallbackOutcome)")
            return
        }
        #expect(fallbackState.entry == .fallbackToBrand)
        #expect(
            BookCoverPaletteLogic.paletteOverride(
                from: fallbackState,
                bookID: "mono",
                source: .remote(url: remoteURL),
                colorScheme: .light
            ) == nil
        )

        // Mismatched loadedVersionKey or expectedGeneration returns .staleCoverNeedsReload without extracting or caching.
        let staleExtractCalls = Mutex(0)
        let staleVersionOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "stale-ver",
            source: .remote(url: remoteURL),
            cgImage: image,
            colorScheme: .light,
            cache: cache,
            loadedVersionKey: "remote:https://covers.example.com/different.jpg",
            extract: { _, _ in
                staleExtractCalls.withLock { $0 += 1 }
                return AppPalette.light
            }
        )
        #expect(staleVersionOutcome == .staleCoverNeedsReload)
        #expect(
            cache.entry(
                bookID: "stale-ver",
                coverVersionKey: "remote:https://covers.example.com/cover.jpg",
                colorScheme: .light
            ) == nil
        )

        let preToken = cache.generationToken(forBookID: "stale-gen")
        cache.invalidate(bookID: "stale-gen")
        let staleGenOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "stale-gen",
            source: .remote(url: remoteURL),
            cgImage: image,
            colorScheme: .light,
            cache: cache,
            expectedGeneration: preToken,
            extract: { _, _ in
                staleExtractCalls.withLock { $0 += 1 }
                return AppPalette.light
            }
        )
        #expect(staleGenOutcome == .staleCoverNeedsReload)
        #expect(
            cache.entry(
                bookID: "stale-gen",
                coverVersionKey: "remote:https://covers.example.com/cover.jpg",
                colorScheme: .light
            ) == nil
        )
        #expect(staleExtractCalls.withLock { $0 } == 0)

        // Cover existing local file with nil loadedVersionKey, non-blank encryptedBlob overwrite, and mid-extract overwrite.
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "palette-logic-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appending(path: "cover.jpg")
        try Data("cover-v1".utf8).write(to: fileURL)

        let localSource = LoadedCoverSource.local(path: fileURL.path)
        let localV1Key = BookCoverPaletteCache.coverVersionKey(
            for: localSource,
            fileStamp: BookCoverPaletteCache.localFileStamp(forPath: fileURL.path)
        )
        let nilLocalOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "local-nil-key",
            source: localSource,
            cgImage: image,
            colorScheme: .light,
            cache: cache,
            loadedVersionKey: nil,
            extract: { _, _ in
                staleExtractCalls.withLock { $0 += 1 }
                return AppPalette.light
            }
        )
        #expect(nilLocalOutcome == .staleCoverNeedsReload)
        #expect(cache.entry(bookID: "local-nil-key", coverVersionKey: localV1Key, colorScheme: .light) == nil)

        let blobSource = LoadedCoverSource.encryptedBlob(blobID: "blob-1", localPath: fileURL.path)
        let blobV1Key = BookCoverPaletteCache.coverVersionKey(
            for: blobSource,
            fileStamp: BookCoverPaletteCache.localFileStamp(forPath: fileURL.path)
        )
        try Data("cover-v2-longer".utf8).write(to: fileURL)
        let blobV2Key = BookCoverPaletteCache.coverVersionKey(
            for: blobSource,
            fileStamp: BookCoverPaletteCache.localFileStamp(forPath: fileURL.path)
        )
        #expect(blobV2Key != blobV1Key)
        let blobOverwriteOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "blob-overwrite",
            source: blobSource,
            cgImage: image,
            colorScheme: .light,
            cache: cache,
            loadedVersionKey: blobV1Key,
            extract: { _, _ in
                staleExtractCalls.withLock { $0 += 1 }
                return AppPalette.light
            }
        )
        #expect(blobOverwriteOutcome == .staleCoverNeedsReload)
        #expect(cache.entry(bookID: "blob-overwrite", coverVersionKey: blobV2Key, colorScheme: .light) == nil)
        #expect(staleExtractCalls.withLock { $0 } == 0)

        let localV2Key = BookCoverPaletteCache.coverVersionKey(
            for: localSource,
            fileStamp: BookCoverPaletteCache.localFileStamp(forPath: fileURL.path)
        )
        let midExtractOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "local-mid-extract",
            source: localSource,
            cgImage: image,
            colorScheme: .light,
            cache: cache,
            loadedVersionKey: localV2Key,
            extract: { _, _ in
                try? Data("cover-v3-even-longer".utf8).write(to: fileURL)
                return AppPalette.light
            }
        )
        let localV3Key = BookCoverPaletteCache.coverVersionKey(
            for: localSource,
            fileStamp: BookCoverPaletteCache.localFileStamp(forPath: fileURL.path)
        )
        #expect(localV3Key != localV2Key)
        #expect(midExtractOutcome == .staleCoverNeedsReload)
        #expect(cache.entry(bookID: "local-mid-extract", coverVersionKey: localV2Key, colorScheme: .light) == nil)
        #expect(cache.entry(bookID: "local-mid-extract", coverVersionKey: localV3Key, colorScheme: .light) == nil)

        // Generation change during extraction drops the stale write and returns .staleCoverNeedsReload.
        let staleOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "stale",
            source: .remote(url: remoteURL),
            cgImage: image,
            colorScheme: .dark,
            cache: cache,
            extract: { _, _ in
                cache.invalidate(bookID: "stale")
                return AppPalette.dark
            }
        )
        #expect(staleOutcome == .staleCoverNeedsReload)
        #expect(
            cache.entry(
                bookID: "stale",
                coverVersionKey: "remote:https://covers.example.com/cover.jpg",
                colorScheme: .dark
            ) == nil
        )
    }

    @Test func resolvePaletteReturnsUnavailableWhenLocalFileDeletedDuringExtract() async throws {
        let cache = BookCoverPaletteCache()
        let image = try makeTestImage { _ in (21, 122, 121, 255) }
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "palette-delete-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appending(path: "cover.jpg")
        try Data("cover-v1".utf8).write(to: fileURL)
        let localSource = LoadedCoverSource.local(path: fileURL.path)
        let localV1Key = BookCoverPaletteCache.coverVersionKey(
            for: localSource,
            fileStamp: BookCoverPaletteCache.localFileStamp(forPath: fileURL.path)
        )

        let outcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "deleted-mid-extract",
            source: localSource,
            cgImage: image,
            colorScheme: .light,
            cache: cache,
            loadedVersionKey: localV1Key,
            extract: { _, _ in
                try? FileManager.default.removeItem(at: fileURL)
                return AppPalette.light
            }
        )

        #expect(outcome == .unavailable)
        #expect(cache.entry(bookID: "deleted-mid-extract", coverVersionKey: localV1Key, colorScheme: .light) == nil)
    }

    @Test func resolvePaletteReturnsUnavailableOnCacheMissWithNilCGImage() async throws {
        let cache = BookCoverPaletteCache()
        let remoteURL = try #require(URL(string: "https://covers.example.com/nil-image.jpg"))
        let extractCalls = Mutex(0)

        let outcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "nil-miss",
            source: .remote(url: remoteURL),
            cgImage: nil,
            colorScheme: .light,
            cache: cache,
            extract: { _, _ in
                extractCalls.withLock { $0 += 1 }
                return AppPalette.light
            }
        )

        #expect(outcome == .unavailable)
        #expect(extractCalls.withLock { $0 } == 0)
        #expect(
            cache.entry(
                bookID: "nil-miss",
                coverVersionKey: "remote:https://covers.example.com/nil-image.jpg",
                colorScheme: .light
            ) == nil
        )
    }

    @Test func resolvePaletteReturnsUnavailableWhenTaskIsCancelled() async throws {
        let cache = BookCoverPaletteCache()
        let image = try makeTestImage { _ in (21, 122, 121, 255) }
        let remoteURL = try #require(URL(string: "https://covers.example.com/cancelled.jpg"))
        let remoteKey = "remote:https://covers.example.com/cancelled.jpg"
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "palette-cancel-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appending(path: "cover.jpg")
        try Data("cover-cancel".utf8).write(to: fileURL)
        let localSource = LoadedCoverSource.local(path: fileURL.path)
        let localKey = BookCoverPaletteCache.coverVersionKey(
            for: localSource,
            fileStamp: BookCoverPaletteCache.localFileStamp(forPath: fileURL.path)
        )

        let preCancelExtractCalls = Mutex(0)
        // Mismatched loadedVersionKey ensures early Task.isCancelled guards win before returning .staleCoverNeedsReload.
        let preCancelledRemoteTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await BookCoverPaletteLogic.resolvePalette(
                bookID: "pre-cancel-remote",
                source: .remote(url: remoteURL),
                cgImage: image,
                colorScheme: .light,
                cache: cache,
                loadedVersionKey: "remote:https://covers.example.com/mismatch.jpg",
                extract: { _, _ in
                    preCancelExtractCalls.withLock { $0 += 1 }
                    return AppPalette.light
                }
            )
        }
        #expect(await preCancelledRemoteTask.value == .unavailable)
        #expect(cache.entry(bookID: "pre-cancel-remote", coverVersionKey: remoteKey, colorScheme: .light) == nil)

        let preCancelledLocalTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await BookCoverPaletteLogic.resolvePalette(
                bookID: "pre-cancel-local",
                source: localSource,
                cgImage: image,
                colorScheme: .light,
                cache: cache,
                loadedVersionKey: "local:mismatch",
                extract: { _, _ in
                    preCancelExtractCalls.withLock { $0 += 1 }
                    return AppPalette.light
                }
            )
        }
        #expect(await preCancelledLocalTask.value == .unavailable)
        #expect(preCancelExtractCalls.withLock { $0 } == 0)
        #expect(cache.entry(bookID: "pre-cancel-local", coverVersionKey: localKey, colorScheme: .light) == nil)

        let midExtractCalls = Mutex(0)
        let midCancelTask = Task {
            await BookCoverPaletteLogic.resolvePalette(
                bookID: "mid-cancel",
                source: .remote(url: remoteURL),
                cgImage: image,
                colorScheme: .light,
                cache: cache,
                extract: { _, _ in
                    midExtractCalls.withLock { $0 += 1 }
                    withUnsafeCurrentTask { $0?.cancel() }
                    return AppPalette.light
                }
            )
        }
        #expect(await midCancelTask.value == .unavailable)
        #expect(midExtractCalls.withLock { $0 } == 1)
        #expect(cache.entry(bookID: "mid-cancel", coverVersionKey: remoteKey, colorScheme: .light) == nil)
    }

    @Test func paletteTaskKeyTracksVersionGenerationAndBookIDMismatch() throws {
        let remoteURL = try #require(URL(string: "https://covers.example.com/task-key.jpg"))
        let request = BookCoverRequest(localPath: nil, encryptedBlobID: nil, remoteURL: remoteURL)
        let source = LoadedCoverSource.remote(url: remoteURL)
        let image = UIImage()
        let tokenA = BookCoverPaletteCache.GenerationToken(wipe: 0, book: 1)
        let tokenB = BookCoverPaletteCache.GenerationToken(wipe: 0, book: 2)
        let tokenWiped = BookCoverPaletteCache.GenerationToken(wipe: 1, book: 1)

        func makeCover(
            bookID: String = "book-1",
            versionKey: String? = "v1",
            generation: BookCoverPaletteCache.GenerationToken? = tokenA
        ) -> LoadedBookCover {
            LoadedBookCover(
                bookID: bookID,
                request: request,
                source: source,
                image: image,
                loadedVersionKey: versionKey,
                loadedGeneration: generation
            )
        }

        let baseKey = try #require(
            BookCoverPaletteLogic.taskKey(bookID: "book-1", loadedCover: makeCover(), colorScheme: .light)
        )
        let changedVersionKey = try #require(
            BookCoverPaletteLogic.taskKey(
                bookID: "book-1",
                loadedCover: makeCover(versionKey: "v2"),
                colorScheme: .light
            )
        )
        let changedBookGenKey = try #require(
            BookCoverPaletteLogic.taskKey(
                bookID: "book-1",
                loadedCover: makeCover(generation: tokenB),
                colorScheme: .light
            )
        )
        let changedWipeGenKey = try #require(
            BookCoverPaletteLogic.taskKey(
                bookID: "book-1",
                loadedCover: makeCover(generation: tokenWiped),
                colorScheme: .light
            )
        )
        let nilGenKey = try #require(
            BookCoverPaletteLogic.taskKey(
                bookID: "book-1",
                loadedCover: makeCover(generation: nil),
                colorScheme: .light
            )
        )

        #expect(baseKey != changedVersionKey)
        #expect(baseKey != changedBookGenKey)
        #expect(baseKey != changedWipeGenKey)
        #expect(baseKey != nilGenKey)
        #expect(
            BookCoverPaletteLogic.taskKey(
                bookID: "book-1",
                loadedCover: makeCover(bookID: "book-2"),
                colorScheme: .light
            ) == nil
        )
        #expect(
            BookCoverPaletteLogic.taskKey(bookID: "book-1", loadedCover: nil, colorScheme: .light) == nil
        )
    }

    private func expectRoundedContrast(
        accent: RGBColor,
        accentText: RGBColor,
        buttonBackground: RGBColor,
        buttonPressed: RGBColor,
        onAccent: RGBColor,
        badgeBackground: RGBColor,
        badgeForeground: RGBColor,
        canvas: RGBColor,
        surface: RGBColor,
        surfaceSecondary: RGBColor,
        reflectionStay: RGBColor,
        fileID: String = #fileID,
        filePath: String = #filePath,
        line: Int = #line,
        column: Int = #column
    ) throws {
        let sourceLocation = SourceLocation(fileID: fileID, filePath: filePath, line: line, column: column)
        let roundedCanvas = try rgbFromHex(canvas.roundedTo8Bit.hexString, sourceLocation: sourceLocation)
        let roundedSurface = try rgbFromHex(surface.roundedTo8Bit.hexString, sourceLocation: sourceLocation)
        let roundedSurfaceSecondary = try rgbFromHex(
            surfaceSecondary.roundedTo8Bit.hexString,
            sourceLocation: sourceLocation
        )
        let roundedReflectionStay = try rgbFromHex(
            reflectionStay.roundedTo8Bit.hexString,
            sourceLocation: sourceLocation
        )
        let roundedAccent = try rgbFromHex(accent.hexString, sourceLocation: sourceLocation)
        let roundedAccentText = try rgbFromHex(accentText.hexString, sourceLocation: sourceLocation)
        let roundedButton = try rgbFromHex(buttonBackground.hexString, sourceLocation: sourceLocation)
        let roundedPressed = try rgbFromHex(buttonPressed.hexString, sourceLocation: sourceLocation)
        let roundedOnAccent = try rgbFromHex(onAccent.hexString, sourceLocation: sourceLocation)
        let roundedBadgeBg = try rgbFromHex(badgeBackground.hexString, sourceLocation: sourceLocation)
        let roundedBadgeFg = try rgbFromHex(badgeForeground.hexString, sourceLocation: sourceLocation)

        #expect(
            BookCoverPaletteExtractor.contrastRatio(roundedAccent, roundedCanvas) >= 3.0,
            sourceLocation: sourceLocation
        )
        #expect(
            BookCoverPaletteExtractor.contrastRatio(roundedAccentText, roundedCanvas) >= 4.5,
            sourceLocation: sourceLocation
        )
        #expect(
            BookCoverPaletteExtractor.contrastRatio(roundedAccentText, roundedSurface) >= 4.5,
            sourceLocation: sourceLocation
        )
        #expect(
            BookCoverPaletteExtractor.contrastRatio(roundedAccentText, roundedSurfaceSecondary) >= 4.5,
            sourceLocation: sourceLocation
        )
        #expect(
            BookCoverPaletteExtractor.contrastRatio(roundedAccentText, roundedReflectionStay) >= 4.5,
            sourceLocation: sourceLocation
        )
        #expect(
            BookCoverPaletteExtractor.contrastRatio(roundedButton, roundedOnAccent) >= 4.7,
            sourceLocation: sourceLocation
        )
        #expect(
            BookCoverPaletteExtractor.contrastRatio(roundedPressed, roundedOnAccent) >= 4.7,
            sourceLocation: sourceLocation
        )
        #expect(
            BookCoverPaletteExtractor.contrastRatio(roundedBadgeFg, roundedBadgeBg) >= 4.5,
            sourceLocation: sourceLocation
        )
    }

    private func makeTestImage(
        width: Int = BookCoverPaletteExtractor.sampleWidth,
        height: Int = BookCoverPaletteExtractor.sampleHeight,
        colorSpace: CGColorSpace? = nil,
        bitmapInfo: CGBitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ),
        fileID: String = #fileID,
        filePath: String = #filePath,
        line: Int = #line,
        column: Int = #column,
        pixel: (Int) -> (UInt8, UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        let sourceLocation = SourceLocation(fileID: fileID, filePath: filePath, line: line, column: column)
        let count = width * height
        var bytes = [UInt8](repeating: 0, count: count * 4)
        for index in 0..<count {
            let (r, g, b, a) = pixel(index)
            let offset = index * 4
            bytes[offset] = r
            bytes[offset + 1] = g
            bytes[offset + 2] = b
            bytes[offset + 3] = a
        }

        let data = Data(bytes)
        let provider = try #require(CGDataProvider(data: data as CFData), sourceLocation: sourceLocation)
        let resolvedSpace = try #require(
            colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB), sourceLocation: sourceLocation)
        return try #require(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: resolvedSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ),
            sourceLocation: sourceLocation
        )
    }

    private func makeGrayscaleImage(
        level: UInt8,
        fileID: String = #fileID,
        filePath: String = #filePath,
        line: Int = #line,
        column: Int = #column
    ) throws -> CGImage {
        let sourceLocation = SourceLocation(fileID: fileID, filePath: filePath, line: line, column: column)
        let width = BookCoverPaletteExtractor.sampleWidth
        let height = BookCoverPaletteExtractor.sampleHeight
        let data = Data(repeating: level, count: width * height)
        let provider = try #require(CGDataProvider(data: data as CFData), sourceLocation: sourceLocation)
        let space = try #require(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2), sourceLocation: sourceLocation)
        return try #require(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: width,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ),
            sourceLocation: sourceLocation
        )
    }

    private func rgb(from color: Color) -> RGBColor {
        let resolved = color.resolve(in: EnvironmentValues())
        return RGBColor(r: Double(resolved.red), g: Double(resolved.green), b: Double(resolved.blue))
    }

    private func rgbFromHex(_ hex: String, sourceLocation: SourceLocation) throws -> RGBColor {
        let stripped = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        let value = try #require(UInt32(stripped, radix: 16), sourceLocation: sourceLocation)
        return RGBColor(hex: value)
    }
}
