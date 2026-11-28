import AppKit
import SwiftUI
import WebKit

public struct VelaPlayerView: NSViewRepresentable {
    public let engine: YouTubeEmbedPlayerEngine

    public init(engine: YouTubeEmbedPlayerEngine) {
        self.engine = engine
    }

    public func makeNSView(context: Context) -> PlayerContainerNSView {
        let container = PlayerContainerNSView()
        container.attach(webView: engine.webView)
        return container
    }

    public func updateNSView(_ nsView: PlayerContainerNSView, context: Context) {
        nsView.attach(webView: engine.webView)
    }
}

@MainActor
public final class PlayerContainerNSView: NSView {
    private weak var hostedWebView: WKWebView?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(webView: WKWebView) {
        guard hostedWebView !== webView || webView.superview !== self else {
            return
        }
        hostedWebView = webView
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
}
