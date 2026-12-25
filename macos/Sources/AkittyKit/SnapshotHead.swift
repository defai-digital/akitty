import Foundation

/// Reads a snapshot reply without its cells by hand. A busy pane receives this small object many times a second, and
/// JSONDecoder spends far longer building containers for its fixed fields than the core spends writing them.
/// It accepts only what the core is known to send: a failed or unchanged reply, an unknown, repeated or missing field,
/// or any other surprise makes it return nil, and the caller decodes the same bytes with JSONDecoder instead.
enum SnapshotHead {
    static func decode(_ data: Data) -> Snapshot? {
        data.withUnsafeBytes { raw -> Snapshot? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var reader = CellScanner.Reader(p: base, end: raw.count)
            var version: Int?, ok: Bool?, snapshot: Snapshot?
            let complete = reader.object(replyFields) { reader, field in
                switch field {
                case .version: version = reader.int(); return version == 1
                case .ok: ok = reader.bool(); return ok == true
                case .data: snapshot = reader.snapshot(); return snapshot != nil
                }
            }
            reader.ws()
            guard complete, reader.i == reader.end, version != nil, ok != nil else { return nil }
            return snapshot
        }
    }

    // Fields are listed in the order the core writes them, so a lookup normally succeeds on its first comparison.
    fileprivate enum ReplyField: String, CaseIterable { case version, ok, data }
    fileprivate enum Field: String, CaseIterable {
        case changed, revision, cols, rows, title, cells, cells_binary, lines, wrapped, wrap_padding, links, links_base, images,
             animating, cursor, bracketed_paste, app_cursor, backarrow_key, mouse_mode, mouse_sgr, mouse_drag, mouse_motion,
             focus_reporting, alternate, alternate_scroll, kitty_flags, offset, history, clipboard, bell, error, exited,
             exit_code, chrome, shell, control, program_status, partial, dirty, shift
    }
    fileprivate enum BinaryField: String, CaseIterable { case version, count, bytes }
    fileprivate enum CursorField: String, CaseIterable { case row, col, visible }
    fileprivate enum ShellField: String, CaseIterable { case cwd, last_command_id, ready, rejected, untrusted }
    fileprivate enum ControlField: String, CaseIterable { case agent, audit_seq, owner, prompt_edited }
    fileprivate enum StatusField: String, CaseIterable { case records, source, untrusted }
    fileprivate enum RecordField: String, CaseIterable { case app, id, kind, msg, progress, state, title }
    fileprivate static let replyFields = ReplyField.allCases, fields = Field.allCases, binaryFields = BinaryField.allCases,
        cursorFields = CursorField.allCases, shellFields = ShellField.allCases, controlFields = ControlField.allCases,
        statusFields = StatusField.allCases, recordFields = RecordField.allCases
}

private extension CellScanner.Reader {
    /// Reads an object whose every key is one of `fields`, at most once each. `read` consumes the value.
    mutating func object<Field: RawRepresentable>(_ fields: [Field], _ read: (inout Self, Field) -> Bool) -> Bool where Field.RawValue == String {
        guard eat(UInt8(ascii: "{")) else { return false }
        if eat(UInt8(ascii: "}")) { return true }
        var seen: UInt64 = 0, next = 0
        repeat {
            guard let key = string(), eat(UInt8(ascii: ":")) else { return false }
            guard let index = fields[next...].firstIndex(where: { $0.rawValue == key }) ?? fields[..<next].firstIndex(where: { $0.rawValue == key }),
                  seen & 1 << UInt64(index) == 0 else { return false }
            seen |= 1 << UInt64(index)
            next = index + 1
            guard read(&self, fields[index]) else { return false }
        } while eat(UInt8(ascii: ","))
        return eat(UInt8(ascii: "}"))
    }

    mutating func bool() -> Bool? { literal("true") ? true : literal("false") ? false : nil }

    mutating func number<T: FixedWidthInteger>(_ type: T.Type = T.self) -> T? { int().flatMap { T(exactly: $0) } }

    /// Reads into an optional field, where null means absent. False when the value is neither null nor readable.
    mutating func optional<T>(_ target: inout T?, _ read: (inout Self) -> T?) -> Bool {
        if literal("null") { target = nil; return true }
        target = read(&self)
        return target != nil
    }

    mutating func array<T>(_ read: (inout Self) -> T?) -> [T]? {
        guard eat(UInt8(ascii: "[")) else { return nil }
        var values: [T] = []
        if eat(UInt8(ascii: "]")) { return values }
        repeat {
            guard let value = read(&self) else { return nil }
            values.append(value)
        } while eat(UInt8(ascii: ","))
        return eat(UInt8(ascii: "]")) ? values : nil
    }

