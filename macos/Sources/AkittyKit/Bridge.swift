import Foundation
import CoreGraphics
import AkittyCore
import Darwin

public enum AkittyError: Error, LocalizedError {
    case core(String)
    public var errorDescription: String? { if case let .core(message) = self { return message }; return nil }
}

public enum CoreBridge {
    /// The core's response envelope, after size and ABI checks, without any JSON parsing.
    static func raw(_ request: [String: Any]) throws -> Data {
        guard akitty_abi_version() == 1 else { throw AkittyError.core("Incompatible AkiTTY core ABI") }
        let bytes = try JSONSerialization.data(withJSONObject: request)
        guard bytes.count <= 1_048_576 else { throw AkittyError.core("Request too large") }
        let buffer = bytes.withUnsafeBytes { raw in
            akitty_request_v1(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
        guard let pointer = buffer.data, buffer.len > 0, buffer.len <= 8 * 1_048_576 else {
            akitty_buffer_free_v1(buffer)
            throw AkittyError.core("Invalid core response")
        }
        return Data(bytesNoCopy: pointer, count: buffer.len, deallocator: .custom { _, _ in
            akitty_buffer_free_v1(buffer)
        })
    }
    public static func call(_ request: [String: Any]) throws -> Data {
        try payload(raw(request))
    }
    static func payload(_ data: Data) throws -> Data {
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              envelope["version"] as? Int == 1, let ok = envelope["ok"] as? Bool else {
            throw AkittyError.core("Invalid core response schema")
        }
        guard ok else { throw AkittyError.core(envelope["error"] as? String ?? "Unknown core failure") }
        guard let payload = envelope["data"], payload is [String: Any] || payload is [Any] else {
            throw AkittyError.core("Invalid response data")
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }
}

/// A cell colour: the bytes the core sent, held inline. A snapshot holds two per cell, and a partial
/// snapshot copies every held cell, so a colour that owns storage costs a retain and a release per copy.
/// It reads as the `[UInt8]` it replaces. Only the first three bytes are kept; `count` still reports a
/// colour that did not arrive as three, which every renderer refuses.
public struct CellColor: Sendable, Hashable, RandomAccessCollection, ExpressibleByArrayLiteral {
    private let r: UInt8, g: UInt8, b: UInt8, length: UInt8
    /// 0xRRGGBB, as the core packs it.
    public init(packed: UInt32) {
        r = UInt8(truncatingIfNeeded: packed >> 16); g = UInt8(truncatingIfNeeded: packed >> 8)
        b = UInt8(truncatingIfNeeded: packed); length = 3
    }
    public init<Bytes: Sequence>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        var kept: (UInt8, UInt8, UInt8) = (0, 0, 0), count = 0
        for byte in bytes {
            switch count { case 0: kept.0 = byte; case 1: kept.1 = byte; case 2: kept.2 = byte; default: break }
            count += 1
        }
        (r, g, b) = kept; length = UInt8(Swift.min(count, 255))
    }
    public init(arrayLiteral elements: UInt8...) { self.init(elements) }
    public var startIndex: Int { 0 }
    public var endIndex: Int { Int(length) }
    public subscript(position: Int) -> UInt8 {
        precondition(position >= 0 && position < Int(length), "CellColor index out of range")
        switch position { case 0: return r; case 1: return g; case 2: return b; default: return 0 }
    }
    public static func == (color: CellColor, bytes: [UInt8]) -> Bool { color.elementsEqual(bytes) }
    public static func != (color: CellColor, bytes: [UInt8]) -> Bool { !color.elementsEqual(bytes) }
    public static func == (bytes: [UInt8], color: CellColor) -> Bool { color.elementsEqual(bytes) }
    public static func != (bytes: [UInt8], color: CellColor) -> Bool { !color.elementsEqual(bytes) }
}

public struct Cell: Codable, Sendable {
    /// A scrolled partial moves held cells up, so the row is the one field the client rewrites.
    public internal(set) var row: Int
    public let col: Int
    public let text: String
    public let fg: CellColor
    public let bg: CellColor
    public let bold: Bool
    public let italic: Bool
    public let underline: Bool
    public let selected: Bool
    /// A visible literal find hit. `activeSearch` is the hit next/previous last landed on.
    public let search: Bool
    public let activeSearch: Bool
    public let wide: Bool
    /// The text is immutable. Classify it once for repeated atlas scans of retained rows.
    let isPrintableASCII: Bool
    /// 1 single, 2 double, 3 curly, 4 dotted, 5 dashed; absent when the cell is not underlined.
    public let ustyle: UInt8?
    public let ucolor: CellColor?
    public let strike: Bool?
    /// Index into `Snapshot.links` for OSC 8 hyperlinks.
    public let link: Int?
    /// A copy without the selection attribute. The host clears the cached mark when it drops a
    /// selection, without waiting for the snapshot that follows the core's own `select` clear.
    func clearingSelection() -> Cell {
        guard selected else { return self }
        let attrs: UInt16 = (bold ? 1 : 0) | (italic ? 2 : 0) | (underline ? 4 : 0) | (wide ? 16 : 0)
            | (strike == true ? 32 : 0) | (search ? 64 : 0) | (activeSearch ? 128 : 0) | UInt16(ustyle ?? 0) << 8
        return Cell(row: row, col: col, text: text, fg: fg, bg: bg, attrs: attrs, ucolor: ucolor, link: link)
    }
    /// The core sends a cell as `[row, col, text, fg, bg, attrs]`, then `ucolor` (or null) and `link` when set.
    /// Colours are packed 0xRRGGBB; `attrs` bits are 1 bold, 2 italic, 4 underline, 8 selected, 16 wide,
    /// 32 strike, 64 search, 128 active search, with the underline style in bits 8-10.
    /// Positional cells decode several times faster than keyed ones.
    private enum CodingKeys: String, CodingKey { case row, col, text, fg, bg, bold, italic, underline, selected, wide, strike, search, active_search, ustyle, ucolor, link }
    public init(from decoder: Decoder) throws {
        if let c = try? decoder.container(keyedBy: CodingKeys.self) {
            var attrs: UInt16 = 0
            for (key, flag): (CodingKeys, UInt16) in [(.bold, 1), (.italic, 2), (.underline, 4), (.selected, 8), (.wide, 16)] {
                if try c.decode(Bool.self, forKey: key) { attrs |= flag }
            }
            for (key, flag): (CodingKeys, UInt16) in [(.strike, 32), (.search, 64), (.active_search, 128)] {
                if try c.decodeIfPresent(Bool.self, forKey: key) == true { attrs |= flag }
            }
            attrs |= UInt16(try c.decodeIfPresent(UInt8.self, forKey: .ustyle) ?? 0) << 8
            self.init(row: try c.decode(Int.self, forKey: .row), col: try c.decode(Int.self, forKey: .col),
                      text: try c.decode(String.self, forKey: .text), fg: CellColor(try c.decode([UInt8].self, forKey: .fg)),
                      bg: CellColor(try c.decode([UInt8].self, forKey: .bg)), attrs: attrs,
                      ucolor: try c.decodeIfPresent([UInt8].self, forKey: .ucolor).map { CellColor($0) }, link: try c.decodeIfPresent(Int.self, forKey: .link))
            return
        }
        var c = try decoder.unkeyedContainer()
        let row = try c.decode(Int.self), col = try c.decode(Int.self), text = try c.decode(String.self)
        let fg = CellColor(packed: try c.decode(UInt32.self)), bg = CellColor(packed: try c.decode(UInt32.self)), attrs = try c.decode(UInt16.self)
        let ucolor = c.isAtEnd ? nil : try c.decodeNil() ? nil : CellColor(packed: try c.decode(UInt32.self))
        self.init(row: row, col: col, text: text, fg: fg, bg: bg, attrs: attrs, ucolor: ucolor, link: c.isAtEnd ? nil : try c.decode(Int.self))
    }
    /// A cell from its wire fields. The positional decoder and a hand-written reader share this mapping.
    init(row: Int, col: Int, text: String, fg: CellColor, bg: CellColor, attrs: UInt16, ucolor: CellColor?, link: Int?) {
        self.row = row; self.col = col; self.text = text; self.fg = fg; self.bg = bg; self.ucolor = ucolor; self.link = link
        bold = attrs & 1 != 0
        italic = attrs & 2 != 0
        underline = attrs & 4 != 0
        selected = attrs & 8 != 0
        search = attrs & 64 != 0
        activeSearch = attrs & 128 != 0
        wide = attrs & 16 != 0
        isPrintableASCII = text.utf8.count == 1 && (0x20...0x7e).contains(text.utf8.first ?? 0)
        strike = attrs & 32 != 0 ? true : nil
        let style = UInt8(attrs >> 8 & 7)
        ustyle = style == 0 ? nil : style
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(row); try c.encode(col); try c.encode(text); try c.encode(Self.packed(fg)); try c.encode(Self.packed(bg))
        let attrs: UInt16 = (bold ? 1 : 0) | (italic ? 2 : 0) | (underline ? 4 : 0) | (selected ? 8 : 0) | (wide ? 16 : 0)
            | (strike == true ? 32 : 0) | (search ? 64 : 0) | (activeSearch ? 128 : 0) | UInt16(ustyle ?? 0) << 8
        try c.encode(attrs)
        if ucolor != nil || link != nil { if let ucolor { try c.encode(Self.packed(ucolor)) } else { try c.encodeNil() } }
        if let link { try c.encode(link) }
    }
    private static func packed(_ rgb: CellColor) -> UInt32 { rgb.prefix(3).reduce(0) { $0 << 8 | UInt32($1) } }
}

/// OSC 8 targets come from untrusted terminal output; only inert schemes may be opened.
public enum LinkPolicy {
    public static let allowedSchemes: Set<String> = ["http", "https", "mailto"]
    public static func url(for target: String) -> URL? {
        guard target.utf8.count <= 2048, !target.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: target), let scheme = url.scheme?.lowercased(), allowedSchemes.contains(scheme) else { return nil }
        if scheme != "mailto", url.host?.isEmpty != false { return nil }
        return url
    }
}
/// A Kitty graphics placement: pixels live in the core and are fetched by id and generation.
public struct ImagePlacement: Codable, Sendable, Equatable {
    public let id: UInt32
    public let gen: UInt64
    public let w: Int
    public let h: Int
    public let row: Int
    public let col: Int
    public let cols: Int
    public let rows: Int
    public let z: Int
    /// Source rectangle in image pixels; absent (or a zero width/height) means "to the image edge".
    public let sx: Int?
    public let sy: Int?
    public let sw: Int?
    public let sh: Int?
    /// Offset of the image inside its first cell, in device pixels.
    public let ox: Int?
    public let oy: Int?
    /// Destination size inside the placed cells, in device pixels; absent (or non-positive) means the cell rectangle.
    public let dw: Int?
    public let dh: Int?
    /// The source rectangle clamped to the image, defaulting to the whole image.
    public var sourceRect: CGRect {
        let x = min(max(0, sx ?? 0), w), y = min(max(0, sy ?? 0), h)
        let maxW = w - x, maxH = h - y
        let requestedW = sw ?? maxW, requestedH = sh ?? maxH
        return CGRect(x: x, y: y, width: requestedW <= 0 ? maxW : min(requestedW, maxW), height: requestedH <= 0 ? maxH : min(requestedH, maxH))
    }
}
struct SnapshotReply: Decodable {
    let version: Int
    let ok: Bool
    let error: String?
    let data: Payload?
    static func snapshot(from bytes: Data) throws -> Snapshot? {
        if let snapshot = SnapshotHead.decode(bytes) { return snapshot }
        return try decoded(from: bytes)
    }
    /// The general decoder, and the reference `SnapshotHead` must agree with.
    static func decoded(from bytes: Data) throws -> Snapshot? {
        let reply = try JSONDecoder().decode(Self.self, from: bytes)
        guard reply.version == 1 else { throw AkittyError.core("Invalid core response schema") }
        guard reply.ok else { throw AkittyError.core(reply.error ?? "Unknown core failure") }
        switch reply.data {
        case .full(let snapshot): return snapshot
        case .unchanged: return nil
        case nil: throw AkittyError.core("Missing response data")
        }
    }
    enum Payload: Decodable {
        case unchanged, full(Snapshot)
        private enum Key: String, CodingKey { case changed }
        init(from decoder: Decoder) throws {
            let unchanged = try decoder.container(keyedBy: Key.self).decode(Bool.self, forKey: .changed) == false
            self = unchanged ? .unchanged : .full(try Snapshot(from: decoder))
        }
    }
}
public struct Cursor: Codable, Sendable { public let row: Int; public let col: Int; public let visible: Bool }
/// `data.cells_binary`: the cell count and byte length of the block after the NUL separator.
public struct CellsBinary: Codable, Sendable {
    public let version: UInt8
    public let count: Int
    public let bytes: Int
}

public struct ChromeStatus: Codable, Equatable, Sendable {
    public let text: String
    public let tone: String
}

/// A tab activity mark. A frame index selects a sprite frame; named marks use frame 0.
public enum ChromeMark: Equatable, Sendable {
    case idle, busy, error, frame(Int)
}

extension ChromeMark: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let name = try? container.decode(String.self) {
            switch name {
            case "idle": self = .idle
            case "busy": self = .busy
            case "error": self = .error
            default: throw DecodingError.dataCorruptedError(in: container, debugDescription: "chrome mark must be idle, busy, error, or a frame")
            }
            return
        }
        let frame = try container.decode(Int.self)
        guard (0...3).contains(frame) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "chrome mark frame must be 0..3")
        }
        self = .frame(frame)
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .idle: try container.encode("idle")
        case .busy: try container.encode("busy")
        case .error: try container.encode("error")
        case .frame(let index): try container.encode(index)
        }
    }
}

