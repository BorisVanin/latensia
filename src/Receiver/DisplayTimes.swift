import os

/// When the generator's frames were on the screen, for the last seconds. Written by the display side,
/// read by the camera side. Uses the clock of `CACurrentMediaTime`.
nonisolated final class DisplayTimes: Sendable {
    /// Older times are not used: a camera picture cannot be that late.
    static let limit = 10.0
    /// At least `limit` seconds of frames. Divides 65536, after which the codes repeat.
    private static let places = 1024

    private struct State {
        var entries = [(number: Int, time: Double)](repeating: (-1, 0), count: places)
        var newest: Int?
        var end = Double.infinity
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func add(_ number: Int, at time: Double) {
        state.withLock {
            $0.entries[number % Self.places] = (number, time)
            $0.newest = number
        }
    }

    /// The generator stopped by itself: what arrives from the camera from now on is not measured.
    func end(at time: Double) {
        state.withLock { $0.end = min($0.end, time) }
    }

    /// When the generator stopped by itself; infinity as long as it has not.
    var end: Double { state.withLock { $0.end } }

    /// The last number that was on the screen.
    var newest: Int? { state.withLock { $0.newest } }

    /// The frame with this code that was displayed before `time`, or nil if there is none.
    func find(code: Int, before time: Double) -> (number: Int, time: Double)? {
        let entry = state.withLock { $0.entries[code % Self.places] }
        guard entry.number >= 0, entry.number & 0xFFFF == code, entry.time < time, time - entry.time <= Self.limit else { return nil }
        return entry
    }
}
