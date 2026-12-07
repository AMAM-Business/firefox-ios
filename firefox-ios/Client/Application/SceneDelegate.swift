// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/

import UIKit
import CoreSpotlight
import Shared
import UserNotifications
import Common

class SceneDelegate: UIResponder,
                     UIWindowSceneDelegate,
                     FeatureFlaggable {
    var window: UIWindow?
    private var filteredDisplay: FilteredSceneDisplay?

    let profile: Profile = AppContainer.shared.resolve()
    lazy var introScreenManager = IntroScreenManager(prefs: profile.prefs)
    var sessionManager: AppSessionProvider = AppContainer.shared.resolve()
    var downloadQueue: DownloadQueue = AppContainer.shared.resolve()

    var sceneCoordinator: SceneCoordinator?
    var routeBuilder = RouteBuilder()
    lazy var browserDataTransferActivityHandler = BrowserDataTransferActivityHandler()
    var shareTelemetry: ShareTelemetry = AppContainer.shared.resolve()

    private let logger: Logger = DefaultLogger.shared
    private let tabErrorTelemetryHelper = TabErrorTelemetryHelper.shared
    private var isDeeplinkOptimizationRefactorEnabled: Bool {
        return featureFlagsProvider.isEnabled(.deeplinkOptimizationRefactor)
    }

    // MARK: - Connecting / Disconnecting Scenes

    /// Invoked when the app creates OR restores an instance of the UI. This is also where deeplinks are handled
    /// when the app is launched from a cold start. The deeplink URLs are passed in via the `connectionOptions`.
    ///
    /// Use this method to respond to the addition of a new scene, and begin loading data that needs to display.
    /// Take advantage of what's given in `options`.
    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard !AppConstants.isRunningUnitTest else { return }
        logger.log("SceneDelegate: will connect to session", level: .info, category: .lifecycle)

        routeBuilder.configure(
            isPrivate: UserDefaults.standard.bool(
                forKey: PrefsKeys.LastSessionWasPrivate
            ),
            prefs: profile.prefs
        )

        guard let windowScene = scene as? UIWindowScene else { return }
        filteredDisplay = FilteredSceneDisplay(scene: windowScene)
        let sceneCoordinator = SceneCoordinator(scene: scene, introManager: introScreenManager)
        self.sceneCoordinator = sceneCoordinator
        self.window = sceneCoordinator.window
        filteredDisplay?.source = sceneCoordinator.window
        sceneCoordinator.start()
        handle(connectionOptions: connectionOptions, in: scene)
        if !sessionManager.launchSessionProvider.openedFromExternalSource {
            shareTelemetry.cancelOpenURLTimeRecord()
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        filteredDisplay?.suspend()
        filteredDisplay = nil
        let logUUID = sceneCoordinator?.windowUUID.uuidString ?? "<nil>"
        logger.log("SceneDelegate: scene did disconnect. UUID: \(logUUID)", level: .info, category: .lifecycle)
        // Handle clean-up here for closing windows on iPad
        guard let sceneCoordinator = (scene.delegate as? SceneDelegate)?.sceneCoordinator else { return }

        // For now, we explicitly cancel downloads for windows that are closed.
        // On iPhone this will happen during app termination, for iPad it will
        // occur on termination or when a window is disconnected/closed by iPadOS
        downloadQueue.cancelAll(for: sceneCoordinator.windowUUID)

        // Notify WindowManager that window is closing
        (AppContainer.shared.resolve() as WindowManager).windowWillClose(uuid: sceneCoordinator.windowUUID)
        self.sceneCoordinator?.removeAllChildren()
        self.sceneCoordinator = nil

        // The set of open windows changed; only offer the "Combine Windows" Quick Action when 2+ remain.
        MergeWindowsQuickActionController().update()
    }

    // MARK: - Transitioning to Foreground

    /// Invoked when the interface is finished loading for your screen, but before that interface appears on screen.
    ///
    /// Use this method to refresh the contents of your scene's view (especially if it's a restored scene),
    /// or other activities that need to begin.
    func sceneDidBecomeActive(_ scene: UIScene) {
        guard !AppConstants.isRunningUnitTest else { return }
        let logUUID = sceneCoordinator?.windowUUID.uuidString ?? "<nil>"
        logger.log("SceneDelegate: scene did become active. UUID: \(logUUID)", level: .info, category: .lifecycle)

        filteredDisplay?.resume()

        // Resume previously stopped downloads for, and on, THIS scene only.
        if let uuid = sceneCoordinator?.windowUUID {
            downloadQueue.resumeAll(for: uuid)
            AppEventQueue.wait(for: .tabRestoration(uuid)) {
                self.tabErrorTelemetryHelper.validateTabCountForForegroundedScene(uuid)
            }
        }

        // The set of open windows may have changed; only offer the "Combine Windows" Quick Action
        // when 2+ windows are open.
        MergeWindowsQuickActionController().update()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        filteredDisplay?.suspend()
    }

    // MARK: - Transitioning to Background

    /// The scene's running in the background and not visible on screen.
    ///
    /// Use this method to reduce the scene's memory usage, clear claims to resources & dependencies / services.
    /// UIKit takes a snapshot of the scene for the app switcher after this method returns.
    func sceneDidEnterBackground(_ scene: UIScene) {
        let logUUID = sceneCoordinator?.windowUUID.uuidString ?? "<nil>"
        logger.log("SceneDelegate: scene did enter background. UUID: \(logUUID)", level: .info, category: .lifecycle)
        if let uuid = sceneCoordinator?.windowUUID {
            downloadQueue.pauseAll(for: uuid)
            tabErrorTelemetryHelper.recordTabCountForBackgroundedScene(uuid)
        }
    }

    // MARK: - Opening URLs

    /// Asks the delegate to open one or more URLs.
    ///
    /// This method is equivalent to AppDelegate's openURL method. Deeplinks opened while
    /// the app is running are passed in through this delegate method.
    func scene(
        _ scene: UIScene,
        openURLContexts URLContexts: Set<UIOpenURLContext>
    ) {
        guard let url = URLContexts.first?.url else { return }
        handleOpenURL(url)
    }

    // MARK: - Continuing User Activities

    /// Use this method to handle Handoff-related data or other activities.
    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        guard !browserDataTransferActivityHandler.handle(userActivity, in: scene) else { return }
        guard let route = routeBuilder.makeRoute(userActivity: userActivity) else { return }
        handle(route: route)
    }

    // MARK: - Performing Tasks

    /// Use this method to handle a selected shortcut action.
    ///
    /// Invoked when:
    /// - a user activates the application by selecting a shortcut item on the home screen AND
    /// - the window scene is already connected.
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        routeBuilder.configure(
            isPrivate: UserDefaults.standard.bool(
                forKey: PrefsKeys.LastSessionWasPrivate
            ),
            prefs: profile.prefs
        )

        guard let route = routeBuilder.makeRoute(shortcutItem: shortcutItem,
                                                 tabSetting: NewTabAccessors.getNewTabPage(profile.prefs))
        else { return }
        handle(route: route)
    }

    func handleOpenURL(_ url: URL) {
        routeBuilder.configure(
            isPrivate: UserDefaults.standard.bool(
                forKey: PrefsKeys.LastSessionWasPrivate
            ),
            prefs: profile.prefs
        )

        // Before processing the incoming URL, check if it is a widget that is opening a tab via UUID.
        // If so, we want to be sure that we select the tab in the correct iPad window.
        if shouldRerouteIncomingURLToSpecificWindow(url),
           let tabUUID = URLScanner(url: url)?.value(query: "uuid"),
           let targetWindow = (AppContainer.shared.resolve() as WindowManager).windowUUID(forTab: tabUUID),
           targetWindow != sceneCoordinator?.windowUUID {
            DefaultApplicationHelper().open(url, inWindow: targetWindow)
        } else {
            guard let route = routeBuilder.makeRoute(url: url) else { return }
            handle(route: route)
        }
    }

    // MARK: - Misc. Helpers

    private func shouldRerouteIncomingURLToSpecificWindow(_ url: URL) -> Bool {
        return routeBuilder.parseURLHost(url)?.shouldRouteDeeplinkToSpecificIPadWindow ?? false
    }

    private func handle(connectionOptions: UIScene.ConnectionOptions, in scene: UIScene) {
        if let context = connectionOptions.urlContexts.first,
           let route = routeBuilder.makeRoute(url: context.url) {
            handle(route: route)
        }

        let routableActivities = browserDataTransferActivityHandler.routableActivities(
            from: connectionOptions.userActivities,
            in: scene
        )
        if let activity = routableActivities.first,
           let route = routeBuilder.makeRoute(userActivity: activity) {
            handle(route: route)
        }

        if let shortcut = connectionOptions.shortcutItem,
           let route = routeBuilder.makeRoute(shortcutItem: shortcut,
                                              tabSetting: NewTabAccessors.getNewTabPage(profile.prefs)) {
            handle(route: route)
        }

        // Check if our connection options include a user response to a push
        // notification that is for Sent Tabs. If so, route the related tab URLs.
        let sentTabsKey = NotificationSentTabs.sentTabsKey
        if let notification = connectionOptions.notificationResponse?.notification,
           let userInfo = notification.request.content.userInfo[sentTabsKey] as? [[String: Any]] {
            handleConnectionOptionsSentTabs(userInfo)
        }
    }

    private func handleConnectionOptionsSentTabs(_ userInfo: [[String: Any]]) {
        // For Sent Tab data structure, see also:
        // NotificationService.displayNewSentTabNotification()
        for tab in userInfo {
            guard let urlString = tab["url"] as? String,
                  let url = URL(string: urlString),
                  let route = routeBuilder.makeRoute(url: url) else { continue }
            handle(route: route)
        }
    }

    private func handle(route: Route) {
        guard let sceneCoordinator = sceneCoordinator else {
            logger.log("Scene coordinator should exist", level: .fatal, category: .coordinator)
            return
        }

        logger.log("Scene coordinator will handle a route", level: .info, category: .coordinator)
        sessionManager.launchSessionProvider.openedFromExternalSource = true

        // Deeplinks also wait while the VPN reconnects at launch, so they load through the proxy
        let vpnReconnectEvents: [AppEvent] = AppEventQueue.activityIsInProgress(.vpnReconnect) ? [.vpnReconnect] : []

        if isDeeplinkOptimizationRefactorEnabled {
            AppEventQueue.wait(for: [.startupFlowComplete] + vpnReconnectEvents) { [weak self] in
                ensureMainThread {
                    self?.logger.log("Start up flow done, will handle route",
                                     level: .info,
                                     category: .coordinator)
                    sceneCoordinator.findAndHandle(route: route)
                    self?.shareTelemetry.sendOpenDeeplinkTimeRecord()
                }
            }
        } else {
            AppEventQueue.wait(for: [.startupFlowComplete,
                                     .tabRestoration(sceneCoordinator.windowUUID)
                                    ] + vpnReconnectEvents) { [weak self] in
                ensureMainThread {
                    self?.logger.log("Start up flow and restoration done, will handle route",
                                     level: .info,
                                     category: .coordinator)
                    sceneCoordinator.findAndHandle(route: route)
                    self?.shareTelemetry.sendOpenDeeplinkTimeRecord()
                }
            }
        }
    }
}