public enum ChromeProgress: Equatable, Sendable {
    case fraction(Double)
    case indeterminate
    var label: String {
        switch self {
        case .fraction(let value): return "\(Int((value * 100).rounded()))%"
        case .indeterminate: return "…"
        }
    }
}

extension ChromeProgress: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Double.self) {
            guard value.isFinite, (0...1).contains(value) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "chrome progress out of range")
            }
            self = .fraction(value)
            return
        }
        guard try container.decode(String.self) == "indeterminate" else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "chrome progress must be a fraction or indeterminate")
        }
        self = .indeterminate
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .fraction(let value): try container.encode(value)
        case .indeterminate: try container.encode("indeterminate")
        }
    }
}

public struct ChromeSprite: Equatable, Sendable {
    public let w: Int
    public let h: Int
    public let frames: [Data]
}

extension ChromeSprite: Codable {
    enum CodingKeys: String, CodingKey { case w, h, frames }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let w = try container.decode(Int.self, forKey: .w)
        let h = try container.decode(Int.self, forKey: .h)
        let encoded = try container.decode([String].self, forKey: .frames)
        // ABI schema 1: 1 through 32 pixels on each edge and 1 through 4 frames.
        // Validate before multiplying so a hostile size cannot overflow Int and trap.
        guard (1...32).contains(w), (1...32).contains(h) else {
            throw DecodingError.dataCorruptedError(forKey: .w, in: container, debugDescription: "chrome sprite size must be 1..32 by 1..32")
        }
        guard (1...4).contains(encoded.count) else {
            throw DecodingError.dataCorruptedError(forKey: .frames, in: container, debugDescription: "chrome sprite must have 1..4 frames")
        }
        let expected = w * h * 4
        self.w = w
        self.h = h
        frames = try encoded.map { text in
            guard let data = Data(base64Encoded: text), data.count == expected else {
                throw DecodingError.dataCorruptedError(forKey: .frames, in: container, debugDescription: "chrome sprite frame is not inline RGBA8")
            }
            return data
        }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(w, forKey: .w)
        try container.encode(h, forKey: .h)
        try container.encode(frames.map { $0.base64EncodedString() }, forKey: .frames)
    }
}

