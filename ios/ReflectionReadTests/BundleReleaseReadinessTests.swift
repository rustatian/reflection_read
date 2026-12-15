import Foundation
import ReflectionReadCore
import SwiftUI
import Testing
import UIKit
@testable import ReflectionRead

struct BundleReleaseReadinessTests {
    private struct PrivacyAPICase: Sendable, CustomTestStringConvertible {
        let name: String
        let category: String
        let expectedReasons: Set<String>

        var testDescription: String { name }
    }

    private struct CollectedDataTypeCase: Sendable, CustomTestStringConvertible {
        let name: String
        let dataType: String

        var testDescription: String { name }
    }

    private static let requiredReasonAPICases: [PrivacyAPICase] = [
        PrivacyAPICase(
            name: "UserDefaults accessed by @AppStorage theme preference",
            category: "NSPrivacyAccessedAPICategoryUserDefaults",
            expectedReasons: ["CA92.1"]
        ),
        PrivacyAPICase(
            name: "FileTimestamp accessed by local audio attribute inspection",
            category: "NSPrivacyAccessedAPICategoryFileTimestamp",
            expectedReasons: ["C617.1"]
        ),
    ]

    private static let collectedDataTypeCases: [CollectedDataTypeCase] = [
        CollectedDataTypeCase(name: "User ID", dataType: "NSPrivacyCollectedDataTypeUserID"),
        CollectedDataTypeCase(name: "Audio Data", dataType: "NSPrivacyCollectedDataTypeAudioData"),
        CollectedDataTypeCase(name: "Photos or Videos", dataType: "NSPrivacyCollectedDataTypePhotosorVideos"),
        CollectedDataTypeCase(name: "Other User Content", dataType: "NSPrivacyCollectedDataTypeOtherUserContent"),
        CollectedDataTypeCase(name: "Purchase History", dataType: "NSPrivacyCollectedDataTypePurchaseHistory"),
    ]

    @Test
    func exportComplianceConfigDeclaresAppleOSOnlyExemption() throws {
        let usesNonExempt = try #require(
            Bundle.main.object(forInfoDictionaryKey: "ITSAppUsesNonExemptEncryption") as? Bool
        )
        let complianceCode = Bundle.main.object(forInfoDictionaryKey: "ITSEncryptionExportComplianceCode") as? String

        // All encryption calls stay inside Apple OS frameworks (CryptoKit, Security, Network, URLSession), so App Store Connect requires no export compliance document upload: https://developer.apple.com/documentation/bundleresources/information-property-list/itsappusesnonexemptencryption
        #expect(usesNonExempt == false)
        #expect(complianceCode == nil)
    }

    @Test
    func configuresPublicRevenueCatAppleKeyAndEntitlementKey() throws {
        let apiKey = try #require(
            Bundle.main.object(forInfoDictionaryKey: "RevenueCatAppleAPIKey") as? String
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let entitlementKey = try #require(
            Bundle.main.object(forInfoDictionaryKey: "RevenueCatEntitlementLookupKey") as? String
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        #expect(apiKey.hasPrefix("appl_"))
        #expect(apiKey.count > "appl_".count)
        #expect(entitlementKey == "reflection_read_pro")
    }

    @Test
    func pointsPrivacyPolicyURLToLiveHTTPSHost() {
        #expect(
            GDPRConsentPolicy.privacyPolicyURL.absoluteString
                == "https://reflection-read-api-isx25dxi2a-ez.a.run.app/privacy"
        )
    }

    @Test
    func bundlesPrivacyManifestWithTrackingDisabled() throws {
        let manifest = try loadPrivacyManifest()
        let tracking = try #require(manifest["NSPrivacyTracking"] as? Bool)
        let domains = try #require(manifest["NSPrivacyTrackingDomains"] as? [String])

        #expect(tracking == false)
        #expect(domains.isEmpty)
    }

    @Test(arguments: Self.requiredReasonAPICases)
    private func privacyManifestDeclaresRequiredReasonAPI(_ testCase: PrivacyAPICase) throws {
        let manifest = try loadPrivacyManifest()
        let apiTypes = try #require(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let entry = try #require(
            apiTypes.first { ($0["NSPrivacyAccessedAPIType"] as? String) == testCase.category }
        )
        let reasons = Set(try #require(entry["NSPrivacyAccessedAPITypeReasons"] as? [String]))

        #expect(testCase.expectedReasons.isSubset(of: reasons))
    }

    @Test(arguments: Self.collectedDataTypeCases)
    private func privacyManifestDeclaresCollectedDataType(_ testCase: CollectedDataTypeCase) throws {
        let manifest = try loadPrivacyManifest()
        let dataTypes = try #require(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let entry = try #require(
            dataTypes.first { ($0["NSPrivacyCollectedDataType"] as? String) == testCase.dataType }
        )
        let linked = try #require(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool)
        let tracking = try #require(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool)
        let purposes = try #require(entry["NSPrivacyCollectedDataTypePurposes"] as? [String])

        #expect(linked == true)
        #expect(tracking == false)
        #expect(purposes.contains("NSPrivacyCollectedDataTypePurposeAppFunctionality"))
    }

    @Test
    func privacyManifestOmitsEmailAndNameInZeroKnowledgeMode() throws {
        let manifest = try loadPrivacyManifest()
        let dataTypes = try #require(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let declared = Set(dataTypes.compactMap { $0["NSPrivacyCollectedDataType"] as? String })

        #expect(declared.contains("NSPrivacyCollectedDataTypeEmailAddress") == false)
        #expect(declared.contains("NSPrivacyCollectedDataTypeName") == false)
    }

    @Test
    func bundlesCompiledPrimaryAppIcon() throws {
        let icons = try #require(Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any])
        let primaryIcon = try #require(icons["CFBundlePrimaryIcon"] as? [String: Any])
        let iconName = try #require(primaryIcon["CFBundleIconName"] as? String)
        let iconFiles = try #require(primaryIcon["CFBundleIconFiles"] as? [String])
        let firstIconFile = try #require(iconFiles.first)

        #expect(iconName == "AppIcon")

        let image = try #require(UIImage(named: firstIconFile, in: .main, compatibleWith: nil))
        #expect(image.size.width > 0)
        #expect(image.size.height > 0)
    }

    private func loadPrivacyManifest(sourceLocation: SourceLocation = #_sourceLocation) throws -> [String: Any] {
        let url = try #require(
            Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
            sourceLocation: sourceLocation
        )
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(plist as? [String: Any], sourceLocation: sourceLocation)
    }
}

