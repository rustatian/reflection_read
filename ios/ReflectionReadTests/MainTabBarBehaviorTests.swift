import Foundation
import ReflectionReadCore
import SwiftData
import SwiftUI
import Testing
import UIKit
@testable import ReflectionRead

#if DEBUG
    @MainActor
    @Suite(.serialized)
    struct MainTabBarBehaviorTests {
        fileprivate struct RootTabCase: Sendable, CustomTestStringConvertible {
            let name: String
            let tab: AppTab

            var testDescription: String { name }
        }

        fileprivate struct BookDetailTabCase: Sendable, CustomTestStringConvertible {
            let name: String
            let detailTab: BookDetailTab

            var testDescription: String { name }
        }

        nonisolated private static let rootTabCases: [RootTabCase] = [
            RootTabCase(name: "Library tab", tab: .library),
            RootTabCase(name: "Insights tab", tab: .insights),
            RootTabCase(name: "Me tab", tab: .me),
        ]

        nonisolated private static let bookDetailTabCases: [BookDetailTabCase] = [
            BookDetailTabCase(name: "Book detail notes tab", detailTab: .notes),
            BookDetailTabCase(name: "Book detail quotes tab", detailTab: .quotes),
            BookDetailTabCase(name: "Book detail reflection tab", detailTab: .reflection),
        ]

        @Test(arguments: Self.rootTabCases)
        fileprivate func `Root tab minimizes tab bar on scroll down`(testCase: RootTabCase) async throws {
            let hosted = try await Self.mountMainTabShell(initialTab: testCase.tab, libraryRoute: nil)
            defer { hosted.tearDown() }

            let tabBarController = try #require(
                Self.findDescendant(ofType: UITabBarController.self, from: hosted.rootViewController),
                "Expected MainTabShellView to host a UITabBarController"
            )

            #expect(tabBarController.tabBarMinimizeBehavior == .onScrollDown)
            #expect(tabBarController.isTabBarHidden == false)

            let selectedVC = try #require(tabBarController.selectedViewController)
            try await Self.waitUntil {
                Self.findDescendant(ofType: UINavigationController.self, from: selectedVC)?
                    .topViewController?
                    .contentScrollView(for: .bottom) != nil
            }
            let navigationController = try #require(
                Self.findDescendant(ofType: UINavigationController.self, from: selectedVC),
                "Expected \(testCase.name) to host a UINavigationController"
            )
            let rootTopVC = try #require(navigationController.topViewController)
            #expect(
                rootTopVC.contentScrollView(for: .bottom) != nil,
                "Expected \(testCase.name) root view to expose contentScrollView(for: .bottom)"
            )
        }

        @Test(arguments: Self.bookDetailTabCases)
        fileprivate func `Book detail hides tab bar`(testCase: BookDetailTabCase) async throws {
            let route = LibraryRoute.bookDetail(LaunchPreviewMode.sampleGiveAndTakeBookID, testCase.detailTab)
            let hosted = try await Self.mountMainTabShell(initialTab: .library, libraryRoute: route)
            defer { hosted.tearDown() }

            let tabBarController = try #require(
                Self.findDescendant(ofType: UITabBarController.self, from: hosted.rootViewController),
                "Expected MainTabShellView to host a UITabBarController"
            )
            let navigationController = try #require(
                Self.findDescendant(ofType: UINavigationController.self, from: tabBarController),
                "Expected Library tab to host a UINavigationController"
            )

            try await Self.waitUntil {
                navigationController.viewControllers.count >= 2 && tabBarController.isTabBarHidden
            }

            #expect(navigationController.viewControllers.count >= 2)
            #expect(tabBarController.isTabBarHidden == true)
        }

        private struct HostedShell {
            let window: UIWindow
            let previousKeyWindow: UIWindow?
            let rootViewController: UIViewController

            @MainActor
            func tearDown() {
                window.isHidden = true
                window.rootViewController = nil
                previousKeyWindow?.makeKeyAndVisible()
            }
        }

        private static func mountMainTabShell(
            initialTab: AppTab,
            libraryRoute: LibraryRoute?
        ) async throws -> HostedShell {
            let container = try ModelContainerFactory.makeInMemoryContainer()
            LaunchPreviewMode.library.seedPreviewData(into: container)

            let profile = ReaderProfile(
                id: "01950000-0000-7000-8000-000000000001",
                aiConsentAt: .now
            )
            let tokenStore = AppTestTokenStore()
            let authClient = AppMockAuthClient()
            let tokenCoordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: authClient)
            let sessionStore = AuthSessionStore(
                authClient: authClient,
                tokenCoordinator: tokenCoordinator,
                initialState: .signedIn(profile)
            )
            let billingCoordinator = BillingCoordinator.makePreview(isPaywallPresented: false)
            let vaultCoordinator = VaultCoordinator(apiClient: nil, initialState: .needsSetup)

            let rootView = MainTabShellTestHost(
                profile: profile,
                sessionStore: sessionStore,
                billingCoordinator: billingCoordinator,
                vaultCoordinator: vaultCoordinator,
                initialTab: initialTab,
                previewLibraryRoute: libraryRoute
            )
            .modelContainer(container)

            let windowScene = try #require(
                UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first,
                "Expected an active UIWindowScene in the test host"
            )
            let previousKeyWindow = windowScene.keyWindow
            let window = UIWindow(windowScene: windowScene)
            let hostController = UIHostingController(rootView: rootView)
            window.rootViewController = hostController
            window.makeKeyAndVisible()
            window.layoutIfNeeded()

            try await waitUntil {
                findDescendant(ofType: UITabBarController.self, from: hostController) != nil
            }
            window.layoutIfNeeded()

            return HostedShell(
                window: window,
                previousKeyWindow: previousKeyWindow,
                rootViewController: hostController
            )
        }

        private static func waitUntil(
            timeout: Duration = .seconds(3),
            condition: @MainActor () -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while !condition() {
                if clock.now >= deadline {
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        private static func findDescendant<T: UIViewController>(
            ofType type: T.Type,
            from root: UIViewController
        ) -> T? {
            if let match = root as? T {
                return match
            }
            for child in root.children {
                if let match = findDescendant(ofType: type, from: child) {
                    return match
                }
            }
            return nil
        }
    }

    private struct MainTabShellTestHost: View {
        let profile: ReaderProfile
        let sessionStore: AuthSessionStore
        let billingCoordinator: BillingCoordinator
        let vaultCoordinator: VaultCoordinator
        let previewLibraryRoute: LibraryRoute?
        @State private var selectedTab: AppTab
        @State private var themeMode: AppThemeMode = .dark

        init(
            profile: ReaderProfile,
            sessionStore: AuthSessionStore,
            billingCoordinator: BillingCoordinator,
            vaultCoordinator: VaultCoordinator,
            initialTab: AppTab,
            previewLibraryRoute: LibraryRoute?
        ) {
            self.profile = profile
            self.sessionStore = sessionStore
            self.billingCoordinator = billingCoordinator
            self.vaultCoordinator = vaultCoordinator
            self.previewLibraryRoute = previewLibraryRoute
            _selectedTab = State(initialValue: initialTab)
        }

        var body: some View {
            MainTabShellView(
                profile: profile,
                sessionStore: sessionStore,
                billingCoordinator: billingCoordinator,
                vaultCoordinator: vaultCoordinator,
                syncCoordinator: nil,
                selectedTab: $selectedTab,
                themeMode: $themeMode,
                previewLibraryRoute: previewLibraryRoute
            )
        }
    }
#endif
