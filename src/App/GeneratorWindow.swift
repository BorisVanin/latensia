import AppKit
import Metal
import QuartzCore

/// Window 1: only the generated frame.
///
/// A standard macOS window, set up as Apple describes in "Managing your game window for Metal in
/// macOS". The buttons and full screen are left to the system; this class only follows them.
final class GeneratorWindowController: NSObject, NSWindowDelegate {
    private(set) var window: StandardWindow
    let view = GeneratorMetalView()
    private let model: GeneratorModel
    private var isClosed = false

    private static let savedFrame = "generatorWindow"

    init(model: GeneratorModel) {
        self.model = model
        window = Self.makeWindow()
        super.init()
        connect()
    }

    private static func makeWindow() -> StandardWindow {
        let size = PictureSize.original.points ?? NSSize(width: 1280, height: 720)
        let window = StandardWindow.make(title: "Latensia – Generator", size: size,
                                         minSize: NSSize(width: 320, height: 180))
        window.backgroundColor = .black
        if !window.setFrameUsingName(savedFrame) { window.center() }
        return window
    }

    private func connect() {
        window.contentView = view
        window.delegate = self
        window.onSpace = { [weak model] in model?.toggle() }
        window.makeFirstResponder(view)
        isClosed = false
        windowChanged()
    }

    /// Opens the window. After it was closed this is a new window with the same size and place, so
    /// nothing is left over from the closed one, also if that was in full screen.
    func show() {
        if isClosed {
            window = Self.makeWindow()
            connect()
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Size

    /// Keeps the top left corner of the window where it is, unless the window would leave the screen.
    func setSize(_ size: PictureSize) {
        guard let points = size.points, !model.isFullScreen else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: points))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        if let screen = window.screen?.visibleFrame {
            frame.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
            frame.origin.y = min(screen.maxY - frame.height, max(frame.minY, screen.minY))
        }
        window.setFrame(frame, display: true)
    }

    /// Remembers size and place for the next time. In full screen they belong to the system.
    private func windowChanged() {
        guard !model.isFullScreen else { return }
        window.saveFrame(usingName: Self.savedFrame)
        let size = PictureSize(points: window.contentRect(forFrameRect: window.frame).size)
        if size != model.pictureSize { model.pictureSize = size }
    }

    func windowDidResize(_ notification: Notification) { windowChanged() }
    func windowDidMove(_ notification: Notification) { windowChanged() }
    func windowDidChangeScreen(_ notification: Notification) { model.restart() }

    // MARK: Full screen

    func windowWillEnterFullScreen(_ notification: Notification) { model.isFullScreen = true }

    func windowDidExitFullScreen(_ notification: Notification) {
        model.isFullScreen = false
        windowChanged()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        model.isFullScreen = false
        windowChanged()
    }

    // MARK: Close and minimize

    func windowWillClose(_ notification: Notification) {
        window.delegate = nil
        isClosed = true
        model.isFullScreen = false
        model.stop(because: "The generator window was closed.")
    }

    func windowWillMiniaturize(_ notification: Notification) {
        model.stop(because: "The generator window was minimized.")
    }
}

/// Holds the Metal layer that the frames are drawn into.
final class GeneratorMetalView: NSView {
    let metalLayer = CAMetalLayer()

    init() {
        super.init(frame: .zero)
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = .black
        metalLayer.contentsGravity = .resizeAspect
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func makeBackingLayer() -> CALayer { metalLayer }

    /// Size of the picture itself, without the black area around it, in display pixels.
    var pictureSize: CGSize {
        let size = metalLayer.drawableSize
        let scale = min(size.width / CGFloat(FrameLayout.width), size.height / CGFloat(FrameLayout.height))
        return CGSize(width: (CGFloat(FrameLayout.width) * scale).rounded(),
                      height: (CGFloat(FrameLayout.height) * scale).rounded())
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let size = convertToBacking(bounds).size
        guard size.width >= 1, size.height >= 1 else { return }
        metalLayer.contentsScale = window?.backingScaleFactor ?? 1
        metalLayer.drawableSize = size
    }

    // MARK: Esc leaves full screen

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let escape: UInt16 = 53
        if event.keyCode == escape, let window, window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        } else {
            super.keyDown(with: event)
        }
    }
}
