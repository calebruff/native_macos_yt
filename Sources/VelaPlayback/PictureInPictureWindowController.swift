import AppKit
import Foundation
import QuartzCore
import WebKit

@MainActor
final class PictureInPictureWindowController: NSObject, NSWindowDelegate {
    internal static let minimumPanelSize = NSSize(width: 128, height: 72)
    internal static let maximumPanelSize = NSSize(width: 960, height: 540)
    internal static let compactLayoutWidthThreshold: CGFloat = 220

    var onRestoreRequested: (@MainActor () -> Void)?
    var onCloseRequested: (@MainActor () -> Void)?
    var onDidResize: (@MainActor () -> Void)?

    private var panel: PiPPanel?
    private var rootView: PiPContentNSView?
    private nonisolated(unsafe) var screenParametersObserver: (any NSObjectProtocol)?

    internal var activePanel: NSPanel? { panel }
    internal var isCompactHoverBarActive: Bool { rootView?.isCompactLayout ?? false }
    internal var isHoverBarHidden: Bool { rootView?.isHoverBarHidden ?? true }
    internal var hoverBarView: NSView? { rootView?.hoverBarView }

    override init() {
        super.init()
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.clampPanelToVisibleScreen()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.clampPanelToVisibleScreen()
                }
            }
        }
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    func show(webView: WKWebView, title: String) {
        let panel = ensurePanel()
        panel.title = title.isEmpty ? "Картинка в картинке" : title
        rootView?.attach(webView: webView)
        clampPanelToVisibleScreen()
        panel.orderFrontRegardless()
    }

    func updateTitle(_ title: String) {
        guard let panel else { return }
        panel.title = title.isEmpty ? "Картинка в картинке" : title
    }

    func hide() {
        rootView?.resetHoverControlsImmediately()
        rootView?.detach()
        panel?.orderOut(nil)
    }

    internal func setHoverControlsVisibleForTesting(_ visible: Bool, animated: Bool = false) {
        rootView?.setHoverControlsVisible(visible, animated: animated)
    }

    internal static func clampedFrame(_ frame: NSRect, within visibleFrames: [NSRect]) -> NSRect {
        guard !visibleFrames.isEmpty else { return frame }

        let target: NSRect
        if let bestOverlap = visibleFrames
            .map({ screenFrame -> (frame: NSRect, area: CGFloat) in
                let overlap = frame.intersection(screenFrame)
                let area = overlap.isNull ? 0 : (overlap.width * overlap.height)
                return (screenFrame, area)
            })
            .max(by: { $0.area < $1.area }),
           bestOverlap.area > 0 {
            target = bestOverlap.frame
        } else {
            let center = NSPoint(x: frame.midX, y: frame.midY)
            target = visibleFrames.min { lhs, rhs in
                squaredDistance(from: center, to: lhs) < squaredDistance(from: center, to: rhs)
            } ?? visibleFrames[0]
        }

        var width = frame.width
        var height = frame.height
        if width > target.width || height > target.height {
            let scale = min(target.width / max(width, 1), target.height / max(height, 1))
            width = max(min(Self.minimumPanelSize.width, target.width), floor(width * scale))
            height = max(min(Self.minimumPanelSize.height, target.height), floor(height * scale))
        }

        let maxX = max(target.minX, target.maxX - width)
        let maxY = max(target.minY, target.maxY - height)
        let clampedX = min(max(frame.origin.x, target.minX), maxX)
        let clampedY = min(max(frame.origin.y, target.minY), maxY)
        return NSRect(x: clampedX, y: clampedY, width: width, height: height)
    }

    private static func squaredDistance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let clampedX = min(max(point.x, rect.minX), rect.maxX)
        let clampedY = min(max(point.y, rect.minY), rect.maxY)
        let dx = point.x - clampedX
        let dy = point.y - clampedY
        return dx * dx + dy * dy
    }

    private func currentVisibleFrames() -> [NSRect] {
        var frames: [NSRect] = []
        if let mainFrame = NSScreen.main?.visibleFrame {
            frames.append(mainFrame)
        }
        for screen in NSScreen.screens {
            let frame = screen.visibleFrame
            if !frames.contains(frame) {
                frames.append(frame)
            }
        }
        return frames
    }

    internal func clampPanelToVisibleScreen(visibleFrames: [NSRect]? = nil) {
        guard let panel else { return }
        let frames = visibleFrames ?? currentVisibleFrames()
        guard !frames.isEmpty else { return }
        let clamped = Self.clampedFrame(panel.frame, within: frames)
        if clamped != panel.frame {
            panel.setFrame(clamped, display: panel.isVisible)
        }
    }

    func activateMainAppWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow = NSApp.windows.first(where: { $0 !== panel && $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) })
            ?? NSApp.windows.first(where: { $0 !== panel && $0.canBecomeMain }) {
            if mainWindow.isMiniaturized {
                mainWindow.deminiaturize(nil)
            }
            mainWindow.makeKeyAndOrderFront(nil)
        }
    }

    private func ensurePanel() -> PiPPanel {
        if let panel {
            return panel
        }

        let initialSize = NSSize(width: 480, height: 270)
        let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = NSPoint(
            x: visibleFrame.maxX - initialSize.width - 24,
            y: visibleFrame.minY + 24
        )
        let initialRect = NSRect(origin: origin, size: initialSize)

        let created = PiPPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        created.hidesOnDeactivate = false
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.isMovableByWindowBackground = true
        created.isReleasedWhenClosed = false
        created.minSize = Self.minimumPanelSize
        created.contentMinSize = Self.minimumPanelSize
        created.maxSize = Self.maximumPanelSize
        created.contentAspectRatio = NSSize(width: 16, height: 9)
        created.delegate = self

        let content = PiPContentNSView(frame: NSRect(origin: .zero, size: initialSize))
        content.onRestoreRequested = { [weak self] in
            self?.onRestoreRequested?()
        }
        content.onCloseRequested = { [weak self] in
            self?.onCloseRequested?()
        }
        created.contentView = content

        self.panel = created
        self.rootView = content
        return created
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        panel?.invalidateShadow()
        onDidResize?()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onCloseRequested?()
        return false
    }
}

