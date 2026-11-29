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
public final class PlayerWKWebView: WKWebView {
    public var isInPictureInPicture = false {
        didSet {
            if !isInPictureInPicture {
                pendingDragDownEvent = nil
            }
        }
    }

    private nonisolated(unsafe) var eventMonitor: Any?
    private var pendingDragDownEvent: NSEvent?
    private var isForwardingScrollWheel = false

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installEventMonitorIfNeeded()
        } else {
            removeEventMonitor()
        }
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        if isInPictureInPicture {
            return true
        }
        return super.acceptsFirstMouse(for: event)
    }

    public override func scrollWheel(with event: NSEvent) {
        if forwardScrollWheelIfInline(event) {
            return
        }
        super.scrollWheel(with: event)
    }

    public func findEnclosingScrollView() -> NSScrollView? {
        var current = superview
        while let view = current {
            if let scrollView = view as? NSScrollView {
                return scrollView
            }
            current = view.superview
        }
        return nil
    }

    private func forwardScrollWheelIfInline(_ event: NSEvent) -> Bool {
        guard !isInPictureInPicture,
              !isForwardingScrollWheel,
              let scrollView = findEnclosingScrollView() else {
            return false
        }
        isForwardingScrollWheel = true
        defer { isForwardingScrollWheel = false }
        scrollView.scrollWheel(with: event)
        return true
    }

    private func installEventMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalEvent(event)
        }
    }

    private func removeEventMonitor() {
        pendingDragDownEvent = nil
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        guard let window = self.window, event.window === window else {
            if event.type == .leftMouseUp {
                pendingDragDownEvent = nil
            }
            return event
        }

        switch event.type {
        case .scrollWheel:
            if !isInPictureInPicture,
               let hitView = window.contentView?.hitTest(event.locationInWindow),
               hitView.isDescendant(of: self),
               forwardScrollWheelIfInline(event) {
                return nil
            }
            return event

        case .leftMouseDown:
            guard isInPictureInPicture,
                  event.clickCount == 1,
                  let hitView = window.contentView?.hitTest(event.locationInWindow),
                  hitView.isDescendant(of: self) else {
                pendingDragDownEvent = nil
                return event
            }
            let localPoint = convert(event.locationInWindow, from: nil)
            let bottomY = isFlipped ? (bounds.height - localPoint.y) : localPoint.y
            if bottomY <= 54 {
                pendingDragDownEvent = nil
                return event
            }
            pendingDragDownEvent = event
            return event

        case .leftMouseDragged:
            guard isInPictureInPicture, let downEvent = pendingDragDownEvent else {
                return event
            }
            let currentPoint = event.locationInWindow
            let dx = currentPoint.x - downEvent.locationInWindow.x
            let dy = currentPoint.y - downEvent.locationInWindow.y
            if (dx * dx + dy * dy) >= 16 {
                pendingDragDownEvent = nil
                window.performDrag(with: event)
                return nil
            }
            return event

        case .leftMouseUp:
            pendingDragDownEvent = nil
            return event

        default:
            return event
        }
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
