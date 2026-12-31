import AppKit

/// What macOS says about the display that shows the generator window.
struct DisplayInfo: Equatable {
    let id: CGDirectDisplayID
    let name: String
    let reportedRate: Double
    let isVariable: Bool
    let isScaled: Bool
    let rotation: Int

    init?(_ screen: NSScreen?) {
        guard let screen,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { return nil }
        self.id = id
        name = screen.localizedName
        reportedRate = screen.minimumRefreshInterval > 0
            ? 1 / screen.minimumRefreshInterval : Double(screen.maximumFramesPerSecond)
        isVariable = screen.maximumRefreshInterval - screen.minimumRefreshInterval > 0.0001
        rotation = Int(CGDisplayRotation(id).rounded())
        isScaled = Self.isScaled(id)
    }

    /// True if macOS draws the desktop at another size than the panel has.
    private static func isScaled(_ id: CGDirectDisplayID) -> Bool {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let current = CGDisplayCopyDisplayMode(id),
              let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else { return false }
        let native = modes.filter { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }
        guard !native.isEmpty else { return false }
        let currentSize = Set([current.pixelWidth, current.pixelHeight])
        return !native.contains { Set([$0.pixelWidth, $0.pixelHeight]) == currentSize }
    }
}
