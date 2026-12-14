// SPDX-License-Identifier: MIT
// Copyright © 2018-2023 WireGuard LLC. All Rights Reserved.

import UIKit

class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?
    var mainVC: MainViewController?
    var isLaunchedForSpecificAction = false

    private static let tunnelDetailActivityType = "com.wireguard.ios.tunnelDetail"
    private static let tunnelNameKey = "tunnelName"

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }

        if !connectionOptions.urlContexts.isEmpty || connectionOptions.shortcutItem != nil {
            isLaunchedForSpecificAction = true
        }

        let window = UIWindow(windowScene: windowScene)
        self.window = window

        let mainVC = MainViewController()
        window.rootViewController = mainVC
        window.makeKeyAndVisible()

        self.mainVC = mainVC

        for urlContext in connectionOptions.urlContexts {
            mainVC.importFromDisposableFile(url: urlContext.url)
        }
        if let shortcutItem = connectionOptions.shortcutItem {
            performShortcutItem(shortcutItem) { _ in }
        }
        if !isLaunchedForSpecificAction,
           let tunnelName = session.stateRestorationActivity?.userInfo?[Self.tunnelNameKey] as? String {
            mainVC.showTunnelDetailForTunnel(named: tunnelName, animated: false, shouldToggleStatus: false)
        }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        mainVC?.refreshTunnelConnectionStatuses()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        guard let allTunnelNames = mainVC?.allTunnelNames() else { return }
        UIApplication.shared.shortcutItems = QuickActionItem.createItems(allTunnelNames: allTunnelNames)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        for urlContext in URLContexts {
            mainVC?.importFromDisposableFile(url: urlContext.url)
        }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        performShortcutItem(shortcutItem, completionHandler: completionHandler)
    }

    func stateRestorationActivity(for scene: UIScene) -> NSUserActivity? {
        guard let tunnelName = mainVC?.tunnelsListVC?.detailDisplayedTunnel?.name else { return nil }
        let activity = NSUserActivity(activityType: Self.tunnelDetailActivityType)
        activity.userInfo = [Self.tunnelNameKey: tunnelName]
        return activity
    }

    private func performShortcutItem(_ shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        guard shortcutItem.type == QuickActionItem.type else {
            completionHandler(false)
            return
        }
        let tunnelName = shortcutItem.localizedTitle
        mainVC?.showTunnelDetailForTunnel(named: tunnelName, animated: false, shouldToggleStatus: true)
        completionHandler(true)
    }
}
