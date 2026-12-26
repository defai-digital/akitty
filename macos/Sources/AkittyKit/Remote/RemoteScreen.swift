import Foundation

/// One non-default cell encoded for the phone wire format.
struct RemoteScreenCell: Equatable, Sendable {
    let row: Int
    let col: Int
    let text: String
    let fg: Int
    let bg: Int
    let attrs: Int
    let ucolor: Int?

    func jsonArray() -> [Any] {
        var fields: [Any] = [row, col, text, fg, bg, attrs]
        if let ucolor { fields.append(ucolor) }
        return fields
    }
}

/// The sanitized screen split into per-row content so the session can send only changed rows.
struct RemoteScreenRows: Equatable, Sendable {
    let cols: Int
    let rows: Int
    let title: String
    let cursorRow: Int
    let cursorCol: Int
    let cursorVisible: Bool
    let fg: Int
    let bg: Int
    let cursorColor: Int
    let agent: Bool
    let exited: Bool
    let cells: [[RemoteScreenCell]]
    let lines: [String]
    let wrapped: [Int]
    let wrapPadding: [Int]
    let alternate: Bool
}

/// Projects a terminal snapshot into the phone protocol's screen frame. Only the visual
/// state the phone draws is exported; clipboard, links, images, selection and search stay
/// on the Mac.
enum RemoteScreen {
    // These limits must match the phone validator in packages/akitty-web/remote/protocol.ts.
    // Text limits are measured in UTF-16 code units like JavaScript's String.length.
    static let maxCols = 1024
    static let maxRows = 512
    static let maxCells = 262_144
    static let maxCellText = 64
    static let maxTitle = 1024

    static func frame(_ snapshot: Snapshot, seq: Int, appearance: RenderAppearance, pane: String? = nil) -> Data {
        let rows = encodedRows(snapshot, appearance: appearance)
        return frame(rows, seq: seq, base: nil, baseSeq: 0, pane: pane)
    }

    /// Encode the sanitized screen as per-row data. The session compares rows to send deltas.
    static func encodedRows(_ snapshot: Snapshot, appearance: RenderAppearance) -> RemoteScreenRows {
        let originalCols = snapshot.cols
        let originalRows = snapshot.rows
        let cols = min(max(originalCols, 2), maxCols)
        var rows = min(max(originalRows, 1), maxRows)
        if cols * rows > maxCells {
            rows = maxCells / cols
        }
        // Reducing rows keeps the bottom of the screen, where the prompt lives.
        let rowOffset = max(0, originalRows - rows)
        var perRow = [[RemoteScreenCell]](repeating: [], count: rows)
        for cell in snapshot.cells {
            guard cell.col >= 0, cell.col < cols, cell.row >= rowOffset, cell.row < originalRows else {
                continue
            }
            let row = cell.row - rowOffset
            // The phone expands each wide cell itself. Its empty spacer would
            // overwrite the continuation and add a blank to reader text.
            if cell.text.isEmpty, let lead = perRow[row].last, lead.col + 1 == cell.col, lead.attrs & 16 != 0 {
                continue
            }
            var attrs = 0
            if cell.bold { attrs |= 1 }
            if cell.italic { attrs |= 2 }
            if cell.underline { attrs |= 4 }
            if cell.wide { attrs |= 16 }
            if cell.strike == true { attrs |= 32 }
            attrs |= Int(cell.ustyle ?? 0) << 8
            let text = cell.text.utf16.count > maxCellText ? "\u{FFFD}" : cell.text
            perRow[row].append(RemoteScreenCell(
                row: row,
                col: cell.col,
                text: text,
                fg: packed(cell.fg),
                bg: packed(cell.bg),
                attrs: attrs,
                ucolor: cell.ucolor.map { packed($0) }
            ))
        }
        for index in perRow.indices {
            perRow[index].sort { $0.col < $1.col }
        }
        var lines: [String] = []
        if snapshot.lines.count == originalRows {
            let shifted = Array(snapshot.lines.dropFirst(rowOffset))
            if shifted.count == rows { lines = shifted }
        }
        // Cropped columns make row positions meaningless for the phone's reflow.
        let wrapped: [Int]
        if originalCols > maxCols {
            wrapped = []
        } else {
            wrapped = Set((snapshot.wrapped ?? []).compactMap { position -> Int? in
                let shifted = position - rowOffset
                return (0..<rows).contains(shifted) ? shifted : nil
            }).sorted()
        }
        let padded = Set(snapshot.wrap_padding ?? [])
        return RemoteScreenRows(
            cols: cols,
            rows: rows,
            title: truncate(snapshot.title, toUTF16: maxTitle),
            cursorRow: min(max(snapshot.cursor.row - rowOffset, 0), rows - 1),
            cursorCol: min(max(snapshot.cursor.col, 0), cols - 1),
            cursorVisible: snapshot.cursor.visible,
            fg: packed(appearance.foreground),
            bg: packed(appearance.background),
            cursorColor: packed(appearance.cursor),
            agent: snapshot.control?.agent == true,
            exited: snapshot.exited,
            cells: perRow,
            lines: lines,
            wrapped: wrapped,
            wrapPadding: wrapped.filter { padded.contains($0 + rowOffset) },
            alternate: snapshot.alternate
        )
    }