/// The current chrome document from a snapshot. Absent fields were omitted by the core.
public struct ChromeDocument: Codable, Equatable, Sendable {
    public let status: ChromeStatus?
    public let mark: ChromeMark?
    public let progress: ChromeProgress?
    public let sprite: ChromeSprite?
    /// Status text and progress, joined for the pane status line. Nil when neither is current.
    var presentation: String? {
        var parts: [String] = []
        if let text = status?.text, !text.isEmpty { parts.append(text) }
        if let progress { parts.append(progress.label) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
    /// True while the program reports work in progress: any progress, or the busy mark.
    var isWorking: Bool { progress != nil || mark == .busy }
    /// Sprite frame to draw. Reduce motion always uses frame 0; a named mark does too.
    func shownPixels(reduceMotion: Bool) -> Data? {
        guard let sprite, let first = sprite.frames.first else { return nil }
        if reduceMotion { return first }
        if case .frame(let index) = mark, sprite.frames.indices.contains(index) { return sprite.frames[index] }
        return first
    }
}

public struct ShellState: Codable, Sendable {
    public let shell: ShellSummary?
    public let control: ControlSummary?
    /// The snapshot's title, exit flag and program reports, read without consuming one-shot events.
    public let title: String?
    public let exited: Bool?
    public let program_status: ProgramStatus?
    /// The PTY terminal's device number; nil for a headless session.
    public let tty_device: UInt64?
}

public struct ShellSummary: Codable, Sendable {
    public let cwd: String?
    public let ready: Bool
    public let last_command_id: UInt64
    public let rejected: UInt64
    public let untrusted: Bool
}

public struct ProgramStatusRecord: Codable, Equatable, Sendable {
    public let id: String
    public let state: String
    public let app: String?
    public let title: String?
    public let msg: String?
    public let kind: String?
    public let progress: UInt8?
    var presentation: String {
        let identity = title ?? app ?? (id.isEmpty ? "Program" : id)
        let detail = [kind, msg].compactMap { $0 }.joined(separator: ": ")
        return Self.displayText("\(identity): \(state)\(progress.map { " \($0)%" } ?? "")\(detail.isEmpty ? "" : " · " + detail)")
    }
    // Do not allow a report to reorder or conceal trusted UI text with directional controls.
    static func displayText(_ value: String) -> String {
        String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0)
            && !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value)
            && ![0x200B, 0x200E, 0x200F, 0xFEFF].contains($0.value) }.prefix(512))
    }
}
public struct ProgramStatus: Codable, Equatable, Sendable {
    public let source: String
    public let untrusted: Bool
    public let records: [ProgramStatusRecord]
    var active: ProgramStatusRecord? {
        let priority = ["blocked", "error", "working", "done", "idle"]
        return records.min { (priority.firstIndex(of: $0.state) ?? 5) < (priority.firstIndex(of: $1.state) ?? 5) }
    }
    var presentation: String? {
        guard let active else { return nil }
        return "Reported: \(active.presentation)\(records.count > 1 ? " · \(records.count) reports" : "")"
    }
}

