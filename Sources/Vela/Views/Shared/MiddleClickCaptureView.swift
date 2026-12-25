import AppKit
import SwiftUI

struct MiddleClickCaptureView: NSViewRepresentable {
    let onMiddleClick: () -> Void

    func makeNSView(context: Context) -> MiddleClickNSView {
        MiddleClickNSView(onMiddleClick: onMiddleClick)
    }

    func updateNSView(_ nsView: MiddleClickNSView, context: Context) {
        nsView.onMiddleClick = onMiddleClick
    }
}

final class MiddleClickNSView: NSView {
    var onMiddleClick: () -> Void
    private var trackedButtonNumber: Int?

    init(onMiddleClick: @escaping () -> Void) {
        self.onMiddleClick = onMiddleClick
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            trackedButtonNumber = nil
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHiddenOrHasHiddenAncestor,
              let event = NSApp.currentEvent,
              event.buttonNumber == 2,
              bounds.contains(convert(point, from: superview)) else {
            return nil
        }
        switch event.type {
        case .otherMouseDown:
            return self
        case .otherMouseDragged, .otherMouseUp:
            return trackedButtonNumber == event.buttonNumber ? self : nil
        default:
            return nil
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        trackedButtonNumber = (!isHiddenOrHasHiddenAncestor && bounds.contains(localPoint))
            ? event.buttonNumber
            : nil
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber == 2, trackedButtonNumber == event.buttonNumber else {
            super.otherMouseDragged(with: event)
            return
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseUp(with: event)
            return
        }
        let wasTracking = (trackedButtonNumber == event.buttonNumber)
        trackedButtonNumber = nil
        guard wasTracking, !isHiddenOrHasHiddenAncestor else { return }

        let localPoint = convert(event.locationInWindow, from: nil)
        if bounds.contains(localPoint) {
            onMiddleClick()
        }
    }
}
