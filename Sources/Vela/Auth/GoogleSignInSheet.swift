import AppKit
import SwiftUI
import VelaCore
import VelaState
import WebKit

enum GoogleAuthSheetMode: Equatable, Sendable {
    case signIn
    case switchAccount
}

struct GoogleSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    let authManager: any AuthSessionProviding
    let mode: GoogleAuthSheetMode
    let onAuthenticated: @MainActor () -> Void

    @State private var isLoadingPage = true
    @State private var isFinishingAuth = false
    @State private var initialNamespace: String?
    @State private var pageErrorMessage: String?
    @State private var authFeedbackMessage: String?
    @State private var reloadTrigger = UUID()
    @State private var verifyTask: Task<Void, Never>?

    init(
        authManager: any AuthSessionProviding,
        mode: GoogleAuthSheetMode = .signIn,
        onAuthenticated: @escaping @MainActor () -> Void
    ) {
        self.authManager = authManager
        self.mode = mode
        self.onAuthenticated = onAuthenticated
        self._initialNamespace = State(
            initialValue: mode == .switchAccount ? authManager.credentials.cacheNamespace : nil
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("Отмена") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                VStack(spacing: 2) {
                    Text(mode == .switchAccount ? "Смена аккаунта Google" : "Вход в аккаунт Google")
                        .font(.headline)
                    Text(
                        mode == .switchAccount
                            ? "Выберите другой аккаунт или войдите в новый"
                            : "Войдите, чтобы загрузить ленту, подписки и плейлисты"
                    )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if isLoadingPage || isFinishingAuth {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("Готово") {
                        startVerifyAndComplete(manualConfirmation: true)
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            if let error = pageErrorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Повторить") {
                        pageErrorMessage = nil
                        authFeedbackMessage = nil
                        isLoadingPage = true
                        reloadTrigger = UUID()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.45))

                Divider()
            } else if let feedback = authFeedbackMessage {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.secondary)
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.35))

                Divider()
            }

            GoogleLoginWebView(
                mode: mode,
                reloadTrigger: reloadTrigger,
                isLoading: $isLoadingPage,
                errorMessage: $pageErrorMessage,
                onPotentialLoginRedirect: {
                    startVerifyAndComplete(manualConfirmation: false)
                }
            )
        }
        .frame(width: 520, height: 680)
        .onDisappear {
            verifyTask?.cancel()
            verifyTask = nil
        }
    }

    private func startVerifyAndComplete(manualConfirmation: Bool) {
        guard !isFinishingAuth else { return }
        verifyTask?.cancel()
        verifyTask = Task { @MainActor in
            await verifyAndComplete(manualConfirmation: manualConfirmation)
        }
    }

    private func verifyAndComplete(manualConfirmation: Bool) async {
        guard !isFinishingAuth, !Task.isCancelled else { return }
        isFinishingAuth = true
        if manualConfirmation {
            authFeedbackMessage = nil
        }
        defer {
            isFinishingAuth = false
            verifyTask = nil
        }

        await authManager.restoreSession()
        guard !Task.isCancelled else { return }

        let completed: Bool
        switch mode {
        case .signIn:
            completed = authManager.isAuthenticated
        case .switchAccount:
            completed = authManager.isAuthenticated
                && authManager.credentials.cacheNamespace != initialNamespace
        }

        if completed {
            authFeedbackMessage = nil
            onAuthenticated()
            dismiss()
        } else if manualConfirmation {
            if !authManager.isAuthenticated {
                authFeedbackMessage = "Вход ещё не завершён. Завершите авторизацию в окне ниже и нажмите «Готово»."
            } else {
                authFeedbackMessage = "Текущий аккаунт не изменился. Выберите другой аккаунт в списке ниже."
            }
        }
    }
}

private struct GoogleLoginWebView: NSViewRepresentable {
    let mode: GoogleAuthSheetMode
    let reloadTrigger: UUID
    @Binding var isLoading: Bool
    @Binding var errorMessage: String?
    let onPotentialLoginRedirect: @MainActor () -> Void

    private static let loginURL = URL(
        string: "https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https%3A%2F%2Fwww.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26app%3Ddesktop%26next%3Dhttps%253A%252F%252Fwww.youtube.com%252F"
    )!
    private static let accountChooserURL = URL(
        string: "https://accounts.google.com/AccountChooser?service=youtube&passive=false&continue=https%3A%2F%2Fwww.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26app%3Ddesktop%26next%3Dhttps%253A%252F%252Fwww.youtube.com%252F"
    )!
    private static let safariUserAgent = BrowserUserAgent.safariUserAgent()

    private var initialURL: URL {
        switch mode {
        case .signIn:
            return Self.loginURL
        case .switchAccount:
            return Self.accountChooserURL
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            reloadTrigger: reloadTrigger,
            isLoading: $isLoading,
            errorMessage: $errorMessage,
            onPotentialLoginRedirect: onPotentialLoginRedirect
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = Self.safariUserAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: initialURL))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onPotentialLoginRedirect = onPotentialLoginRedirect
        if context.coordinator.lastReloadTrigger != reloadTrigger {
            context.coordinator.lastReloadTrigger = reloadTrigger
            if let currentURL = nsView.url,
               let scheme = currentURL.scheme?.lowercased(),
               scheme == "https" || scheme == "http" {
                nsView.reload()
            } else {
                nsView.load(URLRequest(url: initialURL))
            }
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        nsView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var lastReloadTrigger: UUID
        @Binding var isLoading: Bool
        @Binding var errorMessage: String?
        var onPotentialLoginRedirect: @MainActor () -> Void

        init(
            reloadTrigger: UUID,
            isLoading: Binding<Bool>,
            errorMessage: Binding<String?>,
            onPotentialLoginRedirect: @escaping @MainActor () -> Void
        ) {
            self.lastReloadTrigger = reloadTrigger
            _isLoading = isLoading
            _errorMessage = errorMessage
            self.onPotentialLoginRedirect = onPotentialLoginRedirect
        }

        private static func shouldIgnoreNavigationError(_ error: Error) -> Bool {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return true
            }
            if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
                return true
            }
            return false
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading = true
            errorMessage = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
            errorMessage = nil
            if let host = webView.url?.host?.lowercased(),
               host == "www.youtube.com" || host == "m.youtube.com" {
                onPotentialLoginRedirect()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            guard !Self.shouldIgnoreNavigationError(error) else { return }
            errorMessage = error.localizedDescription
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            guard !Self.shouldIgnoreNavigationError(error) else { return }
            errorMessage = error.localizedDescription
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            isLoading = false
            errorMessage = "Страница авторизации неожиданно перезагрузилась. Нажмите «Повторить»."
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "https" || scheme == "http" {
                webView.load(navigationAction.request)
            }
            return nil
        }
    }
}
