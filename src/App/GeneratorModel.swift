import AppKit
import Observation

enum BufferSize: String, CaseIterable, Identifiable {
    case threeFrames = "3 frames"
    case tenth = "0.1 s"
    case quarter = "0.25 s"
    case half = "0.5 s"
    case one = "1 s"
    case two = "2 s"

    var id: Self { self }

    func frames(at rate: Double) -> Int {
        let seconds: Double = switch self {
        case .threeFrames: 0
        case .tenth: 0.1
        case .quarter: 0.25
        case .half: 0.5
        case .one: 1
        case .two: 2
        }
        return max(3, Int((seconds * rate).rounded()))
    }
}

/// Size of the picture in the generator window, in points: the units of the display's resolution in
/// System Settings. It is the same on every display; a Retina display uses more pixels for it.
enum PictureSize: String, CaseIterable, Identifiable {
    case original = "1920 × 1080"
    case small = "1280 × 720"
    case medium = "1600 × 900"
    case large = "2560 × 1440"
    case custom = "Custom (window resized)"

    var id: Self { self }

    var points: CGSize? {
        switch self {
        case .original: CGSize(width: 1920, height: 1080)
        case .small: CGSize(width: 1280, height: 720)
        case .medium: CGSize(width: 1600, height: 900)
        case .large: CGSize(width: 2560, height: 1440)
        case .custom: nil
        }
    }

    init(points: CGSize) {
        self = Self.allCases.first { $0.points == points } ?? .custom
    }
}

struct AppStatus: Equatable {
    enum Level { case normal, warning, error }

    var level = Level.normal
    var title = "Ready"
    var messages = ["Press Start."]
}

/// Connects the two windows with the engine. Reads the engine four times per second, but changes the
/// statistics window only once per second: macOS composes the windows of all displays in one place, so
/// every change on the second display takes time from the generator's display.
@Observable
final class GeneratorModel {
    private(set) var status = AppStatus()
    private(set) var snapshot: FrameEngine.Snapshot?
    private(set) var display: DisplayInfo?
    private(set) var pictureSizeInPixels = CGSize.zero
    private(set) var isRunning = false
    private(set) var cpu = CPULoad()
    let camera = CameraModel()

    var bufferSize = BufferSize.one {
        didSet { if bufferSize != oldValue { restart() } }
    }
    var codeRow = CodeRow.bottom {
        didSet { engine?.setRow(codeRow) }
    }
    /// Both follow the generator window, which sets them. To change the size, call its `setSize`.
    var pictureSize = PictureSize.original
    var isFullScreen = false

    @ObservationIgnored weak var window: GeneratorWindowController?
    @ObservationIgnored private var engine: FrameEngine?
    @ObservationIgnored private var latest: FrameEngine.Snapshot?
    @ObservationIgnored private var lastError: String?
    @ObservationIgnored private var startWhenVisible = false
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var stopReason: [String] = []
    @ObservationIgnored private var cpuMonitor = CPUMonitor()
    /// For the camera side. New for each start, because the numbers start from 1 again.
    @ObservationIgnored private var displayTimes = DisplayTimes()
    @ObservationIgnored private var cameraAddress: RTSPAddress?