@MainActor
private final class PiPPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
private final class PiPContentNSView: NSView {
    var onRestoreRequested: (@MainActor () -> Void)?
    var onCloseRequested: (@MainActor () -> Void)?

    private let playerContainer = PlayerContainerNSView()
    private let hoverBar = PiPHoverBarNSView()
    private var trackingArea: NSTrackingArea?
    private var hoverBarHeightConstraint: NSLayoutConstraint!
    private var appliedCompactLayout: Bool?
    private var hoverAnimationGeneration: UInt64 = 0
    private(set) var isCompactLayout = false

    var isHoverBarHidden: Bool { hoverBar.isHidden }
    var hoverBarView: NSView { hoverBar }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        playerContainer.translatesAutoresizingMaskIntoConstraints = false
        hoverBar.translatesAutoresizingMaskIntoConstraints = false
        hoverBar.alphaValue = 0
        hoverBar.isHidden = true

        hoverBar.onRestore = { [weak self] in
            self?.onRestoreRequested?()
        }
        hoverBar.onClose = { [weak self] in
            self?.onCloseRequested?()
        }

        addSubview(playerContainer)
        addSubview(hoverBar)

        hoverBarHeightConstraint = hoverBar.heightAnchor.constraint(equalToConstant: 36)

        NSLayoutConstraint.activate([
            playerContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            playerContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            playerContainer.topAnchor.constraint(equalTo: topAnchor),
            playerContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            hoverBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            hoverBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            hoverBar.topAnchor.constraint(equalTo: topAnchor),
            hoverBarHeightConstraint
        ])

        updateLayoutForCurrentSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLayoutForCurrentSize()
    }

    private func updateLayoutForCurrentSize() {
        let compact = bounds.width < PictureInPictureWindowController.compactLayoutWidthThreshold
        guard appliedCompactLayout != compact else { return }
        appliedCompactLayout = compact
        isCompactLayout = compact
        hoverBarHeightConstraint.constant = compact ? 24 : 36
        layer?.cornerRadius = compact ? 8 : 12
        hoverBar.setCompactLayout(compact)
    }

    func attach(webView: WKWebView) {
        playerContainer.attach(webView: webView)
    }

    func detach() {
        playerContainer.detach()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func resetHoverControlsImmediately() {
        setHoverControlsVisible(false, animated: false)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        setHoverControlsVisible(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHoverControlsVisible(false)
    }

    func setHoverControlsVisible(_ visible: Bool, animated: Bool = true) {
        hoverAnimationGeneration &+= 1
        let generation = hoverAnimationGeneration
        if visible {
            hoverBar.isHidden = false
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    hoverBar.animator().alphaValue = 1
                }
            } else {
                hoverBar.alphaValue = 1
            }
        } else {
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    hoverBar.animator().alphaValue = 0
                } completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.hoverAnimationGeneration == generation else { return }
                        self.hoverBar.isHidden = true
                    }
                }
            } else {
                hoverBar.alphaValue = 0
                hoverBar.isHidden = true
            }
        }
    }
}

@MainActor
private final class NonInteractiveView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

@MainActor
private final class PiPHoverBarNSView: NSView {
    var onRestore: (@MainActor () -> Void)?
    var onClose: (@MainActor () -> Void)?

    private let gradientLayer = CAGradientLayer()
    private let gripView = NonInteractiveView()
    private let restoreButton = FirstMouseButton()
    private let closeButton = FirstMouseButton()

