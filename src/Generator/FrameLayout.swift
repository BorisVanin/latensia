/// Where the row of squares is drawn.
nonisolated enum CodeRow: String, CaseIterable, Identifiable, Sendable {
    case top = "Top"
    case middle = "Middle"
    case bottom = "Bottom"

    var id: Self { self }
}

/// Positions inside a frame, in frame pixels from the top left corner.
nonisolated enum FrameLayout {
    static let width = 1920
    static let height = 1080

    static let square: Float = 64
    static let marker: Float = 96
    static let labelTop: Float = 32

    static func rowTop(_ row: CodeRow) -> Float {
        switch row {
        case .top: 200
        case .middle: 508
        case .bottom: 968
        }
    }

    /// Vertical centre of the number. It moves down to make room for a row in the middle.
    static func numberCentre(_ row: CodeRow) -> Float {
        row == .middle ? 780 : 560
    }
}
