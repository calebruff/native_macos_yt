import AppKit
import SwiftUI
import VelaState
import WebKit

struct GoogleSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    let authManager: any AuthSessionProviding
    let onAuthenticated: @MainActor () -> Void

    @State private var isLoadingPage = true
    @State private var isFinishingAuth = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("Отмена") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                VStack(spacing: 2) {
                    Text("Вход в аккаунт Google")
                        .font(.headline)
                    Text("Войдите, чтобы загрузить ленту, подписки и плейлисты")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if isLoadingPage || isFinishingAuth {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("Готово") {
                        Task { await verifyAndComplete() }
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            GoogleLoginWebView(
                isLoading: $isLoadingPage,
                onPotentialLoginRedirect: {
                    Task { await verifyAndComplete() }
                }
            )
        }
        .frame(width: 520, height: 680)
    }

    private func verifyAndComplete() async {
        guard !isFinishingAuth else { return }
        isFinishingAuth = true
        await authManager.restoreSession()
        isFinishingAuth = false

        if authManager.isAuthenticated {
            onAuthenticated()
            dismiss()
        }
    }
}

private struct GoogleLoginWebView: NSViewRepresentable {
    @Binding var isLoading: Bool
    let onPotentialLoginRedirect: @MainActor () -> Void

    private static let loginURL = URL(
        string: "https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https%3A%2F%2Fwww.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26app%3Ddesktop%26next%3Dhttps%253A%252F%252Fwww.youtube.com%252F"
    )!
    private static let safariUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Safari/605.1.15"

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading, onPotentialLoginRedirect: onPotentialLoginRedirect)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = Self.safariUserAgent
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: Self.loginURL))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        @Binding var isLoading: Bool
        let onPotentialLoginRedirect: @MainActor () -> Void

        init(isLoading: Binding<Bool>, onPotentialLoginRedirect: @escaping @MainActor () -> Void) {
            _isLoading = isLoading
            self.onPotentialLoginRedirect = onPotentialLoginRedirect
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
            if let host = webView.url?.host?.lowercased(),
               host == "www.youtube.com" || host == "m.youtube.com" {
                onPotentialLoginRedirect()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            isLoading = false
        }
    }
}
