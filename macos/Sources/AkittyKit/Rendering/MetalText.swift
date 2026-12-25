import CoreGraphics
import CoreText
import Foundation

/// One quad of a GPU text frame. `uv.zw` of zero makes the quad a solid fill; otherwise it samples the glyph
/// atlas and multiplies the coverage by `rgba`. Colours are device-RGB, premultiplied in the fragment shader.
/// A negative `a` is a sentinel: the quad samples the colour page instead and is not tinted, so `rgb` is unused.
struct TextInstance: Equatable {
    var destX: Float, destY: Float, destW: Float, destH: Float
    var u: Float, v: Float, uw: Float, uh: Float
    var r: Float, g: Float, b: Float, a: Float
    /// A zero-sized instance draws nothing: the vertex shader sends every corner off-screen.
    static let zero = TextInstance(destX: 0, destY: 0, destW: 0, destH: 0, r: 0, g: 0, b: 0)
    init(destX: Float, destY: Float, destW: Float, destH: Float, u: Float = 0, v: Float = 0, uw: Float = 0, uh: Float = 0,
         r: Float, g: Float, b: Float, a: Float = 1) {
        self.destX = destX; self.destY = destY; self.destW = destW; self.destH = destH
        self.u = u; self.v = v; self.uw = uw; self.uh = uh
        self.r = r; self.g = g; self.b = b; self.a = a
    }
}

/// Why a frame keeps the CPU rasterizer. Each case is content the atlas does not yet reproduce
/// pixel-for-pixel; the software path remains the reference for all of them.
enum TextFallback: String, Equatable, Sendable {
    case composition, images, wideCell, decoratedCell, nonASCII, geometry
}

/// The device-pixel placement a grid has in `GridRasterizer`, recomputed for the GPU path so both draw the
/// same cells at the same pixels. Eligibility guarantees every offset is integral; the fractional parts that
/// remain are constant for the whole grid and are baked into each glyph mask.
struct TextGeometry: Equatable {
    let cols: Int, rows: Int
    let cell: CGSize
    let scale: CGFloat
    let size: CGSize
    let width: Int, height: Int
    let descent: CGFloat, xHeight: CGFloat
    /// Fractional device-pixel offset of a cell's left edge and of its baseline.
    let phaseX: CGFloat, phaseY: CGFloat
    var baseline: CGFloat { descent + 2 }
    var gridTop: CGFloat { size.height - GridRasterizer.margin }

    func box(_ item: Cell) -> CGRect {
        CGRect(x: GridRasterizer.margin + CGFloat(item.col) * cell.width,
               y: gridTop - CGFloat(item.row + 1) * cell.height,
               width: cell.width * (item.wide ? 2 : 1), height: cell.height)
    }
    /// Points (y-up) to device pixels with the drawable's top-left origin. Only integral for eligible grids.
    func deviceBox(_ rect: CGRect) -> CGRect {
        CGRect(x: (rect.minX * scale).rounded(), y: (CGFloat(height) - rect.maxY * scale).rounded(),
               width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
    }
    /// Top-down device-pixel position of the cell's text baseline.
    func deviceOrigin(_ item: Cell) -> CGPoint {
        let rect = box(item)
        return CGPoint(x: floor(rect.minX * scale), y: deviceOriginY(row: item.row))
    }
    func deviceOriginY(row: Int) -> CGFloat {
        let y = gridTop - CGFloat(row + 1) * cell.height
        return floor(CGFloat(height) - (y + baseline) * scale)
    }
}

enum TextEligibility {
    static func unsupportedFrame(_ snapshot: Snapshot, composition: String) -> TextFallback? {
        if !composition.isEmpty { return .composition }
        if !(snapshot.images ?? []).isEmpty { return .images }
        return nil
    }
    /// Single-cell classification. A rejected lead must either start a complete colour
    /// join or keep the whole frame on the reference renderer.
    enum Glyph {
        case plain, fitted, colour, refused(TextFallback)
    }

    static func classify(_ cell: Cell) -> Glyph {
        if cell.underline && (cell.ustyle ?? 1) != 1 { return .refused(.decoratedCell) }
        // Decorations on a wide lead overdraw its spacer, including on invisible SGR-8 glyphs.
        if cell.wide && (cell.underline || cell.strike == true) { return .refused(.wideCell) }
        if !cell.wide && cell.isPrintableASCII { return .plain }
        let text = cell.text
        if text.isEmpty || text == " " { return .plain }
        // Never stretch a one-column geometric mask across a wide cell.
        if !cell.wide, text.unicodeScalars.count == 1,
           let scalar = text.unicodeScalars.first, CellGlyphs.handles(scalar) { return .plain }
        if cell.fg.count == 3 {
            if isFitted(cell) { return .fitted }
            if colourCluster(cell) { return .colour }
        }
        return .refused(cell.wide ? .wideCell : .nonASCII)
    }

    /// One standalone scalar that can be fitted into its cell without merging with a neighbour. A wide
    /// cell qualifies on the same terms and is drawn into a two-column box, centred like the CPU path.
    static func fittedScalar(_ cell: Cell) -> Unicode.Scalar? {
        guard !cell.underline || (cell.ustyle ?? 1) == 1,
              cell.text.unicodeScalars.count == 1, let scalar = cell.text.unicodeScalars.first,
              cell.text.utf8.count > 1, !CellGlyphs.handles(scalar) else { return nil }
        // A wide cell's decoration quads span two columns and overdraw its spacer, a blend the atlas has
        // never exercised; wide decorations stay on the CPU reference until they are separately qualified.
        if cell.wide, cell.underline || cell.strike == true { return nil }
        let value = scalar.value
        if value <= 0x1f || (0x7f...0x9f).contains(value) || (0x1f1e6...0x1f1ff).contains(value)
            || value == 0x200d || (0xfe00...0xfe0f).contains(value) || (0xe0100...0xe01ef).contains(value)
            || (0x1f3fb...0x1f3ff).contains(value) || scalar.properties.isEmojiPresentation { return nil }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .spacingMark, .format: return nil
        default: return scalar
        }
    }
    /// A single letter with one combining accent uses the same clipped CTLine as the software renderer.
    /// Keep the original scalars so the shaping and cache key never depend on canonical normalization.
    static func accent(_ text: String) -> (base: UInt32, mark: UInt32)? {
        var it = text.unicodeScalars.makeIterator()
        guard let base = it.next(), let mark = it.next(), it.next() == nil,
              (0x0300...0x036f).contains(mark.value), mark.value != 0x034f,
              base.properties.isAlphabetic, !base.properties.isEmoji else { return nil }
        switch base.properties.generalCategory {
        case .lowercaseLetter, .uppercaseLetter, .titlecaseLetter: return (base.value, mark.value)
        default: return nil
        }
    }

    static func isFitted(_ cell: Cell) -> Bool {
        fittedScalar(cell) != nil || (!cell.wide && accent(cell.text) != nil)
    }

    /// Bound the work before appending a follower, building a key or asking CoreText to shape a line.
    static let maxClusterScalars = 8

    /// Single-cell candidates exclude joiners and regional indicators. Only the shared cross-cell
    /// traversal below may admit them, after establishing the entire span.
    static func colourCluster(_ cell: Cell) -> Bool {
        let text = cell.text
        guard !text.isEmpty, text != " " else { return false }
        var scalars = 0, emojiish = false
        for scalar in text.unicodeScalars {
            scalars += 1
            guard scalars <= maxClusterScalars else { return false }
            let value = scalar.value
            if value == 0x200d || (0x1f1e6...0x1f1ff).contains(value) { return false }
            if scalar.properties.isEmojiPresentation || (0xfe00...0xfe0f).contains(value)
                || (0x1f3fb...0x1f3ff).contains(value) || value == 0x20e3 { emojiish = true }
        }
        return emojiish
    }
    /// Match the software renderer's exact span, including a narrow lead with a wide follower.
    /// Backgrounds and selection still draw per raw cell. Refuse decorations anywhere in the span.
    static func joinedColour(in cells: ArraySlice<Cell>, at index: Int) -> GlyphClusters.Join? {
        guard let join = GlyphClusters.joined(in: cells, at: index, maxScalars: maxClusterScalars),
              join.columns == 2,
              cells[index..<join.next].allSatisfy({ !$0.underline && $0.strike != true && $0.fg.count == 3 }) else { return nil }
        // An indicator join always consumes exactly two indicators. In a ZWJ span
        // require an emoji on both sides of every joiner, with an optional VS16.
        if join.text.unicodeScalars.count == 2,
           join.text.unicodeScalars.allSatisfy({ (0x1f1e6...0x1f1ff).contains($0.value) }) { return join }
        var needsEmoji = true
        for scalar in join.text.unicodeScalars {
            if scalar.value == 0x200d {
                guard !needsEmoji else { return nil }
                needsEmoji = true
            } else if scalar.value == 0xfe0f {
                guard !needsEmoji else { return nil }
            } else {
                guard !scalar.isASCII && scalar.properties.isEmoji,
                      !(0x1f1e6...0x1f1ff).contains(scalar.value) else { return nil }
                needsEmoji = false
            }
        }
        guard !needsEmoji else { return nil }
        return join
    }

