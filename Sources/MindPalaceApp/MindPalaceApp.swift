import SwiftUI
import AppKit
import UserNotifications

@main
struct MindPalaceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environmentObject(appDelegate.appState)
        } label: {
            Image(nsImage: NSImage.pipe())
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    // @MainActor ensures AppState() (also @MainActor) is created on the main actor.
    let appState = AppState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // Must be set before requestAuthorization so banners fire while app is "active".
        UNUserNotificationCenter.current().delegate = self
        AppStateRef.shared = appState
        Task { @MainActor in
            await appState.startServer()
        }
    }

    // Without this, LSUIElement apps suppress all banners (treated as always-foreground).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