public struct Snapshot: Codable, Sendable {
    public let changed: Bool
    public let revision: UInt64
    public let cols: Int
    public let rows: Int
    public let title: String
    public let shell: ShellSummary?
    public internal(set) var control: ControlSummary?
    public let program_status: ProgramStatus?
    /// For a partial snapshot, only the cells of the `dirty` rows; `TerminalSession.snapshot` merges them.
    public internal(set) var cells: [Cell]
    /// Metadata for the negotiated binary cell block; absent when cells arrived as JSON.
    public internal(set) var cells_binary: CellsBinary?
    /// For a partial snapshot, the text of the `dirty` rows in order.
    public internal(set) var lines: [String]
    /// Visible rows that continue on the next row; describes the whole screen even in a partial snapshot.
    /// Missing on older cores.
    public let wrapped: [Int]?
    /// Wrapped rows whose final column is unused padding before a wide glyph.
    public let wrap_padding: [Int]?
    public let partial: Bool?
    public let dirty: [Int]?
    /// For a scrolled partial, the rows the client moves up before replacing `dirty`; absent otherwise.
    public let shift: Int?
    public internal(set) var links: [String]?
    /// For a partial snapshot requested with `links_delta`: `links` holds only the targets that follow
    /// this many held ones. Absent when `links` is the whole table.
    public internal(set) var links_base: Int?
    public let images: [ImagePlacement]?
    /// True while a Kitty graphics animation still needs frames; absent on snapshots from older cores.
    public internal(set) var animating: Bool?
    public let cursor: Cursor
    public let bracketed_paste: Bool
    public let app_cursor: Bool
    /// DEC backarrow key mode. Missing on older cores, where Backspace sends DEL.
    public let backarrow_key: Bool?
    public let mouse_mode: Bool
    public let mouse_sgr: Bool
    public let mouse_drag: Bool
    public let mouse_motion: Bool
    public let focus_reporting: Bool
    public let alternate: Bool
    /// DEC mode 1007. Older cores omit it and used alternate scrolling by default.
    public let alternate_scroll: Bool?
    /// Active Kitty keyboard flags (1 disambiguate, 2 events, 4 alternates, 8 all keys, 16 text).
    public let kitty_flags: UInt8?
    public let offset: Int
    public let history: Int
    public internal(set) var clipboard: [String]
    /// A BEL arrived since the previous snapshot.
    public internal(set) var bell: Bool?
    public let error: String?
    public let exited: Bool
    public let exit_code: UInt32?
    /// Present when a mark, sprite, status, or progress is still current. Omitted by the core otherwise.
    public let chrome: ChromeDocument?
    public var text: String { lines.joined(separator: "\n") }
    /// This snapshot also carrying the one-shot events of an earlier reply the host could not use.
    /// The core commits a reply's bell and clipboard entries when it sends them, so a resync that
    /// replaces that reply must hand them on or they are lost.
    func carrying(bell earlierBell: Bool?, clipboard earlier: [String]) -> Snapshot {
        var copy = self
        if earlierBell == true { copy.bell = true }
        copy.clipboard = earlier + clipboard
        return copy
    }
    func validateWorkspaceFrame() throws {
        let valid = (2...512).contains(cols) && (1...256).contains(rows) && cols * rows <= 32768
        guard valid, (0...20000).contains(history), (0...history).contains(offset),
              (-256...20256).contains(cursor.row), (0..<cols).contains(cursor.col),
              cells.count <= cols * rows, lines.count <= rows,
              (wrap_padding ?? []).count <= rows, (wrap_padding ?? []).allSatisfy({ (0..<rows).contains($0) }),
              (wrapped ?? []).allSatisfy({ (0..<rows).contains($0) }),
              (dirty ?? []).count <= rows, (dirty ?? []).allSatisfy({ (0..<rows).contains($0) }),
              lines.count == (partial == true ? (dirty?.count ?? -1) : rows) else {
            throw AkittyError.core("Invalid workspace screen snapshot.")
        }
        var previous = -1
        for cell in cells {
            guard (0..<rows).contains(cell.row), (0..<cols).contains(cell.col),
                  cell.fg.count == 3, cell.bg.count == 3, cell.ucolor == nil || cell.ucolor?.count == 3 else {
                throw AkittyError.core("Invalid workspace screen cell.")
            }
            let index = cell.row * cols + cell.col
            guard index > previous else { throw AkittyError.core("Workspace cells are out of order.") }
            previous = index
        }
        try validateWorkspaceImages(images ?? [])
    }

