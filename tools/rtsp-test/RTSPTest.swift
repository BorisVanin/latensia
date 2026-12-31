import Foundation
import os

/// Receives the camera's stream with the same code as the app and prints what arrived and when.
@main
enum RTSPTest {
    private struct State {
        var stream: RTSPReceiver.Stream?
        var frames: [ReceivedFrame] = []
        var counters = RTSPReceiver.Counters()
        var error: String?
    }

    static func main() {
        var seconds = 10.0
        var file: String?
        var url: String?
        var transport = RTSPTransport.udp
        var overwrites = false
        var arguments = CommandLine.arguments.dropFirst()
        while let argument = arguments.popFirst() {
            switch argument {
            case "--seconds":
                guard let value = arguments.popFirst().flatMap(Double.init), value > 0 else { usage() }
                seconds = value
            case "--save":
                guard let value = arguments.popFirst() else { usage() }
                file = value
            case "--tcp": transport = .tcp
            case "--overwrite": overwrites = true
            default:
                guard url == nil, !argument.hasPrefix("-") else { usage() }
                url = argument
            }
        }

        guard let url else { usage() }
        let address: RTSPAddress
        do { address = try RTSPAddress(url) } catch { fail(error.localizedDescription) }

        var output: FileHandle?
        if let file {
            guard overwrites || !FileManager.default.fileExists(atPath: file) else {
                fail("\(file) already exists. Add --overwrite to replace it")
            }
            guard FileManager.default.createFile(atPath: file, contents: nil),
                  let handle = FileHandle(forWritingAtPath: file) else { fail("Cannot write \(file)") }
            output = handle
        }

        let state = OSAllocatedUnfairLock(initialState: State())
        let ended = DispatchSemaphore(value: 0)
        let receiver = RTSPReceiver(
            address: address, transport: transport,
            onStream: { stream in state.withLock { $0.stream = stream } },
            onFrame: { frame, counters in
                state.withLock {
                    $0.frames.append(frame)
                    $0.counters = counters
                }
            },
            onEnd: { error in
                let text = error?.localizedDescription
                state.withLock { $0.error = text }
                ended.signal()
            })

        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { receiver.stop() }
        interrupt.resume()

        print("Connecting…")
        receiver.start()

        var summary = Summary()
        var hasEnded = false
        var isFirst = true
        while !hasEnded {
            hasEnded = ended.wait(timeout: .now() + 1) == .success
            // Printing and writing happen here, away from the receiving thread.
            let (stream, frames, counters) = state.withLock { state in
                defer { state.frames.removeAll(keepingCapacity: true) }
                return (state.stream, state.frames, state.counters)
            }
            if isFirst, let stream, !frames.isEmpty {
                isFirst = false
                summary.clockRate = stream.clockRate
                print("Receiving H.265 over \(transport.rawValue). Ctrl+C stops.\n")
                print("frames  slices  first slice -> whole frame  damaged  lost packets")
                if let output { write(stream.parameters, to: output) }
            }
            if !frames.isEmpty {
                summary.add(frames)
                if let output { for frame in frames { write(frame.units, to: output) } }
                if !hasEnded { printLine(frames, counters) }
            }
            if summary.duration >= seconds { receiver.stop() }
            if hasEnded { summary.print(counters) }
        }
        interrupt.cancel()
        try? output?.close()
        if let file, summary.count > 0 { print("Video saved: \(file)") }
        if let error = state.withLock({ $0.error }) { fail(error) }
    }

    private static func printLine(_ frames: [ReceivedFrame], _ counters: RTSPReceiver.Counters) {
        let slices = Set(frames.map(\.slices)).sorted().map(String.init).joined(separator: ",")
        let wait = frames.reduce(0) { $0 + $1.complete - $1.firstSlice } / Double(frames.count)
        print(pad("\(frames.count)", 6), pad(slices, 7), pad(String(format: "%.2f ms", wait * 1000), 27),
              pad("\(frames.count { $0.isDamaged })", 8), pad("\(counters.lostPackets)", 13))
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        String(repeating: " ", count: max(0, width - text.count)) + text
    }

    private static func write(_ units: [[UInt8]], to file: FileHandle) {
        for unit in units { try? file.write(contentsOf: Data([0, 0, 0, 1] + unit)) }
    }

    private static func usage() -> Never { fail("usage: rtsp-test 'rtsp://user:password@host/path' [--tcp] [--seconds 10] [--save video.h265 [--overwrite]]") }

    private static func fail(_ text: String) -> Never {
        FileHandle.standardError.write(Data((text + "\n").utf8))
        exit(1)
    }
}

/// Results of the whole test. Keeps only times, not the video.
private struct Summary {
    var clockRate = 90000.0
    private var toFirstSlice: [Double] = []
    private var toWhole: [Double] = []
    private var arrivals: [Double] = []
    private var cameraTimes: [UInt32] = []
    private var slices: [Int: Int] = [:]
    private var damaged = 0
    private var bytes = 0

    var count: Int { arrivals.count }
    var duration: Double { (arrivals.last ?? 0) - (arrivals.first ?? 0) }

    mutating func add(_ frames: [ReceivedFrame]) {
        for frame in frames {
            toFirstSlice.append(frame.firstSlice - frame.firstPacket)
            toWhole.append(frame.complete - frame.firstSlice)
            arrivals.append(frame.complete)
            cameraTimes.append(frame.cameraTime)
            slices[frame.slices, default: 0] += 1
            if frame.isDamaged { damaged += 1 }
            bytes += frame.size
        }
    }

    func print(_ counters: RTSPReceiver.Counters) {
        guard count > 1, duration > 0 else {
            Swift.print("No video was received.")
            return
        }
        let camera = zip(cameraTimes.dropFirst(), cameraTimes).map { Double(Int32(bitPattern: $0 &- $1)) / clockRate }
        Swift.print("""

        Frames:                      \(count) in \(String(format: "%.1f", duration)) s, damaged: \(damaged), lost packets: \(counters.lostPackets)
        Slices per frame:            \(slices.sorted { $0.key < $1.key }.map { "\($0.key) in \($0.value) frames" }.joined(separator: ", "))
        Bit rate:                    \(String(format: "%.1f Mbit/s", Double(bytes) * 8 / duration / 1_000_000))

        ms                              min     mean      max
        First packet -> first slice \(row(toFirstSlice))
        First slice -> whole frame  \(row(toWhole))
        Between frames, arrival     \(row(zip(arrivals.dropFirst(), arrivals).map { $0 - $1 }))
        Between frames, camera      \(row(camera))
        """)
        if counters.wrongEnds > 0 {
            Swift.print("\nWarning: \(counters.wrongEnds) times a frame continued after its marked end, so frames and their times are not reliable.")
        }
    }

    private func row(_ values: [Double]) -> String {
        [values.min() ?? 0, values.reduce(0, +) / Double(max(values.count, 1)), values.max() ?? 0]
            .map { String(format: "%8.2f", $0 * 1000) }.joined(separator: " ")
    }
}