    init() {
        let info = Bundle.main.infoDictionary
        Log.shared.write("App opened, version \(info?["CFBundleShortVersionString"] ?? "?") "
                         + "(\(info?["CFBundleVersion"] ?? "?")), \(ProcessInfo.processInfo.operatingSystemVersionString)")
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            Log.shared.write("App closed")
            Log.shared.close()
        }
        Task { [weak self] in
            var tick = 0
            while let self {
                self.refresh(publish: tick % 4 == 0)
                tick += 1
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    var canSave: Bool { !isRunning && (snapshot?.frames.taken ?? 0) > 0 }

    // MARK: Start and stop

    /// The space bar.
    func toggle() {
        if isRunning { stop() } else { start() }
    }

    /// Starts from frame 1, together with the camera if its address was entered. Opens the generator window if it is closed or minimized, and starts as
    /// soon as it is there.
    func start() {
        lastError = nil
        stopReason = []
        camera.clear()
        displayTimes = DisplayTimes()
        do {
            cameraAddress = try camera.address()
        } catch {
            lastError = error.localizedDescription
            refresh()
            return
        }
        startWhenVisible = true
        window?.show()
        refresh()
    }

    /// The window went away: stops and says why. Does nothing if the generator is not running.
    func stop(because reason: String) {
        startWhenVisible = false
        guard isRunning else { return }
        stopReason = [reason]
        Log.shared.write("Stopping. \(reason)")
        stop()
    }

    func stop() {
        startWhenVisible = false
        engine?.stop()
        if let engine { snapshot = engine.snapshot() }
        endRun()
        refresh()
    }

    /// The window moved to another display, or the buffer size changed: new statistics, same numbering.
    func restart() {
        guard isRunning, let engine else { return }
        engine.stop()
        launch(firstNumber: engine.nextNumber)
    }

    private func launch(firstNumber: Int) {
        guard let layer = window?.view.metalLayer, let display = DisplayInfo(window?.window.screen) else { return }
        self.display = display
        do {
            let engine = try FrameEngine(layer: layer, configuration: .init(
                capacity: bufferSize.frames(at: display.reportedRate), firstNumber: firstNumber,
                row: codeRow, expectedRefreshRate: display.reportedRate, displayTimes: displayTimes))
            self.engine = engine
            latest = nil
            isRunning = true
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled], reason: "Measuring")
            }
            Log.shared.write("Start at frame \(firstNumber). Display: \(display.name), "
                             + "\(String(format: "%.2f", display.reportedRate)) Hz reported. Buffer: \(bufferSize.rawValue). "
                             + "Picture: \(isFullScreen ? "full screen" : pictureSize.rawValue)")
            engine.start()
        } catch {
            lastError = error.localizedDescription
            Log.shared.write("Error at start: \(error.localizedDescription)")
            endRun()
        }
    }

    private func endRun() {
        if isRunning, let frames = snapshot?.frames {
            Log.shared.write("Stop. Displayed: \(frames.displayed), without a display time: \(frames.withoutTime), "
                             + "refreshes without a new frame: \(frames.missedRefreshes)")
        }
        isRunning = false
        camera.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    // MARK: Reading the engine

    /// `publish`: also show the new numbers. A stop and a new status are always shown at once.
    private func refresh(publish: Bool = true) {
        let window = self.window?.window
        if publish { camera.refresh() }
        if publish, let load = cpuMonitor.sample(engine: isRunning ? engine : nil) { cpu = load }
        if let window, window.isVisible {
            let current = DisplayInfo(window.screen)
            if current != display { display = current }
            let size = self.window?.view.pictureSize ?? .zero
            if size != pictureSizeInPixels { pictureSizeInPixels = size }
            if startWhenVisible, !isRunning {
                startWhenVisible = false
                launch(firstNumber: 1)
                if isRunning, let cameraAddress { camera.start(cameraAddress, displayTimes: displayTimes) }
            }
        }
        if isRunning, camera.isRunning, let error = camera.error {
            lastError = "Camera: \(error)"
            stop()
            return
        }
        if isRunning, let engine {
            let snapshot = engine.snapshot()
            latest = snapshot
            if publish || snapshot.error != nil || snapshot.lateFrame != nil { self.snapshot = snapshot }
            if let error = snapshot.error {
                lastError = error
                engine.stop()
                endRun()
            } else if let problem = snapshot.lateFrame {
                engine.stop()
                let last = snapshot.frames.lastDisplayed.map { "Stopped at frame \($0). " } ?? ""
                stopReason = [problem, last + "CPU load of the Mac: \(cpu.host.map { "\(Int($0 * 100))%" } ?? "unknown")."]
                if window?.occlusionState.contains(.visible) != true {
                    stopReason.append("The generator window is hidden.")
                }
                endRun()
            }
        }
        let status = currentStatus(window: window)
        if status != self.status { self.status = status }
    }

    private func currentStatus(window: NSWindow?) -> AppStatus {
        if let lastError { return AppStatus(level: .error, title: "Error", messages: [lastError]) }
        if !stopReason.isEmpty { return AppStatus(level: .warning, title: "Stopped", messages: stopReason) }

        var warnings = displayWarnings()
        if let problem = Log.shared.problem { warnings.append(problem) }
        if isRunning, let snapshot = latest {
            warnings += runWarnings(snapshot, isVisible: window?.occlusionState.contains(.visible) ?? false)
        }
        let title = !isRunning ? "Ready" : latest?.isFilling == true ? "Filling the buffer" : "Running"
        if !warnings.isEmpty { return AppStatus(level: .warning, title: title, messages: warnings) }
        return AppStatus(level: .normal, title: title,
                         messages: [isRunning ? "Everything works normally." : "Press Start."])
    }

    private func displayWarnings() -> [String] {
        guard let display else { return [] }
        var warnings: [String] = []
        if abs(display.reportedRate - 60) > 0.5 {
            warnings.append("The display does not run at 60 Hz.")
        }
        if display.isVariable { warnings.append("The display has a variable refresh rate.") }
        if display.isScaled {
            warnings.append("macOS scales the picture on this display, so the squares are not sharp.")
        }
        if display.rotation != 0 {
            warnings.append("The display is rotated by \(display.rotation)°, which may change the order of its lines.")
        }
        return warnings
    }

    private func runWarnings(_ snapshot: FrameEngine.Snapshot, isVisible: Bool) -> [String] {
        let frames = snapshot.frames
        guard isVisible else { return ["The generator window is hidden, so the results are not reliable."] }

        var warnings: [String] = []
        if frames.taken >= 120, frames.displayed == 0 {
            warnings.append("macOS does not report when frames are displayed, so delays cannot be measured.")
        }
        if frames.withoutTime > 0 {
            warnings.append("macOS gave no display time for \(frames.withoutTime) frame(s), last: "
                            + frames.lastWithoutTime.map(String.init).joined(separator: ", ") + ".")
        }
        if frames.wrongClock > 0 {
            warnings.append("\(frames.wrongClock) display times do not fit the app's clock and are left out.")
        }
        if let rate = frames.refreshRate, let display, abs(rate - display.reportedRate) > display.reportedRate * 0.01 {
            warnings.append("The measured refresh rate differs from the one macOS reports.")
        }
        if camera.isCodeMissing {
            warnings.append("The number cannot be read in the camera's picture. The whole row of squares with the markers "
                            + "at both ends must be visible.")
        }
        if frames.refreshVaries { warnings.append("The time between refreshes varies.") }
        return warnings
    }

    // MARK: Saving

    func saveCSV() {
        guard let recorder = engine?.recorder else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "latensia-frames.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        var text = "frame,outcome,generated_s,ready_s,taken_s,submitted_s,copied_s,deadline_s,due_s,displayed_s,"
            + "generated_to_displayed_ms,buffer_wait_ms,taken_to_displayed_ms\n"
        for entry in recorder.entries() {
            let shown = entry.outcome == .displayed
            let fields = [
                "\(entry.number)", entry.outcome.rawValue,
                seconds(entry.generated), seconds(entry.ready), seconds(entry.taken),
                seconds(entry.submitted), seconds(entry.copied), seconds(entry.deadline), seconds(entry.due),
                shown ? seconds(entry.displayed) : "",
                shown ? milliseconds(entry.displayed - entry.generated) : "",
                milliseconds(entry.taken - entry.ready),
                shown ? milliseconds(entry.displayed - entry.taken) : ""
            ]
            text += fields.joined(separator: ",") + "\n"
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func seconds(_ value: Double) -> String { String(format: "%.6f", value) }
    private func milliseconds(_ value: Double) -> String { String(format: "%.3f", value * 1000) }
}