    /// Encode a full frame (`base == 0`) or a delta against `base`/`baseSeq`.
    /// Geometry or color changes and deltas covering more than 60% of rows fall back to a full frame.
    static func frame(_ rows: RemoteScreenRows, seq: Int, base: RemoteScreenRows?, baseSeq: Int,
                      pane: String? = nil) -> Data {
        if let base, sameGeometryAndColors(rows, base) {
            let changed = changedRows(rows, base: base)
            if Double(changed.count) <= Double(rows.rows) * 0.6 {
                return delta(rows, seq: seq, baseSeq: baseSeq, changed: changed, pane: pane)
            }
        }
        return full(rows, seq: seq, pane: pane)
    }

    /// True when a delta would carry nothing the phone does not already show.
    static func isUnchanged(_ rows: RemoteScreenRows, from base: RemoteScreenRows) -> Bool {
        guard sameGeometryAndColors(rows, base),
              rows.title == base.title,
              rows.cursorRow == base.cursorRow, rows.cursorCol == base.cursorCol,
              rows.cursorVisible == base.cursorVisible,
              rows.agent == base.agent, rows.exited == base.exited,
              rows.wrapped == base.wrapped, rows.wrapPadding == base.wrapPadding,
              rows.alternate == base.alternate,
              changedRows(rows, base: base).isEmpty else {
            return false
        }
        return true
    }

    static func message(_ type: String, _ fields: [String: Any] = [:]) -> Data {
        var object = fields
        object["t"] = type
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private static func sameGeometryAndColors(_ rows: RemoteScreenRows, _ base: RemoteScreenRows) -> Bool {
        rows.cols == base.cols && rows.rows == base.rows
            && rows.fg == base.fg && rows.bg == base.bg && rows.cursorColor == base.cursorColor
    }

    private static func changedRows(_ rows: RemoteScreenRows, base: RemoteScreenRows) -> [Int] {
        var changed: [Int] = []
        for row in 0..<rows.rows {
            let cellsDiffer = rows.cells[row] != base.cells[row]
            let lineDiffers: Bool
            if rows.lines.isEmpty && base.lines.isEmpty {
                lineDiffers = false
            } else if rows.lines.isEmpty || base.lines.isEmpty {
                lineDiffers = true
            } else {
                lineDiffers = rows.lines[row] != base.lines[row]
            }
            if cellsDiffer || lineDiffers { changed.append(row) }
        }
        return changed
    }

    private static func commonFields(_ rows: RemoteScreenRows, seq: Int, pane: String?) -> [String: Any] {
        var object: [String: Any] = [
            "t": "screen",
            "seq": seq,
            "cols": rows.cols,
            "rows": rows.rows,
            "title": rows.title,
            "cursor": [
                "row": rows.cursorRow,
                "col": rows.cursorCol,
                "visible": rows.cursorVisible
            ],
            "fg": rows.fg,
            "bg": rows.bg,
            "cursorColor": rows.cursorColor,
            "agent": rows.agent,
            "exited": rows.exited
        ]
        if let pane { object["pane"] = pane }
        if !rows.wrapped.isEmpty { object["wrapped"] = rows.wrapped }
        if !rows.wrapPadding.isEmpty { object["wrapPadding"] = rows.wrapPadding }
        if rows.alternate { object["alternate"] = true }
        return object
    }

    /// Preview frames are full and bounded independently of the selected stream.
    /// Oversized terminals remain available by selecting them.
    static func preview(_ snapshot: Snapshot, appearance: RenderAppearance,
                        pane: String, version: Int, request: Int) -> Data {
        let fields: [String: Any] = ["pane": pane, "request": request, "status": "large"]
        guard (2...320).contains(snapshot.cols), (1...160).contains(snapshot.rows),
              snapshot.cols * snapshot.rows <= 24_000, snapshot.cells.count <= 24_000 else {
            return message("preview", fields)
        }
        let rows = encodedRows(snapshot, appearance: appearance)
        var object = commonFields(rows, seq: version, pane: pane)
        object["base"] = 0
        object["lines"] = []
        object["cells"] = rows.cells.flatMap { $0.map { $0.jsonArray() } }
        let data = message("preview", ["pane": pane, "request": request, "status": "ready", "screen": object])
        return data.isEmpty || data.count > 524_288 ? message("preview", fields) : data
    }

    private static func full(_ rows: RemoteScreenRows, seq: Int, pane: String?) -> Data {
        var object = commonFields(rows, seq: seq, pane: pane)
        object["base"] = 0
        object["lines"] = rows.lines
        object["cells"] = rows.cells.flatMap { row in row.map { $0.jsonArray() } }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private static func delta(_ rows: RemoteScreenRows, seq: Int, baseSeq: Int, changed: [Int], pane: String?) -> Data {
        var object = commonFields(rows, seq: seq, pane: pane)
        object["base"] = baseSeq
        object["changed"] = changed
        object["lines"] = rows.lines.isEmpty ? [] : changed.map { rows.lines[$0] }
        var cells: [[Any]] = []
        for row in changed {
            cells.append(contentsOf: rows.cells[row].map { $0.jsonArray() })
        }
        object["cells"] = cells
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private static func truncate(_ value: String, toUTF16 limit: Int) -> String {
        guard value.utf16.count > limit else { return value }
        var result = ""
        var units = 0
        for character in value {
            let count = String(character).utf16.count
            if units + count > limit { break }
            result.append(character)
            units += count
        }
        return result
    }

    private static func packed<Bytes: Collection<UInt8>>(_ rgb: Bytes) -> Int {
        rgb.prefix(3).reduce(0) { $0 << 8 | Int($1) }
    }
}
