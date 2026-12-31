import Foundation

enum H265File {
    /// Cuts the file at its start codes (0, 0, 1) and puts the units of each frame together.
    static func split(_ data: [UInt8]) -> [ReceivedFrame] {
        var starts: [Int] = []
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var place = 0
            while place < bytes.count, let next = memmem(base + place, bytes.count - place, [0, 0, 1] as [UInt8], 3) {
                place = base.distance(to: UnsafeRawPointer(next)) + 3
                starts.append(place)
            }
        }
        var frames: [ReceivedFrame] = []
        var current = ReceivedFrame()
        for (index, start) in starts.enumerated() {
            var end = index + 1 < starts.count ? starts[index + 1] - 3 : data.count
            while end > start, data[end - 1] == 0 { end -= 1 }
            guard end - start > 2 else { continue }
            let isPicture = (data[start] >> 1) & 0x3F < 32
            // A frame ends before the first slice of the next one, or before what precedes that slice.
            if current.slices > 0, !isPicture || data[start + 2] & 0x80 != 0 {
                frames.append(current)
                current = ReceivedFrame()
            }
            if isPicture { current.slices += 1 }
            current.units.append(Array(data[start..<end]))
        }
        if current.slices > 0 { frames.append(current) }
        return frames
    }
}
