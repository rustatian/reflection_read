import CoreGraphics
import Foundation
import SwiftUI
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
        let expectedButton: UInt32
        let expectedPressed: UInt32
        let expectedOnAccent: UInt32

        var testDescription: String { "\(name) (\(colorScheme == .dark ? "dark" : "light"))" }
    }

    private struct SkipFilterCase: Sendable, CustomTestStringConvertible {
        let name: String
        let rgba: (UInt8, UInt8, UInt8, UInt8)

        var testDescription: String { name }
    }

    private static let referenceCases: [ReferenceCase] = [
        ReferenceCase(
            name: "Culture Code",
            baseHex: 0x157A79,
            colorScheme: .light,
            expectedAccent: 0x157A79,
            expectedButton: 0x157A79,
            expectedPressed: 0x126666,
            expectedOnAccent: 0xFFFFFF
        ),
        ReferenceCase(
            name: "Culture Code",
            baseHex: 0x157A79,
            colorScheme: .dark,
            expectedAccent: 0x5EA3A3,
            expectedButton: 0x5EA3A3,
            expectedPressed: 0x78B2B2,
            expectedOnAccent: 0x111C17
        ),
        ReferenceCase(
            name: "Give and Take",
            baseHex: 0xF53925,
            colorScheme: .light,
            expectedAccent: 0xF53925,
            expectedButton: 0xD83221,
            expectedPressed: 0xB52A1C,
            expectedOnAccent: 0xFFFFFF
        ),
        ReferenceCase(
            name: "Give and Take",
            baseHex: 0xF53925,
            colorScheme: .dark,
            expectedAccent: 0xF87669,
            expectedButton: 0xF87669,
            expectedPressed: 0xF98C81,
            expectedOnAccent: 0x111C17
        ),
        ReferenceCase(
            name: "Deep Work",
            baseHex: 0x2952C1,
            colorScheme: .light,
            expectedAccent: 0x2952C1,
            expectedButton: 0x2952C1,
            expectedPressed: 0x2245A2,
            expectedOnAccent: 0xFFFFFF
        ),
        ReferenceCase(
            name: "Deep Work",
            baseHex: 0x2952C1,
            colorScheme: .dark,
            expectedAccent: 0x6B88D4,
            expectedButton: 0x6B88D4,
            expectedPressed: 0x839BDB,
            expectedOnAccent: 0x111C17
        ),
    ]

    private static let skipFilterCases: [SkipFilterCase] = [
        SkipFilterCase(name: "transparent border pixel (alpha 159)", rgba: (120, 20, 20, 159)),
        SkipFilterCase(name: "gray pixel (chroma 31)", rgba: (131, 100, 100, 255)),
        SkipFilterCase(name: "dark pixel (max channel 59)", rgba: (59, 10, 10, 255)),
        SkipFilterCase(name: "near-white pixel (min channel 223)", rgba: (255, 223, 223, 255)),
    ]

    @Test func brandLightTokensMatchSpecification() {
        let light = AppPalette.light
        #expect(rgb(from: light.accent).hexString == "#205037")
        #expect(rgb(from: light.buttonBackground).hexString == "#205037")
        #expect(rgb(from: light.buttonPressed).hexString == "#103123")
        #expect(rgb(from: light.onAccent).hexString == "#FFFFFF")
        #expect(rgb(from: light.voiceWaveform).hexString == "#205037")

        let expectedBadgeBg = BookCoverPaletteExtractor.mix(
            AppPalette.lightSurfaceRGB,
            RGBColor(hex: 0x205037),
            amount: 0.12
        )
        #expect(rgb(from: light.aiBadgeBackground).hexString == expectedBadgeBg.hexString)
        #expect(
            BookCoverPaletteExtractor.contrastRatio(
                rgb(from: light.aiBadgeForeground),
                rgb(from: light.aiBadgeBackground)
            ) >= 4.5
        )
    }

    @Test func brandDarkTokensMatchSpecification() {
        let dark = AppPalette.dark
        #expect(rgb(from: dark.accent).hexString == "#FFD089")
        #expect(rgb(from: dark.accentSecondary).hexString == "#E9B46B")
        #expect(rgb(from: dark.buttonBackground).hexString == "#FFD089")
        #expect(rgb(from: dark.buttonPressed).hexString == "#E9B46B")
        #expect(rgb(from: dark.onAccent).hexString == "#111C17")
        #expect(rgb(from: dark.voiceWaveform).hexString == "#FFD089")

        let expectedBadgeBg = BookCoverPaletteExtractor.mix(
            AppPalette.darkSurfaceRGB,
            RGBColor(hex: 0xFFD089),
            amount: 0.18
        )
        #expect(rgb(from: dark.aiBadgeBackground).hexString == expectedBadgeBg.hexString)
        #expect(
            BookCoverPaletteExtractor.contrastRatio(
                rgb(from: dark.aiBadgeForeground),
                rgb(from: dark.aiBadgeBackground)
            ) >= 4.5
        )
    }

    @Test func rgbColorClampsAndFormatsUppercaseHex() {
        let clamped = RGBColor(r: -0.5, g: 1.5, b: 0xAB / 255.0)
        #expect(clamped.r == 0.0)
        #expect(clamped.g == 1.0)
        #expect(clamped.hexString == "#00FFAB")
    }

    @Test(arguments: Self.skipFilterCases)
    private func extractBaseRGBSkipsFilteredPixels(_ testCase: SkipFilterCase) throws {
        let image = try makeTestImage { _ in testCase.rgba }
        #expect(BookCoverPaletteExtractor.extractBaseRGB(from: image) == nil)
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

    @Test func extractBaseRGBUnpremultipliesOpaqueEnoughPixels() throws {
        // Alpha 160 passes minimumAlpha (160). Premultiplied (128, 32, 32) -> (204, 51, 51).
        let image = try makeTestImage { _ in (128, 32, 32, 160) }
        let extracted = try #require(BookCoverPaletteExtractor.extractBaseRGB(from: image))
        #expect(withinOneChannel(extracted, RGBColor(r: 204.0 / 255.0, g: 51.0 / 255.0, b: 51.0 / 255.0)))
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
        let derived = BookCoverPaletteExtractor.deriveAccentPalette(
            from: RGBColor(hex: testCase.baseHex),
            colorScheme: testCase.colorScheme,
            canvas: canvas,
            surface: surface
        )

        #expect(
            withinOneChannel(derived.accent, RGBColor(hex: testCase.expectedAccent)),
            "accent \(derived.accent.hexString) != \(RGBColor(hex: testCase.expectedAccent).hexString)"
        )
        #expect(
            withinOneChannel(derived.buttonBackground, RGBColor(hex: testCase.expectedButton)),
            "button \(derived.buttonBackground.hexString) != \(RGBColor(hex: testCase.expectedButton).hexString)"
        )
        #expect(
            withinOneChannel(derived.buttonPressed, RGBColor(hex: testCase.expectedPressed)),
            "pressed \(derived.buttonPressed.hexString) != \(RGBColor(hex: testCase.expectedPressed).hexString)"
        )
        #expect(derived.onAccent.hexString == RGBColor(hex: testCase.expectedOnAccent).hexString)

        let expectedMixAmount = testCase.colorScheme == .dark ? 0.18 : 0.12
        let expectedBadgeBg = BookCoverPaletteExtractor.mix(surface, derived.accent, amount: expectedMixAmount)
        #expect(derived.aiBadgeBackground.hexString == expectedBadgeBg.hexString)

        #expect(BookCoverPaletteExtractor.contrastRatio(derived.accent, canvas) >= 3.0)
        #expect(BookCoverPaletteExtractor.contrastRatio(derived.buttonBackground, derived.onAccent) >= 4.7)
        #expect(
            BookCoverPaletteExtractor.contrastRatio(derived.aiBadgeForeground, derived.aiBadgeBackground) >= 4.5
        )
        let roundedAccent = try rgbFromHex(derived.accent.hexString)
        let roundedButton = try rgbFromHex(derived.buttonBackground.hexString)
        let roundedOnAccent = try rgbFromHex(derived.onAccent.hexString)
        #expect(BookCoverPaletteExtractor.contrastRatio(roundedAccent, canvas) >= 3.0)
        #expect(BookCoverPaletteExtractor.contrastRatio(roundedButton, roundedOnAccent) >= 4.7)
    }

    @Test func brightYellowCoverDarkensToMeetLightModeContrast() throws {
        let image = try makeTestImage { _ in (255, 230, 0, 255) }
        let palette = try #require(BookCoverPaletteExtractor.extractPalette(from: image, colorScheme: .light))
        let accent = rgb(from: palette.accent)
        let button = rgb(from: palette.buttonBackground)
        let onAccent = rgb(from: palette.onAccent)
        let badgeBg = rgb(from: palette.aiBadgeBackground)
        let badgeFg = rgb(from: palette.aiBadgeForeground)

        #expect(onAccent.hexString == "#FFFFFF")
        #expect(BookCoverPaletteExtractor.contrastRatio(accent, AppPalette.lightCanvasRGB) >= 3.0)
        #expect(BookCoverPaletteExtractor.contrastRatio(button, onAccent) >= 4.7)
        #expect(BookCoverPaletteExtractor.contrastRatio(badgeFg, badgeBg) >= 4.5)
        #expect(accent.hexString != "#FFE600")
    }

    @Test func darkModeBrightensVeryDarkCoverBeyondDarkBase() {
        let baseRGB = RGBColor(hex: 0x3C0000)
        let darkBase = BookCoverPaletteExtractor.mix(baseRGB, RGBColor(hex: 0xFFFFFF), amount: 0.31)
        let derived = BookCoverPaletteExtractor.deriveAccentPalette(
            from: baseRGB,
            colorScheme: .dark,
            canvas: AppPalette.darkCanvasRGB,
            surface: AppPalette.darkSurfaceRGB
        )
        let black = RGBColor(hex: 0x000000)

        #expect(BookCoverPaletteExtractor.contrastRatio(derived.accent, AppPalette.darkCanvasRGB) >= 3.0)
        #expect(BookCoverPaletteExtractor.contrastRatio(derived.buttonBackground, RGBColor(hex: 0x111C17)) >= 4.7)
        #expect(
            BookCoverPaletteExtractor.contrastRatio(derived.buttonBackground, black)
                > BookCoverPaletteExtractor.contrastRatio(darkBase, black)
        )
    }

    @Test func extractBaseRGBResamplesLargerImage() throws {
        let width = 240
        let height = 336
        let image = try makeTestImage(width: width, height: height) { index in
            let row = index / width
            return row < height / 4 ? (250, 250, 250, 255) : (21, 122, 121, 255)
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
        let accent = BookCoverPaletteExtractor.deriveAccentPalette(
            from: RGBColor(hex: 0xF53925),
            colorScheme: colorScheme,
            canvas: canvas,
            surface: surface
        )
        let updated = base.applyingCoverAccent(accent)

        // Replaced tokens
        #expect(updated.accent == accent.accent.color)
        #expect(updated.accentSecondary == accent.accent.color)
        #expect(updated.buttonBackground == accent.buttonBackground.color)
        #expect(updated.buttonPressed == accent.buttonPressed.color)
        #expect(updated.onAccent == accent.onAccent.color)
        #expect(updated.aiBadgeBackground == accent.aiBadgeBackground.color)
        #expect(updated.aiBadgeForeground == accent.aiBadgeForeground.color)
        #expect(updated.voiceWaveform == accent.accent.color)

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
        #expect(updated.reflectionStuck == base.reflectionStuck)
        #expect(updated.reflectionStuckIcon == base.reflectionStuckIcon)
        #expect(updated.reflectionAha == base.reflectionAha)
        #expect(updated.reflectionAhaIcon == base.reflectionAhaIcon)
        #expect(updated.reflectionConnection == base.reflectionConnection)
        #expect(updated.reflectionConnectionIcon == base.reflectionConnectionIcon)
        #expect(updated.reflectionAction == base.reflectionAction)
        #expect(updated.destructive == base.destructive)
        #expect(updated.onDestructive == base.onDestructive)
    }

    @Test func resolvedReturnsOverrideOrBrandPalette() {
        #expect(EnvironmentValues().bookPaletteOverride == nil)
        #expect(AppPalette.resolved(for: .light, override: nil) == .light)
        #expect(AppPalette.resolved(for: .dark, override: nil) == .dark)

        let overrideAccent = BookCoverPaletteExtractor.deriveAccentPalette(
            from: RGBColor(hex: 0x2952C1),
            colorScheme: .light,
            canvas: AppPalette.lightCanvasRGB,
            surface: AppPalette.lightSurfaceRGB
        )
        let custom = AppPalette.light.applyingCoverAccent(overrideAccent)
        #expect(AppPalette.resolved(for: .light, override: custom) == custom)
        #expect(AppPalette.resolved(for: .dark, override: custom) == custom)
    }

    private func makeTestImage(
        width: Int = BookCoverPaletteExtractor.sampleWidth,
        height: Int = BookCoverPaletteExtractor.sampleHeight,
        pixel: (Int) -> (UInt8, UInt8, UInt8, UInt8)
    ) throws -> CGImage {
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
        let provider = try #require(CGDataProvider(data: data as CFData))
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        return try #require(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
    }

    private func rgb(from color: Color) -> RGBColor {
        let resolved = color.resolve(in: EnvironmentValues())
        return RGBColor(r: Double(resolved.red), g: Double(resolved.green), b: Double(resolved.blue))
    }

    private func rgbFromHex(_ hex: String) throws -> RGBColor {
        let stripped = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        let value = try #require(UInt32(stripped, radix: 16))
        return RGBColor(hex: value)
    }

    private func withinOneChannel(_ lhs: RGBColor, _ rhs: RGBColor) -> Bool {
        let lr = Int((lhs.r * 255.0).rounded())
        let lg = Int((lhs.g * 255.0).rounded())
        let lb = Int((lhs.b * 255.0).rounded())
        let rr = Int((rhs.r * 255.0).rounded())
        let rg = Int((rhs.g * 255.0).rounded())
        let rb = Int((rhs.b * 255.0).rounded())
        return abs(lr - rr) <= 1 && abs(lg - rg) <= 1 && abs(lb - rb) <= 1
    }
}
