import CoreVideo
import Foundation
import QuartzCore

/// Decodes a recorded H.265 file, reads the generator's number in every frame with the same code as
/// the app, and measures how long it takes.
@main
enum ReadTest {
    private static let framesBetweenSearches = 30

    static func main() {
        guard CommandLine.arguments.count == 2 else { fail("usage: read-test video.h265") }
        guard let data = FileManager.default.contents(atPath: CommandLine.arguments[1]) else { fail("Cannot read \(CommandLine.arguments[1])") }
        let frames = H265File.split([UInt8](data))
        guard !frames.isEmpty else { fail("No H.265 frames in the file") }

        let decoder = VideoDecoder()
        var decoding: [Double] = [], reading: [Double] = [], searching: [Double] = []
        var numbers: [(frame: Int, number: Int)] = []
        var mixed = 0
        var placement: CodeReader.Placement?
        let cpuBefore = cpuTime()

        for (index, frame) in frames.enumerated() {
            let start = CACurrentMediaTime()
            let picture: CVPixelBuffer?
            do { picture = try decoder.decode(frame) } catch { fail("Frame \(index): \(error.localizedDescription)") }
            guard let picture else { continue }
            decoding.append(CACurrentMediaTime() - start)

            _ = Luma.read(picture) { luma in
                if placement == nil || index % framesBetweenSearches == 0 {
                    let start = CACurrentMediaTime()
                    if let new = CodeReader.locate(in: luma, numbers: numbers.last.map { near($0.number) } ?? 0..<65536) { placement = new }
                    searching.append(CACurrentMediaTime() - start)
                }
                guard let placement else { return }
                let start = CACurrentMediaTime()
                let result = CodeReader.read(luma, at: placement, numbers: numbers.last.map { near($0.number) } ?? 0..<65536)
                reading.append(CACurrentMediaTime() - start)
                if let result {
                    numbers.append((index, result.newest))
                    if result.isMixed { mixed += 1 }
                }
            }
        }
        let cpu = cpuTime() - cpuBefore

        print("Frames in the file:   \(frames.count), decoded: \(decoding.count)")
        guard let first = numbers.first, let last = numbers.last else { fail("No number was read") }
        // Every camera frame should show the number after the one before it.
        let breaks = zip(numbers.dropFirst(), numbers).count { ($0.number - $1.number) & 0xFFFF != $0.frame - $1.frame }
        print("Numbers read:         \(numbers.count), from \(first.number) to \(last.number), breaks in the order: \(breaks)")
        print("Two numbers visible:  \(mixed) frames\n")
        print("ms per frame                       mean      max")
        printLine("Video decoder, first frame", Array(decoding.prefix(1)))
        printLine("Video decoder, all others", Array(decoding.dropFirst()))
        printLine("Reading the number", reading)
        printLine("Finding the markers", searching)
        let total = (decoding + reading + searching).reduce(0, +)
        print(String(format: "\nSpeed: %.0f frames per second for everything, %.0f for the reading alone",
                     Double(decoding.count) / total, Double(reading.count) / reading.reduce(0, +)))
        print(String(format: "CPU at 60 fps: %.1f%% of one core, markers searched twice per second", cpu / Double(frames.count) * 60 * 100))
    }

    /// The numbers that can follow, as in the app, where they are known from the display.
    private static func near(_ number: Int) -> Range<Int> { (number - 8)..<(number + 64) }

    private static func printLine(_ name: String, _ times: [Double]) {
        let mean = times.reduce(0, +) / Double(max(times.count, 1))
        print(name.padding(toLength: 30, withPad: " ", startingAt: 0), String(format: "%8.3f %8.3f", mean * 1000, (times.max() ?? 0) * 1000))
    }

    /// CPU time used by this process, in seconds.
    private static func cpuTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    private static func fail(_ text: String) -> Never {
        FileHandle.standardError.write(Data((text + "\n").utf8))
        exit(1)
    }
}
