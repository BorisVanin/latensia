import AppKit
import SwiftUI

@main
enum LatensiaApp {
    private static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = GeneratorModel()
    private lazy var generator = GeneratorWindowController(model: model)
    private var statistics: NSWindow?

    func applicationWillFinishLaunching(_ notification: Notification) {
        MainMenu.install(about: #selector(showAbout), statistics: #selector(showStatistics),
                         generator: #selector(showGenerator), target: self)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.window = generator
        showGenerator()
        showStatistics()
        NSApp.activate()
    }

    /// The Dock icon was clicked: with no window open, open them again.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showStatistics() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @objc func showAbout() { AboutWindow.show() }

    @objc func showGenerator() { generator.show() }

    /// After the window was closed this opens a new one with the same size and place.
    @objc func showStatistics() {
        if let statistics, statistics.isVisible || statistics.isMiniaturized {
            if statistics.isMiniaturized { statistics.deminiaturize(nil) }
            statistics.makeKeyAndOrderFront(nil)
            return
        }
        statistics?.setFrameAutosaveName("")   // two windows cannot have the same name
        let window = makeStatisticsWindow()
        statistics = window
        window.makeKeyAndOrderFront(nil)
    }

    private func makeStatisticsWindow() -> NSWindow {
        let size = NSSize(width: 560, height: 960)
        let window = StandardWindow.make(title: "Latensia – Statistics", size: size, minSize: NSSize(width: 520, height: 480))
        let content = NSHostingView(rootView: StatisticsView(model: model))
        // Otherwise SwiftUI limits the size of the window, and with it the green button.
        content.sizingOptions = []
        window.contentView = content
        window.onSpace = { [weak model] in model?.toggle() }
        if !window.setFrameUsingName("statistics") { window.center() }
        window.setFrameAutosaveName("statistics")
        return window
    }
}