    private func validateWorkspaceImages(_ images: [ImagePlacement]) throws {
        var seen: [UInt32: ImagePlacement] = [:]
        var totalPixels = 0
        // The engine bounds both ordinary placements and Unicode placeholder fragments.
        guard images.count <= 4352 else { throw AkittyError.core("Too many workspace image placements.") }
        for image in images {
            guard (1...32768).contains(image.w), (1...32768).contains(image.h),
                  image.w <= (8 * 1_048_576) / image.h,
                  (-32768...32768).contains(image.row), (-32768...32768).contains(image.col),
                  (1...32768).contains(image.cols), (1...32768).contains(image.rows) else {
                throw AkittyError.core("Invalid workspace image geometry.")
            }
            if let previous = seen[image.id] {
                guard previous.gen == image.gen, previous.w == image.w, previous.h == image.h else {
                    throw AkittyError.core("Inconsistent workspace image metadata.")
                }
                continue
            }
            seen[image.id] = image
            totalPixels += image.w * image.h
            guard totalPixels <= 32 * 1_048_576 else { throw AkittyError.core("Workspace image budget exceeded.") }
        }
    }

    /// Drops `selected` marks from this cached snapshot. Used when the host has no selection but
    /// the core still reports one, before the core's own `select` clear has landed.
    mutating func clearSelectionMarks() -> Bool {
        guard cells.contains(where: \.selected) else { return false }
        cells = cells.map { $0.clearingSelection() }
        return true
    }
    /// Cells are ordered by row on both transports. Locate row boundaries without
    /// scanning all retained cells for a small update.
    private static func cellIndex(_ cells: [Cell], row: Int) -> Int {
        var low = 0, high = cells.count
        while low < high {
            let middle = low + (high - low) / 2
            if cells[middle].row < row { low = middle + 1 } else { high = middle }
        }
        return low
    }
    /// The composer only reads a row during this frame. A slice avoids copying its cells.
    func cells(in row: Int) -> ArraySlice<Cell> {
        let start = Self.cellIndex(cells, row: row), end = Self.cellIndex(cells, row: row + 1)
        return cells[start..<end]
    }
    func cells(in rows: Set<Int>) -> [Cell] {
        var selected: [Cell] = []
        for row in rows.sorted() { selected.append(contentsOf: cells(in: row)) }
        return selected
    }
    /// This snapshot with a partial one applied: shift held rows up by `shift`, replace dirty rows, keep the rest.
    func applying(_ partial: Snapshot) -> Snapshot? {
        guard let dirty = partial.dirty, partial.cols == cols, partial.rows == rows, lines.count == rows,
              partial.lines.count == dirty.count, dirty.allSatisfy({ (0..<rows).contains($0) }) else { return nil }
        // A shift that cannot be applied is never guessed at: the caller falls back to a full snapshot.
        let shift = partial.shift ?? 0
        guard partial.shift == nil || (1..<rows).contains(shift) else { return nil }
        var result = partial
        if let base = partial.links_base {
            // The new targets follow the ones this snapshot holds. A base it cannot honour is never guessed at.
            let known = links ?? []
            guard (0...known.count).contains(base) else { return nil }
            result.links = Array(known.prefix(base)) + (partial.links ?? [])
            result.links_base = nil
        }
        var newLines = lines
        let held = cells, changed = Set(dirty)
        guard changed.count == dirty.count else { return nil }
        if shift > 0 {
            // A scrolled partial moved the held screen up, so its bottom `shift` rows have no source and
            // must be replaced: anything less would paint the update onto the wrong rows.
            guard (rows - shift..<rows).allSatisfy(changed.contains) else { return nil }
            newLines.removeFirst(shift)
            newLines.append(contentsOf: Array(repeating: String(repeating: " ", count: cols), count: shift))
        }
        for (slot, row) in dirty.enumerated() { newLines[row] = partial.lines[slot] }
        // Relocate and merge in one pass: unchanged spans retain their order, and each
        // surviving cell is copied into the final array only once.
        var merged = held
        if !changed.isEmpty {
            merged = []
            var kept = Self.cellIndex(held, row: shift)
            merged.reserveCapacity(held.count - kept + partial.cells.count)
            func appendHeld(until end: Int) {
                let start = merged.count
                merged.append(contentsOf: held[kept..<end])
                // Rewrite the row in place on the unique `merged`. The bulk append retains each cell's storage
                // once; copying each cell out, changing it and appending it again added a retain and release.
                if shift > 0 { for index in start..<merged.count { merged[index].row -= shift } }
                kept = end
            }
            var consumed = 0
            for row in changed.sorted() {
                let sourceRow = row + shift
                appendHeld(until: Self.cellIndex(held, row: sourceRow))
                // Every incoming cell must belong to a replacement row, including after a scroll.
                guard consumed == Self.cellIndex(partial.cells, row: row) else { return nil }
                let incomingEnd = Self.cellIndex(partial.cells, row: row + 1)
                merged.append(contentsOf: partial.cells[consumed..<incomingEnd])
                consumed = incomingEnd
                kept = Self.cellIndex(held, row: sourceRow + 1)
            }
            guard consumed == partial.cells.count else { return nil }
            appendHeld(until: held.count)
        } else if !partial.cells.isEmpty { return nil }
        result.cells = merged
        result.lines = newLines
        // The merged cells no longer correspond to any one wire block.
        result.cells_binary = nil
        // A partial snapshot may not repeat the animation flag, but the animation is still running.
        if result.animating == nil { result.animating = animating }
        return result
    }
    /// The openable hyperlink under a cell, if any.
    public func hyperlink(row: Int, col: Int) -> URL? {
        guard let links else { return nil }
        func linked(_ column: Int) -> Cell? { cells.first { $0.row == row && $0.col == column && $0.link != nil } }
        // The spacer half of a wide character belongs to the link of the leading half.
        guard let cell = linked(col) ?? (col > 0 ? linked(col - 1).flatMap { $0.wide ? $0 : nil } : nil),
              let index = cell.link, links.indices.contains(index) else { return nil }
        return LinkPolicy.url(for: links[index])
    }
    public func textOffset(row: Int, col: Int) -> Int {
        let row = min(max(0, row), max(0, rows - 1)), col = min(max(0, col), cols)
        let before = lines.prefix(row).reduce(0) { $0 + $1.utf16.count + 1 }
        // The core omits blank default cells; each one is a single space, so count the gaps as one unit each.
        var present = 0, units = 0
        for cell in cells where cell.row == row && cell.col < col { present += 1; units += cell.text.utf16.count }
        return before + units + (col - present)
    }
    /// Cell coordinates keep combining text and both halves of a wide glyph together.
    func selectionColumns(row: Int, col: Int, wholeLine: Bool) -> Range<Int> {
        let width = max(1, cols), column = min(max(0, col), width - 1)
        if wholeLine { return 0..<width }
        var kinds = Array(repeating: 0, count: width)
        for cell in cells where cell.row == row && cell.col >= 0 && cell.col < width && !cell.text.isEmpty {
            let kind = cell.text.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) } ? 0
                : (cell.text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) || $0 == "_" } ? 1 : 2)
            kinds[cell.col] = kind
            if cell.wide && cell.col + 1 < width { kinds[cell.col + 1] = kind }
        }
        let kind = kinds[column]
        var start = column, end = column + 1
        while start > 0 && kinds[start - 1] == kind { start -= 1 }
        while end < width && kinds[end] == kind { end += 1 }
        return start..<end
    }
}

