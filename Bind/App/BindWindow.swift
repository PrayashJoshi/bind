//
//  BindWindow.swift
//  Bind
//
//  Custom NSWindow subclass managing traffic light alignment in the tab bar strip.
//

import AppKit

final class BindWindow: NSWindow {
    var onPerformKeyEquivalent: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let handler = onPerformKeyEquivalent, handler(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        let centerFromTop = BindStyle.Size.tabBar / 2
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let b = standardWindowButton(type), let container = b.superview else { continue }
            let y = container.frame.height - centerFromTop - b.frame.height / 2
            if abs(b.frame.origin.y - y) > 0.5 {
                b.setFrameOrigin(NSPoint(x: b.frame.origin.x, y: y))
            }
        }
    }
}
