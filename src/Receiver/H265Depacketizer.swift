import Foundation

/// One received video frame, still encoded. All times are in the clock of `CACurrentMediaTime`.
nonisolated struct ReceivedFrame: Sendable {
    /// The camera's own time of the frame, in units of the stream's clock (normally 1/90000 s).
    var cameraTime: UInt32 = 0
    /// When its first packet arrived.
    var firstPacket = 0.0
    /// When its first slice had arrived completely: the earliest moment to start decoding.
    var firstSlice = 0.0
    /// When the whole frame had arrived.
    var complete = 0.0
    var slices = 0
    var isKeyFrame = false
    /// Packets are missing.
    var isDamaged = false
    /// The parts of the H.265 stream in this frame, without start codes.
    var units: [[UInt8]] = []

    var size: Int { units.reduce(0) { $0 + $1.count } }
}

/// Puts the RTP packets of an H.265 stream together to frames (RFC 7798).
///
/// Some cameras send several units as if they were one, with start codes (0, 0, 1) between them. A
/// start code never occurs inside a unit, so such data is split there.
nonisolated struct H265Depacketizer {
    private(set) var lostPackets = 0
    /// Frames that continued after the packet marked as their last one. Their `complete` is too early.
    private(set) var wrongEnds = 0

    private var frame = ReceivedFrame()
    private var hasPackets = false
    private var fragment: [UInt8]?
    /// How much of `fragment` was already searched for start codes.
    private var searched = 0
    private var expected: UInt16?
    private var lastArrival = 0.0
    private var lastFinished: UInt32?

    /// Returns the frames that this packet completed: none, one, or two if the end of the one before was lost.
    mutating func add(_ packet: ArraySlice<UInt8>, arrival: Double, payloadType: UInt8) -> [ReceivedFrame] {
        let base = packet.startIndex
        guard packet.count >= 12, packet[base] >> 6 == 2, packet[base + 1] & 0x7F == payloadType else { return [] }
        let isLast = packet[base + 1] & 0x80 != 0
        let sequence = UInt16(packet[base + 2]) << 8 | UInt16(packet[base + 3])
        let time = packet[(base + 4)..<(base + 8)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }

        var content = base + 12 + Int(packet[base] & 0x0F) * 4
        var end = packet.endIndex
        if packet[base] & 0x10 != 0 {
            guard content + 4 <= end else { return [] }
            content += 4 + (Int(packet[content + 2]) << 8 | Int(packet[content + 3])) * 4
        }
        if packet[base] & 0x20 != 0 { end -= Int(packet[end - 1]) }

        var isAfterGap = false
        if let expected, sequence != expected {
            let gap = Int(sequence &- expected)
            guard gap < 32768 else { return [] }   // an old packet
            lostPackets += gap
            isAfterGap = true
            fragment = nil
            if hasPackets { frame.isDamaged = true }
        }
        expected = sequence &+ 1

        var finished: [ReceivedFrame] = []
        if hasPackets, time != frame.cameraTime {
            // The packet that marks the end did not come.
            if let previous = finish(at: lastArrival) { finished.append(previous) }
        }
        if !hasPackets {
            hasPackets = true
            // Parameters sent before the picture with the same time belong to it.
            if frame.firstPacket == 0 || frame.cameraTime != time { frame.firstPacket = arrival }
            frame.cameraTime = time
            if time == lastFinished { wrongEnds += 1 }
        }
        if isAfterGap { frame.isDamaged = true }
        lastArrival = arrival

        if content + 2 < end { addContent(packet[content..<end], arrival: arrival) }
        if isLast, let current = finish(at: arrival) { finished.append(current) }
        return finished
    }

    private mutating func addContent(_ bytes: ArraySlice<UInt8>, arrival: Double) {
        let base = bytes.startIndex
        switch (bytes[base] >> 1) & 0x3F {
        case 48:   // several units in one packet
            var place = base + 2
            while place + 2 <= bytes.endIndex {
                let length = Int(bytes[place]) << 8 | Int(bytes[place + 1])
                place += 2
                guard length > 2, place + length <= bytes.endIndex else { break }
                addUnits(Array(bytes[place..<(place + length)]), arrival: arrival)
                place += length
            }
        case 49:   // a piece of one unit
            let piece = bytes[base + 2]
            if piece & 0x80 != 0 {
                fragment = [bytes[base] & 0x81 | (piece & 0x3F) << 1, bytes[base + 1]]
                searched = 0
            }
            guard var data = fragment else {
                frame.isDamaged = true
                return
            }
            fragment = nil   // so that `data` is changed in place, not copied
            data.append(contentsOf: bytes[(base + 3)...])
            // A slice is complete as soon as the next start code has arrived.
            addCompleteUnits(from: &data, arrival: arrival)
            if piece & 0x40 != 0 {
                addUnit(data, arrival: arrival)
            } else {
                fragment = data
            }
        case 50...: break
        default: addUnits(Array(bytes), arrival: arrival)
        }
    }

    private mutating func addUnits(_ data: [UInt8], arrival: Double) {
        var data = data
        searched = 0
        addCompleteUnits(from: &data, arrival: arrival)
        addUnit(data, arrival: arrival)
    }

    /// Takes out every unit that is followed by a start code and leaves the rest.
    private mutating func addCompleteUnits(from data: inout [UInt8], arrival: Double) {
        while let place = Self.startCode(in: data, from: searched) {
            addUnit(Array(data[..<place]), arrival: arrival)
            data.removeSubrange(..<(place + 3))
            searched = 0
        }
        searched = max(0, data.count - 2)
    }

    private static func startCode(in data: [UInt8], from start: Int) -> Int? {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress, start < bytes.count,
                  let place = memmem(base + start, bytes.count - start, [0, 0, 1] as [UInt8], 3) else { return nil }
            return base.distance(to: UnsafeRawPointer(place))
        }
    }

    private mutating func addUnit(_ data: [UInt8], arrival: Double) {
        var unit = data
        while unit.last == 0 { unit.removeLast() }   // the first zero of a four-byte start code
        guard unit.count > 2 else { return }
        let type = (unit[0] >> 1) & 0x3F
        if type < 32 {
            if frame.slices == 0 { frame.firstSlice = arrival }
            frame.slices += 1
            if (16...23).contains(type) { frame.isKeyFrame = true }
        }
        frame.units.append(unit)
    }

    private mutating func finish(at time: Double) -> ReceivedFrame? {
        if fragment != nil { frame.isDamaged = true }
        fragment = nil
        hasPackets = false
        guard frame.slices > 0 else {
            // Only parameters, no picture: they belong to the next frame.
            return nil
        }
        lastFinished = frame.cameraTime
        var result = frame
        result.complete = time
        frame = ReceivedFrame()
        return result
    }
}
