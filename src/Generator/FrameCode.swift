/// The machine-readable form of a frame number: one row of black and white squares.
///
/// Left to right: a white and a black reference square, 16 bits of the frame number in Gray
/// code (highest bit first), 8 bits of checksum (highest bit first). `true` is white.
/// The number repeats after 65536 frames.
nonisolated enum FrameCode {
    static let squareCount = 26

    static func squares(for number: Int) -> [Bool] {
        let value = UInt16(truncatingIfNeeded: number)
        let gray = value ^ (value >> 1)
        let checksum = crc8(of: value)

        var squares = [true, false]
        squares.reserveCapacity(squareCount)
        for bit in (0..<16).reversed() { squares.append((gray >> bit) & 1 == 1) }
        for bit in (0..<8).reversed() { squares.append((checksum >> bit) & 1 == 1) }
        return squares
    }

    /// CRC-8, polynomial 0x07, over the two bytes of the number, high byte first.
    static func crc8(of value: UInt16) -> UInt8 {
        var crc: UInt8 = 0
        for byte in [UInt8(value >> 8), UInt8(value & 0xFF)] {
            crc ^= byte
            for _ in 0..<8 {
                crc = crc & 0x80 != 0 ? (crc << 1) ^ 0x07 : crc << 1
            }
        }
        return crc
    }
}
