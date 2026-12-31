import CoreVideo
import Foundation
import os

/// One frame from the camera and what was measured with it. Times in seconds, 0 if there is none.
nonisolated struct CameraFrame: Identifiable, Sendable {
    enum Result: String, Sendable {
        case measured = ""
        case damaged = "Packets are missing"
        case notDecoded = "Not decoded"
        case notRead = "Number not readable"
        case noDisplayTime = "No display time from macOS"
    }

    /// Counts the camera's frames, starting with 1.
    let id: Int
    var result = Result.notDecoded
    /// The newest number visible in it.
    var number: Int?
    var showsTwoNumbers = false
    var displayed = 0.0
    var firstSlice = 0.0
    var received = 0.0

    /// From the display of the number on the screen to the arrival of the whole frame.
    var latency: Double? { result == .measured ? received - displayed : nil }
}

/// Decodes the camera's frames on its own thread, reads their numbers and calculates the latency.
nonisolated final class LatencyMeter: @unchecked Sendable {
    struct Summary: Sendable {
        var frames = 0
        var measured = 0
        var damaged = 0
        /// Frames whose number was readable.
        var read = 0
        var sum = 0.0

        var average: Double? { measured > 0 ? sum / Double(measured) : nil }
    }

    /// One hour at 60 fps. Older frames leave the list, but stay in the average.
    private static let listSize = 216_000

    private let displayTimes: DisplayTimes
    private let queue = DispatchQueue(label: "Camera decoder", qos: .userInteractive)
    /// Finding the markers is slow and must not hold up the frames.
    private let searchQueue = DispatchQueue(label: "Marker search", qos: .utility)
    private let summaryLock = OSAllocatedUnfairLock(initialState: Summary())
    private let placement = OSAllocatedUnfairLock<CodeReader.Placement?>(initialState: nil)
    private let isSearching = OSAllocatedUnfairLock(initialState: false)

    // Used only on `queue`.
    private let decoder = VideoDecoder()
    private var frames: [CameraFrame] = []
    private var summaryNow = Summary()
    private var hasDecoderProblem = false
    private var isFinished = false

    init(displayTimes: DisplayTimes) {
        self.displayTimes = displayTimes
    }

    var summary: Summary { summaryLock.withLock { $0 } }

    /// Called on the receiving thread; returns at once. The times of arrival are already in the frame.
    func add(_ frame: ReceivedFrame) {
        queue.async { [self] in
            guard !isFinished, frame.complete < displayTimes.end else { return }
            let result = measure(frame)
            if frames.count < Self.listSize {
                frames.append(result)
            } else {
                frames[(result.id - 1) % Self.listSize] = result
            }
            let now = summaryNow
            summaryLock.withLock { $0 = now }
        }
    }

    /// Ends the measurement. Returns all frames in the order in which they came.
    func finish() -> [CameraFrame] {
        queue.sync {
            isFinished = true
            let start = summaryNow.frames > frames.count ? summaryNow.frames % Self.listSize : 0
            return Array(frames[start...] + frames[..<start])
        }
    }

    private func measure(_ frame: ReceivedFrame) -> CameraFrame {
        summaryNow.frames += 1
        var result = CameraFrame(id: summaryNow.frames, firstSlice: frame.firstSlice, received: frame.complete)

        // A damaged frame is decoded too, because the next ones are based on it.
        var picture: CVPixelBuffer?
        do {
            picture = try decoder.decode(frame)
        } catch {
            if !hasDecoderProblem { Log.shared.write("Camera: \(error.localizedDescription)") }
            hasDecoderProblem = true
        }
        if frame.isDamaged {
            summaryNow.damaged += 1
            result.result = .damaged
            return result
        }
        guard let picture else { return result }

        guard let reading = read(picture) else {
            result.result = .notRead
            return result
        }
        summaryNow.read += 1
        result.showsTwoNumbers = reading.isMixed
        guard let shown = displayTimes.find(code: reading.newest, before: frame.complete) else {
            result.result = .noDisplayTime
            return result
        }
        result.number = shown.number
        result.displayed = shown.time
        result.result = .measured
        summaryNow.measured += 1
        summaryNow.sum += frame.complete - shown.time
        return result
    }

    private func read(_ picture: CVPixelBuffer) -> CodeReader.Reading? {
        // Only what was on the screen in the last seconds can be in the picture.
        guard let newest = displayTimes.newest else { return nil }
        let numbers = (newest - Int(DisplayTimes.limit) * 60)..<(newest + 2)
        let reading = placement.withLock { $0 }.flatMap { placement in
            Luma.read(picture) { CodeReader.read($0, at: placement, numbers: numbers) } ?? nil
        }
        // At the start, and when the camera or the screen has moved.
        if reading == nil || reading?.isWeak == true { search(picture, numbers: numbers) }
        return reading
    }

    private func search(_ picture: CVPixelBuffer, numbers: Range<Int>) {
        let isFree = isSearching.withLock { isSearching in
            defer { isSearching = true }
            return !isSearching
        }
        guard isFree else { return }
        nonisolated(unsafe) let picture = picture
        searchQueue.async { [self] in
            let new = Luma.read(picture) { CodeReader.locate(in: $0, numbers: numbers) } ?? nil
            if let new { placement.withLock { $0 = new } }
            // Not more than twice per second.
            searchQueue.asyncAfter(deadline: .now() + 0.5) { [self] in isSearching.withLock { $0 = false } }
        }
    }
}