@MainActor
private final class FilteredSceneDisplay {
    weak var source: UIWindow?
    private let cover: UIWindow
    private let output = UIImageView()
    private var task: Task<Void, Never>?

    init(scene: UIWindowScene) {
        cover = UIWindow(windowScene: scene)
        cover.windowLevel = .init(rawValue: UIWindow.Level.alert.rawValue + 1)
        cover.backgroundColor = .black
        cover.isOpaque = true
        cover.isUserInteractionEnabled = false
        cover.accessibilityElementsHidden = true
        let controller = UIViewController()
        output.backgroundColor = .black
        output.isOpaque = true
        controller.view = output
        cover.rootViewController = controller
        cover.isHidden = false
    }

    func suspend() {
        task?.cancel()
        task = nil
        output.image = nil
    }

    func resume() {
        suspend()
        task = Task { @MainActor [weak self] in
            let filter = SceneFrameFilter()
            await ViewportPersonFilter.shared.warmUp()
            while !Task.isCancelled {
                guard let self else { return }
                await displayFrame(using: filter)
                let delay: UInt64 = ProcessInfo.processInfo.isLowPowerModeEnabled ? 100_000_000 : 16_666_667
                try? await Task.sleep(nanoseconds: delay)
            }
        }
    }

    private func displayFrame(using filter: SceneFrameFilter) async {
        guard let source, !source.bounds.isEmpty, source.windowScene?.activationState == .foregroundActive else {
            output.image = nil
            return
        }
        let bounds = source.bounds
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = min(source.screen.scale, 2048 / max(bounds.width, bounds.height))
        var complete = false
        let captured = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            complete = source.drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        guard complete, let bitmap = captured.cgImage else {
            output.image = nil
            return
        }
        let result = await filter.render(bitmap)
        guard !Task.isCancelled else { return }
        output.image = source.bounds == bounds ? result : nil
    }
}

private actor SceneFrameFilter {
    private var previous: (pixels: CFData, bitmap: CGImage, result: UIImage)?

    func render(_ bitmap: CGImage) async -> UIImage? {
        let pixels = bitmap.dataProvider?.data
        if let previous, let pixels,
           bitmap.width == previous.bitmap.width, bitmap.height == previous.bitmap.height,
           bitmap.bytesPerRow == previous.bitmap.bytesPerRow,
           bitmap.bitsPerComponent == previous.bitmap.bitsPerComponent,
           bitmap.bitmapInfo == previous.bitmap.bitmapInfo,
           bitmap.colorSpace == previous.bitmap.colorSpace,
           CFEqual(pixels, previous.pixels) {
            return previous.result
        }
        previous = nil
        guard !Task.isCancelled, let result = await ViewportPersonFilter.shared.render(bitmap) else { return nil }
        if let pixels {
            previous = (pixels, bitmap, result)
        }
        return result
    }
}
