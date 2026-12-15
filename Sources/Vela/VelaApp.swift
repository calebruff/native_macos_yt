import AppKit
import Network
import SwiftUI
import VelaState

private final class PathChangeTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSignature: (status: NWPath.Status, interfaces: [String])?

    func recordAndShouldTriggerRecovery(for path: NWPath) -> Bool {
        let signature = (
            status: path.status,
            interfaces: path.availableInterfaces.map(\.name).sorted()
        )
        return lock.withLock {
            defer { lastSignature = signature }
            guard let previous = lastSignature else { return false }
            guard path.status == .satisfied else { return false }
            return previous.status != signature.status || previous.interfaces != signature.interfaces
        }
    }
}

@MainActor
final class VelaAppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    private var wakeObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.vela.network-monitor")

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppUpdateManager.writeUpdateLaunchMarkerIfRequested()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.appState?.handleSystemWakeOrNetworkRecovery()
            }
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.appState?.handleAppDidBecomeActive()
            }
        }

        let monitor = NWPathMonitor()
        let tracker = PathChangeTracker()
        monitor.pathUpdateHandler = { [weak self] path in
            guard tracker.recordAndShouldTriggerRecovery(for: path) else { return }
            Task { @MainActor [weak self] in
                await self?.appState?.handleSystemWakeOrNetworkRecovery()
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
        appState?.playerEngine.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        .terminateNow
    }
}

@main
struct VelaApp: App {
    @NSApplicationDelegateAdaptor(VelaAppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        Window("Vela", id: "main") {
            RootView(appState: appState)
                .frame(minWidth: 920, minHeight: 620)
                .onAppear {
                    appDelegate.appState = appState
                }
        }
        .defaultSize(width: 1280, height: 820)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Проверить обновления…") {
                    appState.checkForUpdates()
                }
                Toggle(
                    "Блокировка рекламы",
                    isOn: Binding(
                        get: { appState.isAdBlockEnabled },
                        set: { appState.setAdBlockEnabled($0) }
                    )
                )
            }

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

                Button("Назад") {
                    appState.navigateBack()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!appState.canNavigateBack)

                Divider()

                Button("Закрыть вкладку видео") {
                    if appState.activeVideoTabID != nil {
                        appState.closeActiveVideoTab()
                    } else {
                        NSApp.keyWindow?.performClose(nil)
                    }
                }
                .keyboardShortcut("w", modifiers: .command)

                Button("Предыдущая вкладка") {
                    appState.selectPreviousTab()
                }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(appState.openVideoTabs.isEmpty)

                Button("Следующая вкладка") {
                    appState.selectNextTab()
                }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(appState.openVideoTabs.isEmpty)

                Button("Закрыть все вкладки") {
                    appState.closeAllVideoTabs()
                }
                .disabled(appState.openVideoTabs.isEmpty)

                Divider()

                Button("Картинка в картинке") {
                    appState.togglePictureInPicture()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(appState.activeVideoTabID == nil && appState.activePlayerTabID == nil && appState.playerEngine.currentVideoId == nil)

                Button("Обновить") {
                    Task { await appState.refreshActiveFeed() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }

        Settings {
            SettingsView(appState: appState)
        }
    }
}
