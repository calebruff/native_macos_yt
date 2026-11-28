import AppKit
import SwiftUI

@MainActor
final class VelaAppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState?.playerEngine.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct VelaApp: App {
    @NSApplicationDelegateAdaptor(VelaAppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup("Vela") {
            RootView(appState: appState)
                .frame(minWidth: 920, minHeight: 620)
                .onAppear {
                    appDelegate.appState = appState
                }
        }
        .defaultSize(width: 1280, height: 820)
        .windowToolbarStyle(.unified)
        .commands {
            CommandMenu("Навигация") {
                Button("Главная") { appState.handleSidebarDestinationActivated(.home) }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Подписки") { appState.handleSidebarDestinationActivated(.subscriptions) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("История") { appState.handleSidebarDestinationActivated(.history) }
                    .keyboardShortcut("3", modifiers: .command)
                Button("Понравившиеся") { appState.handleSidebarDestinationActivated(.liked) }
                    .keyboardShortcut("4", modifiers: .command)
                Button("Смотреть позже") { appState.handleSidebarDestinationActivated(.watchLater) }
                    .keyboardShortcut("5", modifiers: .command)
                Button("Плейлисты") { appState.handleSidebarDestinationActivated(.playlists) }
                    .keyboardShortcut("6", modifiers: .command)

                Divider()

                Button("Поиск видео") {
                    appState.activateSearch()
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("Назад к ленте") {
                    appState.closeWatch()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(appState.navigationPath.isEmpty)

                Button("Обновить ленту") {
                    Task { await appState.refreshActiveFeed() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
    }
}