    private var closeTrailingConstraint: NSLayoutConstraint!
    private var closeTopConstraint: NSLayoutConstraint!
    private var closeWidthConstraint: NSLayoutConstraint!
    private var closeHeightConstraint: NSLayoutConstraint!
    private var restoreTrailingConstraint: NSLayoutConstraint!
    private var restoreTopConstraint: NSLayoutConstraint!
    private var restoreWidthConstraint: NSLayoutConstraint!
    private var restoreHeightConstraint: NSLayoutConstraint!
    private var currentCompactLayout: Bool?

    override var mouseDownCanMoveWindow: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else {
            return nil
        }
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else {
            return nil
        }

        let hostSize = superview?.bounds.size ?? bounds.size
        let resizeMargin = min(6, PlayerWKWebView.pictureInPictureHitMargins(for: hostSize).resizeMargin)
        let topEdgeInset = isFlipped ? localPoint.y : (bounds.height - localPoint.y)

        if topEdgeInset > min(3, resizeMargin) {
            if let buttonHit = restoreButton.hitTest(localPoint) {
                return buttonHit
            }
            if let buttonHit = closeButton.hitTest(localPoint) {
                return buttonHit
            }
        }

        if topEdgeInset <= resizeMargin
            || localPoint.x <= resizeMargin
            || localPoint.x >= bounds.width - resizeMargin {
            return nil
        }

        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        window?.performDrag(with: event)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        gradientLayer.colors = [
            NSColor.black.withAlphaComponent(0.68).cgColor,
            NSColor.clear.cgColor
        ]
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(gradientLayer)

        gripView.translatesAutoresizingMaskIntoConstraints = false
        gripView.wantsLayer = true
        gripView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.45).cgColor
        gripView.layer?.cornerRadius = 2

        configureActionButton(
            restoreButton,
            symbolName: "pip.exit",
            toolTip: "Вернуть в окно",
            action: #selector(didTapRestore)
        )
        configureActionButton(
            closeButton,
            symbolName: "xmark",
            toolTip: "Закрыть «Картинку в картинке»",
            action: #selector(didTapClose)
        )

        addSubview(gripView)
        addSubview(restoreButton)
        addSubview(closeButton)

        closeTrailingConstraint = closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        closeTopConstraint = closeButton.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        closeWidthConstraint = closeButton.widthAnchor.constraint(equalToConstant: 24)
        closeHeightConstraint = closeButton.heightAnchor.constraint(equalToConstant: 24)

        restoreTrailingConstraint = restoreButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6)
        restoreTopConstraint = restoreButton.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        restoreWidthConstraint = restoreButton.widthAnchor.constraint(equalToConstant: 24)
        restoreHeightConstraint = restoreButton.heightAnchor.constraint(equalToConstant: 24)

        NSLayoutConstraint.activate([
            gripView.centerXAnchor.constraint(equalTo: centerXAnchor),
            gripView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            gripView.widthAnchor.constraint(equalToConstant: 36),
            gripView.heightAnchor.constraint(equalToConstant: 4),

            closeTrailingConstraint,
            closeTopConstraint,
            closeWidthConstraint,
            closeHeightConstraint,

            restoreTrailingConstraint,
            restoreTopConstraint,
            restoreWidthConstraint,
            restoreHeightConstraint
        ])

        setCompactLayout(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
    }

    func setCompactLayout(_ compact: Bool) {
        guard currentCompactLayout != compact else { return }
        currentCompactLayout = compact

        gripView.isHidden = compact

        let buttonSize: CGFloat = compact ? 18 : 24
        let cornerRadius: CGFloat = compact ? 9 : 12
        let symbolSize: CGFloat = compact ? 9.5 : 11.5
        let config = NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .semibold)

        closeWidthConstraint.constant = buttonSize
        closeHeightConstraint.constant = buttonSize
        restoreWidthConstraint.constant = buttonSize
        restoreHeightConstraint.constant = buttonSize

        closeTrailingConstraint.constant = compact ? -5 : -8
        closeTopConstraint.constant = compact ? 3 : 6
        restoreTrailingConstraint.constant = compact ? -4 : -6
        restoreTopConstraint.constant = compact ? 3 : 6

        closeButton.layer?.cornerRadius = cornerRadius
        restoreButton.layer?.cornerRadius = cornerRadius

        restoreButton.image = NSImage(systemSymbolName: "pip.exit", accessibilityDescription: "Вернуть в окно")?
            .withSymbolConfiguration(config)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Закрыть «Картинку в картинке»")?
            .withSymbolConfiguration(config)
    }

    private func configureActionButton(
        _ button: NSButton,
        symbolName: String,
        toolTip: String,
        action: Selector
    ) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.setButtonType(.momentaryChange)
        button.title = ""
        button.toolTip = toolTip
        button.target = self
        button.action = action
        button.wantsLayer = true
        button.layer?.cornerRadius = 12
        button.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(config)
        button.contentTintColor = .white
        button.imagePosition = .imageOnly
    }

    @objc private func didTapRestore() {
        onRestore?()
    }

    @objc private func didTapClose() {
        onClose?()
    }
}
