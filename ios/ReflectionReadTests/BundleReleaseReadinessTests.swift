import Foundation
import ReflectionReadCore
import Testing
import UIKit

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
        CollectedDataTypeCase(name: "Email Address", dataType: "NSPrivacyCollectedDataTypeEmailAddress"),
        CollectedDataTypeCase(name: "Name", dataType: "NSPrivacyCollectedDataTypeName"),
        CollectedDataTypeCase(name: "Audio Data", dataType: "NSPrivacyCollectedDataTypeAudioData"),
        CollectedDataTypeCase(name: "Photos or Videos", dataType: "NSPrivacyCollectedDataTypePhotosorVideos"),
        CollectedDataTypeCase(name: "Other User Content", dataType: "NSPrivacyCollectedDataTypeOtherUserContent"),
        CollectedDataTypeCase(name: "Purchase History", dataType: "NSPrivacyCollectedDataTypePurchaseHistory"),
    ]

    @Test
    func declaresNonExemptEncryptionFalseInInfoPlist() throws {
        let value = try #require(
            Bundle.main.object(forInfoDictionaryKey: "ITSAppUsesNonExemptEncryption") as? Bool
        )
        #expect(value == false)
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
