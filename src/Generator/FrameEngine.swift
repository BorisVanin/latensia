import Foundation
import Metal
import os
import QuartzCore

/// Generates frames on its own thread(s), and displays one per screen refresh on another.
///
/// It runs once: after a stop or an error, a new engine is made. If a refresh comes and the next
/// frame is not in the buffer, it turns the window red, stops and reports the error. If a frame is
/// late, it stops with the last displayed frame on the screen and reports the reason.
nonisolated final class FrameEngine: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    struct Configuration: Sendable {
        var capacity: Int
        var firstNumber: Int
        var row: CodeRow
        var expectedRefreshRate: Double
        var displayTimes: DisplayTimes
    }

    struct Snapshot: Sendable {
        var error: String?
        var lateFrame: String?
        var isFilling = false
        var generated = 0
        var generatedRate = 0.0
        var timePerFrame = 0.0
        var threads = 0
        var buffered = 0
        var capacity = 0
        var bytes = 0
        var frames = FrameRecorder.Snapshot()
    }

    private struct Shared {
        var row: CodeRow
        var error: String?
        var lateFrame: String?
        var isFilling = true
        var generated = 0
        var timePerFrame = 0.0
        var generatedTimes: [Double] = []
        var threads = 0
        var runLoop: CFRunLoop?
        var generatorPorts: [thread_t] = []
        var displayPort: thread_t?
    }

    let recorder: FrameRecorder
    private let displayTimes: DisplayTimes

    private let layer: CAMetalLayer
    private let configuration: Configuration
    private let buffer: FrameBuffer
    private let renderer: FrameRenderer
    private let lock = NSLock()
    private var shared: Shared
    private let displayEnded = DispatchSemaphore(value: 0)
    private let maximumThreads = FrameEngine.performanceCores()
    private var lowRefreshes = 0   // display thread only

    init(layer: CAMetalLayer, configuration: Configuration) throws {
        guard let device = layer.device else { throw FrameRenderer.Failure.unavailable("a device") }
        guard let buffer = FrameBuffer(device: device, capacity: configuration.capacity,
                                       firstNumber: configuration.firstNumber) else {
            throw FrameRenderer.Failure.unavailable("a buffer of \(configuration.capacity) frames")
        }
        self.layer = layer
        self.configuration = configuration
        self.buffer = buffer
        renderer = try FrameRenderer(device: device, screenFormat: layer.pixelFormat)
        displayTimes = configuration.displayTimes
        recorder = FrameRecorder(firstNumber: configuration.firstNumber,
                                 firstMeasured: configuration.firstNumber + configuration.capacity,
                                 expectedInterval: 1 / configuration.expectedRefreshRate,
                                 displayTimes: configuration.displayTimes)
        shared = Shared(row: configuration.row)
        super.init()
    }

    // MARK: Control

    func start() {
        addGeneratorThread()
        startThread("Latensia display") { $0.runDisplay() }
    }

    /// Returns when the display thread has let go of the window. The last picture stays on it.
    func stop() {
        buffer.stop()
        if let runLoop = withShared({ $0.runLoop }) { CFRunLoopStop(runLoop) }
        _ = displayEnded.wait(timeout: .now() + 0.5)
        displayEnded.signal()
    }

    func setRow(_ row: CodeRow) {
        withShared { $0.row = row }
    }

    /// The number a following engine should start with, so that numbers continue.
    var nextNumber: Int { buffer.nextNumberToDisplay }

    func snapshot() -> Snapshot {
        let now = CACurrentMediaTime()
        var result = withShared { shared in
            Snapshot(error: shared.error, lateFrame: shared.lateFrame, isFilling: shared.isFilling, generated: shared.generated,
                     generatedRate: Double(shared.generatedTimes.count { $0 > now - 1 }),
                     timePerFrame: shared.timePerFrame, threads: shared.threads)
        }
        result.buffered = buffer.readyCount
        result.capacity = buffer.capacity
        result.bytes = buffer.bytes
        result.frames = recorder.snapshot(now: now)
        return result
    }

    /// CPU seconds used so far by the generator thread(s) and by the display thread.
    func threadTimes() -> (generator: Double, display: Double)? {
        guard !buffer.isStopped else { return nil }
        let (generators, display) = withShared { ($0.generatorPorts, $0.displayPort) }
        guard let display, let displayTime = CPUMonitor.time(of: display) else { return nil }
        return (generators.compactMap(CPUMonitor.time).reduce(0, +), displayTime)
    }

    // MARK: Generator threads

    private func addGeneratorThread() {
        let index = withShared { shared in
            shared.threads += 1
            return shared.threads
        }
        Log.shared.write("Generator thread \(index) started")
        startThread("Latensia generator \(index)") { $0.runGenerator() }
    }

    private func runGenerator() {
        withShared { $0.generatorPorts.append(pthread_mach_thread_np(pthread_self())) }
        while var frame = buffer.claim() {
            autoreleasepool {
                frame.generated = CACurrentMediaTime()
                let claimed = frame
                renderer.generate(claimed, row: withShared { $0.row }) { [self] error in
                    if let error {
                        fail(error)
                        return
                    }
                    var finished = claimed
                    finished.ready = CACurrentMediaTime()
                    count(finished)
                    buffer.markReady(finished)
                }
            }
        }
    }

    private func count(_ frame: FrameBuffer.Frame) {
        withShared { shared in
            let time = frame.ready - frame.generated
            shared.timePerFrame = shared.generated == 0 ? time : shared.timePerFrame * 0.95 + time * 0.05
            shared.generated += 1
            shared.generatedTimes.append(frame.ready)
            if shared.generatedTimes.count > 512 { shared.generatedTimes.removeFirst() }
        }
    }

    // MARK: Display thread

    private func runDisplay() {
        defer { displayEnded.signal() }
        withShared { $0.displayPort = pthread_mach_thread_np(pthread_self()) }
        waitForFrames()

        let link = CAMetalDisplayLink(metalLayer: layer)
        let rate = Float(configuration.expectedRefreshRate)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.delegate = self
        link.add(to: .current, forMode: .default)
        withShared { $0.runLoop = CFRunLoopGetCurrent() }
        while !buffer.isStopped {
            autoreleasepool {
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
            }
        }
        link.invalidate()
    }

    /// The display starts with a full buffer. An error while filling it ends the wait too.
    private func waitForFrames() {
        buffer.waitUntilFull()
        withShared { $0.isFilling = false }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        autoreleasepool {
            guard !buffer.isStopped else { return }
            let now = CACurrentMediaTime()
            recorder.refresh(due: update.targetPresentationTimestamp)

            guard withShared({ $0.error }) == nil else {
                endInRed(update.drawable)
                return
            }
            guard let frame = buffer.takeNext() else {
                fail("The frame buffer ran empty. Frame \(buffer.nextNumberToDisplay) is not ready: "
                     + "\(buffer.reasonNextIsMissing()).")
                endInRed(update.drawable)
                return
            }
            recorder.taken(frame, at: now, deadline: update.targetTimestamp, due: update.targetPresentationTimestamp)
            let drawable = update.drawable
            drawable.addPresentedHandler { [self] drawable in
                if let problem = recorder.displayed(frame.number, at: drawable.presentedTime) {
                    stopAfterLateFrame(problem)
                }
            }
            renderer.show(frame.texture, on: drawable) { [buffer, recorder] time, error in
                recorder.copied(frame.number, at: time, error: error)
                buffer.release(frame)
            }
            recorder.submitted(frame.number, at: CACurrentMediaTime())
            addThreadIfFallingBehind()
        }
    }

    /// Shows no further frame, so the last displayed one stays on the screen.
    private func stopAfterLateFrame(_ problem: String) {
        guard !buffer.isStopped else { return }
        displayTimes.end(at: CACurrentMediaTime())
        withShared { if $0.lateFrame == nil { $0.lateFrame = problem } }
        buffer.stop()
    }

    private func endInRed(_ drawable: any CAMetalDrawable) {
        displayTimes.end(at: CACurrentMediaTime())
        renderer.showRed(on: drawable)
        buffer.stop()
    }

    /// Less than half a buffer for 15 refreshes in a row: one more generator thread.
    private func addThreadIfFallingBehind() {
        lowRefreshes = buffer.readyCount * 2 < buffer.capacity ? lowRefreshes + 1 : 0
        guard lowRefreshes >= 15, withShared({ $0.threads }) < maximumThreads else { return }
        lowRefreshes = 0
        addGeneratorThread()
    }

    // MARK: Helpers

    /// Keeps the first error. The display thread sees it at the next refresh and turns the window red.
    private func fail(_ message: String) {
        withShared { if $0.error == nil { $0.error = message } }
        Log.shared.write("Error: \(message)")
        buffer.endFilling()
    }

    private func startThread(_ name: String, _ body: @escaping @Sendable (FrameEngine) -> Void) {
        let thread = Thread { [self] in body(self) }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func withShared<Result>(_ body: (inout Shared) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&shared)
    }

    private static func performanceCores() -> Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 else {
            return max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
        }
        return Int(count)
    }
}
