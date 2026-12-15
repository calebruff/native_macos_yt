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

    init(onMiddleClick: @escaping () -> Void) {
        self.onMiddleClick = onMiddleClick
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHiddenOrHasHiddenAncestor,
              let event = NSApp.currentEvent,
              event.type == .otherMouseDown,
              event.buttonNumber == 2,
              bounds.contains(convert(point, from: superview)) else {
            return nil
        }
        return self
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 {
            onMiddleClick()
        } else {
            super.otherMouseDown(with: event)
        }
    }
}
