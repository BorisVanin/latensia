import AppKit
import Observation
import os
import QuartzCore

/// The camera side of a measurement, for the statistics window. The address contains a password: it
/// is not saved and not logged.
@Observable
final class CameraModel {
    var url = ""
    var transport = RTSPTransport.udp
    private(set) var summary = LatencyMeter.Summary()
    private(set) var lostPackets = 0
    private(set) var framesPerSecond: Double?
    /// The frames of the last measurement; empty while one is running.
    private(set) var report: [CameraFrame] = []

    private struct Connection: Sendable {
        var lostPackets = 0
        var error: String?
    }

    @ObservationIgnored private var receiver: RTSPReceiver?
    @ObservationIgnored private var meter: LatencyMeter?
    @ObservationIgnored private var connection = OSAllocatedUnfairLock(initialState: Connection())
    /// The times in the report count from here.
    @ObservationIgnored private var started = 0.0
    @ObservationIgnored private var last = (time: 0.0, frames: 0, read: 0)
    /// Whether frames arrived in the last second, but none with a readable number.
    @ObservationIgnored private(set) var isCodeMissing = false

    var isRunning: Bool { receiver != nil }

    /// Why the connection ended, if it did not end by `stop`.
    var error: String? { connection.withLock { $0.error } }

    /// Nil if no address was entered: then only the generator runs.
    func address() throws -> RTSPAddress? {
        url.allSatisfy(\.isWhitespace) ? nil : try RTSPAddress(url)
    }

    /// Forgets the last measurement.
    func clear() {
        summary = .init()
        lostPackets = 0
        framesPerSecond = nil
        report = []
        isCodeMissing = false
        connection = OSAllocatedUnfairLock(initialState: Connection())
    }

    func start(_ address: RTSPAddress, displayTimes: DisplayTimes) {
        clear()
        let connection = connection
        let meter = LatencyMeter(displayTimes: displayTimes)
        let receiver = RTSPReceiver(
            address: address, transport: transport,
            onStream: { _ in Log.shared.write("Camera: connected") },
            onFrame: { frame, counters in
                meter.add(frame)
                connection.withLock { $0.lostPackets = counters.lostPackets }
            },
            onEnd: { error in
                let text = error?.localizedDescription
                Log.shared.write("Camera: disconnected. \(text ?? "")")
                connection.withLock { $0.error = text }
            })
        self.meter = meter
        self.receiver = receiver
        started = CACurrentMediaTime()
        last = (ProcessInfo.processInfo.systemUptime, 0, 0)
        Log.shared.write("Camera: connecting, video over \(transport.rawValue)")
        receiver.start()
    }

    /// Ends the measurement and makes its report.
    func stop() {
        guard let receiver, let meter else { return }
        receiver.stop()
        report = meter.finish()
        summary = meter.summary
        lostPackets = connection.withLock { $0.lostPackets }
        framesPerSecond = nil
        isCodeMissing = false
        self.receiver = nil
        self.meter = nil
        Log.shared.write("Camera: \(summary.frames) frames, \(summary.measured) measured, average latency "
                         + (summary.average.map { String(format: "%.2f ms", $0 * 1000) } ?? "unknown"))
    }

    /// Called once per second, together with the other numbers of the window.
    func refresh() {
        guard let meter else { return }
        let time = ProcessInfo.processInfo.systemUptime
        guard time - last.time > 0.9 else { return }
        summary = meter.summary
        lostPackets = connection.withLock { $0.lostPackets }
        framesPerSecond = Double(summary.frames - last.frames) / (time - last.time)
        isCodeMissing = summary.frames > last.frames && summary.read == last.read
        last = (time, summary.frames, summary.read)
    }

    // MARK: Report

    /// Writes the report into the Downloads folder and shows it in Finder.
    func saveReport() {
        var text = "camera_frame,screen_frame,latency_ms,note,two_numbers_visible,displayed_s,first_slice_s,received_s\n"
        for frame in report {
            let fields = [
                "\(frame.id)", frame.number.map(String.init) ?? "",
                frame.latency.map { String(format: "%.3f", $0 * 1000) } ?? "",
                frame.result.rawValue, frame.showsTwoNumbers ? "yes" : "",
                seconds(frame.displayed), seconds(frame.firstSlice), seconds(frame.received)
            ]
            text += fields.joined(separator: ",") + "\n"
        }
        text += "average,,\(summary.average.map { String(format: "%.3f", $0 * 1000) } ?? ""),"
            + "\(summary.measured) of \(summary.frames) frames measured,,,,\n"

        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let file = URL.downloadsDirectory.appending(path: "latensia-\(format.string(from: .now)).csv")
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func seconds(_ time: Double) -> String { time == 0 ? "" : String(format: "%.6f", time - started) }
}