    /// Validate a whole grid or a single nonzero-based row slice. Only fitted and colour glyphs
    /// require font resolution. A join consumes the same follower cells here and during encoding.
    static func firstUnsupported(in cells: ArraySlice<Cell>,
                                 accepts: (Cell, String, Bool) -> Bool) -> (row: Int, reason: TextFallback)? {
        var i = cells.startIndex
        while i < cells.endIndex {
            // Do not retain the text and colour arrays for the common ASCII case.
            if cells[i].isPrintableASCII && !cells[i].wide && !cells[i].underline {
                i += 1
                continue
            }
            let cell = cells[i]
            switch classify(cell) {
            case .plain: break
            case .fitted:
                guard accepts(cell, cell.text, false) else { return (cell.row, .nonASCII) }
            case .colour:
                guard accepts(cell, cell.text, true) else { return (cell.row, .nonASCII) }
            case .refused(let reason):
                guard let join = joinedColour(in: cells, at: i), accepts(cell, join.text, true) else {
                    return (cell.row, reason)
                }
                i = join.next
                continue
            }
            i += 1
        }
        return nil
    }

    static func unsupportedContent(_ snapshot: Snapshot, composition: String) -> TextFallback? {
        if let reason = unsupportedFrame(snapshot, composition: composition) { return reason }
        return firstUnsupported(in: snapshot.cells[...]) { _, _, _ in true }?.reason
    }
    /// The grid geometry the GPU path can place exactly: integral margins, cells and bitmap in device pixels,
    /// and a backing scale the mask rasteriser has been validated at. Fractional scales keep the CPU path.
    static func geometry(size: CGSize, scale: CGFloat, cell: CGSize, fontName: String, fontSize: CGFloat,
                         cols: Int, rows: Int, descent cachedDescent: CGFloat? = nil, xHeight cachedXHeight: CGFloat? = nil) -> TextGeometry? {
        guard scale.isFinite, scale == scale.rounded(), (1...3).contains(scale), size.width > 0, size.height > 0 else { return nil }
        func integral(_ value: CGFloat) -> Bool { value.isFinite && value == value.rounded() }
        guard integral(GridRasterizer.margin * scale), integral(cell.width * scale), integral(cell.height * scale),
              integral(size.width * scale), integral(size.height * scale) else { return nil }
        // A fitted mask has to fit the atlas texture, and a two-column tile is the widest one. Refusing here
        // keeps an oversized cell from growing the atlas and burning a rebuild before `allocate` fails. The
        // comparison stays in CGFloat so an absurd finite cell size cannot trap in an Int conversion.
        guard cell.width > 0, cell.height > 0,
              (cell.width * 2 * scale).rounded() <= CGFloat(GlyphAtlas.textureSize),
              (cell.height * scale).rounded() <= CGFloat(GlyphAtlas.textureSize) else { return nil }
        let font = cachedDescent == nil || cachedXHeight == nil ? CTFontCreateWithName(fontName as CFString, fontSize, nil) : nil
        let descent = cachedDescent ?? CTFontGetDescent(font!), xHeight = cachedXHeight ?? CTFontGetXHeight(font!)
        guard descent.isFinite, descent >= 0, xHeight.isFinite, xHeight >= 0 else { return nil }
        let width = max(1, Int(ceil(size.width * scale))), height = max(1, Int(ceil(size.height * scale)))
        let baseline = descent + 2
        let originX = GridRasterizer.margin * scale
        let originY = CGFloat(height) - (size.height - GridRasterizer.margin - cell.height + baseline) * scale
        func fraction(_ value: CGFloat) -> CGFloat { value - floor(value) }
        return TextGeometry(cols: cols, rows: rows, cell: cell, scale: scale, size: size, width: width, height: height,
                            descent: descent, xHeight: xHeight, phaseX: fraction(originX), phaseY: fraction(originY))
    }
    static func fallback(snapshot: Snapshot, composition: String, size: CGSize, scale: CGFloat, cell: CGSize,
                         fontName: String, fontSize: CGFloat) -> TextFallback? {
        if let reason = unsupportedContent(snapshot, composition: composition) { return reason }
        guard geometry(size: size, scale: scale, cell: cell, fontName: fontName, fontSize: fontSize,
                       cols: snapshot.cols, rows: snapshot.rows) != nil else { return .geometry }
        return nil
    }
}

/// A frame the presenter can upload and draw: instance rows plus any new atlas coverage.
struct TextFrame {
    let rows: Int
    /// Ascending instance rows, parallel to `content`.
    let dirtyRows: [Int]
    let content: [[TextInstance]]
    let uploads: [GlyphAtlas.Upload]
    /// New colour tiles for the separate BGRA page; empty for a frame with no colour glyph.
    let colourUploads: [GlyphAtlas.ColourUpload]
    /// The frame may sample the colour page, so the presenter must have one bound. True whenever a colour
    /// tile is cached, which is a superset of "this frame draws one": a warm frame redraws cached tiles and
    /// carries no uploads at all, so the uploads alone cannot drive the allocation.
    let usesColourPage: Bool
    /// The atlas must be recreated: every row was re-encoded because earlier UVs are gone.
    let resetAtlas: Bool
}

/// Groups text colours that macOS smooths alike.
///
/// The rule from colour to strength is private to the system, so nothing here assumes one: each new colour draws one
/// small probe, and colours whose probes match share a key. The probe is drawn at 1x and 2x because 1x text uses a
/// strength that 2x text does not. Used only by the raster queue that owns the atlas.
final class SmoothingStrengths {
    private static let width = 28, height = 22
    /// Truecolor output can name any number of colours; a dropped one is only probed again.
    static let maxColors = 4096
    /// Far above the five strengths seen so far. Past it, a colour keeps its own key as if none were shared.
    static let maxStrengths = 32
    private let font = CTFontCreateWithName("Menlo" as CFString, 12, nil)
    private let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    private lazy var glyph: CGGlyph = {
        var character: UniChar = 0x67, glyph: CGGlyph = 0 // g
        return CTFontGetGlyphsForCharacters(font, &character, &glyph, 1) ? glyph : 0
    }()
    private var keys: [UInt32: UInt32] = [:]
    private var probes: [[UInt8]] = []
    private var last: (color: UInt32, key: UInt32)?

    /// A key for a packed 0xRRGGBB colour. Two colours have equal keys only if their probes are identical.
    func key(for color: UInt32) -> UInt32 {
        if let last, last.color == color { return last.key }
        let key: UInt32
        if let known = keys[color] { key = known } else {
            key = classify(color)
            if keys.count >= Self.maxColors { keys.removeAll(keepingCapacity: true) }
            keys[color] = key
        }
        last = (color, key)
        return key
    }
    private func classify(_ color: UInt32) -> UInt32 {
        let own = 1 << 24 | color
        guard let probe = draw(color) else { return own }
        if let index = probes.firstIndex(of: probe) { return UInt32(index) }
        guard probes.count < Self.maxStrengths else { return own }
        probes.append(probe)
        return UInt32(probes.count - 1)
    }
    private func draw(_ color: UInt32) -> [UInt8]? {
        guard glyph != 0, let context, let data = context.data else { return nil }
        memset(data, 0, Self.width * 4 * Self.height)
        context.setFillColor(CGColor(red: CGFloat(color >> 16 & 255) / 255, green: CGFloat(color >> 8 & 255) / 255,
                                     blue: CGFloat(color & 255) / 255, alpha: 1))
        var glyph = glyph, position = CGPoint(x: 1, y: 5)
        context.saveGState()
        CTFontDrawGlyphs(font, &glyph, &position, 1, context)
        context.scaleBy(x: 2, y: 2)
        position = CGPoint(x: 5.5, y: 3.5)
        CTFontDrawGlyphs(font, &glyph, &position, 1, context)
        context.restoreGState()
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        return (0..<Self.width * Self.height).map { bytes[$0 * 4 + 3] }
    }
}

