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
        NSApp.activate()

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
        if let updater = appState?.updater, !updater.isTerminatingForUpdate {
            switch updater.state {
            case .checking:
                updater.cancelCheck()
            case .downloading, .installing:
                updater.cancelDownload()
            case .idle, .upToDate, .available, .failed:
                break
            }
        }
        return .terminateNow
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

            CommandGroup(replacing: .saveItem) {
                Button(closeCommandTitle) {
                    handleCloseCommand()
                }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(appState.updater.isBusy)
            }

            CommandMenu("Навигация") {
                Button("Главная") { appState.handleSidebarDestinationActivated(.home) }
                    .keyboardShortcut("1", modifiers: .command)
                    .disabled(hasModalSheet)
                Button("Подписки") { appState.handleSidebarDestinationActivated(.subscriptions) }
                    .keyboardShortcut("2", modifiers: .command)
                    .disabled(hasModalSheet)
                Button("История") { appState.handleSidebarDestinationActivated(.history) }
                    .keyboardShortcut("3", modifiers: .command)
                    .disabled(hasModalSheet)
                Button("Понравившиеся") { appState.handleSidebarDestinationActivated(.liked) }
                    .keyboardShortcut("4", modifiers: .command)
                    .disabled(hasModalSheet)
                Button("Смотреть позже") { appState.handleSidebarDestinationActivated(.watchLater) }
                    .keyboardShortcut("5", modifiers: .command)
                    .disabled(hasModalSheet)
                Button("Плейлисты") { appState.handleSidebarDestinationActivated(.playlists) }
                    .keyboardShortcut("6", modifiers: .command)
                    .disabled(hasModalSheet)

                Divider()

                Button("Поиск видео") {
                    appState.activateSearch()
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(hasModalSheet)

                Button("Назад") {
                    appState.navigateBack()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(hasModalSheet || !appState.canNavigateBack)

                Divider()

                Button("Закрыть вкладку видео") {
                    appState.closeActiveVideoTab()
                }
                .disabled(hasModalSheet || appState.activeVideoTabID == nil || appState.updater.isBusy)

                Button("Предыдущая вкладка") {
                    appState.selectPreviousTab()
                }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(hasModalSheet || appState.openVideoTabs.isEmpty)

                Button("Следующая вкладка") {
                    appState.selectNextTab()
                }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(hasModalSheet || appState.openVideoTabs.isEmpty)

                Button("Закрыть все вкладки") {
                    appState.closeAllVideoTabs()
                }
                .disabled(hasModalSheet || appState.openVideoTabs.isEmpty)

                Divider()

                Button("Картинка в картинке") {
                    appState.togglePictureInPicture()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(hasModalSheet || (appState.activeVideoTabID == nil && appState.activePlayerTabID == nil && appState.playerEngine.currentVideoId == nil))

                Button("Обновить") {
                    Task { await appState.refreshActiveFeed() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(hasModalSheet)
            }
        }

        Settings {
            SettingsView(appState: appState)
        }
    }

    private var hasModalSheet: Bool {
        appState.auth.isShowingLoginSheet || appState.updater.isShowingSheet
    }

    private var closeCommandTitle: String {
        if appState.activeVideoTabID != nil,
           !appState.auth.isShowingLoginSheet,
           !appState.updater.isShowingSheet {
            return "Закрыть вкладку видео"
        }
        return "Закрыть"
    }

    private func handleCloseCommand() {
        guard !appState.updater.isBusy else { return }
        if appState.activeVideoTabID != nil,
           let keyWindow = NSApp.keyWindow,
           keyWindow === NSApp.mainWindow,
           keyWindow.attachedSheet == nil,
           !appState.auth.isShowingLoginSheet,
           !appState.updater.isShowingSheet {
            appState.closeActiveVideoTab()
        } else {
            NSApp.keyWindow?.performClose(nil)
        }
    }
}
