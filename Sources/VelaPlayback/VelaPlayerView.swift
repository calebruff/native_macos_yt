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
        if !engine.isPictureInPictureActive {
            container.attach(webView: engine.webView)
        }
        return container
    }

    public func updateNSView(_ nsView: PlayerContainerNSView, context: Context) {
        if engine.isPictureInPictureActive {
            nsView.detach()
        } else {
            nsView.attach(webView: engine.webView)
        }
    }

    public static func dismantleNSView(_ nsView: PlayerContainerNSView, coordinator: ()) {
        nsView.detach()
    }
}

@MainActor
public final class PlayerContainerNSView: NSView {
    private weak var hostedWebView: WKWebView?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layout() {
        super.layout()
        if let hostedWebView, hostedWebView.frame != bounds {
            hostedWebView.frame = bounds
        }
    }

    func attach(webView: WKWebView) {
        if hostedWebView !== webView || webView.superview !== self {
            hostedWebView = webView
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.width, .height]
            webView.frame = bounds
            addSubview(webView)
        } else if webView.frame != bounds {
            webView.frame = bounds
        }
    }

    func detach() {
        guard let hostedWebView else { return }
        if hostedWebView.superview === self {
            hostedWebView.removeFromSuperview()
        }
        self.hostedWebView = nil
    }
}
