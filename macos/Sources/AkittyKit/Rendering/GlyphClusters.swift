import Foundation

/// Emoji clusters arrive as consecutive wcwidth cells because the core does not use grapheme-cluster widths: a ZWJ
/// sequence is one wide cell per joined piece, and a flag is one narrow cell per regional indicator. Joining them
/// here lets the rasterizer draw the whole cluster as one line in the first cell's box instead of three faces or
/// boxed letters, and the absorbed cells keep their columns so following text stays aligned.
enum GlyphClusters {
    /// A cell to draw: `text` may come from several source cells, inside a box `columns` cells wide at `cell.col`.
    struct Drawn {
        let cell: Cell
        let text: String
        let columns: Int
    }

    private static let zwj: Unicode.Scalar = "\u{200D}"

    /// A successful join consumes the lead, its followers and their blank spacers.
    /// Indices are those of the original slice, including when it starts in the middle of the grid.
    struct Join {
        let text: String
        let columns: Int
        let next: Int
    }

    static func merge(_ cells: [Cell]) -> [Drawn] {
        var drawn: [Drawn] = []
        let slice = cells[...]
        var index = 0
        while index < cells.count {
            let first = cells[index]
            if !first.isPrintableASCII, let cluster = joined(in: slice, at: index) {
                drawn.append(Drawn(cell: first, text: cluster.text, columns: cluster.columns))
                index = cluster.next
            } else {
                drawn.append(Drawn(cell: first, text: first.text, columns: first.wide ? 2 : 1))
                index += 1
            }
        }
        return drawn
    }

    /// Both renderers consume the same span. The atlas limits concatenation before shaping.
    /// An overlong or incomplete lead cannot draw independently on the atlas path.
    static func joined(in cells: ArraySlice<Cell>, at index: Int, maxScalars: Int? = nil) -> Join? {
        let first = cells[index]
        var text = first.text
        let flag = isRegionalIndicator(text)
        guard flag || text.unicodeScalars.last == zwj else { return nil }
        var columns = first.wide ? 2 : 1
        var end = first.col + columns
        var next = index + 1
        while flag || text.unicodeScalars.last == zwj {
            guard let piece = follower(cells, from: next, row: first.row, column: end),
                  !flag || isRegionalIndicator(piece.cell.text) else { break }
            if let maxScalars, text.unicodeScalars.count + piece.cell.text.unicodeScalars.count > maxScalars {
                return nil
            }
            // A wide follower makes even a narrow lead (such as a heart with VS16) two columns wide.
            if flag || piece.cell.wide { columns = 2 }
            text += piece.cell.text
            next = piece.index + 1
            end = piece.cell.col + (piece.cell.wide ? 2 : 1)
            if flag { break }
        }
        guard next > index + 1 else { return nil }
        while next < cells.endIndex, cells[next].row == first.row, cells[next].col < end, isBlank(cells[next].text) { next += 1 }
        return Join(text: text, columns: columns, next: next)
    }

    /// The next non-blank cell that starts exactly at `column`, skipping the blank spacers of a wide cell's span.
    private static func follower(_ cells: ArraySlice<Cell>, from start: Int, row: Int, column: Int) -> (index: Int, cell: Cell)? {
        var index = start
        while index < cells.endIndex, cells[index].row == row, cells[index].col < column {
            guard isBlank(cells[index].text) else { return nil }
            index += 1
        }
        guard index < cells.endIndex, cells[index].row == row, cells[index].col == column, !isBlank(cells[index].text) else { return nil }
        return (index, cells[index])
    }

    private static func isBlank(_ text: String) -> Bool { text.isEmpty || text == " " }

    private static func isRegionalIndicator(_ text: String) -> Bool {
        guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first else { return false }
        return (0x1F1E6...0x1F1FF).contains(scalar.value)
    }
}