struct AppPaletteContrastTests {
    private struct ContrastCase: Sendable, CustomTestStringConvertible {
        let name: String
        let foreground: Color
        let background: Color
        let minimumRatio: Double

        var testDescription: String { name }
    }

    private static let contrastCases: [ContrastCase] = [
        ContrastCase(
            name: "Light destructive button text meets WCAG AA", foreground: AppPalette.light.onDestructive,
            background: AppPalette.light.destructive, minimumRatio: 4.5),
        ContrastCase(
            name: "Dark destructive button text meets WCAG AA", foreground: AppPalette.dark.onDestructive,
            background: AppPalette.dark.destructive, minimumRatio: 4.5),
        ContrastCase(
            name: "Light voice waveform over dock meets WCAG AA", foreground: AppPalette.light.voiceWaveform,
            background: AppPalette.light.reflectionStay, minimumRatio: 4.5),
        ContrastCase(
            name: "Dark voice waveform over dock meets WCAG AA", foreground: AppPalette.dark.voiceWaveform,
            background: AppPalette.dark.reflectionStay, minimumRatio: 4.5),
        ContrastCase(
            name: "Light stuck icon over card meets WCAG AA", foreground: AppPalette.light.reflectionStuckIcon,
            background: AppPalette.light.reflectionStuck, minimumRatio: 4.5),
        ContrastCase(
            name: "Dark stuck icon over card meets WCAG AA", foreground: AppPalette.dark.reflectionStuckIcon,
            background: AppPalette.dark.reflectionStuck, minimumRatio: 4.5),
        ContrastCase(
            name: "Light aha icon over card meets WCAG AA", foreground: AppPalette.light.reflectionAhaIcon,
            background: AppPalette.light.reflectionAha, minimumRatio: 4.5),
        ContrastCase(
            name: "Dark aha icon over card meets WCAG AA", foreground: AppPalette.dark.reflectionAhaIcon,
            background: AppPalette.dark.reflectionAha, minimumRatio: 4.5),
        ContrastCase(
            name: "Light connection icon over card meets WCAG AA",
            foreground: AppPalette.light.reflectionConnectionIcon, background: AppPalette.light.reflectionConnection,
            minimumRatio: 4.5),
        ContrastCase(
            name: "Dark connection icon over card meets WCAG AA", foreground: AppPalette.dark.reflectionConnectionIcon,
            background: AppPalette.dark.reflectionConnection, minimumRatio: 4.5),
    ]

    @Test(arguments: Self.contrastCases)
    private func paletteColorPairMeetsWCAGContrast(_ testCase: ContrastCase) {
        let ratio = Self.wcagContrastRatio(foreground: testCase.foreground, background: testCase.background)
        #expect(ratio >= testCase.minimumRatio)
    }

    // WCAG 2.1 relative luminance and contrast ratio: https://www.w3.org/TR/WCAG21/#dfn-contrast-ratio
    private static func wcagContrastRatio(foreground: Color, background: Color) -> Double {
        let l1 = relativeLuminance(of: foreground)
        let l2 = relativeLuminance(of: background)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private static func relativeLuminance(of color: Color) -> Double {
        let resolved = color.resolve(in: EnvironmentValues())
        func linearize(_ channel: Float) -> Double {
            let value = Double(channel)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(resolved.red) + 0.7152 * linearize(resolved.green) + 0.0722 * linearize(resolved.blue)
    }
}
