//
//  AppDelegate.swift
//  DashCast
//
//  Classic app lifecycle (no scene manifest): one window, one root controller.
//
import UIKit
import DashCastCore

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private var controller: RootViewController?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // A previous process may have been killed mid-broadcast; start from the
        // persisted settings and an idle state.
        Settings.shared.synchronizeShared()

        let window = UIWindow(frame: UIScreen.main.bounds)
        let controller = RootViewController()
        self.controller = controller
        let navigation = UINavigationController(rootViewController: controller)
        navigation.navigationBar.prefersLargeTitles = false
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        controller?.refreshNetworkState()
    }
}