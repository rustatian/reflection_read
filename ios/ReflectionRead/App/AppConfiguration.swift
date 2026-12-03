import Foundation
import ReflectionReadCore

struct AppConfiguration: Sendable {
    let endpoint: APIEndpoint
    let googleClientID: String

    #if DEBUG
    let launchPreviewMode: LaunchPreviewMode?
    let launchThemeOverride: AppThemeMode?
    #endif

    static func current(
        bundle: Bundle = .main,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> AppConfiguration {
        let rawEndpoint = (bundle.object(forInfoDictionaryKey: "APIBaseURL") as? String)
            ?? "https://reflection-read-api-isx25dxi2a-ez.a.run.app"
        let endpoint: APIEndpoint
        if let parsed = try? APIEndpoint(urlString: rawEndpoint) {
            endpoint = parsed
        } else {
            #if DEBUG
            assertionFailure("Invalid APIBaseURL in Info.plist: \(rawEndpoint)")
            #endif
            endpoint = APIEndpoint(host: "reflection-read-api-isx25dxi2a-ez.a.run.app", port: 443, usesTLS: true)
        }
        let googleClientID = (bundle.object(forInfoDictionaryKey: "GIDClientID") as? String) ?? ""

        #if DEBUG
        let previewMode = Self.argumentValue(flag: "-ui-preview-mode", in: arguments)
            .flatMap(LaunchPreviewMode.init(rawValue:))
        let themeOverride = Self.argumentValue(flag: "-ui-theme", in: arguments)
            .flatMap(AppThemeMode.init(rawValue:))
        return AppConfiguration(
            endpoint: endpoint,
            googleClientID: googleClientID,
            launchPreviewMode: previewMode,
            launchThemeOverride: themeOverride
        )
        #else
        return AppConfiguration(
            endpoint: endpoint,
            googleClientID: googleClientID
        )
        #endif
    }

    #if DEBUG
    private static func argumentValue(flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else {
            return nil
        }
        return arguments[index + 1]
    }
    #endif
}
