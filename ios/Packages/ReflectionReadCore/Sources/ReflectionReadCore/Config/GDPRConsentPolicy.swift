import Foundation

public enum GDPRConsentPolicy: Sendable {
    public static let currentVersion = "2026-12-v1"
    public static let privacyPolicyURL = URL(string: "https://reflection-read-api-isx25dxi2a-ez.a.run.app/privacy")!
    // Apple Standard EULA satisfies App Store Guideline 3.1.2(c) until a custom terms page is published.
    public static let termsOfUseURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
}
