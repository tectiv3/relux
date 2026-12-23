import AppKit
import SwiftUI

extension View {
    /// Makes this area move the panel when dragged.
    ///
    /// The panel's top and bottom bars opt in; its content does not. With
    /// `isMovableByWindowBackground` every point no control claims is a handle, so a text selection
    /// started a few points beside the text dragged the window instead.
    ///
    /// The handle sits behind the bar, so controls keep their clicks. SwiftUI rows swallow clicks even
    /// where they are empty: a bar that only shows hints needs `allowsHitTesting(false)` before this.
    func panelDragRegion() -> some View {
        background(PanelDragHandle())
    }
}

/// SwiftUI's `WindowDragGesture` does not move this panel, so the drag is started through AppKit.
private struct PanelDragHandle: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSView {
        HandleView()
    }

    func updateNSView(_: NSView, context _: Context) {}

    private final class HandleView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }

        override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
            true
        }
    }
}