/// Bounded coverage atlas for glyph masks.
///
/// macOS applies colour-dependent font smoothing, so one grey coverage mask cannot reproduce coloured text:
/// measured error reaches ~50/255, while a mask rasterised in the text's own colour stays within 2/255. macOS picks
/// one of a few smoothing strengths from the colour, though, and every colour with the same strength gives the same
/// mask. Font masks are therefore keyed by style, text and `SmoothingStrengths`, so text that changes colour on every
/// frame reuses its masks. Geometric cell masks are colour-independent and keyed only by scalar and device geometry. The atlas is shelf-packed, capped in entry count and texture size, and
/// recovers by being recreated when it fills; callers then re-encode every row.
final class GlyphAtlas: @unchecked Sendable {
    struct Upload { let x: Int, y: Int, width: Int, height: Int; let coverage: [UInt8] }
    /// A premultiplied BGRA tile from the colour page, in the byte order `.bgra8Unorm` expects.
    struct ColourUpload { let x: Int, y: Int, width: Int, height: Int; let pixels: [UInt8] }
    struct Entry {
        let u: Float, v: Float
        let width: Int, height: Int
        /// Quad origin relative to the cell's floored device origin.
        let dx: Int, dy: Int
    }
    enum Fitted { case blank, entry(Entry) }
    enum Decoration { case underline, strike }
    /// Keyed by scalar values, not by text: Swift hashes strings by canonical equivalence, so a
    /// compatibility ideograph (U+FA10) collides with its unified form (U+585A) and one glyph's line would
    /// be drawn for the other. The single-scalar case is split out for the common CJK cell, as an
    /// array per cell per frame is a heap allocation the CJK hot path cannot afford.
    private enum LineKey: Hashable {
        case one(style: UInt8, scalar: UInt32)
        case many(style: UInt8, scalars: [UInt32])
    }
    /// A shaped line and its standardised glyph-path bounds; both rasterizers place from this one rect.
    private struct FittedLine { let line: CTLine, ink: CGRect }
    private enum FittedAnalysis { case unsupported, blank, monochrome(FittedLine), colour(FittedLine) }
    private enum Key: Hashable {
        /// Reached only by printable ASCII, which has no canonical-equivalence collisions. If eligibility
        /// is ever widened to multi-scalar or non-ASCII text, this must stop keying by `String`: Swift
        /// would then alias U+212A (Kelvin sign) with "K" and serve the wrong mask.
        case text(style: UInt8, text: String, smoothing: UInt32)
        /// Keyed by scalar rather than text for the same canonical-equivalence reason as `LineKey`. Columns
        /// are part of the key because one column left-aligns and may shrink the ink, while two columns centre
        /// it at full size. Only a single scalar reaches this path, so the key stays inline.
        case fitted(style: UInt8, scalar: UInt32, columns: UInt8, smoothing: UInt32)
        /// Accented letters always occupy one column. Keep both scalars inline.
        case accent(style: UInt8, base: UInt32, mark: UInt32, smoothing: UInt32)
        /// Colour tiles carry their own pixels, but the key still includes the foreground: a COLR palette
        /// can reference the text colour, so the same cluster in two colours is two tiles.
        case colour(style: UInt8, scalars: [UInt32], columns: UInt8, fg: UInt32)
        case decoration(Decoration)
        case cell(scalar: UInt32, width: Int, height: Int, scale: Int)
    }

