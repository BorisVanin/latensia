import AppKit
import SwiftUI

/// The About window: as large as its text, so nothing scrolls. As Apple shows for About windows, it
/// can only be closed, not resized or minimized.
enum AboutWindow {
    private static var window: NSWindow?

    static func show() {
        let window = window ?? make()
        self.window = window
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private static func make() -> NSWindow {
        let content = NSHostingView(rootView: AboutView(icon: NSApp.applicationIconImage))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: content.fittingSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "About Latensia"
        window.contentView = content
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.fullScreenNone]
        return window
    }
}

struct AboutView: View {
    let icon: NSImage

    private static let steps = [
        "Latensia shows a new numbered frame at every refresh of the screen and stores the time macOS displayed it.",
        "The RTSP stream shows this screen. Latensia receives it and stores the time each frame arrived completely.",
        "It reads the number in the received frame and looks up when that number was displayed.",
        "Latency = time of arrival − time of display. The result is the average of all measured frames."
    ]
    private static let excluded = [
        "Generating the picture and its wait in the buffer before it is displayed",
        "Decoding the received frame and reading its number",
        "Showing the received video on a screen"
    ]

    private static let version: String = {
        let info = Bundle.main.infoDictionary
        return "Version \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 128, height: 128)
            VStack(alignment: .leading, spacing: 0) {
                Text("Latensia").font(.system(size: 34))
                Text(Self.version).foregroundStyle(.secondary)
                Text("Measures the latency between a generated picture on the screen and its arrival in an RTSP stream.")
                    .padding(.top, 14)
                section("How it works", Self.steps.enumerated().map { ("\($0 + 1).", $1) })
                section("Not included in the result", Self.excluded.map { ("•", $0) })
                section("Accuracy", [("", "One refresh of the screen for a single frame: 16.7 ms at 60 Hz.")])
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 430, alignment: .leading)
        }
        .padding(EdgeInsets(top: 20, leading: 28, bottom: 28, trailing: 32))
    }

    private func section(_ title: String, _ lines: [(mark: String, text: String)]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            ForEach(lines, id: \.text) { line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !line.mark.isEmpty { Text(line.mark).frame(width: 14, alignment: .trailing) }
                    Text(line.text)
                }
                .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 16)
    }
}
