import AppKit
import Carbon
import os

private let log = Logger(subsystem: "com.relux.app", category: "pasteservice")

enum PasteService {
    /// Put text on clipboard and paste into the focused app
    @MainActor
    static func pasteText(_ text: String, richText: ClipboardRichText? = nil, monitor: ClipboardMonitor?) {
        copyToClipboard(text, richText: richText, monitor: monitor)
        sendPaste()
    }

    /// Put image on clipboard and paste into the focused app
    @MainActor
    static func pasteImage(at path: URL, monitor: ClipboardMonitor?) {
        guard copyImageToClipboard(at: path, monitor: monitor) else { return }
        sendPaste()
    }

    /// Copy text to clipboard without pasting
    @MainActor
    static func copyToClipboard(_ text: String, richText: ClipboardRichText? = nil, monitor: ClipboardMonitor?) {
        let pasteboard = NSPasteboard.general
        monitor?.suppressNextCapture = true
        pasteboard.clearContents()
        if let richText {
            pasteboard.setData(richText.data, forType: richText.contentType == ContentType.html ? .html : .rtf)
        }
        pasteboard.setString(text, forType: .string)
    }

    /// Copy an image to clipboard without pasting. False when the file cannot be read, in which
    /// case the clipboard is left as it was.
    @MainActor
    @discardableResult
    static func copyImageToClipboard(at path: URL, monitor: ClipboardMonitor?) -> Bool {
        guard let image = NSImage(contentsOf: path) else { return false }
        let pasteboard = NSPasteboard.general
        monitor?.suppressNextCapture = true
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        return true
    }

    @MainActor
    private static func sendPaste() {
        NSApp.keyWindow?.close()
        simulateCmdV()
    }

    private static func simulateCmdV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        // Suppress local keyboard events so our synthetic paste isn't echoed back
        source?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )

        // Key code 9 = V
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        else { return }

        keyDown.flags = [.maskCommand, .maskNonCoalesced]
        keyUp.flags = [.maskCommand, .maskNonCoalesced]

        keyDown.post(tap: .cgSessionEventTap)
        keyUp.post(tap: .cgSessionEventTap)
    }
}
