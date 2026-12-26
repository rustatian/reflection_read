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

            let expectedIndex =
                switch tab {
                case .library: 0
                case .insights: 1
                case .me: 2
                }
            #expect(hosted.tabBarController.selectedIndex == expectedIndex)
            #expect(hosted.tabBarController.tabBarMinimizeBehavior == .onScrollDown)
            #expect(hosted.tabBarController.isTabBarHidden == false)

            let selectedVC = try #require(hosted.tabBarController.selectedViewController)
            let label = isLocalOnly ? "local-only \(tab)" : "\(tab)"
            if !isLocalOnly || tab == .library {
                let scrollView = try await Self.waitUntil(
                    in: hosted.window,
                    description: "\(label) bottom contentScrollView to register"
                ) {
                    Self.firstDescendant(from: selectedVC) { $0 as? UINavigationController }?
                        .topViewController?
                        .contentScrollView(for: .bottom)
                }
                #expect(scrollView.alwaysBounceVertical == true)
                #expect(scrollView.alwaysBounceHorizontal == false)
            } else {
                try await Self.waitUntil(
                    in: hosted.window,
                    description: "\(label) LocalAccountCheckView to render"
                ) { () -> Void? in
                    guard selectedVC.isViewLoaded else { return nil }
                    let ready =
                        Self.hasRenderedContent(in: selectedVC.view)
                        || Self.firstDescendant(from: selectedVC) { $0 as? UINavigationController } != nil
                    return ready ? () : nil
                }
                #expect(Self.firstDescendant(from: selectedVC) { $0 as? UINavigationController } == nil)
                #expect(Self.firstDescendant(from: selectedVC) { $0.contentScrollView(for: .bottom) } == nil)
            }
        }

        @Test(arguments: BookDetailTab.allCases)
        func `Book detail hides tab bar and restores it on pop`(detailTab: BookDetailTab) async throws {
            let route = LibraryRoute.bookDetail(LaunchPreviewMode.sampleGiveAndTakeBookID, detailTab)
            let hosted = try await Self.mountMainTabShell(initialTab: .library, libraryRoute: route)
            defer { hosted.tearDown() }

            let selectedVC = try #require(hosted.tabBarController.selectedViewController)
            let navigationController = try await Self.waitUntil(
                in: hosted.window,
                description: "BookDetailView(\(detailTab)) to push and hide tab bar"
            ) { () -> UINavigationController? in
                guard
                    let navigationController = Self.firstDescendant(
                        from: selectedVC,
                        matching: { $0 as? UINavigationController }
                    ),
                    navigationController.viewControllers.count >= 2,
                    hosted.tabBarController.isTabBarHidden
                else {
                    return nil
                }
                return navigationController
            }

            navigationController.popToRootViewController(animated: false)
            try await Self.waitUntil(
                in: hosted.window,
                description: "popping BookDetailView(\(detailTab)) to restore tab bar"
            ) { () -> Void? in
                (navigationController.viewControllers.count == 1 && !hosted.tabBarController.isTabBarHidden)
                    ? () : nil
            }
        }

        private struct HostedShell {
            let window: UIWindow
            let previousKeyWindow: UIWindow?
            let tabBarController: UITabBarController

            @MainActor
            func tearDown() {
                Self.tearDown(window: window, restoring: previousKeyWindow)
            }

            @MainActor
            static func tearDown(window: UIWindow, restoring previousKeyWindow: UIWindow?) {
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

            let tabBarController: UITabBarController
            do {
                tabBarController = try await waitUntil(
                    in: window,
                    description: "UITabBarController to mount"
                ) {
                    firstDescendant(from: hostController) { $0 as? UITabBarController }
                }
            } catch {
                HostedShell.tearDown(window: window, restoring: previousKeyWindow)
                throw error
            }
            window.layoutIfNeeded()

            return HostedShell(
                window: window,
                previousKeyWindow: previousKeyWindow,
                tabBarController: tabBarController
            )
        }

        @discardableResult
        private static func waitUntil<T>(
            in window: UIWindow,
            timeout: Duration = .seconds(5),
            description: String,
            fileID: String = #fileID,
            filePath: String = #filePath,
            line: Int = #line,
            column: Int = #column,
            evaluate: @MainActor () -> T?
        ) async throws -> T {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while true {
                if let value = evaluate() {
                    return value
                }
                if clock.now >= deadline {
                    break
                }
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            return try #require(
                evaluate(),
                "Timed out after \(timeout) waiting for \(description)",
                sourceLocation: SourceLocation(
                    fileID: fileID,
                    filePath: filePath,
                    line: line,
                    column: column
                )
            )
        }

        private static func firstDescendant<T>(
            from root: UIViewController,
            matching transform: (UIViewController) -> T?
        ) -> T? {
            if let match = transform(root) {
                return match
            }
            for child in root.children {
                if let match = firstDescendant(from: child, matching: transform) {
                    return match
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