    /// A value that is rarely present and has its own decoding rules.
    mutating func decoded<T: Decodable>(_ type: T.Type) -> T? {
        ws()
        let start = i
        guard skip() else { return nil }
        return try? JSONDecoder().decode(type, from: Data(bytes: p + start, count: i - start))
    }

    mutating func snapshot() -> Snapshot? {
        var changed: Bool?, revision: UInt64?, cols: Int?, rows: Int?, title: String?, cells: [Cell]?, cellsBinary: CellsBinary?
        var lines: [String]?, wrapped: [Int]?, wrapPadding: [Int]?, links: [String]?, linksBase: Int?, images: [ImagePlacement]?
        var animating: Bool?, cursor: Cursor?, bracketedPaste: Bool?, appCursor: Bool?, backarrowKey: Bool?
        var mouseMode: Bool?, mouseSGR: Bool?, mouseDrag: Bool?, mouseMotion: Bool?, focusReporting: Bool?
        var alternate: Bool?, alternateScroll: Bool?, kittyFlags: UInt8?, offset: Int?, history: Int?
        var clipboard: [String]?, bell: Bool?, error: String?, exited: Bool?, exitCode: UInt32?, chrome: ChromeDocument?
        var shell: ShellSummary?, control: ControlSummary?, programStatus: ProgramStatus?, partial: Bool?, dirty: [Int]?, shift: Int?
        let complete = object(SnapshotHead.fields) { reader, field in
            switch field {
            case .changed: changed = reader.bool(); return changed == true
            case .revision: revision = reader.number(); return revision != nil
            case .cols: cols = reader.int(); return cols != nil
            case .rows: rows = reader.int(); return rows != nil
            case .title: title = reader.string(); return title != nil
            // The cells arrive separately; a reply that still carries some is not this reader's to decode.
            case .cells: cells = reader.eat(UInt8(ascii: "[")) && reader.eat(UInt8(ascii: "]")) ? [] : nil; return cells != nil
            case .cells_binary: return reader.optional(&cellsBinary) { $0.cellsBinary() }
            case .lines: lines = reader.array { $0.string() }; return lines != nil
            case .wrapped: return reader.optional(&wrapped) { $0.array { $0.int() } }
            case .wrap_padding: return reader.optional(&wrapPadding) { $0.array { $0.int() } }
            case .links: return reader.optional(&links) { $0.array { $0.string() } }
            case .links_base: return reader.optional(&linksBase) { $0.int() }
            case .images: return reader.optional(&images) { $0.array { $0.decoded(ImagePlacement.self) } }
            case .animating: return reader.optional(&animating) { $0.bool() }
            case .cursor: cursor = reader.cursor(); return cursor != nil
            case .bracketed_paste: bracketedPaste = reader.bool(); return bracketedPaste != nil
            case .app_cursor: appCursor = reader.bool(); return appCursor != nil
            case .backarrow_key: return reader.optional(&backarrowKey) { $0.bool() }
            case .mouse_mode: mouseMode = reader.bool(); return mouseMode != nil
            case .mouse_sgr: mouseSGR = reader.bool(); return mouseSGR != nil
            case .mouse_drag: mouseDrag = reader.bool(); return mouseDrag != nil
            case .mouse_motion: mouseMotion = reader.bool(); return mouseMotion != nil
            case .focus_reporting: focusReporting = reader.bool(); return focusReporting != nil
            case .alternate: alternate = reader.bool(); return alternate != nil
            case .alternate_scroll: return reader.optional(&alternateScroll) { $0.bool() }
            case .kitty_flags: return reader.optional(&kittyFlags) { $0.number() }
            case .offset: offset = reader.int(); return offset != nil
            case .history: history = reader.int(); return history != nil
            case .clipboard: clipboard = reader.array { $0.string() }; return clipboard != nil
            case .bell: return reader.optional(&bell) { $0.bool() }
            case .error: return reader.optional(&error) { $0.string() }
            case .exited: exited = reader.bool(); return exited != nil
            case .exit_code: return reader.optional(&exitCode) { $0.number() }
            case .chrome: return reader.optional(&chrome) { $0.decoded(ChromeDocument.self) }
            case .shell: return reader.optional(&shell) { $0.shellSummary() }
            case .control: return reader.optional(&control) { $0.controlSummary() }
            case .program_status: return reader.optional(&programStatus) { $0.programStatus() }
            case .partial: return reader.optional(&partial) { $0.bool() }
            case .dirty: return reader.optional(&dirty) { $0.array { $0.int() } }
            case .shift: return reader.optional(&shift) { $0.int() }
            }
        }
        guard complete, let changed, let revision, let cols, let rows, let title, let cells, let lines, let cursor,
              let bracketedPaste, let appCursor, let mouseMode, let mouseSGR, let mouseDrag, let mouseMotion, let focusReporting,
              let alternate, let offset, let history, let clipboard, let exited else { return nil }
        return Snapshot(changed: changed, revision: revision, cols: cols, rows: rows, title: title, shell: shell, control: control,
                        program_status: programStatus, cells: cells, cells_binary: cellsBinary, lines: lines, wrapped: wrapped,
                        wrap_padding: wrapPadding, partial: partial, dirty: dirty, shift: shift, links: links, links_base: linksBase,
                        images: images, animating: animating, cursor: cursor, bracketed_paste: bracketedPaste, app_cursor: appCursor,
                        backarrow_key: backarrowKey, mouse_mode: mouseMode, mouse_sgr: mouseSGR, mouse_drag: mouseDrag,
                        mouse_motion: mouseMotion, focus_reporting: focusReporting, alternate: alternate,
                        alternate_scroll: alternateScroll, kitty_flags: kittyFlags, offset: offset, history: history,
                        clipboard: clipboard, bell: bell, error: error, exited: exited, exit_code: exitCode, chrome: chrome)
    }