    /// Side of both atlas textures: 4 MiB of R8 coverage and, once a pane shows a colour glyph, 16 MiB of
    /// premultiplied BGRA. Sharing one side keeps the two shelf packers and the UV denominators identical.
    static let textureSize = 2048
    /// Hard entry cap, independent of packing; bounds the dictionary and the mask count under eviction churn.
    static let maxEntries = 4096
    /// Cap for the colour page. Tiles are whole cell boxes rather than cropped ink, so which bound bites
    /// first depends on the backing scale: at 3x an 8x18 cell's tiles fill the page area before 4096 of
    /// them exist, at 1x and 2x the cap bites first. Either way both pages reset and every row re-encodes,
    /// so this only bounds the dictionary.
    static let maxColourEntries = 4096
    /// Transparent device pixels around a mask so antialiased ink never touches a neighbouring entry.
    private static let pad = 2
    private static let colorFromContext = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)

    private var entries: [Key: Entry] = [:]
    private var analyses: [LineKey: FittedAnalysis] = [:]
    private let strengths = SmoothingStrengths()
    private var shelfTop = 0, shelfBottom = 0, cursorX = 0
    /// The colour page packs independently but shares the reset budget: resetting one page invalidates
    /// every row's UVs either way, so there is nothing to gain by tracking them separately.
    private var colourEntries: [Key: Entry] = [:]
    private var colourShelfTop = 0, colourShelfBottom = 0, colourCursorX = 0
    private(set) var resets = 0
    /// The last lookup ran out of space on either page; the caller resets and retries.
    private(set) var exhausted = false
    var count: Int { entries.count }
    var colourCount: Int { colourEntries.count }

    /// Every entry is invalid after a layout change, so the atlas starts over rather than reusing stale UVs.
    func reset() {
        entries.removeAll(keepingCapacity: true)
        colourEntries.removeAll(keepingCapacity: true)
        // Coverage queued by the attempt that filled the atlas belongs to the old packing and must not reach
        // the new texture, where it could overwrite a live entry at the same coordinates.
        pending.removeAll(keepingCapacity: true)
        colourPending.removeAll(keepingCapacity: true)
        shelfTop = 0; shelfBottom = 0; cursorX = 0
        colourShelfTop = 0; colourShelfBottom = 0; colourCursorX = 0
        resets += 1; exhausted = false
    }
    func resetAnalysis() { analyses.removeAll(keepingCapacity: true) }
    func clearExhausted() { exhausted = false }

    /// Coverage for one glyph at one smoothing strength, rasterising it the first time it is seen.
    func entry(style: UInt8, text: String, fg: CellColor, face: CTFont, geometry: TextGeometry) -> Entry? {
        guard fg.count == 3 else { return nil }
        let key = Key.text(style: style, text: text, smoothing: strengths.key(for: Self.pack(fg)))
        if let cached = entries[key] { return cached }
        guard entries.count < Self.maxEntries else { exhausted = true; return nil }
        guard let mask = Self.rasterize(text: text, face: face, fg: fg, geometry: geometry) else { return nil }
        return insert(mask, key: key)
    }

    /// Whether the monochrome fitted path can draw this text.
    func canFit(style: UInt8, text: String, face: CTFont) -> Bool {
        switch fittedAnalysis(style: style, text: text, face: face) {
        case .blank, .monochrome: return true
        case .unsupported, .colour: return false
        }
    }
    /// Whether the colour page can draw this text. A cluster with any colour run is drawn whole from the
    /// colour page, since it is one CTLine and cannot be split between pages.
    func canFitColour(style: UInt8, text: String, face: CTFont) -> Bool {
        if case .colour = fittedAnalysis(style: style, text: text, face: face) { return true }
        return false
    }
    func fittedEntry(style: UInt8, text: String, columns: Int, fg: CellColor, face: CTFont,
                     geometry: TextGeometry) -> Fitted? {
        guard fg.count == 3, columns == 1 || columns == 2 else { return nil }
        let key: Key
        var iterator = text.unicodeScalars.makeIterator()
        if let scalar = iterator.next(), iterator.next() == nil {
            key = .fitted(style: style, scalar: scalar.value, columns: UInt8(columns), smoothing: strengths.key(for: Self.pack(fg)))
        } else {
            guard columns == 1, let accent = TextEligibility.accent(text) else { return nil }
            key = .accent(style: style, base: accent.base, mark: accent.mark, smoothing: strengths.key(for: Self.pack(fg)))
        }
        // A cached entry was already proven monochrome under the current face, and the face only changes
        // with a layout change that resets the atlas. Answering from the cache must not pay for a CoreText
        // analysis, which matters once the analysis cache has stopped taking residents.
        if let cached = entries[key] { return .entry(cached) }
        switch fittedAnalysis(style: style, text: text, face: face) {
        case .unsupported, .colour: return nil
        case .blank: return .blank
        case .monochrome(let fitted):
            guard entries.count < Self.maxEntries else { exhausted = true; return nil }
            guard let mask = Self.rasterizeFitted(line: fitted.line, ink: fitted.ink, fg: fg, geometry: geometry,
                                                  columns: columns) else { return nil }
            return insert(mask, key: key).map { .entry($0) }
        }
    }

    /// A colour cluster's tile, or nil if it cannot be drawn. The tile covers the whole cell box, so the
    /// caller maps it onto the box with no offset.
    func colourEntry(style: UInt8, text: String, columns: Int, fg: CellColor, face: CTFont,
                     geometry: TextGeometry) -> Entry? {
        guard fg.count == 3, columns == 1 || columns == 2,
              let scalars = Self.boundedScalars(text) else { return nil }
        let key = Key.colour(style: style, scalars: scalars, columns: UInt8(columns), fg: Self.pack(fg))
        if let cached = colourEntries[key] { return cached }
        guard case .colour(let fitted) = fittedAnalysis(style: style, text: text, face: face) else { return nil }
        guard colourEntries.count < Self.maxColourEntries else { exhausted = true; return nil }
        guard let tile = Self.rasterizeColour(line: fitted.line, ink: fitted.ink, fg: fg, geometry: geometry,
                                              columns: columns) else { return nil }
        guard let origin = allocateColour(tile.width, tile.height) else { exhausted = true; return nil }
        let entry = Entry(u: Float(origin.x) / Float(Self.textureSize), v: Float(origin.y) / Float(Self.textureSize),
                          width: tile.width, height: tile.height, dx: 0, dy: 0)
        colourEntries[key] = entry
        colourPending.append(ColourUpload(x: origin.x, y: origin.y, width: tile.width, height: tile.height,
                                          pixels: tile.pixels))
        return entry
    }

    private static func pack(_ fg: CellColor) -> UInt32 { UInt32(fg[0]) << 16 | UInt32(fg[1]) << 8 | UInt32(fg[2]) }

    /// A cluster's scalars, or nil past the cap. `colourCluster` already refused longer text, but the bound
    /// belongs here too: this is the one colour-path key built by allocation rather than by a counted walk.
    private static func boundedScalars(_ text: String) -> [UInt32]? {
        var values: [UInt32] = []
        for scalar in text.unicodeScalars {
            guard values.count < TextEligibility.maxClusterScalars else { return nil }
            values.append(scalar.value)
        }
        return values
    }

    /// Geometric glyphs need no font, style or colour key: the same white coverage is tinted by each instance.
    func entry(scalar: Unicode.Scalar, geometry: TextGeometry) -> Entry? {
        guard CellGlyphs.handles(scalar) else { return nil }
        let width = max(1, Int((geometry.cell.width * geometry.scale).rounded()))
        let height = max(1, Int((geometry.cell.height * geometry.scale).rounded()))
        let key = Key.cell(scalar: scalar.value, width: width, height: height, scale: Int(geometry.scale))
        if let cached = entries[key] { return cached }
        guard entries.count < Self.maxEntries else { exhausted = true; return nil }
        guard let mask = Self.rasterize(scalar: scalar, width: width, height: height, geometry: geometry) else { return nil }
        return insert(mask, key: key)
    }

    func decorationEntry(_ kind: Decoration, geometry: TextGeometry) -> Entry? {
        let key = Key.decoration(kind)
        if let cached = entries[key] { return cached }
        guard entries.count < Self.maxEntries else { exhausted = true; return nil }
        guard let mask = Self.rasterizeDecoration(kind, geometry: geometry) else { return nil }
        return insert(mask, key: key)
    }

    private func insert(_ mask: Mask, key: Key) -> Entry? {
        guard let origin = allocate(mask.width, mask.height) else { exhausted = true; return nil }
        let entry = Entry(u: Float(origin.x) / Float(Self.textureSize), v: Float(origin.y) / Float(Self.textureSize),
                          width: mask.width, height: mask.height, dx: mask.dx, dy: mask.dy)
        entries[key] = entry
        pending.append(Upload(x: origin.x, y: origin.y, width: mask.width, height: mask.height, coverage: mask.coverage))
        return entry
    }
    /// Masks rasterised since the last call; the presenter uploads them before the next draw.
    private(set) var pending: [Upload] = []
    /// Colour tiles rasterised since the last call, for the separate BGRA page.
    private(set) var colourPending: [ColourUpload] = []
    func clearPending() { pending.removeAll(keepingCapacity: true); colourPending.removeAll(keepingCapacity: true) }

    private func allocate(_ width: Int, _ height: Int) -> (x: Int, y: Int)? {
        let size = Self.textureSize
        guard width > 0, height > 0, width <= size, height <= size else { return nil }
        var top = shelfTop, bottom = shelfBottom, x = cursorX
        if x + width > size { top = bottom; x = 0 }
        if x == 0 { bottom = top + height }
        else if top + height > bottom { top = bottom; x = 0; bottom = top + height }
        guard bottom <= size, top >= 0 else { return nil }
        shelfTop = top; shelfBottom = bottom; cursorX = x + width
        return (x, top)
    }

    /// The colour page packs with the same shelf algorithm over its own cursor, so a full coverage page and
    /// a full colour page are independent until one of them sets `exhausted` and both are reset together.
    private func allocateColour(_ width: Int, _ height: Int) -> (x: Int, y: Int)? {
        let size = Self.textureSize
        guard width > 0, height > 0, width <= size, height <= size else { return nil }
        var top = colourShelfTop, bottom = colourShelfBottom, x = colourCursorX
        if x + width > size { top = bottom; x = 0 }
        if x == 0 { bottom = top + height }
        else if top + height > bottom { top = bottom; x = 0; bottom = top + height }
        guard bottom <= size, top >= 0 else { return nil }
        colourShelfTop = top; colourShelfBottom = bottom; colourCursorX = x + width
        return (x, top)
    }

    private static func rasterizeDecoration(_ kind: Decoration, geometry: TextGeometry) -> Mask? {
        let backing = geometry.scale
        let height = max(1, Int((geometry.cell.height * backing).rounded()))
        let rect = CGRect(x: (3 / backing - geometry.cell.width) / 2, y: 0, width: geometry.cell.width, height: geometry.cell.height)
        var pixels = [UInt8](repeating: 0, count: 3 * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: 3, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 12, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            context.scaleBy(x: backing, y: backing)
            let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
            switch kind {
            case .underline: GridRasterizer.underline(context, style: 1, rect: rect, baseline: geometry.baseline, color: white)
            case .strike: GridRasterizer.strike(context, rect: rect, baseline: geometry.baseline, xHeight: geometry.xHeight, color: white)
            }
            return true
        }
        guard drawn else { return nil }
        var coverage = [UInt8](repeating: 0, count: 3 * height)
        for index in 0..<(3 * height) { coverage[index] = pixels[index * 4 + 3] }
        return Mask(width: 3, height: height, dx: 0, dy: 0, coverage: coverage)
    }

    /// The analysis is a pure function of (style, text, face). A full cache stops taking new residents
    /// rather than evicting them or refusing the glyph: the result is re-derivable, clearing would drop
    /// every hot entry and refill within a few frames on a CJK repertoire larger than the cap, and
    /// refusing would pin the path to the software rasterizer for the rest of the epoch.
    private func fittedAnalysis(style: UInt8, text: String, face: CTFont) -> FittedAnalysis {
        // Walk the scalars once, without allocating when there is only one, because
        // a CJK screen builds this key thousands of times a frame. The same walk enforces the cluster bound
        // at the CoreText boundary, so no caller can hand the shaper an unbounded string.
        var iterator = text.unicodeScalars.makeIterator()
        guard let first = iterator.next() else { return .unsupported }
        let key: LineKey
        if let second = iterator.next() {
            var values: [UInt32] = [first.value, second.value]
            while let next = iterator.next() {
                guard values.count < TextEligibility.maxClusterScalars else { return .unsupported }
                values.append(next.value)
            }
            key = .many(style: style, scalars: values)
        } else {
            key = .one(style: style, scalar: first.value)
        }
        if let cached = analyses[key] { return cached }
        let result = Self.analyse(text: text, face: face)
        if analyses.count < Self.maxEntries { analyses[key] = result }
        return result
    }

    private static func analyse(text: String, face: CTFont) -> FittedAnalysis {
        let attributes: [NSAttributedString.Key: Any] = [.font: face, colorFromContext: true, .ligature: 0]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        guard CTLineGetGlyphCount(line) > 0, let runs = CTLineGetGlyphRuns(line) as? [CTRun], !runs.isEmpty else {
            return .unsupported
        }
        // One colour run makes the whole cluster a colour tile: it is drawn as a single line, exactly as the
        // CPU draws it, so a mixed cluster cannot be split across the two pages.
        var colour = false
        for run in runs {
            guard let raw = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { return .unsupported }
            let font = raw as! CTFont
            if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) { colour = true }
        }
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        // A non-finite ink box would poison the placement arithmetic, so it is refused here rather than
        // failing later inside a rasterizer after other cells already grew the atlas.
        guard !bounds.isNull, bounds.minX.isFinite, bounds.minY.isFinite, bounds.width.isFinite,
              bounds.height.isFinite else { return .unsupported }
        // Standardised once, here, so the fitted crop and the colour tile are placed from the same rect and
        // a font reporting a negative extent cannot make them disagree.
        let ink = bounds.standardized
        if colour { return ink.isEmpty ? .unsupported : .colour(FittedLine(line: line, ink: ink)) }
        return ink.isEmpty ? .blank : .monochrome(FittedLine(line: line, ink: ink))
    }

    private struct Mask { let width: Int, height: Int; let dx: Int, dy: Int; let coverage: [UInt8] }
    private struct ColourTile { let width: Int, height: Int; let pixels: [UInt8] }

    /// Rasterises a fitted line into the device-pixel window `(dx, dy, width, height)` of a cell box that is
    /// `columns` wide, with exactly the placement and clip the CPU rasterizer uses. Returns premultiplied BGRA
    /// rows in the order both atlas textures expect; the coverage path keeps the alpha byte, the colour path
    /// keeps all four. Sharing one transform is what makes a colour tile land where the mask would.
    private static func rasterizeWindow(line: CTLine, ink: CGRect, fg: CellColor, geometry: TextGeometry,
                                        columns: Int, dx: Int, dy: Int, width: Int, height: Int) -> [UInt8]? {
        let boxWidth = geometry.cell.width * CGFloat(columns)
        let localBox = CGRect(origin: .zero, size: CGSize(width: boxWidth, height: geometry.cell.height))
        let place = GlyphFonts.placement(ink: ink, box: localBox, baseline: geometry.baseline, centre: columns == 2)
        // Fail closed on a non-finite placement: CTLineDraw into an invalid CTM is a silent no-op, and a
        // context that still reports success would cache an all-zero tile and hide the glyph for the epoch
        // instead of handing the frame to the rasterizer.
        guard place.origin.x.isFinite, place.origin.y.isFinite, place.scale.isFinite else { return nil }
        let backing = geometry.scale
        let cellH = Int((geometry.cell.height * backing).rounded())
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            context.scaleBy(x: backing, y: backing)
            context.translateBy(x: -CGFloat(dx) / backing, y: -CGFloat(cellH - dy - height) / backing)
            context.clip(to: localBox)
            context.translateBy(x: place.origin.x, y: place.origin.y)
            context.scaleBy(x: place.scale, y: place.scale)
            context.setFillColor(CGColor(red: CGFloat(fg[0]) / 255, green: CGFloat(fg[1]) / 255, blue: CGFloat(fg[2]) / 255, alpha: 1))
            context.textPosition = .zero
            CTLineDraw(line, context)
            return true
        }
        return drawn ? pixels : nil
    }

    /// A colour cluster drawn into a tile exactly the size of its cell box, so the instance maps the whole
    /// tile onto the box with no cropping or offset arithmetic.
    ///
    /// Coverage masks need `pad` because their quad is a tight ink crop; a colour tile needs none because it
    /// is 1:1 with its destination. `TextGeometry` admits only integral device pixels and `deviceBox` sizes a
    /// box with the same two rounded products used here, so `destW == width` and `destH == height` exactly and
    /// nearest sampling lands on texel centres. Relaxing either integrality or the nearest sampler would make
    /// an unpadded tile sample its neighbour's edge column.
    private static func rasterizeColour(line: CTLine, ink: CGRect, fg: CellColor, geometry: TextGeometry,
                                        columns: Int) -> ColourTile? {
        let boxWidth = geometry.cell.width * CGFloat(columns)
        let width = Int((boxWidth * geometry.scale).rounded()), height = Int((geometry.cell.height * geometry.scale).rounded())
        guard width > 0, height > 0, width <= textureSize, height <= textureSize else { return nil }
        guard let pixels = rasterizeWindow(line: line, ink: ink, fg: fg, geometry: geometry, columns: columns,
                                           dx: 0, dy: 0, width: width, height: height) else { return nil }
        return ColourTile(width: width, height: height, pixels: pixels)
    }

    /// A non-ASCII line fitted into its cell exactly as GridRasterizer fits it, then cropped to that cell.
    /// `columns` is 2 for a wide cell: its box is twice as wide and the CPU path centres the ink in it.
    private static func rasterizeFitted(line: CTLine, ink: CGRect, fg: CellColor, geometry: TextGeometry,
                                        columns: Int) -> Mask? {
        guard columns == 1 || columns == 2 else { return nil }
        // One product feeds the placement box, the clip and the device-pixel clamp so all three agree.
        let boxWidth = geometry.cell.width * CGFloat(columns)
        let place = GlyphFonts.placement(ink: ink, box: CGRect(origin: .zero, size: CGSize(width: boxWidth, height: geometry.cell.height)),
                                         baseline: geometry.baseline, centre: columns == 2)
        let placed = CGRect(x: place.origin.x + place.scale * ink.minX, y: place.origin.y + place.scale * ink.minY,
                            width: place.scale * ink.width, height: place.scale * ink.height)
        guard placed.minX.isFinite, placed.minY.isFinite, placed.width.isFinite, placed.height.isFinite, !placed.isEmpty else { return nil }
        let backing = geometry.scale
        let cellW = Int((boxWidth * backing).rounded()), cellH = Int((geometry.cell.height * backing).rounded())
        let dx = max(0, Int(floor(placed.minX * backing)) - pad)
        let maxX = min(cellW, Int(ceil(placed.maxX * backing)) + pad)
        let dy = max(0, Int(floor(CGFloat(cellH) - placed.maxY * backing)) - pad)
        let maxY = min(cellH, Int(ceil(CGFloat(cellH) - placed.minY * backing)) + pad)
        let width = maxX - dx, height = maxY - dy
        guard width > 0, height > 0, width <= cellW, height <= cellH else { return nil }
        guard let pixels = rasterizeWindow(line: line, ink: ink, fg: fg, geometry: geometry, columns: columns,
                                           dx: dx, dy: dy, width: width, height: height) else { return nil }
        var coverage = [UInt8](repeating: 0, count: width * height)
        for index in 0..<(width * height) { coverage[index] = pixels[index * 4 + 3] }
        return Mask(width: width, height: height, dx: dx, dy: dy, coverage: coverage)
    }

    /// Rasterises one line at the exact device position the CPU path draws it, so an integer-offset blit of
    /// this coverage is the same pixels.
    private static func rasterize(text: String, face: CTFont, fg: CellColor, geometry: TextGeometry) -> Mask? {
        // The bound belongs at the CoreText boundary as well as in eligibility: an eligible frame only ever
        // reaches here with a single ASCII scalar, so a longer string means a stale eligibility certificate
        // and must be refused rather than shaped.
        var scalars = 0
        for _ in text.unicodeScalars {
            scalars += 1
            if scalars > TextEligibility.maxClusterScalars { return nil }
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: face, colorFromContext: true, .ligature: 0]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard !ink.isNull, ink.width.isFinite, ink.height.isFinite, !ink.isEmpty else { return nil }
        let scale = geometry.scale
        let width = min(textureSize, max(1, Int(ceil(ink.width * scale)) + 2 * pad + 2))
        let height = min(textureSize, max(1, Int(ceil(ink.height * scale)) + 2 * pad + 2))
        // The quad's top-left relative to the floored cell origin. The integer part of the origin cancels, so
        // only the layout's constant fractional phase matters.
        let dx = Int(floor(geometry.phaseX + ink.minX * scale)) - pad
        let dy = Int(floor(geometry.phaseY - ink.maxY * scale)) - pad
        // Baseline position inside the mask, in device pixels from its top-left.
        let x = geometry.phaseX - CGFloat(dx), y = geometry.phaseY - CGFloat(dy)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            context.scaleBy(x: scale, y: scale)
            // The text's own colour is what makes smoothing match the CPU draw; see the type comment.
            context.setFillColor(CGColor(red: CGFloat(fg[0]) / 255, green: CGFloat(fg[1]) / 255, blue: CGFloat(fg[2]) / 255, alpha: 1))
            context.textPosition = CGPoint(x: x / scale, y: (CGFloat(height) - y) / scale)
            CTLineDraw(line, context)
            return true
        }
        guard drawn else { return nil }
        var coverage = [UInt8](repeating: 0, count: width * height)
        for index in 0..<(width * height) { coverage[index] = pixels[index * 4 + 3] }
        return Mask(width: width, height: height, dx: dx, dy: dy, coverage: coverage)
    }

    /// Cell geometry is anchored to the device box, not the font baseline. Every eligible cell has zero subpixel phase,
    /// so one exact-size coverage tile can be reused at every row and column without changing seams or antialiasing.
    private static func rasterize(scalar: Unicode.Scalar, width: Int, height: Int, geometry: TextGeometry) -> Mask? {
        guard width > 0, height > 0, width <= textureSize, height <= textureSize else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            context.scaleBy(x: geometry.scale, y: geometry.scale)
            CellGlyphs.draw(scalar, in: CGRect(origin: .zero, size: geometry.cell), scale: geometry.scale,
                            color: CGColor(red: 1, green: 1, blue: 1, alpha: 1), context: context)
            return true
        }
        guard drawn else { return nil }
        var coverage = [UInt8](repeating: 0, count: width * height)
        for index in 0..<(width * height) { coverage[index] = pixels[index * 4 + 3] }
        return Mask(width: width, height: height, dx: 0, dy: 0, coverage: coverage)
    }
}

