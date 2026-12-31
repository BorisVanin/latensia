import AppKit

/// A window with the three standard buttons, all working: close, minimize, full screen.
enum StandardWindow {
    static func make(title: String, size: NSSize, minSize: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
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
