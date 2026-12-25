import AppKit
import SwiftUI
import WebKit

public struct VelaPlayerView: NSViewRepresentable {
    public let engine: YouTubeEmbedPlayerEngine
    public let isParkedInBackground: Bool

    public init(engine: YouTubeEmbedPlayerEngine, isParkedInBackground: Bool = false) {
        self.engine = engine
        self.isParkedInBackground = isParkedInBackground
    }

    public func makeNSView(context: Context) -> PlayerContainerNSView {
        let container = PlayerContainerNSView()
        configureCallbacks(on: container)
        if !engine.isPictureInPictureActive {
            if container.attach(webView: engine.webView, isParkedInBackground: isParkedInBackground), !isParkedInBackground {
                engine.notifyPlayerReattached()
            }
        }
        return container
    }

    public func updateNSView(_ nsView: PlayerContainerNSView, context: Context) {
        configureCallbacks(on: nsView)
        if engine.isPictureInPictureActive {
            nsView.detach()
        } else {
            if nsView.attach(webView: engine.webView, isParkedInBackground: isParkedInBackground), !isParkedInBackground {
                engine.notifyPlayerReattached()
            }
        }
    }

    public static func dismantleNSView(_ nsView: PlayerContainerNSView, coordinator: ()) {
        nsView.onBoundsSizeChanged = nil
        nsView.onDidMoveToWindow = nil
        nsView.detach()
    }

    private func configureCallbacks(on container: PlayerContainerNSView) {
        if isParkedInBackground {
            container.onBoundsSizeChanged = nil
            container.onDidMoveToWindow = nil
        } else {
            container.onBoundsSizeChanged = { [weak engine] in
                engine?.notifyPlayerResized()
            }
            container.onDidMoveToWindow = { [weak engine] in
                engine?.notifyPlayerAttachedToWindow()
            }
        }
    }
}

@MainActor
public final class PlayerWKWebView: WKWebView {
    public var scrollableMenuRects: [CGRect] = []

    public var isInPictureInPicture = false {
        didSet {
            if isInPictureInPicture != oldValue {
                scrollableMenuRects = []
            }
            if !isInPictureInPicture {
                pendingDragDownEvent = nil
                draggedMouseEventNumber = nil
            }
        }
    }

    var onPerformWindowDrag: ((NSWindow, NSEvent) -> Void)?
    var onReplayClickEvents: ((NSWindow, NSEvent, NSEvent) -> Void)?

    private nonisolated(unsafe) var eventMonitor: Any?
    private var pendingDragDownEvent: NSEvent?
    private var draggedMouseEventNumber: Int?
    private var isPerformingWindowDrag = false
    private var isReplayingDeferredClick = false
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

    public func shouldAllowWebViewScroll(at localPoint: NSPoint) -> Bool {
        guard !scrollableMenuRects.isEmpty else { return false }
        let topY = isFlipped ? localPoint.y : (bounds.height - localPoint.y)
        let zoom = (pageZoom.isFinite && pageZoom > 0) ? pageZoom : 1.0
        let viewportPoint = CGPoint(x: localPoint.x / zoom, y: topY / zoom)
        return scrollableMenuRects.contains { rect in
            rect.width > 0 && rect.height > 0 && rect.contains(viewportPoint)
        }
    }

