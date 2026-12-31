import CoreVideo
import Foundation

/// The brightness of a picture: one byte per pixel.
nonisolated struct Luma {
    let base: UnsafePointer<UInt8>
    let width: Int
    let height: Int
    let stride: Int

    subscript(x: Int, y: Int) -> UInt8 { base[y * stride + x] }

    /// Gives access to the brightness of a decoded picture, without copying it.
    static func read<Result>(_ picture: CVPixelBuffer, _ body: (Luma) -> Result) -> Result? {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(picture, 0) else { return nil }
        return body(Luma(base: base.assumingMemoryBound(to: UInt8.self),
                         width: CVPixelBufferGetWidthOfPlane(picture, 0),
                         height: CVPixelBufferGetHeightOfPlane(picture, 0),
                         stride: CVPixelBufferGetBytesPerRowOfPlane(picture, 0)))
    }
}

/// Reads the number of the generator's frame from a camera picture. The camera usually sees two
/// numbers at once, because the screen changes during the exposure. Consecutive numbers differ in
/// only a few squares: these are gray, and all others have to fit exactly.
nonisolated enum CodeReader {
    struct Reading: Equatable {
        /// The newest number that is visible, 0 to 65535: the numbers repeat after that.
        var newest: Int
        /// Whether the number before it is visible too.
        var isMixed: Bool
        /// The largest deviation of a square from what it should be; 1 is the step from black to white.
        var error: Float

        /// Still certain, but the squares are probably not quite where they were.
        var isWeak: Bool { error > 0.19 }
    }

    /// Where the squares are in the camera picture. Valid as long as camera and screen do not move.
    struct Placement {
        fileprivate struct Point {
            var x: Int
            var y: Int
            var right: Float
            var down: Float
        }

        /// `pointsPerSquare` points for each square, near its centre.
        fileprivate var points: [Point] = []
    }

    private static let pointsPerSquare = 49
    private static let largestError: Float = 0.25
    private static let bits = FrameCode.squareCount - 2

    /// The 24 squares after the two reference squares, as bits, first square highest.
    private static let codes: [UInt32] = (0..<65536).map { number in
        FrameCode.squares(for: number).dropFirst(2).reduce(0) { $0 << 1 | ($1 ? 1 : 0) }
    }

    // MARK: Reading

    /// `numbers`: the ones that are possible. The fewer, the faster.
    static func read(_ picture: Luma, at placement: Placement, numbers: Range<Int>) -> Reading? {
        var levels = [Float](repeating: 0, count: FrameCode.squareCount)
        var values = [Float](repeating: 0, count: pointsPerSquare)
        for square in 0..<FrameCode.squareCount {
            for index in 0..<pointsPerSquare {
                let point = placement.points[square * pointsPerSquare + index]
                let top = Float(picture[point.x, point.y]) * (1 - point.right) + Float(picture[point.x + 1, point.y]) * point.right
                let bottom = Float(picture[point.x, point.y + 1]) * (1 - point.right)
                    + Float(picture[point.x + 1, point.y + 1]) * point.right
                values[index] = top * (1 - point.down) + bottom * point.down
            }
            values.sort()
            levels[square] = values[pointsPerSquare / 2]
        }

        // The first two squares are always white and black.
        let black = levels[1], range = levels[0] - levels[1]
        guard range > 40 else { return nil }
        let squares = levels.dropFirst(2).map { ($0 - black) / range }
        return search(squares, in: numbers)
    }

    private static func search(_ squares: [Float], in numbers: Range<Int>) -> Reading? {
        var best: Reading?
        var bestSum = Float.infinity
        for number in numbers {
            let old = codes[number & 0xFFFF], new = codes[(number + 1) & 0xFFFF]
            guard let fit = compare(squares, old: old, new: new), fit.sum < bestSum else { continue }
            bestSum = fit.sum
            // Rising squares are white only in the new number, falling ones only in the old one.
            let showsNew = fit.rising > 0.15 || fit.falling < 0.85
            let showsOld = fit.rising < 0.95 || fit.falling > 0.1
            best = Reading(newest: (showsNew ? number + 1 : number) & 0xFFFF, isMixed: showsNew && showsOld, error: fit.error)
        }
        return best
    }

    /// Squares equal in both numbers must be black or white. The rising ones must all have the same
    /// brightness, and so must the falling ones. Returns nil if a square does not fit.
    private static func compare(_ squares: [Float], old: UInt32, new: UInt32)
        -> (sum: Float, error: Float, rising: Float, falling: Float)? {
        var sum: Float = 0, error: Float = 0
        var rising: (sum: Float, count: Float, low: Float, high: Float) = (0, 0, .infinity, -.infinity)
        var falling = rising
        for index in 0..<bits {
            let mask = UInt32(1) << UInt32(bits - 1 - index)
            let value = squares[index]
            switch (old & mask != 0, new & mask != 0) {
            case (false, true):
                rising = (rising.sum + value, rising.count + 1, min(rising.low, value), max(rising.high, value))
            case (true, false):
                falling = (falling.sum + value, falling.count + 1, min(falling.low, value), max(falling.high, value))
            case (let isWhite, _):
                let deviation = abs(value - (isWhite ? 1 : 0))
                guard deviation <= largestError else { return nil }
                error = max(error, deviation)
                sum += deviation * deviation
            }
        }
        for group in [rising, falling] where group.count > 0 {
            let spread = (group.high - group.low) / 2
            guard spread <= largestError else { return nil }
            error = max(error, spread)
            sum += spread * spread * group.count
        }
        // A group without squares says nothing: take the value that matches the other one.
        let up = rising.count > 0 ? rising.sum / rising.count : 1 - falling.sum / max(falling.count, 1)
        let down = falling.count > 0 ? falling.sum / falling.count : 1 - up
        return (sum, error, up, down)
    }

    // MARK: Finding the row

    private struct Marker {
        var x: Double
        var y: Double
        /// Top left, top right, bottom right, bottom left.
        var corners: [SIMD2<Double>]
    }

    /// Finds the two markers and with them the squares. Slow compared with `read`: only needed at the
    /// start and when the camera or the screen has moved.
    static func locate(in picture: Luma, numbers: Range<Int>) -> Placement? {
        for threshold: UInt8 in [140, 110, 170, 85] {
            let markers = markers(in: picture, threshold: threshold)
            var best: (placement: Placement, error: Float)?
            for left in markers {
                for right in markers where right.x > left.x + 50 {
                    guard let placement = placement(left: left, right: right, in: picture),
                          let reading = read(picture, at: placement, numbers: numbers), reading.error < best?.error ?? .infinity else { continue }
                    best = (placement, reading.error)
                }
            }
            if let best { return best.placement }
        }
        return nil
    }

    /// Looks along every second line for white, black, white, black, white in the proportions of a
    /// marker (1, 1, 2, 1, 1), and checks the same from top to bottom.
    private static func markers(in picture: Luma, threshold: UInt8) -> [Marker] {
        var found: [Marker] = []
        for y in stride(from: 0, to: picture.height, by: 2) {
            let line = picture.base + y * picture.stride
            var runs = (0, 0, 0, 0, 0)
            var start = 0
            var isWhite = line[0] > threshold
            for x in 1...picture.width {
                let next = x < picture.width ? line[x] > threshold : !isWhite
                if next == isWhite { continue }
                runs = (runs.1, runs.2, runs.3, runs.4, x - start)
                if isWhite, isMarker(runs) {
                    let centre = x - runs.4 - runs.3 - runs.2 / 2 - 1
                    let ring = x - 1 - runs.4 / 2
                    let width = runs.0 + runs.1 + runs.2 + runs.3 + runs.4
                    if !found.contains(where: { abs($0.x - Double(centre)) < Double(width) && abs($0.y - Double(y)) < Double(width) * 2 }),
                       let middle = verticalCentre(picture, x: centre, y: y, threshold: threshold),
                       let corners = corners(picture, fromX: ring, y: y, reach: width * 3, threshold: threshold) {
                        found.append(Marker(x: Double(centre), y: Double(middle), corners: corners))
                        if found.count == 12 { return found }
                    }
                }
                start = x
                isWhite = next
            }
        }
        return found
    }

    private static func isMarker(_ runs: (Int, Int, Int, Int, Int)) -> Bool {
        let total = runs.0 + runs.1 + runs.2 + runs.3 + runs.4
        guard total >= 10, runs.0 > 0 else { return false }
        let unit = Float(total) / 6
        func fits(_ run: Int, _ units: Float) -> Bool { abs(Float(run) - unit * units) <= max(unit * 0.6 * units.squareRoot(), 1.5) }
        return fits(runs.0, 1) && fits(runs.1, 1) && fits(runs.2, 2) && fits(runs.3, 1) && fits(runs.4, 1)
    }

    private static func verticalCentre(_ picture: Luma, x: Int, y: Int, threshold: UInt8) -> Int? {
        func run(from start: Int, step: Int, white: Bool) -> Int {
            var place = start
            while place >= 0, place < picture.height, (picture[x, place] > threshold) == white { place += step }
            return abs(place - start)
        }
        let up = run(from: y, step: -1, white: true), down = run(from: y + 1, step: 1, white: true)
        guard up > 0 else { return nil }
        let blackUp = run(from: y - up, step: -1, white: false), blackDown = run(from: y + 1 + down, step: 1, white: false)
        let whiteUp = run(from: y - up - blackUp, step: -1, white: true)
        let whiteDown = run(from: y + 1 + down + blackDown, step: 1, white: true)
        guard isMarker((whiteUp, blackUp, up + down, blackDown, whiteDown)) else { return nil }
        return y + (down - up) / 2
    }

    /// Follows the white ring and returns its outer corners.
    private static func corners(_ picture: Luma, fromX startX: Int, y startY: Int, reach: Int, threshold: UInt8) -> [SIMD2<Double>]? {
        let side = reach * 2 + 1
        var seen = [Bool](repeating: false, count: side * side)
        var open = [(startX, startY)]
        seen[reach * side + reach] = true
        var extremes = [(startX, startY), (startX, startY), (startX, startY), (startX, startY)]
        while let (x, y) = open.popLast() {
            if x + y < extremes[0].0 + extremes[0].1 { extremes[0] = (x, y) }
            if x - y > extremes[1].0 - extremes[1].1 { extremes[1] = (x, y) }
            if x + y > extremes[2].0 + extremes[2].1 { extremes[2] = (x, y) }
            if x - y < extremes[3].0 - extremes[3].1 { extremes[3] = (x, y) }
            for (nextX, nextY) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] {
                guard nextX >= 0, nextX < picture.width, nextY >= 0, nextY < picture.height,
                      picture[nextX, nextY] > threshold else { continue }
                let column = nextX - startX + reach, row = nextY - startY + reach
                // Larger than any marker of this width: some other white area.
                guard column >= 0, column < side, row >= 0, row < side else { return nil }
                if seen[row * side + column] { continue }
                seen[row * side + column] = true
                open.append((nextX, nextY))
            }
        }
        let outward = [SIMD2(-0.5, -0.5), SIMD2(0.5, -0.5), SIMD2(0.5, 0.5), SIMD2(-0.5, 0.5)]
        return zip(extremes, outward).map { SIMD2(Double($0.0), Double($0.1)) + $1 }
    }

    /// Calculates from the eight corners of the markers how the row is seen by the camera.
    private static func placement(left: Marker, right: Marker, in picture: Luma) -> Placement? {
        let square = Double(FrameLayout.square), half = Double(FrameLayout.marker) / 2
        let rowLeft = (Double(FrameLayout.width) - square * Double(FrameCode.squareCount)) / 2
        let centres = [rowLeft / 2, Double(FrameLayout.width) - rowLeft / 2]

        // Units of 1000 pixels keep the calculation exact. y is 0 in the middle of the row.
        var rows: [[Double]] = []
        for (centre, marker) in zip(centres, [left, right]) {
            let corners = [(-half, -half), (half, -half), (half, half), (-half, half)]
            for ((dx, dy), seen) in zip(corners, marker.corners) {
                let x = (centre + dx) / 1000, y = dy / 1000, u = seen.x / 1000, v = seen.y / 1000
                rows.append([x, y, 1, 0, 0, 0, -u * x, -u * y, u])
                rows.append([0, 0, 0, x, y, 1, -v * x, -v * y, v])
            }
        }
        guard let h = leastSquares(rows) else { return nil }

        var placement = Placement()
        placement.points.reserveCapacity(FrameCode.squareCount * pointsPerSquare)
        for index in 0..<FrameCode.squareCount {
            let centre = rowLeft + square * (Double(index) + 0.5)
            for place in 0..<pointsPerSquare {
                // 7 by 7 points in the inner third of the square.
                let x = (centre + Double(place % 7 - 3) * square * 0.055) / 1000
                let y = Double(place / 7 - 3) * square * 0.055 / 1000
                let depth = h[6] * x + h[7] * y + 1
                guard depth > 0.01 else { return nil }
                let u = (h[0] * x + h[1] * y + h[2]) / depth * 1000, v = (h[3] * x + h[4] * y + h[5]) / depth * 1000
                guard u >= 0, v >= 0, u < Double(picture.width - 1), v < Double(picture.height - 1) else { return nil }
                placement.points.append(.init(x: Int(u), y: Int(v), right: Float(u - u.rounded(.down)), down: Float(v - v.rounded(.down))))
            }
        }
        return placement
    }

    /// Each row: 8 factors and the result they should give.
    private static func leastSquares(_ rows: [[Double]]) -> [Double]? {
        var matrix = (0..<8).map { i in (0..<9).map { j in rows.reduce(0) { $0 + $1[i] * $1[j] } } }
        for column in 0..<8 {
            guard let pivot = (column..<8).max(by: { abs(matrix[$0][column]) < abs(matrix[$1][column]) }),
                  abs(matrix[pivot][column]) > 1e-14 else { return nil }
            matrix.swapAt(column, pivot)
            for row in 0..<8 where row != column {
                let factor = matrix[row][column] / matrix[column][column]
                for place in column..<9 { matrix[row][place] -= factor * matrix[column][place] }
            }
        }
        return (0..<8).map { matrix[$0][8] / matrix[$0][$0] }
    }
}