/// CPU side of the GPU text path: keeps the atlas, the per-row instance lists and damage bookkeeping so an
/// incremental frame rebuilds and uploads only the rows the core marked dirty. Used from the raster queue.
final class TextComposer: @unchecked Sendable {
    private struct Layout: Equatable {
        var width: Int, height: Int, scale: CGFloat, fontName: String, cjkFontName: String, fontSize: CGFloat
        var cell: CGSize, cols: Int, rows: Int, descent: CGFloat, xHeight: CGFloat
        /// Resolved CJK cascade preference; see `GlyphFonts.cascadeKey`. The rasterizer keys on the same
        /// value so a runtime language change rebuilds both font caches on the same frame.
        var cascadeKey: String
        /// Fractional device-pixel offset of every cell; see `TextGeometry`.
        var phaseX: CGFloat, phaseY: CGFloat
        /// Whether the fonts and every cached mask of `other` serve this layout too. A mask depends on the
        /// font, the scale, the cell box and the cell's subpixel phase, not on how many cells the window
        /// holds, so a window resize keeps the atlas and only re-encodes the rows.
        func sharesGlyphs(with other: Layout) -> Bool {
            var grid = other
            grid.width = width; grid.height = height; grid.cols = cols; grid.rows = rows
            return grid == self
        }
    }
    /// Colours named by truecolor output are unbounded, exactly as in the rasterizer; convert each once.
    private static let maxColors = 4096
    /// Full atlas rebuilds allowed per font/scale/grid/theme epoch. A truecolor storm that fills the atlas on
    /// every frame would otherwise rasterise the whole window through CoreText each frame, so after this many
    /// rebuilds the path stands down and the CPU rasterizer takes over until the epoch changes.
    static let maxRebuildsPerEpoch = 2
    /// Frames a suspended composer waits before it is allowed one probation rebuild. Without it, a workload
    /// that outgrew the atlas stays on the software rasterizer until the font, scale, grid or theme changes,
    /// even after its repertoire shrinks; with it, a truecolor storm still costs at most one wasted rebuild
    /// per interval.
    static let suspensionRetryFrames = 600
    private static let colorFromContext = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)

    private var faces: [CTFont] = []
    private var base: CTFont?
    private var layout: Layout?
    private let atlas = GlyphAtlas()
    private var rows: [[TextInstance]] = []
    private var colors: [UInt32: (Float, Float, Float)] = [:]
    private var lastCursorRow: Int?
    /// A successful full-grid scan certifies every row eligible. No-scroll updates retain that certificate only
    /// after rechecking their dirty rows; scrolls and unknown damage always take the full reference scan.
    private var eligibleContentRows: Int?
    private(set) var eligibilityScannedRows = 0
    /// Layout plus appearance: a change re-arms the rebuild budget without invalidating still-valid masks.
    private struct Epoch: Equatable { var layout: Layout; var appearance: RenderAppearance }
    private var epoch: Epoch?
    private var rebuilds = 0
    private var suspendedFrames = 0
    /// A refused or discarded frame may change the atlas and cursor without reaching the presenter.
    /// Keep uploads and reset requests until handoff, and rebuild every row when recovering.
    private var resetPending = false, recoveryPending = false
    private(set) var isSuspended = false
    private(set) var atlasEntries = 0
    private(set) var colourTiles = 0
    private(set) var atlasResets = 0
    private(set) var translatedRowCount = 0
    private(set) var reencodedRowCount = 0

    /// Drops retained rows and masks; the next frame is a full rebuild. Called when the pane leaves its window.
    func releaseFrames() {
        rows = []; layout = nil; lastCursorRow = nil; colors.removeAll(keepingCapacity: true)
        eligibleContentRows = nil; eligibilityScannedRows = 0
        epoch = nil; rebuilds = 0; isSuspended = false; suspendedFrames = 0
        resetPending = false; recoveryPending = false
        atlas.reset(); atlas.resetAnalysis(); atlasEntries = 0; colourTiles = 0; atlasResets = atlas.resets
    }

    /// Builds one frame, or nil when the atlas cannot represent it (the caller then keeps the CPU rasterizer).
    /// Callers that hand off asynchronously defer publication and acknowledge only a successful upload.
    func compose(snapshot: Snapshot, damage: Set<Int>?, size: CGSize, scale: CGFloat, fontName: String, fontSize: CGFloat,
                 cell: CGSize, cjkFontName: String, appearance: RenderAppearance, deferPublication: Bool = false,
                 prevalidated geometry: TextGeometry? = nil, scroll: Int = 0) -> TextFrame? {
        var damage = damage
        guard TextEligibility.unsupportedFrame(snapshot, composition: "") == nil else {
            eligibleContentRows = nil; return nil
        }
        let cachedMetrics = layout.flatMap { $0.fontName == fontName && $0.fontSize == fontSize ? ($0.descent, $0.xHeight) : nil }
        let geometry = if let geometry { geometry } else {
            TextEligibility.geometry(size: size, scale: scale, cell: cell, fontName: fontName,
                                     fontSize: fontSize, cols: snapshot.cols, rows: snapshot.rows,
                                     descent: cachedMetrics?.0, xHeight: cachedMetrics?.1)
        }
        guard let geometry else { eligibleContentRows = nil; return nil }
        let wanted = Layout(width: geometry.width, height: geometry.height, scale: scale, fontName: fontName,
                            cjkFontName: cjkFontName, fontSize: fontSize, cell: cell, cols: snapshot.cols,
                            rows: snapshot.rows, descent: geometry.descent, xHeight: geometry.xHeight,
                            cascadeKey: GlyphFonts.cascadeKey(), phaseX: geometry.phaseX, phaseY: geometry.phaseY)
        let signature = Epoch(layout: wanted, appearance: appearance)
        let changesEpoch = epoch != signature
        let changesLayout = layout != wanted || base == nil || rows.count != snapshot.rows
        let changesGlyphs = base == nil || layout?.sharesGlyphs(with: wanted) != true
        let retrying = isSuspended && !changesEpoch
        if retrying {
            eligibleContentRows = nil
            suspendedFrames += 1
            guard suspendedFrames >= Self.suspensionRetryFrames else { return nil }
            suspendedFrames = 0
        }
        if changesEpoch || changesLayout || recoveryPending || retrying { damage = nil }
        // Validate with the candidate fonts before committing to a new atlas or rebuild budget.
        let fontSet = changesGlyphs ? Self.makeFonts(fontName: fontName, fontSize: fontSize, cjkFontName: cjkFontName) : nil
        let analysisAtlas = changesGlyphs ? GlyphAtlas() : atlas
        guard contentEligible(snapshot: snapshot, damage: damage, scroll: scroll,
                              faces: fontSet?.faces ?? faces, analysisAtlas: analysisAtlas) else { return nil }
        if changesEpoch { epoch = signature; rebuilds = 0 }
        // One probation rebuild allows the atlas to recover after the working set shrinks.
        if retrying { rebuilds = Self.maxRebuildsPerEpoch - 1 }
        isSuspended = false; suspendedFrames = 0
        var resetAtlas = resetPending
        if let fontSet {
            // A new font, size, scale or cell box invalidates every UV and every row.
            applyFonts(fontSet)
            layout = wanted
            atlas.reset()
            rows = Array(repeating: [], count: snapshot.rows)
            lastCursorRow = nil
            resetAtlas = true
            resetPending = true
        } else if changesLayout {
            // Only the window or the grid changed: every row moves, and every mask is still exact.
            layout = wanted
            rows = Array(repeating: [], count: snapshot.rows)
            lastCursorRow = nil
        }
        recoveryPending = true
        atlas.clearExhausted()
        var result = build(snapshot: snapshot, damage: damage, geometry: geometry, appearance: appearance,
                           resetAtlas: resetAtlas, scroll: scroll)
        if result == nil, atlas.exhausted {
            // The atlas filled: recreate it and re-encode everything, up to the per-epoch budget.
            guard rebuilds < Self.maxRebuildsPerEpoch else {
                // The probation interval counts from the moment of standing down, not from earlier refusals.
                isSuspended = true; suspendedFrames = 0; atlasEntries = atlas.count; colourTiles = atlas.colourCount; atlasResets = atlas.resets; return nil
            }
            rebuilds += 1
            atlas.reset()
            rows = Array(repeating: [], count: snapshot.rows)
            resetAtlas = true
            resetPending = true
            result = build(snapshot: snapshot, damage: nil, geometry: geometry, appearance: appearance, resetAtlas: true, scroll: 0)
        }
        guard let result else {
            // The attempt's entries and uploads are deliberately kept. `pending` only ever holds uploads for
            // entries that exist, `recoveryPending` forces a full re-encode that draws exactly what is cached,
            // and those coordinates were never written before, so a later frame republishing them is
            // idempotent. Resetting here instead would turn every repeated build failure — a cell whose `fg`
            // is not three bytes, say — into a cold CoreText re-rasterisation of the whole grid per frame.
            recoveryPending = true; atlasEntries = atlas.count; colourTiles = atlas.colourCount; atlasResets = atlas.resets; return nil
        }
        atlasEntries = atlas.count; colourTiles = atlas.colourCount; atlasResets = atlas.resets
        let frame = TextFrame(rows: snapshot.rows, dirtyRows: result.rows, content: result.content,
                              uploads: atlas.pending, colourUploads: atlas.colourPending,
                              usesColourPage: atlas.colourCount > 0, resetAtlas: resetAtlas)
        if !deferPublication { acknowledgePublication() }
        return frame
    }

    private func contentEligible(snapshot: Snapshot, damage: Set<Int>?, scroll: Int, faces: [CTFont], analysisAtlas: GlyphAtlas) -> Bool {
        func accepts(_ cell: Cell, _ text: String, _ colour: Bool) -> Bool {
            let style = UInt8((cell.bold ? 1 : 0) + (cell.italic ? 2 : 0))
            guard let face = faces[safe: Int(style)] else { return false }
            return colour
                ? analysisAtlas.canFitColour(style: style, text: text, face: face)
                : analysisAtlas.canFit(style: style, text: text, face: face)
        }
        eligibilityScannedRows = 0
        if scroll == 0, eligibleContentRows == snapshot.rows, let damage {
            for row in damage.sorted() where (0..<snapshot.rows).contains(row) {
                eligibilityScannedRows += 1
                if TextEligibility.firstUnsupported(in: snapshot.cells(in: row), accepts: accepts) != nil {
                    eligibleContentRows = nil
                    return false
                }
            }
        } else {
            eligibleContentRows = nil
            if let failure = TextEligibility.firstUnsupported(in: snapshot.cells[...], accepts: accepts) {
                eligibilityScannedRows = min(snapshot.rows, max(1, failure.row + 1))
                return false
            }
            eligibilityScannedRows = snapshot.rows
            eligibleContentRows = snapshot.rows
        }
        #if DEBUG
        // The release fast path relies on core damage. Check that contract against a full scan in tests.
        assert(TextEligibility.firstUnsupported(in: snapshot.cells[...], accepts: accepts) == nil)
        #endif
        return true
    }

    func acknowledgePublication() {
        atlas.clearPending()
        resetPending = false; recoveryPending = false
    }

    private struct FontSet { let base: CTFont, faces: [CTFont] }

    private static func makeFonts(fontName: String, fontSize: CGFloat, cjkFontName: String) -> FontSet {
        let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
        let languages = Locale.preferredLanguages
        let faces = [font,
                     CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .boldTrait, .boldTrait) ?? font,
                     CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .italicTrait, .italicTrait) ?? font,
                     CTFontCreateCopyWithSymbolicTraits(font, 0, nil, [.boldTrait, .italicTrait], [.boldTrait, .italicTrait]) ?? font]
            .map { GlyphFonts.cascadeFont(base: $0, cjkFontName: cjkFontName, languages: languages) }
        return FontSet(base: font, faces: faces)
    }

    private func applyFonts(_ fonts: FontSet) {
        base = fonts.base
        faces = fonts.faces
        atlas.resetAnalysis()
    }

    private func build(snapshot: Snapshot, damage: Set<Int>?, geometry: TextGeometry, appearance: RenderAppearance,
                       resetAtlas: Bool, scroll: Int) -> (rows: [Int], content: [[TextInstance]])? {
        translatedRowCount = 0; reencodedRowCount = 0
        if resetAtlas {
            // Pack the uniform full-cell shelves before shorter font masks; interleaving them strands shelf space.
            for cell in snapshot.cells where !cell.isPrintableASCII {
                let text = cell.text
                guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first,
                      scalar.value != 0x2800, CellGlyphs.handles(scalar) else { continue }
                guard atlas.entry(scalar: scalar, geometry: geometry) != nil else { return nil }
            }
        }
        if !resetAtlas, scroll > 0, scroll < snapshot.rows, damage != nil {
            let delta = CGFloat(scroll) * geometry.cell.height * geometry.scale
            // The baseline is floored after several floating-point operations. Integral
            // geometry alone does not prove that a translated row matches a fresh encode.
            // The integral delta also moves cell-fill tops by whole pixels, so fills blit exactly.
            let exact = delta.isFinite && delta > 0 && delta.rounded() == delta
                && (0..<snapshot.rows - scroll).allSatisfy { row in
                    geometry.deviceOriginY(row: row + scroll) - delta == geometry.deviceOriginY(row: row)
                }
            if exact {
                let shiftedCursorRow = lastCursorRow.flatMap { $0 >= scroll ? $0 - scroll : nil }
                var rebuild = damage ?? []
                rebuild.formUnion(snapshot.rows - scroll..<snapshot.rows)
                if let last = shiftedCursorRow { rebuild.insert(last) }
                if snapshot.cursor.visible { rebuild.insert(snapshot.cursor.row) }
                let ordered = rebuild.filter { (0..<snapshot.rows).contains($0) }.sorted()
                // Rows about to be re-encoded skip translation: their instances are replaced anyway.
                var translated = 0
                for row in 0..<snapshot.rows - scroll where !rebuild.contains(row) {
                    // Each source is read once; release it before editing so the row buffer moves without a CoW copy.
                    var moved = rows[row + scroll]
                    rows[row + scroll] = []
                    for index in moved.indices { moved[index].destY -= Float(delta) }
                    rows[row] = moved
                    translated += 1
                }
                for row in ordered {
                    let cells = snapshot.cells(in: row)
                    guard let instances = instances(row: row, cells: cells, geometry: geometry, appearance: appearance,
                                                    cursor: snapshot.cursor) else { return nil }
                    rows[row] = instances
                }
                lastCursorRow = snapshot.cursor.visible ? snapshot.cursor.row : nil
                translatedRowCount = translated; reencodedRowCount = ordered.count
                // Every destination row moved or was exposed, so every row needs an
                // upload even though only `ordered` rows were re-encoded.
                return (Array(0..<snapshot.rows), rows)
            }
        }
        var dirty: [Int]
        if resetAtlas || damage == nil || scroll != 0 {
            dirty = Array(0..<snapshot.rows)
        } else {
            var set = damage ?? []
            // The cursor is drawn over its row, so the row it left also repaints; a hidden cursor only clears.
            if let last = lastCursorRow { set.insert(last) }
            if snapshot.cursor.visible { set.insert(snapshot.cursor.row) }
            dirty = set.filter { (0..<snapshot.rows).contains($0) }.sorted()
        }
        lastCursorRow = snapshot.cursor.visible ? snapshot.cursor.row : nil
        var content: [[TextInstance]] = []
        content.reserveCapacity(dirty.count)
        for row in dirty {
            let cells = snapshot.cells(in: row)
            guard let instances = instances(row: row, cells: cells, geometry: geometry, appearance: appearance,
                                            cursor: snapshot.cursor) else { return nil }
            content.append(instances)
        }
        for (index, row) in dirty.enumerated() where row < rows.count { rows[row] = content[index] }
        reencodedRowCount = dirty.count
        return (dirty, content)
    }

    /// One row's quads in CPU draw order: cell fills, glyphs, then the cursor on top.
    private func instances(row: Int, cells: ArraySlice<Cell>, geometry: TextGeometry, appearance: RenderAppearance,
                           cursor: Cursor) -> [TextInstance]? {
        var instances: [TextInstance] = []
        instances.reserveCapacity(cells.count * 4 + 4)
        for cell in cells {
            let selected = cell.selected, search = cell.search
            guard selected || search || cell.bg != appearance.background else { continue }
            let color: (Float, Float, Float)
            if selected { color = deviceColor(appearance.selection) }
            else if cell.activeSearch { color = TextComposer.deviceRGB(0.62, 0.46, 0.12) }
            else if search { color = TextComposer.deviceRGB(0.40, 0.32, 0.10) }
            else { color = deviceColor(cell.bg) }
            let box = geometry.deviceBox(geometry.box(cell))
            instances.append(TextInstance(destX: Float(box.minX), destY: Float(box.minY),
                                          destW: Float(box.width), destH: Float(box.height),
                                          r: color.0, g: color.1, b: color.2))
        }
        // Only the glyph pass skips absorbed cells. Fills and decorations use the raw grid.
        var next = cells.startIndex
        while next < cells.endIndex {
            let index = next
            let cell = cells[index], text = cell.text
            next += 1
            if text.isEmpty || text == " " || text == "\u{2800}" { continue }
            if !cell.isPrintableASCII, text.unicodeScalars.count == 1,
               let scalar = text.unicodeScalars.first, CellGlyphs.handles(scalar) {
                guard let entry = atlas.entry(scalar: scalar, geometry: geometry) else { return nil }
                let box = geometry.deviceBox(geometry.box(cell)), tile = Float(GlyphAtlas.textureSize)
                let color = deviceColor(cell.fg)
                instances.append(TextInstance(destX: Float(box.minX), destY: Float(box.minY),
                                              destW: Float(box.width), destH: Float(box.height),
                                              u: entry.u, v: entry.v,
                                              uw: Float(entry.width) / tile, uh: Float(entry.height) / tile,
                                              r: color.0, g: color.1, b: color.2))
                continue
            }
            if !cell.isPrintableASCII, TextEligibility.isFitted(cell) {
                let style = UInt8((cell.bold ? 1 : 0) + (cell.italic ? 2 : 0)), fg = cell.fg
                guard let face = faces[safe: Int(style)],
                      let fitted = atlas.fittedEntry(style: style, text: text, columns: cell.wide ? 2 : 1,
                                                     fg: fg, face: face, geometry: geometry) else { return nil }
                if case .blank = fitted { continue }
                guard case .entry(let entry) = fitted else { return nil }
                let box = geometry.deviceBox(geometry.box(cell))
                let quadX = Float(box.minX) + Float(entry.dx), quadY = Float(box.minY) + Float(entry.dy)
                let quadW = Float(entry.width), quadH = Float(entry.height)
                let left = max(quadX, Float(box.minX)), top = max(quadY, Float(box.minY))
                let right = min(quadX + quadW, Float(box.maxX)), bottom = min(quadY + quadH, Float(box.maxY))
                guard right > left, bottom > top else { continue }
                let tile = Float(GlyphAtlas.textureSize), color = deviceColor(fg)
                instances.append(TextInstance(destX: left, destY: top, destW: right - left, destH: bottom - top,
                                              u: entry.u + (left - quadX) / tile, v: entry.v + (top - quadY) / tile,
                                              uw: (right - left) / tile, uh: (bottom - top) / tile,
                                              r: color.0, g: color.1, b: color.2))
                continue
            }
            // A colour cluster is one tile covering its whole cell box, so there is no crop to clamp. The
            // negative alpha selects the colour page in the shader and suppresses tinting: the tile already
            // carries premultiplied BGRA, and its foreground was baked in when it was rasterised.
            if !cell.isPrintableASCII {
                let glyph: String, columns: Int
                if TextEligibility.colourCluster(cell) {
                    glyph = text
                    columns = cell.wide ? 2 : 1
                } else {
                    guard let join = TextEligibility.joinedColour(in: cells, at: index) else { return nil }
                    glyph = join.text
                    columns = join.columns
                    next = join.next
                }
                let style = UInt8((cell.bold ? 1 : 0) + (cell.italic ? 2 : 0)), fg = cell.fg
                guard fg.count == 3, let face = faces[safe: Int(style)],
                      let entry = atlas.colourEntry(style: style, text: glyph, columns: columns,
                                                    fg: fg, face: face, geometry: geometry) else { return nil }
                var rect = geometry.box(cell)
                rect.size.width = geometry.cell.width * CGFloat(columns)
                let box = geometry.deviceBox(rect), tile = Float(GlyphAtlas.textureSize)
                instances.append(TextInstance(destX: Float(box.minX), destY: Float(box.minY),
                                              destW: Float(box.width), destH: Float(box.height),
                                              u: entry.u, v: entry.v,
                                              uw: Float(entry.width) / tile, uh: Float(entry.height) / tile,
                                              r: 0, g: 0, b: 0, a: -1))
                continue
            }
            let style = UInt8((cell.bold ? 1 : 0) + (cell.italic ? 2 : 0))
            let fg = cell.fg
            guard fg.count == 3, let face = faces[safe: Int(style)],
                  let entry = atlas.entry(style: style, text: text, fg: fg, face: face, geometry: geometry) else { return nil }
            // The rasteriser clips every glyph line to its cell box, so a glyph whose ink overflows (an
            // underscore below the baseline, a wide punctuation mark) must be clipped identically here.
            let origin = geometry.deviceOrigin(cell)
            let box = geometry.deviceBox(geometry.box(cell))
            let quadX = Float(origin.x) + Float(entry.dx), quadY = Float(origin.y) + Float(entry.dy)
            let quadW = Float(entry.width), quadH = Float(entry.height)
            let left = max(quadX, Float(box.minX)), top = max(quadY, Float(box.minY))
            let right = min(quadX + quadW, Float(box.maxX)), bottom = min(quadY + quadH, Float(box.maxY))
            guard right > left, bottom > top else { continue }
            let tile = Float(GlyphAtlas.textureSize)
            let color = deviceColor(fg)
            instances.append(TextInstance(destX: left, destY: top, destW: right - left, destH: bottom - top,
                                          u: entry.u + (left - quadX) / tile, v: entry.v + (top - quadY) / tile,
                                          uw: (right - left) / tile, uh: (bottom - top) / tile,
                                          r: color.0, g: color.1, b: color.2))
        }
        func decoration(_ kind: GlyphAtlas.Decoration, _ cell: Cell, colorBytes: CellColor) -> Bool {
            guard let entry = atlas.decorationEntry(kind, geometry: geometry), entry.width == 3 else { return false }
            let box = geometry.deviceBox(geometry.box(cell)), tile = Float(GlyphAtlas.textureSize), color = deviceColor(colorBytes)
            instances.append(TextInstance(destX: Float(box.minX), destY: Float(box.minY), destW: Float(box.width), destH: Float(box.height),
                                          u: entry.u + 1.25 / tile, v: entry.v, uw: 0.5 / tile, uh: Float(entry.height) / tile,
                                          r: color.0, g: color.1, b: color.2))
            return true
        }
        for cell in cells {
            if cell.underline, !decoration(.underline, cell, colorBytes: cell.ucolor ?? cell.fg) { return nil }
            if cell.strike == true, !decoration(.strike, cell, colorBytes: cell.fg) { return nil }
        }
        guard cursor.visible, cursor.row == row else { return instances }
        appendCursor(to: &instances, cursor: cursor, geometry: geometry, appearance: appearance)
        return instances
    }

    /// Cursor quads: the same rectangles the rasterizer fills or strokes, in device pixels.
    private func appendCursor(to instances: inout [TextInstance], cursor: Cursor, geometry: TextGeometry,
                              appearance: RenderAppearance) {
        let width = geometry.cell.width * geometry.scale, height = geometry.cell.height * geometry.scale
        let x = (GridRasterizer.margin + CGFloat(cursor.col) * geometry.cell.width) * geometry.scale
        let y = CGFloat(geometry.height) - (geometry.gridTop - CGFloat(cursor.row) * geometry.cell.height) * geometry.scale
        func fill(_ rect: CGRect, alpha: Float = 1) {
            let color = deviceColor(appearance.cursor)
            instances.append(TextInstance(destX: Float(rect.minX), destY: Float(rect.minY),
                                          destW: Float(rect.width), destH: Float(rect.height),
                                          r: color.0, g: color.1, b: color.2, a: alpha))
        }
        func px(_ originX: CGFloat, _ originY: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: (x + originX * geometry.scale).rounded(), y: (y + originY * geometry.scale).rounded(),
                   width: (w * geometry.scale).rounded(), height: (h * geometry.scale).rounded())
        }
        switch appearance.cursorStyle {
        case .outline:
            // `stroke(box.insetBy(0.5, 0.5))` at width 1 covers one device-pixel-thick band on each edge.
            fill(px(0, 0, geometry.cell.width, 1)); fill(px(0, geometry.cell.height - 1, geometry.cell.width, 1))
            fill(px(0, 0, 1, geometry.cell.height)); fill(px(geometry.cell.width - 1, 0, 1, geometry.cell.height))
        case .block: fill(CGRect(x: x, y: y, width: width, height: height), alpha: 0.55)
        case .bar: fill(px(0, 0, 2, geometry.cell.height))
        case .underline: fill(px(0, geometry.cell.height - 2, geometry.cell.width, 2))
        }
    }

    private func deviceColor<Bytes: RandomAccessCollection<UInt8>>(_ bytes: Bytes) -> (Float, Float, Float) where Bytes.Index == Int {
        guard bytes.count == 3 else { return (1, 1, 1) }
        let key = UInt32(bytes[0]) << 16 | UInt32(bytes[1]) << 8 | UInt32(bytes[2])
        if let cached = colors[key] { return cached }
        if colors.count >= Self.maxColors { colors.removeAll(keepingCapacity: true) }
        let made = TextComposer.deviceRGB(CGFloat(bytes[0]) / 255, CGFloat(bytes[1]) / 255, CGFloat(bytes[2]) / 255)
        colors[key] = made
        return made
    }
    /// Converts a colour exactly as the CPU bitmaps store it, so GPU fills match the software frame's bytes.
    static func deviceRGB(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> (Float, Float, Float) {
        deviceRGB(CGColor(red: red, green: green, blue: blue, alpha: 1))
    }
    static func deviceRGB(_ color: CGColor) -> (Float, Float, Float) {
        var pixel: [UInt8] = [0, 0, 0, 0]
        pixel.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.setFillColor(color); context?.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return (Float(pixel[2]) / 255, Float(pixel[1]) / 255, Float(pixel[0]) / 255)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
