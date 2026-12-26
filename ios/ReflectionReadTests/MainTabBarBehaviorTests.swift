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
        @Test(arguments: [AppTab.library, .insights, .me], [false, true])
        func `Root tab matches tab bar minimization and scroll configuration`(
            tab: AppTab,
            isLocalOnly: Bool
        ) async throws {
            let hosted = try await Self.mountMainTabShell(initialTab: tab, libraryRoute: nil, isLocalOnly: isLocalOnly)
            defer { hosted.tearDown() }

            let tabBarController = try #require(
                Self.findDescendant(ofType: UITabBarController.self, from: hosted.rootViewController),
                "Expected MainTabShellView to host a UITabBarController"
            )

            let expectedIndex =
                switch tab {
                case .library: 0
                case .insights: 1
                case .me: 2
                }
            #expect(tabBarController.selectedIndex == expectedIndex)
            #expect(tabBarController.tabBarMinimizeBehavior == .onScrollDown)
            #expect(tabBarController.isTabBarHidden == false)

            let selectedVC = try #require(tabBarController.selectedViewController)
            let label = isLocalOnly ? "local-only \(tab)" : "\(tab)"
            if !isLocalOnly || tab == .library {
                try await Self.waitUntil(
                    description: "\(label) bottom contentScrollView to register",
                    onRetry: { hosted.window.layoutIfNeeded() }
                ) {
                    Self.findDescendant(ofType: UINavigationController.self, from: selectedVC)?
                        .topViewController?
                        .contentScrollView(for: .bottom) != nil
                }

                let navigationController = try #require(
                    Self.findDescendant(ofType: UINavigationController.self, from: selectedVC),
                    "Expected \(label) to host a UINavigationController"
                )
                let rootTopVC = try #require(navigationController.topViewController)
                let scrollView = try #require(
                    rootTopVC.contentScrollView(for: .bottom),
                    "Expected \(label) root view to expose contentScrollView(for: .bottom)"
                )
                #expect(scrollView.alwaysBounceVertical == true)
                #expect(scrollView.alwaysBounceHorizontal == false)
            } else {
                try await Self.waitUntil(
                    description: "\(label) LocalAccountCheckView to render",
                    onRetry: { hosted.window.layoutIfNeeded() }
                ) {
                    guard selectedVC.isViewLoaded else { return false }
                    return Self.hasRenderedContent(in: selectedVC.view)
                        || Self.findDescendant(ofType: UINavigationController.self, from: selectedVC) != nil
                }
                #expect(Self.findDescendant(ofType: UINavigationController.self, from: selectedVC) == nil)
                #expect(Self.findBottomContentScrollView(from: selectedVC) == nil)
            }
        }

        @Test(arguments: BookDetailTab.allCases)
        func `Book detail hides tab bar and restores it on pop`(detailTab: BookDetailTab) async throws {
            let route = LibraryRoute.bookDetail(LaunchPreviewMode.sampleGiveAndTakeBookID, detailTab)
            let hosted = try await Self.mountMainTabShell(initialTab: .library, libraryRoute: route)
            defer { hosted.tearDown() }

            let tabBarController = try #require(
                Self.findDescendant(ofType: UITabBarController.self, from: hosted.rootViewController),
                "Expected MainTabShellView to host a UITabBarController"
            )
            let selectedVC = try #require(tabBarController.selectedViewController)

            try await Self.waitUntil(
                description: "BookDetailView(\(detailTab)) to push and hide tab bar",
                onRetry: { hosted.window.layoutIfNeeded() }
            ) {
                guard
                    let navigationController = Self.findDescendant(
                        ofType: UINavigationController.self,
                        from: selectedVC
                    )
                else {
                    return false
                }
                return navigationController.viewControllers.count >= 2 && tabBarController.isTabBarHidden
            }

            let navigationController = try #require(
                Self.findDescendant(ofType: UINavigationController.self, from: selectedVC),
                "Expected selected Library tab to host a UINavigationController"
            )
            #expect(navigationController.viewControllers.count >= 2)
            #expect(tabBarController.isTabBarHidden == true)

            navigationController.popToRootViewController(animated: false)
            try await Self.waitUntil(
                description: "popping BookDetailView(\(detailTab)) to restore tab bar",
                onRetry: { hosted.window.layoutIfNeeded() }
            ) {
                navigationController.viewControllers.count == 1 && !tabBarController.isTabBarHidden
            }

            #expect(navigationController.viewControllers.count == 1)
            #expect(tabBarController.isTabBarHidden == false)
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
            libraryRoute: LibraryRoute?,
            isLocalOnly: Bool = false
        ) async throws -> HostedShell {
            let container = try ModelContainerFactory.makeInMemoryContainer()
            LaunchPreviewMode.library.seedPreviewData(into: container)

            let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
            let profile = ReaderProfile(
                id: "01950000-0000-7000-8000-000000000001",
                aiConsentAt: fixedNow
            )

            let sessionStore: AuthSessionStore
            if isLocalOnly {
                let tokenStore = AppTestTokenStore(
                    initialTokens: AuthTokens(
                        accessToken: "jwt-access-valid",
                        refreshToken: "refresh-token-valid-123456",
                        accessTokenExpiresAt: fixedNow.addingTimeInterval(900),
                        userID: profile.id
                    )
                )
                let authClient = AppMockAuthClient(getMeHandler: { _ throws(AuthError) in
                    throw .unavailable("Offline")
                })
                let tokenCoordinator = SessionTokenCoordinator(
                    tokenStore: tokenStore,
                    authClient: authClient,
                    now: { fixedNow }
                )
                sessionStore = AuthSessionStore(authClient: authClient, tokenCoordinator: tokenCoordinator)
                sessionStore.loadLocalProfile = { _ in profile }
                await sessionStore.restoreSession()
                try #require(sessionStore.isLocalOnly == true)
            } else {
                let tokenStore = AppTestTokenStore()
                let authClient = AppMockAuthClient()
                let tokenCoordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: authClient)
                sessionStore = AuthSessionStore(
                    authClient: authClient,
                    tokenCoordinator: tokenCoordinator,
                    initialState: .signedIn(profile)
                )
            }

            let billingCoordinator = BillingCoordinator.makePreview(isPaywallPresented: false)
            let vaultCoordinator = VaultCoordinator(apiClient: nil, initialState: .needsSetup)

            let rootView = MainTabShellView(
                profile: profile,
                sessionStore: sessionStore,
                billingCoordinator: billingCoordinator,
                vaultCoordinator: vaultCoordinator,
                syncCoordinator: nil,
                selectedTab: .constant(initialTab),
                themeMode: .constant(.dark),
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

            let hosted = HostedShell(
                window: window,
                previousKeyWindow: previousKeyWindow,
                rootViewController: hostController
            )
            do {
                try await waitUntil(
                    description: "UITabBarController to mount",
                    onRetry: { window.layoutIfNeeded() }
                ) {
                    findDescendant(ofType: UITabBarController.self, from: hostController) != nil
                }
            } catch {
                hosted.tearDown()
                throw error
            }
            window.layoutIfNeeded()

            return hosted
        }

        private static func waitUntil(
            timeout: Duration = .seconds(5),
            description: String,
            fileID: String = #fileID,
            filePath: String = #filePath,
            line: Int = #line,
            column: Int = #column,
            onRetry: (@MainActor () -> Void)? = nil,
            condition: @MainActor () -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while !condition() {
                if clock.now >= deadline {
                    break
                }
                onRetry?()
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(
                condition(),
                "Timed out after \(timeout) waiting for \(description)",
                sourceLocation: SourceLocation(
                    fileID: fileID,
                    filePath: filePath,
                    line: line,
                    column: column
                )
            )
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

        private static func findBottomContentScrollView(from root: UIViewController) -> UIScrollView? {
            if let scrollView = root.contentScrollView(for: .bottom) {
                return scrollView
            }
            for child in root.children {
                if let scrollView = findBottomContentScrollView(from: child) {
                    return scrollView
                }
            }
            return nil
        }

        private static func hasRenderedContent(in view: UIView) -> Bool {
            guard view.window != nil, !view.bounds.isEmpty else { return false }
            if !view.subviews.isEmpty {
                return true
            }
            let nonEmptySublayers = (view.layer.sublayers ?? []).count { !$0.bounds.isEmpty }
            return nonEmptySublayers > 1
        }
    }
#endif