    private func forwardScrollWheelIfInline(_ event: NSEvent, locationInWindow: NSPoint? = nil) -> Bool {
        guard !isInPictureInPicture,
              !isForwardingScrollWheel else {
            return false
        }
        let localPoint = convert(locationInWindow ?? event.locationInWindow, from: nil)
        if shouldAllowWebViewScroll(at: localPoint) {
            return false
        }
        guard let scrollView = findEnclosingScrollView() else {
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
        draggedMouseEventNumber = nil
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    public static func pictureInPictureHitMargins(for boundsSize: NSSize) -> (bottomControlHeight: CGFloat, resizeMargin: CGFloat) {
        let resizeMargin = min(10, max(5, boundsSize.height * 0.10))
        let bottomControlHeight = boundsSize.width <= 210 ? resizeMargin : min(54, boundsSize.height * 0.30)
        return (bottomControlHeight, resizeMargin)
    }

    func handleScrollWheelEvent(_ event: NSEvent, in window: NSWindow, locationInWindow: NSPoint) -> NSEvent? {
        if !isInPictureInPicture,
           let hitView = window.contentView?.hitTest(locationInWindow),
           hitView.isDescendant(of: self),
           forwardScrollWheelIfInline(event, locationInWindow: locationInWindow) {
            return nil
        }
        return event
    }

    func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        if isPerformingWindowDrag || isReplayingDeferredClick {
            return event
        }

        guard let window = self.window, event.window === window else {
            if event.type == .leftMouseUp {
                pendingDragDownEvent = nil
                draggedMouseEventNumber = nil
            }
            return event
        }

        if window.styleMask.contains(.fullScreen) {
            pendingDragDownEvent = nil
            draggedMouseEventNumber = nil
            return event
        }

        switch event.type {
        case .scrollWheel:
            return handleScrollWheelEvent(event, in: window, locationInWindow: event.locationInWindow)

        case .leftMouseDown:
            draggedMouseEventNumber = nil
            guard isInPictureInPicture,
                  event.clickCount == 1,
                  !event.modifierFlags.contains(.control),
                  let hitView = window.contentView?.hitTest(event.locationInWindow),
                  hitView.isDescendant(of: self) else {
                pendingDragDownEvent = nil
                return event
            }
            let localPoint = convert(event.locationInWindow, from: nil)
            if shouldAllowWebViewScroll(at: localPoint) {
                pendingDragDownEvent = nil
                return event
            }
            let bottomY = isFlipped ? (bounds.height - localPoint.y) : localPoint.y
            let topY = isFlipped ? localPoint.y : (bounds.height - localPoint.y)
            let margins = Self.pictureInPictureHitMargins(for: bounds.size)
            if bottomY <= margins.bottomControlHeight
                || topY <= margins.resizeMargin
                || localPoint.x <= margins.resizeMargin
                || localPoint.x >= bounds.width - margins.resizeMargin {
                pendingDragDownEvent = nil
                return event
            }
            pendingDragDownEvent = event
            return nil

        case .leftMouseDragged:
            if let draggedNumber = draggedMouseEventNumber, event.eventNumber == draggedNumber {
                return nil
            }
            guard isInPictureInPicture, let downEvent = pendingDragDownEvent else {
                return event
            }
            let currentPoint = event.locationInWindow
            let dx = currentPoint.x - downEvent.locationInWindow.x
            let dy = currentPoint.y - downEvent.locationInWindow.y
            if (dx * dx + dy * dy) >= 9 {
                pendingDragDownEvent = nil
                draggedMouseEventNumber = downEvent.eventNumber
                isPerformingWindowDrag = true
                defer { isPerformingWindowDrag = false }
                if let onPerformWindowDrag {
                    onPerformWindowDrag(window, downEvent)
                } else {
                    window.performDrag(with: downEvent)
                    draggedMouseEventNumber = nil
                }
                return nil
            }
            return nil

        case .leftMouseUp:
            if let draggedNumber = draggedMouseEventNumber, event.eventNumber == draggedNumber {
                draggedMouseEventNumber = nil
                pendingDragDownEvent = nil
                return nil
            }
            guard let downEvent = pendingDragDownEvent else {
                return event
            }
            pendingDragDownEvent = nil
            let holdDuration = event.timestamp - downEvent.timestamp
            if isInPictureInPicture && holdDuration <= 0.35 {
                if let onReplayClickEvents {
                    onReplayClickEvents(window, downEvent, event)
                } else {
                    replayDeferredClick(downEvent: downEvent, upEvent: event, in: window)
                }
            }
            return nil

        default:
            return event
        }
    }

    private func replayDeferredClick(downEvent: NSEvent, upEvent: NSEvent, in window: NSWindow) {
        isReplayingDeferredClick = true
        defer { isReplayingDeferredClick = false }
        window.sendEvent(downEvent)
        window.sendEvent(upEvent)
    }
}

@MainActor
public final class PlayerContainerNSView: NSView {
    private weak var hostedWebView: WKWebView?
    public var onBoundsSizeChanged: (() -> Void)?
    public var onDidMoveToWindow: (() -> Void)?
    private var lastNotifiedSize: NSSize = .zero

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && hostedWebView != nil {
            onDidMoveToWindow?()
        }
    }

    public override func layout() {
        super.layout()
        if bounds.width >= 1 && bounds.height >= 1 {
            if let hostedWebView, hostedWebView.frame != bounds {
                hostedWebView.frame = bounds
            }
            if bounds.size != lastNotifiedSize {
                lastNotifiedSize = bounds.size
                onBoundsSizeChanged?()
            }
        }
    }

    @discardableResult
    public func attach(webView: WKWebView, isParkedInBackground: Bool = false) -> Bool {
        if isParkedInBackground,
           let hostWindow = webView.window ?? window,
           let first = hostWindow.firstResponder as? NSView,
           first === webView || first.isDescendant(of: webView) {
            hostWindow.makeFirstResponder(nil)
        }
        if hostedWebView !== webView || webView.superview !== self {
            hostedWebView = webView
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.width, .height]
            if bounds.width >= 1 && bounds.height >= 1 {
                webView.frame = bounds
                lastNotifiedSize = bounds.size
            }
            addSubview(webView)
            return true
        } else if bounds.width >= 1 && bounds.height >= 1 && webView.frame != bounds {
            webView.frame = bounds
        }
        return false
    }

    public func detach() {
        guard let hostedWebView else { return }
        if hostedWebView.superview === self {
            hostedWebView.removeFromSuperview()
        }
        self.hostedWebView = nil
        self.lastNotifiedSize = .zero
    }
}