    mutating func cellsBinary() -> CellsBinary? {
        var version: UInt8?, count: Int?, bytes: Int?
        guard object(SnapshotHead.binaryFields, { reader, field in
            switch field {
            case .version: version = reader.number(); return version != nil
            case .count: count = reader.int(); return count != nil
            case .bytes: bytes = reader.int(); return bytes != nil
            }
        }), let version, let count, let bytes else { return nil }
        return CellsBinary(version: version, count: count, bytes: bytes)
    }

    mutating func cursor() -> Cursor? {
        var row: Int?, col: Int?, visible: Bool?
        guard object(SnapshotHead.cursorFields, { reader, field in
            switch field {
            case .row: row = reader.int(); return row != nil
            case .col: col = reader.int(); return col != nil
            case .visible: visible = reader.bool(); return visible != nil
            }
        }), let row, let col, let visible else { return nil }
        return Cursor(row: row, col: col, visible: visible)
    }

    mutating func shellSummary() -> ShellSummary? {
        var cwd: String?, ready: Bool?, last: UInt64?, rejected: UInt64?, untrusted: Bool?
        guard object(SnapshotHead.shellFields, { reader, field in
            switch field {
            case .cwd: return reader.optional(&cwd) { $0.string() }
            case .last_command_id: last = reader.number(); return last != nil
            case .ready: ready = reader.bool(); return ready != nil
            case .rejected: rejected = reader.number(); return rejected != nil
            case .untrusted: untrusted = reader.bool(); return untrusted != nil
            }
        }), let ready, let last, let rejected, let untrusted else { return nil }
        return ShellSummary(cwd: cwd, ready: ready, last_command_id: last, rejected: rejected, untrusted: untrusted)
    }

    mutating func controlSummary() -> ControlSummary? {
        var owner: String?, agent: Bool?, sequence: UInt64?, edited: Bool?
        guard object(SnapshotHead.controlFields, { reader, field in
            switch field {
            case .agent: agent = reader.bool(); return agent != nil
            case .audit_seq: sequence = reader.number(); return sequence != nil
            case .owner: owner = reader.string(); return owner != nil
            case .prompt_edited: return reader.optional(&edited) { $0.bool() }
            }
        }), let owner, let agent, let sequence else { return nil }
        return ControlSummary(owner: owner, agent: agent, audit_seq: sequence, prompt_edited: edited)
    }

    mutating func programStatus() -> ProgramStatus? {
        var source: String?, untrusted: Bool?, records: [ProgramStatusRecord]?
        guard object(SnapshotHead.statusFields, { reader, field in
            switch field {
            case .records: records = reader.array { $0.statusRecord() }; return records != nil
            case .source: source = reader.string(); return source != nil
            case .untrusted: untrusted = reader.bool(); return untrusted != nil
            }
        }), let source, let untrusted, let records else { return nil }
        return ProgramStatus(source: source, untrusted: untrusted, records: records)
    }

    mutating func statusRecord() -> ProgramStatusRecord? {
        var id: String?, state: String?, app: String?, title: String?, msg: String?, kind: String?, progress: UInt8?
        guard object(SnapshotHead.recordFields, { reader, field in
            switch field {
            case .app: return reader.optional(&app) { $0.string() }
            case .id: id = reader.string(); return id != nil
            case .kind: return reader.optional(&kind) { $0.string() }
            case .msg: return reader.optional(&msg) { $0.string() }
            case .progress: return reader.optional(&progress) { $0.number() }
            case .state: state = reader.string(); return state != nil
            case .title: return reader.optional(&title) { $0.string() }
            }
        }), let id, let state else { return nil }
        return ProgramStatusRecord(id: id, state: state, app: app, title: title, msg: msg, kind: kind, progress: progress)
    }
}