public final class TerminalSession: @unchecked Sendable {
    // The native API is internally serialized; this lock also protects close/call ordering.
    private let lock = NSLock()
    public let id: UInt64
    let workspace: WorkspaceTarget?
    let workspaceApproval: WorkspaceApproval?
    let workspacePane: WorkspacePane?
    var workspaceLabel: String? {
        guard let workspace else { return nil }
        return workspacePane.map { "\(workspace.title) · Pane \($0.id)" } ?? workspace.title
    }
    private let connection: WorkspaceConnection?
    var workspaceWriterLifetime: WorkspaceConnection.WriterLifetime? { connection?.writerLifetime }
    private static let workspaceIDs = NSLock()
    nonisolated(unsafe) private static var nextWorkspaceID = UInt64.max
    var workspaceDisconnected: Bool { connection != nil && (isClosed || connection?.isConnected == false || workspaceApproval?.connected == false) }
    var acceptsLocalAgentRequests: Bool { workspace == nil || (workspaceApproval != nil && !workspaceDisconnected) }
    private var closed = false
    /// Bell and clipboard entries the core already sent in a reply that never reached the caller
    /// because its replacement request failed. Guarded by `lock`; the next snapshot delivers them.
    private var undelivered: (bell: Bool, clipboard: [String]) = (false, [])
    /// The view keeps only the latest clipboard request, so a few held entries are enough.
    private static let maxUndeliveredClipboard = 8
    /// The core's exact reply when nothing changed since `since`; matched byte-for-byte so an idle poll decodes nothing.
    private static let unchangedEnvelope = Data(#"{"version":1,"ok":true,"data":{"changed":false}}"#.utf8)
    public init(cols: Int = 100, rows: Int = 30, headless: Bool = false, shell: String? = nil, directory: String? = nil, scrollback: Int = 5000, shellIntegrationDirectory: String? = nil, folderHistory: Bool = true, restoredText: String? = nil) throws {
        var request: [String: Any] = ["op": "create", "cols": cols, "rows": rows, "headless": headless, "scrollback": scrollback]
        if let shell, !shell.isEmpty { request["shell"] = shell }
        if let directory, !directory.isEmpty { request["cwd"] = directory }
        if let shellIntegrationDirectory { request["shell_integration_dir"] = shellIntegrationDirectory }
        if !folderHistory { request["folder_history"] = false }
        if let restoredText { request["restored_text"] = SavedLayoutText.bounded(restoredText) }
        let data = try CoreBridge.call(request)
        let value = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let id = value?["id"] as? UInt64 else { throw AkittyError.core("No terminal handle") }
        self.id = id
        workspace = nil
        workspaceApproval = nil
        workspacePane = nil
        connection = nil
    }
    init(workspace: WorkspaceTarget, connection: WorkspaceConnection, approval: WorkspaceApproval? = nil, pane: WorkspacePane? = nil) {
        workspacePane = pane
        self.workspace = workspace
        self.connection = connection
        workspaceApproval = workspace.host == nil ? approval : nil
        id = Self.workspaceIDs.withLock {
            defer { Self.nextWorkspaceID -= 1 }
            return Self.nextWorkspaceID
        }
    }
    func makeWorkspaceUpdates() -> WorkspaceUpdates? {
        guard let connection, let workspace else { return nil }
        return WorkspaceUpdates(workspaceName: workspace.name, data: connection, pane: workspacePane?.id)
    }

    /// Older single-pane writers have no layout. Their connection owns the sole pane.
    var hasMatchingWorkspaceWriter: Bool {
        guard let workspace, let connection, workspace.host == connection.sshHost,
              !workspaceDisconnected else { return false }
        guard let workspacePane else { return true }
        return workspacePane.attachment.owns(workspacePane.id, target: workspace, writer: connection)
    }

    var sshReviewTransport: WorkspaceConnection? {
        guard let host = workspace?.host, host == connection?.sshHost, workspacePane != nil,
              !workspaceDisconnected else { return nil }
        return connection
    }
    @discardableResult
    func endWorkspace() throws -> String? {
        guard let connection, !isClosed else { throw AkittyError.core("Attach to a workspace first.") }
        let warning: String?
        do {
            let payload = try connection.payload(["op": "end"])
            let result = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
            warning = result?["cleanup_warning"] as? String
        } catch AkittyError.core(let message)
                    where message == "terminal child did not exit within 1 second; cleanup continues in background" {
            // Older helpers send this error after removing the workspace.
            warning = message
        }
        connection.disconnect()
        try close()
        return warning
    }
    func recentText() throws -> String {
        let data = try call("recent_text")
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any], let text = value["text"] as? String else {
            throw AkittyError.core("Invalid recent text response")
        }
        return SavedLayoutText.bounded(text)
    }
    // Backstop for a session dropped without shutdown(). The core close can wait up to a second for a child
    // that ignores SIGHUP, and the last reference is often released on the main thread, so close off it.
    deinit {
        guard let cleanup = prepareClose() else { return }
        DispatchQueue.global(qos: .utility).async { try? cleanup() }
    }
    public func close() throws {
        try prepareClose()?()
    }
    private static func closeCore(_ id: UInt64) throws -> Data {
        try CoreBridge.call(["op": "close", "id": id])
    }
    private var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }
    private func markClosed() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        closed = true; return true
    }
    func close(using request: (UInt64) throws -> Void) throws {
        guard markClosed() else { return }
        try request(id)
    }
    /// Revoke Swift access synchronously, then transfer the bounded core cleanup
    /// to a worker. Removing a pane must not leave a usable session until that worker runs.
    func prepareClose() -> (@Sendable () throws -> Void)? {
        guard markClosed() else { return nil }
        if let workspacePane {
            workspaceApproval?.retire()
            return workspacePane.attachment.release(workspacePane.id)
        }
        if let connection {
            workspaceApproval?.disconnect()
            connection.disconnect()
            return {}
        }
        let handle = id
        return { _ = try Self.closeCore(handle) }
    }
    public func call(_ op: String, _ values: [String: Any] = [:]) throws -> Data {
        if let connection {
            guard !isClosed else { throw AkittyError.core("Workspace is detached.") }
            if op == "close" { try close(); return Data("{}".utf8) }
            guard !Thread.isMainThread else { throw AkittyError.core("This workspace action requires an asynchronous request.") }
            var request = values; request["op"] = op; request["id"] = 0
            return try CoreBridge.payload(connection.coreRequest(request, pane: workspacePane?.id))
        }
        if op == "close" {
            guard markClosed() else { throw AkittyError.core("Session is closed") }
            return try Self.closeCore(id)
        }
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw AkittyError.core("Session is closed") }
        var request = values; request["op"] = op; request["id"] = id
        return try CoreBridge.call(request)
    }
    /// Snapshots are megabytes on a busy screen, so the envelope is decoded once, directly into `Snapshot`.
    /// Pass the snapshot you hold as `base` (and its revision as `since`) to receive only the rows that changed;
    /// the result is always a complete snapshot.
    public func snapshot(since: UInt64? = nil, base: Snapshot? = nil) throws -> Snapshot? {
        let held = takeUndelivered()
        guard held.bell || !held.clipboard.isEmpty else { return try snapshot(since: since, base: base, binary: !Self.jsonCellsForced) }
        // A full request always answers with a snapshot, so held events surface even on an idle pane.
        return try replacing(bell: held.bell, clipboard: held.clipboard) { try snapshot(since: nil, base: nil, binary: !Self.jsonCellsForced) }
    }
    /// Runs the request that replaces a reply whose bell and clipboard entries the core already committed.
    /// Its result carries them; if it fails, they are held for the next snapshot instead of being lost.
    func replacing(bell: Bool?, clipboard: [String], with request: () throws -> Snapshot?) throws -> Snapshot? {
        do {
            if let full = try request() { return full.carrying(bell: bell, clipboard: clipboard) }
            holdUndelivered(bell: bell, clipboard: clipboard); return nil
        } catch { holdUndelivered(bell: bell, clipboard: clipboard); throw error }
    }
    /// Held events are older than anything a failed nested request held, so they go first.
    private func holdUndelivered(bell: Bool?, clipboard: [String]) {
        guard bell == true || !clipboard.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        undelivered.bell = undelivered.bell || bell == true
        undelivered.clipboard = Array((clipboard + undelivered.clipboard).suffix(Self.maxUndeliveredClipboard))
    }
    private func takeUndelivered() -> (bell: Bool, clipboard: [String]) {
        lock.lock(); defer { lock.unlock() }
        let held = undelivered; undelivered = (false, [])
        return held
    }
    /// `binary` negotiates the cell block; any decode failure falls back to the JSON cells once.
    func snapshot(since: UInt64?, base: Snapshot?, binary: Bool) throws -> Snapshot? {
        // Only the closed check needs the lock. Holding it across the core call would make main-thread
        // input, resize and mouse reports wait behind a large background snapshot. Session IDs are never
        // reused, so a close that lands meanwhile just makes the core answer with an error.
        guard !isClosed else { throw AkittyError.core("Session is closed") }
        var request: [String: Any] = ["op": "snapshot", "id": id, "compact": true, "allow_shift": true]
        if let since { request["since"] = since }
        // Only the linked core is known to accept the flag: a workspace helper may be an older build that
        // refuses a field it does not know. A snapshot with no base to extend is always sent whole.
        if connection == nil, since != nil, base != nil { request["links_delta"] = true }
        if binary { request["cells"] = "binary" }
        let data: Data
        if let connection {
            request["id"] = 0
            data = try connection.coreRequest(request, pane: workspacePane?.id)
        } else {
            data = try CoreBridge.raw(request)
        }
        // An idle pane answers with this same handful of bytes every poll; skip the scan and decode.
        if data == Self.unchangedEnvelope { return nil }
        // The core declines the block (a cell text over 255 bytes, an error reply) by answering with plain JSON:
        // that reply is complete and may carry one-shot events, so decode it rather than re-request.
        let decoded: Snapshot?
        if binary, let separator = data.firstIndex(of: 0) {
            let head = data[..<separator]
            let block = data[data.index(after: separator)...]
            // Only a decode failure of this reply may recover its events; a failed resync inside
            // `finish` already held them, so it must propagate rather than hold them twice.
            do { decoded = try decodeBinarySnapshot(head: head, block: block) }
            catch {
                // A bad block falls back to a full JSON snapshot. The core already committed this reply's
                // one-shot events, so recover them from its head when it is readable.
                let lost = Self.oneShotEvents(head: head)
                return try replacing(bell: lost.bell, clipboard: connection == nil ? lost.clipboard : []) { try snapshot(since: nil, base: nil, binary: false) }
            }
        } else {
            decoded = try decodeJSONSnapshot(data)
        }
        guard var decoded else { return nil }
        if connection != nil {
            do { try decoded.validateWorkspaceFrame() }
            catch { connection?.disconnect(); throw error }
            decoded.clipboard = []
            // Neither SSH nor a terminal-only attachment may claim trusted
            // host ownership through a snapshot field.
            if workspaceApproval == nil { decoded.control = nil }
        }
        return try finish(decoded, since: since, base: base)
    }
    /// The existing transport: read `data.cells` by hand and the rest with JSONDecoder.
    private func decodeJSONSnapshot(_ data: Data) throws -> Snapshot? {
        let scanned = CellScanner.split(data)
        guard var snapshot = try SnapshotReply.snapshot(from: scanned?.rest ?? data) else { return nil }
        if let scanned { snapshot.cells = scanned.cells }
        return snapshot
    }
    /// The negotiated transport: JSON head, one NUL separator, then the version-1 cell block.
    /// Decodes only; the caller applies `finish`, so its resync errors stay out of the decode fallback.
    private func decodeBinarySnapshot(head: Data, block: Data) throws -> Snapshot? {
        guard var snapshot = try SnapshotReply.snapshot(from: head) else { return nil }
        guard let meta = snapshot.cells_binary, meta.version == 1, meta.bytes == block.count,
              let cells = try? CellBlock.decode(block, count: meta.count) else {
            throw AkittyError.core("Invalid binary cell block")
        }
        snapshot.cells = cells
        return snapshot
    }
    /// Common partial-snapshot handling for both transports.
    private func finish(_ snapshot: Snapshot, since: UInt64?, base: Snapshot?) throws -> Snapshot? {
        guard snapshot.partial == true else { return snapshot }
        // A partial snapshot only makes sense on top of the exact snapshot it was computed against.
        // The resync is a full frame, the case the binary block speeds up most; it still falls back to JSON.
        guard let base, base.revision == since, let merged = base.applying(snapshot) else {
            // The unusable partial already took its bell and clipboard entries from the core.
            return try replacing(bell: snapshot.bell, clipboard: snapshot.clipboard) {
                try self.snapshot(since: nil, base: nil, binary: !Self.jsonCellsForced)
            }
        }
        return merged
    }
    /// Bell and clipboard from a reply head whose cells could not be decoded.
    static func oneShotEvents(head: Data) -> (bell: Bool?, clipboard: [String]) {
        guard let reply = (try? JSONSerialization.jsonObject(with: head)) as? [String: Any],
              let data = reply["data"] as? [String: Any] else { return (nil, []) }
        return (data["bell"] as? Bool, data["clipboard"] as? [String] ?? [])
    }
    /// `AKITTY_JSON_CELLS=1` forces the JSON cell path, for transport comparisons and fallback tests.
    private static let jsonCellsForced = ProcessInfo.processInfo.environment["AKITTY_JSON_CELLS"] == "1"
    /// RGBA pixels of a stored graphics image, or nil if it changed size or was removed meanwhile.
    public func imagePixels(_ image: UInt32, width: Int, height: Int) -> Data? {
        // Check the pixel cap before multiplication so even Int.max input fails safely.
        guard width > 0, height > 0, width <= (8 * 1_048_576) / height else { return nil }
        let count = width * height * 4
        // As with snapshots, the copy (up to 32 MiB) runs without the session lock; a closed ID reads as 0.
        guard !isClosed else { return nil }
        if let connection { return connection.pixels(image, count: count, pane: workspacePane?.id) }
        var data = Data(count: count)
        let copied = data.withUnsafeMutableBytes { raw in
            akitty_image_read_v1(id, image, raw.bindMemory(to: UInt8.self).baseAddress, count)
        }
        return copied == count ? data : nil
    }
    /// Shell and control summaries read without taking a snapshot. A snapshot hands its pending
    /// bell, clipboard request and animation transition to whoever asked, so only the poller may take one.
    public func shellState() throws -> ShellState {
        guard connection == nil else { throw AkittyError.core("Local shell state is unavailable in workspaces.") }
        return try JSONDecoder().decode(ShellState.self, from: call("shell_state"))
    }
    /// Duplicates the core's notification descriptor before a concurrent session close can reclaim it.
    /// The caller owns the returned descriptor. Headless and closed sessions have no notification pipe.
    func duplicateNotifyFD() -> Int32? {
        struct Reply: Decodable { let fd: Int32 }
        guard connection == nil else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard !closed, let data = try? CoreBridge.call(["op": "notify_fd", "id": id]),
              let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        // A shell spawned concurrently must never inherit the dispatch source's descriptor.
        let duplicate = fcntl(reply.fd, F_DUPFD_CLOEXEC, 0)
        return duplicate >= 0 ? duplicate : nil
    }
    public func commandHistory(after: UInt64 = 0) throws -> Data { try call("command_history", ["after": after]) }
    public func commandOutput(_ commandID: UInt64) throws -> Data { try call("command_output", ["command_id": commandID]) }
    public func input(_ text: String, paste: Bool = false) throws { _ = try call("input", ["text": text, "paste": paste]) }
}
