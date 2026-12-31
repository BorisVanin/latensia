import Foundation
import os

/// Keeps the times of the displayed frames and everything calculated from them. Its memory is
/// allocated once: the table holds the last `tableSize` frames and overwrites older ones.
nonisolated final class FrameRecorder: @unchecked Sendable {
    struct Entry: Sendable {
        enum Outcome: String, Sendable { case pending, displayed, noTime = "no display time" }

        var number = -1
        var generated = 0.0
        var ready = 0.0
        var taken = 0.0
        /// Until when the frame has to be finished, and when it is due on screen, according to macOS.
        var deadline = 0.0
        var due = 0.0
        /// When the display thread had handed it over, and when the GPU had copied it to the window.
        var submitted = 0.0
        var copied = 0.0
        var displayed = 0.0
        var outcome = Outcome.pending
    }

    struct Snapshot: Sendable {
        var refreshRate: Double?
        var refreshVaries = false
        var displayedRate: Double?
        var taken = 0
        var displayed = 0
        /// Frames for which macOS gave no display time: how many, and the last few of them.
        var withoutTime = 0
        var lastWithoutTime: [Int] = []
        var missedRefreshes = 0
        var wrongClock = 0
        var lastDisplayed: Int?
        /// Mean time from the timestamp on the frame to its display, over the last second of frames.
        var delay: Double?
    }

    static let tableSize = 216_000   // one hour at 60 fps

    private let lock = OSAllocatedUnfairLock()
    private let firstNumber: Int
    private let firstMeasured: Int
    private let expectedInterval: Double
    private let displayTimes: DisplayTimes

    private var table = [Entry](repeating: Entry(), count: tableSize)
    private var refreshes: [Double] = []
    private var shown: [Double] = []
    private var counters = Snapshot()
    private var copyError: (number: Int, text: String)?
    /// Delays of the frames displayed in the last second.
    private var delays: [(displayed: Double, delay: Double)] = []

    /// Frames before `firstMeasured` filled the buffer before the display started, so their wait
    /// is not typical. They are in the table but not in the delay.
    init(firstNumber: Int, firstMeasured: Int, expectedInterval: Double, displayTimes: DisplayTimes) {
        self.firstNumber = firstNumber
        self.firstMeasured = firstMeasured
        self.expectedInterval = expectedInterval
        self.displayTimes = displayTimes
        refreshes.reserveCapacity(513)
        shown.reserveCapacity(513)
        delays.reserveCapacity(256)
    }

    /// The display asked for a frame that is due on screen at `due`.
    func refresh(due: Double) {
        lock.lock()
        Self.append(due, to: &refreshes)
        lock.unlock()
    }

    func taken(_ frame: FrameBuffer.Frame, at time: Double, deadline: Double, due: Double) {
        lock.lock()
        table[frame.number % Self.tableSize] = Entry(
            number: frame.number, generated: frame.generated, ready: frame.ready, taken: time,
            deadline: deadline, due: due)
        counters.taken += 1
        lock.unlock()
    }

    func submitted(_ number: Int, at time: Double) {
        lock.lock()
        table[number % Self.tableSize].submitted = time
        lock.unlock()
    }

    func copied(_ number: Int, at time: Double, error: String?) {
        lock.lock()
        table[number % Self.tableSize].copied = time
        if let error { copyError = (number, error) }
        lock.unlock()
    }

    /// macOS reported when the frame was on screen; 0 means that it gave no
    /// time, which is counted and logged. Returns what went wrong and why, if the frame was late.
    func displayed(_ number: Int, at time: Double) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let place = number % Self.tableSize
        guard table[place].number == number else { return nil }

        guard time > 0 else {
            table[place].outcome = .noTime
            counters.withoutTime += 1
            counters.lastWithoutTime.append(number)
            if counters.lastWithoutTime.count > 10 { counters.lastWithoutTime.removeFirst() }
            Log.shared.write("Frame \(number): macOS gave no display time. \(times(of: number))")
            return nil
        }
        table[place].outcome = .displayed
        table[place].displayed = time
        displayTimes.add(number, at: time)
        counters.displayed += 1
        let previousNumber = counters.lastDisplayed ?? number - 1
        counters.lastDisplayed = number
        if number < firstNumber + 10 { Log.shared.write("Frame \(number): displayed. \(times(of: number))") }

        var problem: String?
        if let previous = shown.last {
            // One refresh per frame, also for the frames in between that got no display time.
            let refreshes = Int(((time - previous) / expectedInterval).rounded())
            let late = refreshes - (number - previousNumber)
            if late > 0 {
                counters.missedRefreshes += late
                problem = "Frame \(number) was shown \(late) refresh(es) late: \(reason(for: number))."
                Log.shared.write("\(problem ?? "") \(times(of: number))")
            }
        }
        Self.append(time, to: &shown)

        let entry = table[place]
        // A frame cannot be on screen before it was taken, or much later.
        guard time >= entry.taken, time - entry.taken < 1 else {
            counters.wrongClock += 1
            return problem
        }
        guard number >= firstMeasured else { return problem }
        delays.removeAll { $0.displayed <= time - 1 }
        delays.append((time, time - entry.generated))
        return problem
    }

    /// The frame's times for the log, relative to when it left the buffer. Called with the lock held.
    private func times(of number: Int) -> String {
        let frame = table[number % Self.tableSize]
        func step(_ name: String, _ time: Double) -> String {
            time == 0 ? "\(name) none" : String(format: "\(name) %+.2f", (time - frame.taken) * 1000)
        }
        return "ms from leaving the buffer (at \(String(format: "%.6f", frame.taken))): "
            + [step("generated", frame.generated), step("ready", frame.ready), step("submitted", frame.submitted),
               step("copied", frame.copied), step("targetTimestamp", frame.deadline),
               step("targetPresentationTimestamp", frame.due), step("presentedTime", frame.displayed)]
            .joined(separator: ", ")
    }

    /// Which step of the frame's way to the screen was late. Called with the lock held.
    private func reason(for number: Int) -> String {
        let frame = table[number % Self.tableSize]
        let before = number > 0 ? table[(number - 1) % Self.tableSize] : Entry()
        func ms(_ seconds: Double) -> String { String(format: "%.1f ms", seconds * 1000) }

        if let copyError, copyError.number == number { return copyError.text }

        if before.number == number - 1 {
            let step = frame.due - before.due
            if step > expectedInterval * 1.5 {
                let missing = Int((step / expectedInterval).rounded()) - 1
                let busy = before.submitted - before.taken
                return busy > expectedInterval
                    ? "the display thread was busy with the frame before it for \(ms(busy))"
                    : "macOS did not ask the app for a frame for \(missing) refresh(es), while the frame was ready"
            }
            if step < expectedInterval * 0.5 {
                return "macOS asked for two frames for the same refresh"
            }
        }
        if frame.taken > frame.deadline {
            return "macOS woke the display thread \(ms(frame.taken - frame.deadline)) after the deadline"
        }
        if frame.submitted > frame.deadline {
            return "the display thread needed \(ms(frame.submitted - frame.taken)) to hand it over, "
                + "\(ms(frame.submitted - frame.deadline)) past the deadline"
        }
        if frame.copied == 0 { return "the GPU had not finished copying it to the window" }
        if frame.copied > frame.deadline {
            return "the GPU finished copying it to the window \(ms(frame.copied - frame.deadline)) after the deadline"
        }
        return "the app finished it \(ms(frame.deadline - frame.copied)) before the deadline, "
            + "but macOS did not show it in time and gives no reason"
    }

    func snapshot(now: Double) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        var result = counters
        if !delays.isEmpty { result.delay = delays.reduce(0) { $0 + $1.delay } / Double(delays.count) }

        let intervals = Self.lastSecondIntervals(refreshes, now: now).sorted()
        if intervals.count >= 10 {
            let median = intervals[intervals.count / 2]
            result.refreshRate = 1 / median
            let unusual = intervals.count { abs($0 - median) > median * 0.05 }
            result.refreshVaries = unusual * 10 > intervals.count
        }
        let shownIntervals = Self.lastSecondIntervals(shown, now: now)
        if shownIntervals.count >= 2 {
            result.displayedRate = Double(shownIntervals.count) / shownIntervals.reduce(0, +)
        }
        return result
    }

    /// All frames still in the table, in number order.
    func entries() -> [Entry] {
        lock.lock()
        let copy = table
        lock.unlock()
        return copy.filter { $0.number >= 0 }.sorted { $0.number < $1.number }
    }

    private static func append(_ time: Double, to times: inout [Double]) {
        times.append(time)
        if times.count > 512 { times.removeFirst() }
    }

    /// Intervals between the times of the last second. Empty if the times stopped coming.
    private static func lastSecondIntervals(_ times: [Double], now: Double) -> [Double] {
        guard let last = times.last, last > now - 1 else { return [] }
        let recent = times.filter { $0 > last - 1.001 }
        return zip(recent.dropFirst(), recent).map { $0 - $1 }.filter { $0 > 0 }
    }
}
