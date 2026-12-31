import Foundation
import Metal
import QuartzCore

/// The generated frames waiting to be displayed: a ring with a fixed number of places.
///
/// All textures are allocated here, once. A generator thread that finds no free place sleeps, so
/// memory use cannot grow. Frame `n` always goes to place `n % capacity`, which keeps the display
/// in number order however many generator threads there are.
nonisolated final class FrameBuffer: @unchecked Sendable {
    /// Only one thread uses a frame's texture at a time; the place's state sees to that.
    struct Frame: @unchecked Sendable {
        let number: Int
        let texture: any MTLTexture
        var generated: Double = 0
        var ready: Double = 0
    }

    private enum State { case free, generating, ready, displaying }

    let capacity: Int
    let bytes: Int

    private let condition = NSCondition()
    private let textures: [any MTLTexture]
    private var states: [State]
    private var frames: [Frame?]
    private var claimedAt: [Double]
    private var nextToGenerate: Int
    private var nextToDisplay: Int
    private var stopped = false
    private var fillingEnded = false

    init?(device: any MTLDevice, capacity: Int, firstNumber: Int) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: FrameLayout.width, height: FrameLayout.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private

        var textures: [any MTLTexture] = []
        for _ in 0..<capacity {
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            textures.append(texture)
        }
        self.textures = textures
        self.capacity = capacity
        bytes = textures.reduce(0) { $0 + $1.allocatedSize }
        states = Array(repeating: .free, count: capacity)
        frames = Array(repeating: nil, count: capacity)
        claimedAt = Array(repeating: 0, count: capacity)
        nextToGenerate = firstNumber
        nextToDisplay = firstNumber
    }

    // MARK: Generator threads

    /// The next frame to draw. Sleeps while the buffer is full; nil once stopped.
    func claim() -> Frame? {
        condition.lock()
        defer { condition.unlock() }
        while !stopped, states[nextToGenerate % capacity] != .free { condition.wait() }
        guard !stopped else { return nil }

        let number = nextToGenerate
        nextToGenerate += 1
        states[number % capacity] = .generating
        claimedAt[number % capacity] = CACurrentMediaTime()
        return Frame(number: number, texture: textures[number % capacity])
    }

    func markReady(_ frame: Frame) {
        condition.lock()
        frames[frame.number % capacity] = frame
        states[frame.number % capacity] = .ready
        condition.broadcast()
        condition.unlock()
    }

    // MARK: Display thread

    /// Returns once every place holds a finished frame, or once stopped or told not to wait.
    func waitUntilFull() {
        condition.lock()
        while !stopped, !fillingEnded, states.contains(where: { $0 != .ready }) { condition.wait() }
        condition.unlock()
    }

    /// Ends `waitUntilFull` early, because a frame failed and the buffer will never be full.
    func endFilling() {
        condition.lock()
        fillingEnded = true
        condition.broadcast()
        condition.unlock()
    }

    /// The next frame in number order, or nil if it is not finished: the buffer ran empty.
    func takeNext() -> Frame? {
        condition.lock()
        defer { condition.unlock() }
        let place = nextToDisplay % capacity
        guard states[place] == .ready, let frame = frames[place] else { return nil }
        states[place] = .displaying
        nextToDisplay += 1
        return frame
    }

    /// Why `takeNext` found nothing.
    func reasonNextIsMissing() -> String {
        condition.lock()
        defer { condition.unlock() }
        let place = nextToDisplay % capacity
        switch states[place] {
        case .generating:
            let time = (CACurrentMediaTime() - claimedAt[place]) * 1000
            return String(format: "it is still being drawn, for %.1f ms so far", time)
        case .free:
            return "no generator thread has started drawing it"
        case .displaying:
            return "its place in the buffer is still being copied to the screen by the GPU"
        case .ready:
            return "it was finished just after it was needed"
        }
    }

    /// The GPU has finished copying the frame to the screen: its place can be used again.
    func release(_ frame: Frame) {
        condition.lock()
        states[frame.number % capacity] = .free
        condition.broadcast()
        condition.unlock()
    }

    // MARK: Any thread

    func stop() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }

    var isStopped: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopped
    }

    var readyCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return states.count { $0 == .ready }
    }

    var nextNumberToDisplay: Int {
        condition.lock()
        defer { condition.unlock() }
        return nextToDisplay
    }
}
