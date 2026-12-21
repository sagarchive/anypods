/// How a group of buttons is laid out everywhere (notch card, menu-bar panel, Settings): one row when it fits, otherwise the
/// fewest rows with equal counts (4 = 2x2, 6 = 3x2, 8 = 4x2, 9 = 3x3). A count that cannot split evenly (5, 7) gets rows that
/// differ by one, each stretched to the full width, so no row ever ends in a hole.
public enum ButtonGrid {
    /// Index ranges, one per row, longest rows first.
    public static func rows(_ count: Int, maxPerRow: Int) -> [Range<Int>] {
        guard count > 0 else { return [] }
        let limit = max(maxPerRow, 1)
        let rowCount = (count + limit - 1) / limit
        let base = count / rowCount, extra = count % rowCount
        var start = 0
        return (0..<rowCount).map { row in
            let length = base + (row < extra ? 1 : 0)
            defer { start += length }
            return start..<(start + length)
        }
    }
}
