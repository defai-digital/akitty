import AppKit
import Metal
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    private var graphicStart: String { "\u{1b}[4;1H\u{1b}_Ga=T,f=24,s=1,v=1,i=9,c=2,r=1,C=1,z=1,q=2;" }

    /// Stop a live shell in the middle of a terminal sequence. The second
    /// fragment comes from the original shell while no GUI owns the writer.
    private func contentFragments(_ id: UInt32, rgb: Data) throws -> (Data, Data) {
        let esc = "\u{1b}"
        let start = "\(esc)[?1049h\(esc)[2J\(esc)[HREADY-\(id)\(esc)[?25l"
        let style = "\(esc)[2;1H\(esc)[1;38;2;17;34;51;48;2;4;5;6m"
        let text = "界e\u{301}👩‍💻\(esc)[0mX"
        let graphic = graphicStart
        let payload = rgb.base64EncodedString()
        let link = "\(esc)]8;;https://example.org/\(id)\(esc)\\doc\(esc)]8;;\(esc)\\"
        let finish = "\(esc)[?2026h\(esc)[3;1H\(link)\(esc)[5;1HCOMMITTED-\(id)\(esc)[6;9H\(esc)[?2026l"
        let frame = Data((start + style + text + graphic + payload + esc + "\\" + finish).utf8)
        let cut: Int
        switch id {
        case 1: cut = (start + style).utf8.count + 1       // First byte of a wide character
        case 2: cut = (start + style).utf8.count - 3      // RGB parameter
        case 3: cut = (start + style + text + graphic).utf8.count + 2 // Partial image
        default: throw AkittyError.core("Unexpected test pane")
        }
        return (frame.prefix(cut), Data(frame.dropFirst(cut)))
    }

    @MainActor func testDetachedTabsFinishSplitUnicodeColorAndKittyUpdatesInTheirOriginalShells() async throws {
        try await checkDetachedContent(metal: false)
    }

    @MainActor func testMetalCompositesRestoredTabsAndReplacesOnlyOneImage() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        try await checkDetachedContent(metal: true)
    }

    @MainActor private func checkDetachedContent(metal: Bool) async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.last)
        let target = try XCTUnwrap(owner.workspace)
        let identity = try XCTUnwrap(owner.active?.session.workspacePane?.attachment.workspaceID)
        let root = URL(fileURLWithPath: try XCTUnwrap(env["AKITTY_WORKSPACE_DIR"]))
        let client = WorkspaceClient(helper: helper, environment: env)
        func shellPID(_ file: String) async throws -> Int {
            let url = root.appendingPathComponent(file)
            for _ in 0..<400 {
                if let text = try? String(contentsOf: url, encoding: .utf8), text.hasSuffix("\n"),
                   let pid = Int(text.dropLast()), pid > 1 { return pid }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw AkittyError.core("No shell identity in \(file)")
        }
        try await waitForLayout(owner, count: 1)
        for n in 2...3 {
            owner.perform(.newTab)
            try await waitForLayout(owner, count: n)
        }
        var colors: [UInt32: Data] = [:], gates: [FileHandle] = []
        let replacement = Data([219, 83, 17])
        let update = graphicStart + replacement.base64EncodedString() + "\u{1b}\\"
        defer { for gate in gates { try? gate.close() } }
        func octal(_ bytes: Data) -> String { bytes.map { String(format: "\\%03o", UInt32($0)) }.joined() }
        for pane in owner.panes {
            let view = pane.terminal
            let id = try XCTUnwrap(view.session.workspacePane?.id)
            // The image ID is deliberately identical in all three panes.
            let rgb = Data([UInt8(id * 50), 100, 230])
            colors[id] = rgb
            let (first, second) = try contentFragments(id, rgb: rgb)
            // Only shell builtins between fragments. Launching cat or sleep
            // here can insert job-control diagnostics inside the APC body.
            let path = root.appendingPathComponent("gate-\(id)").path
            guard mkfifo(path, 0o600) == 0 else { throw AkittyError.core("Cannot create output gate") }
            let fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw AkittyError.core("Cannot open output gate") }
            gates.append(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            let check = (id == 1 ? update : "") + "\u{1b}[5;1HRECHECKED-\(id)"
            let script = """
                printf '\(octal(first))'
                echo $$ > before-\(id)
                read -r gate < gate-\(id)
                printf '\(octal(second))'
                echo $$ > after-\(id)
                read -r line
                printf '\(octal(Data(check.utf8)))'
                echo $$ > updated-\(id)
                read -r line
                """
            try script.write(to: root.appendingPathComponent("show-\(id)"), atomically: true, encoding: .utf8)
            view.send("cd '\(root.path)' && . ./show-\(id)\r")
        }
        XCTAssertEqual(Set(colors.keys), [1, 2, 3])
        var pids: [UInt32: Int] = [:]
        for pane in owner.panes {
            let id = try XCTUnwrap(pane.terminal.session.workspacePane?.id)
            pids[id] = try await shellPID("before-\(id)")
            let screen = try await waitForScreen(pane.terminal) { $0.alternate && $0.lines.first?.hasPrefix("READY-\(id)") == true }
            XCTAssertFalse(screen.text.contains("COMMITTED"))
            XCTAssertTrue(screen.images?.isEmpty != false)
        }
        XCTAssertEqual(Set(pids.values).count, 3)
        func detach(_ window: TerminalWindow) async throws {
            window.window?.close()
            for _ in 0..<400 {
                if try await client.list(host: nil).first(where: { $0.workspace_id == identity })?.attached == false { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw AkittyError.core("Writer was still attached at the output gate")
        }
        try await detach(owner)
        for gate in gates { try gate.write(contentsOf: Data([10])) }
        for (id, expected) in pids {
            let observed = try await shellPID("after-\(id)")
            XCTAssertEqual(observed, expected)
        }
        let state = try await client.list(host: nil)
        XCTAssertEqual(state.first { $0.workspace_id == identity }?.attached, false)
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 3)
        XCTAssertEqual(restored.panes.count, 3)
        for pane in restored.panes {
            let view = pane.terminal
            let session = view.session
            let id = try XCTUnwrap(session.workspacePane?.id)
            let screen = try await waitForScreen(view) { $0.text.contains("COMMITTED-\(id)") }
            XCTAssertTrue(screen.alternate)
            XCTAssertFalse(screen.cursor.visible)
            XCTAssertEqual([screen.cursor.row, screen.cursor.col], [5, 8])
            XCTAssertFalse(screen.text.contains("\u{fffd}"))
            // The native grid retains wcwidth spacers. Both renderers
            // join the emoji without changing the following columns.
            let glyphs = screen.cells.filter { $0.row == 1 && $0.col < 7 }
            XCTAssertEqual(glyphs.map(\.text), ["界", "", "e\u{301}", "👩\u{200D}", "", "💻", ""])
            XCTAssertEqual(glyphs.map(\.col), Array(0...6))
            XCTAssertEqual(glyphs.map(\.wide), [true, false, false, true, false, true, false])
            XCTAssertTrue(glyphs.allSatisfy { $0.bold && $0.fg == [17, 34, 51] && $0.bg == [4, 5, 6] })
            let drawn = GlyphClusters.merge(screen.cells.filter { $0.row == 1 && $0.col < 8 }).filter { !$0.text.isEmpty }
            XCTAssertEqual(drawn.map(\.text), ["界", "e\u{301}", "👩‍💻", "X"])
            XCTAssertEqual(drawn.map(\.columns), [2, 1, 2, 1])
            XCTAssertEqual(drawn.map(\.cell.col), [0, 2, 3, 7])
            XCTAssertEqual(screen.links, ["https://example.org/\(id)"])
        }
        // Composite the view's actual cache even when an occluded window
        // has no drawable. Keep one offscreen presenter per attached pane.
        var presenters: [UInt32: MetalPresenter] = [:]
        var generations: [UInt32: UInt64] = [:]
        func checkFrames(_ window: TerminalWindow, marker: String, changedPane: UInt32? = nil) async throws {
            XCTAssertEqual(window.active?.session.workspacePane?.id, 3)
            XCTAssertEqual(window.panes.count, 3)
            XCTAssertEqual(Set(window.panes.compactMap { $0.terminal.session.workspacePane?.id }), Set(colors.keys))
            for pane in window.panes {
                let view = pane.terminal, session = view.session
                let id = try XCTUnwrap(session.workspacePane?.id)
                XCTAssertEqual(session.workspacePane?.attachment.workspaceID, identity)
                let screen = try await waitForScreen(view) { $0.text.contains("\(marker)-\(id)") }
                let placements = try XCTUnwrap(screen.images)
                XCTAssertEqual(placements.map(\.id), [9])
                let placement = try XCTUnwrap(placements.first, "Missing Kitty image in pane \(id)")
                XCTAssertEqual([placement.w, placement.h, placement.row, placement.col, placement.cols, placement.rows],
                               [1, 1, 3, 0, 2, 1])
                let generation = placement.gen
                if let old = generations.updateValue(generation, forKey: id) {
                    if id == changedPane { XCTAssertGreaterThan(generation, old) }
                    else { XCTAssertEqual(generation, old) }
                }
                let expected = try XCTUnwrap(colors[id]) + Data([255])
                let pixels = await Task.detached { session.imagePixels(9, width: 1, height: 1) }.value
                XCTAssertEqual(pixels, expected)
                XCTAssertEqual(view.imageEntries[9]?.generation, generation)
                if metal && presenters[id] == nil { presenters[id] = try MetalPresenter() }
                try checkComposite(screen, view: view, presenter: presenters[id], rgba: expected)
            }
        }
        try await checkFrames(restored, marker: "COMMITTED")
        // Only pane 1 replaces its image. Require a fresh screen from the
        // other two shells after the replacement, even when their tabs are idle.
        for id in UInt32(1)...3 {
            let pane = try XCTUnwrap(restored.panes.first { $0.terminal.session.workspacePane?.id == id })
            pane.terminal.send("\r")
            let updated = try await shellPID("updated-\(id)")
            XCTAssertEqual(updated, pids[id])
            _ = try await waitForScreen(pane.terminal) { $0.text.contains("RECHECKED-\(id)") }
        }
        colors[1] = replacement
        try await checkFrames(restored, marker: "RECHECKED", changedPane: 1)
        try await detach(restored)
        presenters.removeAll()
        let reopened = try await reattach(app, helper: helper, env: env, target: target)
        try await checkFrames(reopened, marker: "RECHECKED")
        let session = try XCTUnwrap(reopened.active).session
        let warning = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertNil(warning)
        let remaining = try await client.list(host: nil)
        XCTAssertTrue(remaining.isEmpty)
    }

    @MainActor private func checkComposite(_ screen: Snapshot, view: TerminalView, presenter: MetalPresenter?, rgba: Data) throws {
        let cell = CGSize(width: 8, height: 16), margin = GridRasterizer.margin
        let size = CGSize(width: CGFloat(screen.cols) * cell.width + margin * 2,
                          height: CGFloat(screen.rows) * cell.height + margin * 2)
        let bitmap = try GridRasterizer.make(snapshot: screen, size: size, scale: 1, fontName: "Menlo",
                                              fontSize: 13, cellSize: cell, composition: "", images: view.imageBitmaps)
        // Convert the opaque sRGB fixture independently of the image store.
        // The composites use device RGB and quantize to eight bits per channel.
        let bytes = rgba.map { CGFloat($0) / 255 }
        guard bytes.count == 4 else { throw AkittyError.core("Expected one RGBA pixel") }
        let source = CGColor(srgbRed: bytes[0], green: bytes[1], blue: bytes[2], alpha: 1)
        let rgb = try XCTUnwrap(source.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)?.components)
        guard rgb.count == 4 else { throw AkittyError.core("Missing device RGB components") }
        let expected = [rgb[2], rgb[1], rgb[0]].map { Int(($0 * 255).rounded()) }
        let y = Int(margin + 3.5 * cell.height)
        func check(_ pixels: UnsafeRawBufferPointer, stride: Int, path: String) throws {
            func sample(_ column: Int) throws -> [UInt8] {
                let x = Int(margin + (CGFloat(column) + 0.5) * cell.width)
                let offset = y * stride + x * 4
                guard x < bitmap.width, y < bitmap.height, offset + 4 <= pixels.count else {
                    throw AkittyError.core("Missing \(path) pixel at column \(column)")
                }
                return Array(pixels[offset..<(offset + 4)])
            }
            let background = try sample(5)
            for column in 0...1 {
                let pixel = try sample(column)
                let delta = zip(pixel, expected).map { abs(Int($0) - $1) }
                XCTAssertTrue(delta.allSatisfy { $0 <= 1 }, "\(path) column \(column) BGRA \(pixel), expected BGR \(expected)")
                XCTAssertEqual(pixel[3], 255, "\(path) opacity")
                XCTAssertNotEqual(pixel, background)
            }
            XCTAssertEqual(try sample(2), background, "\(path) background beside image")
        }
        let base = try XCTUnwrap(bitmap.data)
        try check(.init(start: base, count: bitmap.height * bitmap.bytesPerRow), stride: bitmap.bytesPerRow, path: "CPU")
        guard let presenter else { return }
        let layers = try GridRasterizer().renderLayers(snapshot: screen, damage: nil, size: size, scale: 1, fontName: "Menlo",
                                                      fontSize: 13, cellSize: cell, composition: "")
        let grid = GridGeometry(cols: screen.cols, rows: screen.rows, cell: cell, scale: 1)
        try presenter.updateLayers(background: layers.background, foreground: layers.foreground, damage: layers.damage,
                                   grid: grid, placements: screen.images ?? [], pixels: view.imageEntries)
        let gpu = try presenter.renderOffscreen(width: bitmap.width, height: bitmap.height)
        try gpu.withUnsafeBytes { try check($0, stride: bitmap.width * 4, path: "Metal") }
    }
}
