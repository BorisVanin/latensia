import Foundation
import QuartzCore

/// Writes the log file on a thread of its own. `write` only puts the message into a buffer, so the
/// threads that generate and display frames never wait for the disk.
///
/// Off by default: then there is no file and no thread. LATENSIA_LOG=on in .envrc builds the app with it.
nonisolated final class Log: @unchecked Sendable {
#if LOG_on
    private static let isOn = true
#else
    private static let isOn = false
#endif

    static let shared = Log(file: .libraryDirectory.appending(path: "Logs/Latensia/latensia.log"))

    private struct Message {
        let date: Date
        let clock: Double   // the same clock as the times of the frames
        let text: String
    }

    /// If the file cannot be written fast enough, further messages are dropped and counted.
    private static let bufferSize = 10_000

    private let file: URL
    private let condition = NSCondition()
    private var buffer: [Message] = []
    private var dropped = 0
    private var closing = false
    private var failure: String?
    private let ended = DispatchSemaphore(value: 0)

    private init(file: URL) {
        self.file = file
        guard Self.isOn else { return }
        buffer.reserveCapacity(256)
        let thread = Thread { [self] in run() }
        thread.name = "Latensia log"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// `text` is only made if the log is on.
    func write(_ text: @autoclosure () -> String) {
        guard Self.isOn else { return }
        let message = Message(date: Date(), clock: CACurrentMediaTime(), text: text())
        condition.lock()
        if buffer.count < Self.bufferSize { buffer.append(message) } else { dropped += 1 }
        condition.signal()
        condition.unlock()
    }

    /// Why the log file cannot be written, or nil.
    var problem: String? {
        condition.lock()
        defer { condition.unlock() }
        return failure
    }

    /// Writes what is still in the buffer. Called when the app quits.
    func close() {
        guard Self.isOn else { return }
        condition.lock()
        closing = true
        condition.signal()
        condition.unlock()
        _ = ended.wait(timeout: .now() + 1)
    }

    // MARK: Log thread

    private func run() {
        defer { ended.signal() }
        var file: FileHandle?
        while let (messages, lost) = nextMessages() {
            autoreleasepool {
                var text = messages.map(line).joined()
                if lost > 0 { text += "\(lost) messages were lost: the log buffer was full\n" }
                do {
                    let handle = try file ?? open()
                    file = handle
                    try handle.write(contentsOf: Data(text.utf8))
                    setFailure(nil)
                } catch {
                    file = nil
                    setFailure("The log file cannot be written: \(error.localizedDescription)")
                }
            }
        }
        try? file?.close()
    }

    /// Sleeps until there are messages. Nil when closing and everything is written.
    private func nextMessages() -> ([Message], Int)? {
        condition.lock()
        defer { condition.unlock() }
        while buffer.isEmpty, dropped == 0, !closing { condition.wait() }
        guard !buffer.isEmpty || dropped > 0 else { return nil }
        let result = (buffer, dropped)
        buffer = []
        dropped = 0
        return result
    }

    private func open() throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        return handle
    }

    private func line(_ message: Message) -> String {
        let date = message.date.formatted(.iso8601.time(includingFractionalSeconds: true))
        return "\(date)  \(String(format: "%.6f", message.clock))  \(message.text)\n"
    }

    private func setFailure(_ text: String?) {
        condition.lock()
        failure = text
        condition.unlock()
    }
}
