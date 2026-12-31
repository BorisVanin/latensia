import AppKit

/// A window with the three standard buttons, all working: close, minimize, full screen.
final class StandardWindow: NSWindow {
    /// Called for the space bar, unless something in the window uses it: a text field that is being
    /// edited, or a control selected with the keyboard.
    var onSpace: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.charactersIgnoringModifiers == " ", modifiers.isEmpty, let onSpace else {
            super.keyDown(with: event)
            return
        }
        if !event.isARepeat { onSpace() }   // holding the key down counts once
    }

    static func make(title: String, size: NSSize, minSize: NSSize) -> StandardWindow {
        let window = StandardWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.contentMinSize = minSize
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        // The Window menu has its own item for it, which also works while the window is closed.
        window.isExcludedFromWindowsMenu = true
        return window
    }
}
