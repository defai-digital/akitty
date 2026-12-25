import AppKit
import MetalKit
import QuartzCore
import CoreText
import os

public struct RendererHealth {
    public private(set) var failure: String?
    public var usesSoftware: Bool { failure != nil }
    public mutating func fail(_ message: String) { if failure == nil { failure = message } }
}

/// Grid metrics in points plus the backing scale: the coordinate space shared by the rasterizer and the presenter.
struct GridGeometry: Equatable {
    let cols: Int, rows: Int
    let cell: CGSize
    let scale: CGFloat
    /// The grid rectangle in device pixels, top-left origin — exactly where the CPU path clips images.
    var rect: CGRect {
        CGRect(x: GridRasterizer.margin * scale, y: GridRasterizer.margin * scale,
               width: CGFloat(cols) * cell.width * scale, height: CGFloat(rows) * cell.height * scale)
    }
}

/// Per-draw uniform of the image pipeline: destination rect in NDC plus source rect in texture UV.
struct Quad {
    var destX: Float, destY: Float, destW: Float, destH: Float
    var srcU: Float, srcV: Float, srcW: Float, srcH: Float
}

/// How a pane draws the parts the core leaves to the host: the frame's clear colour and the cursor.
/// `background` must match the theme background sent to the core, which omits blank cells on it.
struct RenderAppearance: Equatable, Sendable {
    var background: [UInt8] = [8, 10, 13]
    var cursor: [UInt8] = [153, 204, 255]
    var cursorStyle: CursorStyle = .outline
    var selection: [UInt8] = [51, 79, 122]
    /// Uncommitted IME text, drawn by the host rather than the core.
    var foreground: [UInt8] = [0xda, 0xe2, 0xef]
    static let standard = RenderAppearance()
    var backgroundColor: CGColor { CGColor(red: CGFloat(background[0]) / 255, green: CGFloat(background[1]) / 255, blue: CGFloat(background[2]) / 255, alpha: 1) }
    var cursorColor: CGColor { CGColor(red: CGFloat(cursor[0]) / 255, green: CGFloat(cursor[1]) / 255, blue: CGFloat(cursor[2]) / 255, alpha: 1) }
}
enum CursorStyle: String, Codable, CaseIterable, Sendable {
    case outline, block, bar, underline
    var title: String {
        switch self { case .outline: "Outline block"; case .block: "Filled block"; case .bar: "Vertical bar"; case .underline: "Underline" }
    }
}

@MainActor final class MetalPresenter: NSObject, MTKViewDelegate {
    let view: MTKView
    private let device: MTLDevice
    /// Shared by every pane: a queue holds several MiB of its own, and Metal can submit the frames of panes that
    /// redraw together in one call.
    private let queue: MTLCommandQueue
    private static var sharedQueue: MTLCommandQueue?
    /// Metal's default of 64 unfinished frames was enough for one pane. A pane has at most three drawables, so this
    /// covers more than 80 busy panes before one has to wait for another's frame.
    private static let maxUnfinishedFrames = 256
    private static func commandQueue(for device: MTLDevice) -> MTLCommandQueue? {
        if let sharedQueue, sharedQueue.device === device { return sharedQueue }
        sharedQueue = device.makeCommandQueue(maxCommandBufferCount: maxUnfinishedFrames)
        return sharedQueue
    }
    private let pipeline: MTLRenderPipelineState
    private let imagePipeline: MTLRenderPipelineState
    /// Instanced fill/glyph/cursor pipeline for frames the glyph atlas covers.
    private let textPipeline: MTLRenderPipelineState
    private let nearest: MTLSamplerState?
    private let linear: MTLSamplerState?
    private(set) var texture: MTLTexture?
    private(set) var backgroundLayer: MTLTexture?
    private(set) var foregroundLayer: MTLTexture?
    /// What the next draw presents. Exactly one of the three paths owns the frame.
    private enum FrameMode { case none, single, layered, text }
    private var mode: FrameMode = .none
    /// Coverage atlas and the row-sliced instance buffer of the GPU text path.
    private var textAtlas: MTLTexture?
    /// Colour emoji tiles live on their own premultiplied BGRA page, allocated only once a frame needs it.
    private var textColourAtlas: MTLTexture?
    /// The instance buffer the next draw reads. Replaced, never rewritten, while a frame may still read it.
    private var textInstances: MTLBuffer?
    /// CPU mirror of `textInstances`, so a busy frame can publish a complete replacement buffer.
    private var textShadow: [TextInstance] = []
    /// Instance buffers a frame may still be reading, tagged with the last frame that might; reused in order.
    private var retiredTextBuffers: [(buffer: MTLBuffer, frame: UInt64)] = []
    private static let maxRetiredTextBuffers = 2
    /// Slots after each row's live prefix are blank in both the mirror and the draw buffer.
    private var textRowLengths: [Int] = []
    private var textRowCapacity = 0, textInstanceCount = 0
    /// Atlas pages dropped by a reset, tagged with the last frame that could still sample them. Both pages are
    /// a compile-time constant 2048x2048, and a live drag-resize resets the atlas every frame, so without reuse
    /// each such frame allocates 4 MiB plus, once the pane has shown an emoji, 16 MiB.
    private var retiredAtlases: [(texture: MTLTexture, frame: UInt64)] = []
    private static let maxRetiredAtlases = 4
    /// Bounded observations for tests and probes: atlas generations, upload paths and uploaded instance rows.
    private(set) var textAtlasGenerations = 0
    /// Real atlas texture allocations, as opposed to pages reused from the retired pool.
    private(set) var atlasPageAllocations = 0
    /// Retired pages still parked for reuse; observable so a test can prove completed ones are pruned.
    var retiredAtlasCount: Int { retiredAtlases.count }
    private(set) var textAtlasUploads = 0
    private(set) var textRowUploads = 0
    /// Frames whose rows could not be written in place because the GPU was busy, so a whole buffer was published.
    private(set) var textFullUploads = 0
    /// Identity of the draw buffer; a busy upload must change it rather than edit the one in flight.
    var textBufferIdentity: ObjectIdentifier? { textInstances.map(ObjectIdentifier.init) }
    /// Live instance buffers: the draw buffer plus the bounded retired pool.
    var textBufferCount: Int { (textInstances == nil ? 0 : 1) + retiredTextBuffers.count }
    /// Frames submitted and not yet completed; a test waits for this to reach zero before expecting in-place writes.
    var pendingFrameCount: Int { pending.count }
    /// One texture per placed image, re-uploaded only when the core reports a new generation.
    struct ImageBinding { let generation: UInt64; let texture: MTLTexture }
    private(set) var imageTextures: [UInt32: ImageBinding] = [:]
    /// Placements sorted by (z, snapshot order): the exact draw order of the CPU path.
    private(set) var placements: [ImagePlacement] = []
    private(set) var grid: GridGeometry?
    /// Whether frames composite the two text layers and the image textures, rather than the single bitmap.
    var layered: Bool { mode == .layered }
    /// Whether frames draw from the glyph atlas instead of a CPU bitmap.
    var textMode: Bool { mode == .text }
    /// Whether any GPU text resource (atlas texture or instance buffer) is currently retained.
    var hasTextResources: Bool { textAtlas != nil || textColourAtlas != nil || textInstances != nil }
    /// Whether the 16 MiB colour page is resident; observable so a test can prove it is allocated only for a
    /// pane that draws a colour tile and released with the rest.
    var hasColourAtlas: Bool { textColourAtlas != nil }
    var onFailure: ((String) -> Void)?
    var frameRevision: UInt64 = 0
    private var drawID: UInt64 = 0
    func startFrame(revision: UInt64) { frameRevision = revision }
    var onDrawStarted: (@MainActor @Sendable (UInt64, UInt64, Double) -> Void)?
    var onCommitted: (@MainActor @Sendable (UInt64, UInt64, Double) -> Void)?
    var onCompleted: (@MainActor @Sendable (UInt64, UInt64, Double) -> Void)?
    var onPresented: (@MainActor @Sendable (UInt64, UInt64, Double) -> Void)?
    var onUpload: ((Int, Bool, NativeUploadResource) -> Void)?
    init(forceFailure: Bool = false, forceShaderFailure: Bool = false) throws {
        guard !forceFailure, let device = MTLCreateSystemDefaultDevice(), let queue = Self.commandQueue(for: device) else { throw AkittyError.core("Metal device unavailable") }
        self.device = device
        self.queue = queue
        view = MTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.isPaused = true; view.enableSetNeedsDisplay = true
        view.clearColor = Self.clearColor(for: RenderAppearance.standard.backgroundColor)
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Out { float4 position [[position]]; float2 uv; };
        vertex Out vertex_main(uint id [[vertex_id]]) {
            float2 p[3] = {float2(-1,-1),float2(3,-1),float2(-1,3)};
            Out o; o.position=float4(p[id],0,1); o.uv=float2((p[id].x+1)*0.5,1-(p[id].y+1)*0.5); return o;
        }
        fragment float4 fragment_main(Out in [[stage_in]], texture2d<float> image [[texture(0)]]) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
            return image.sample(s,in.uv);
        }
        struct Quad { float4 dest; float4 source; };
        struct ImageOut { float4 position [[position]]; float2 uv; };
        vertex ImageOut image_vertex(uint id [[vertex_id]], constant Quad &quad [[buffer(0)]]) {
            float2 corners[4] = { quad.dest.xy, quad.dest.xy+float2(quad.dest.z,0), quad.dest.xy+float2(0,quad.dest.w), quad.dest.xy+quad.dest.zw };
            float2 uvs[4] = { quad.source.xy, quad.source.xy+float2(quad.source.z,0), quad.source.xy+float2(0,quad.source.w), quad.source.xy+quad.source.zw };
            ImageOut o; o.position=float4(corners[id],0,1); o.uv=uvs[id]; return o;
        }
        fragment float4 image_fragment(ImageOut in [[stage_in]], texture2d<float> image [[texture(0)]], sampler s [[sampler(0)]]) {
            return image.sample(s,in.uv);
        }
        struct TextInstance { float4 dest; float4 uv; float4 color; };
        // mode 0 samples the coverage atlas and tints it, 1 is a solid fill, 2 samples the colour page.
        struct TextOut { float4 position [[position]]; float2 uv; float4 color; [[flat]] float mode; };
        vertex TextOut text_vertex(uint id [[vertex_id]], uint iid [[instance_id]],
                                   constant TextInstance *items [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
            TextInstance item = items[iid];
            float2 corner = float2(float(id & 1u), float(id >> 1u));
            float2 px = item.dest.xy + corner * item.dest.zw;
            TextOut o;
            o.position = float4(px.x / size.x * 2.0 - 1.0, 1.0 - px.y / size.y * 2.0, 0.0, 1.0);
            o.uv = item.uv.xy + corner * item.uv.zw;
            // A negative alpha selects the colour page without growing the instance struct, and abs() turns
            // that sentinel back into the opaque alpha a tile wants: it already carries premultiplied BGRA, so
            // the instance colour must not tint it. Nothing else produces a negative alpha -- fills and cursors
            // are in [0, 1], and the translucent block cursor's 0.55 passes through abs() unchanged.
            float alpha = item.color.a;
            o.color = float4(item.color.rgb, abs(alpha));
            o.mode = alpha < 0.0 ? 2.0 : ((item.uv.z > 0.0 && item.uv.w > 0.0) ? 0.0 : 1.0);
            if (item.dest.z <= 0.0 || item.dest.w <= 0.0) { o.position = float4(2.0, 2.0, 2.0, 1.0); }
            return o;
        }
        fragment float4 text_fragment(TextOut in [[stage_in]], texture2d<float> atlas [[texture(0)]],
                                      texture2d<float> colour [[texture(1)]], sampler s [[sampler(0)]]) {
            if (in.mode > 1.5) {
                float4 tile = colour.sample(s, in.uv);
                return float4(tile.rgb * in.color.a, tile.a * in.color.a);
            }
            float mask = in.mode > 0.5 ? 1.0 : atlas.sample(s, in.uv).r;
            float alpha = in.color.a * mask;
            return float4(in.color.rgb * alpha, alpha);
        }
        """
        let shader = forceShaderFailure || ProcessInfo.processInfo.environment["AKITTY_FORCE_SHADER_ERROR"] == "1" ? "invalid shader" : source
        let library = try device.makeLibrary(source: shader, options: nil)
        func state(_ vertex: String, _ fragment: String, sourceFactor: MTLBlendFactor) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            // Layer bitmaps and image textures are both premultiplied.
            descriptor.colorAttachments[0].isBlendingEnabled = true
            descriptor.colorAttachments[0].sourceRGBBlendFactor = sourceFactor
            descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            descriptor.colorAttachments[0].sourceAlphaBlendFactor = sourceFactor
            descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        pipeline = try state("vertex_main", "fragment_main", sourceFactor: .one)
        textPipeline = try state("text_vertex", "text_fragment", sourceFactor: .one)
        // Image textures hold the device-RGB premultiplied pixels the CPU path would draw, so both pipelines blend alike.
        imagePipeline = try state("image_vertex", "image_fragment", sourceFactor: .one)
        func sampler(_ filter: MTLSamplerMinMagFilter) -> MTLSamplerState? {
            let descriptor = MTLSamplerDescriptor(); descriptor.minFilter = filter; descriptor.magFilter = filter
            descriptor.sAddressMode = .clampToEdge; descriptor.tAddressMode = .clampToEdge
            return device.makeSamplerState(descriptor: descriptor)
        }
        nearest = sampler(.nearest); linear = sampler(.linear)
        super.init()
        view.delegate = self
    }
    /// Commands submitted and not yet completed; the texture is only written in place when this is zero.
    private let pending = PendingCount()
    final class PendingCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        /// Frames submitted and completed so far. One queue completes in submission order, so every frame up to
        /// `completed` has finished sampling whatever textures it used.
        private var submittedFrames: UInt64 = 0, completedFrames: UInt64 = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        var submitted: UInt64 { lock.lock(); defer { lock.unlock() }; return submittedFrames }
        var completed: UInt64 { lock.lock(); defer { lock.unlock() }; return completedFrames }
        func add(_ delta: Int) {
            lock.lock(); value += delta
            if delta > 0 { submittedFrames += UInt64(delta) } else { completedFrames += UInt64(-delta) }
            lock.unlock()
        }
    }
    /// Textures replaced while a frame could still sample them, tagged with the last frame that might. Once that frame
    /// completes they are reused for the next same-sized allocation, so a busy GPU no longer costs one or two fresh
    /// window-sized textures per frame.
    private var retired: [(texture: MTLTexture, frame: UInt64)] = []
    private static let maxRetired = 4
    /// Window bitmap size of the last upload; a change makes every retired texture of the old size useless.
    private var layerSize: (width: Int, height: Int)?
    /// Frees retired textures whose size no longer matches the current drawable once no frame can sample them.
    private func pruneRetired() {
        guard let layerSize else { return }
        let completed = pending.completed
        retired.removeAll { $0.frame <= completed && ($0.texture.width != layerSize.width || $0.texture.height != layerSize.height) }
    }
    /// Remembers the drawable size: a live resize would otherwise keep `maxRetired` full-window textures alive.
    /// Pruned on every update, not only on a size change: a texture retired by a frame still on the GPU becomes
    /// freeable later, when steady output no longer resizes or retires anything.
    private func noteLayerSize(_ bitmap: CGContext) {
        if layerSize?.width != bitmap.width || layerSize?.height != bitmap.height { layerSize = (bitmap.width, bitmap.height) }
        pruneRetired()
    }
    private func retire(_ texture: MTLTexture) {
        pruneRetired()
        retired.append((texture, pending.submitted))
        if retired.count > Self.maxRetired { retired.removeFirst(retired.count - Self.maxRetired) }
    }
    private func makeTexture(width: Int, height: Int) throws -> MTLTexture {
        let completed = pending.completed
        if let index = retired.firstIndex(where: { $0.frame <= completed && $0.texture.width == width && $0.texture.height == height }) {
            return retired.remove(at: index).texture
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead; descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw AkittyError.core("Metal texture allocation failed") }
        return texture
    }
    /// `damage` is the range of bitmap pixel rows that changed since the last call (nil: all of them).
    func update(bitmap: CGContext, damage: Range<Int>? = nil) throws {
        // Leaving the layered path frees its layer and image textures.
        if mode == .layered { backgroundLayer = nil; foregroundLayer = nil; imageTextures = [:]; placements = []; retired = [] }
        if mode == .text { discardInstanceBuffers() }
        mode = .single
        noteLayerSize(bitmap)
        texture = try upload(into: texture, bitmap: bitmap, damage: damage)
        view.needsDisplay = true
    }
    /// The layered Metal frame: both text layers with their shared damage, images re-synced by generation.
    func updateLayers(background: CGContext, foreground: CGContext, damage: Range<Int>?, grid: GridGeometry, placements: [ImagePlacement], pixels: [UInt32: ImageStore.Entry]) throws {
        syncImages(placements: placements, pixels: pixels)
        noteLayerSize(background)
        self.grid = grid; self.placements = Self.ordered(placements)
        backgroundLayer = try upload(into: backgroundLayer, bitmap: background, damage: damage)
        foregroundLayer = try upload(into: foregroundLayer, bitmap: foreground, damage: damage)
        if mode == .text { discardInstanceBuffers() }
        mode = .layered; texture = nil
        view.needsDisplay = true
    }
    /// An image-only frame: the text layers are still valid, so only image textures and geometry move.
    func updateImages(placements: [ImagePlacement], pixels: [UInt32: ImageStore.Entry], grid: GridGeometry) throws {
        syncImages(placements: placements, pixels: pixels)
        self.grid = grid; self.placements = Self.ordered(placements)
        view.needsDisplay = true
    }
    /// The GPU text frame: only the rows the composer rebuilt are uploaded, and only masks new to the atlas
    /// are written into it. Rows are packed at a fixed stride so a row's instances stay at a stable offset.
    func updateText(_ frame: TextFrame, grid: GridGeometry) throws {
        if mode != .text {
            texture = nil; backgroundLayer = nil; foregroundLayer = nil; imageTextures = [:]; placements = []
            // Window-sized textures retired by the image path have no use here and would otherwise linger.
            retired = []
        }
        self.grid = grid; self.placements = []
        try syncText(frame, grid: grid)
        mode = .text
        view.needsDisplay = true
    }
    /// Instances a row may hold: one fill, glyph, underline and strike per column, plus four cursor bands.
    /// One definition, so the composer's worst case and the presenter's buffer size cannot drift apart.
    static func textRowCapacity(cols: Int) -> Int { max(8, cols * 4 + 4) }

    /// A buffer no frame can read yet: the CPU mirror is copied into it whole, so a busy GPU never sees a
    /// half-updated revision. Retired buffers are reused only after the frame that owned them completed.
    /// `cleared` is false only for a caller that overwrites every byte itself: clearing ~2 MB first is wasted
    /// main-thread memory traffic on each frame published while the GPU is busy.
    private func makeTextBuffer(length: Int, cleared: Bool = true) throws -> MTLBuffer {
        let completed = pending.completed
        if let index = retiredTextBuffers.firstIndex(where: { $0.frame <= completed && $0.buffer.length == length }) {
            let buffer = retiredTextBuffers.remove(at: index).buffer
            if cleared { memset(buffer.contents(), 0, length) }
            return buffer
        }
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw AkittyError.core("Metal text buffer allocation failed")
        }
        if cleared { memset(buffer.contents(), 0, length) }
        return buffer
    }
    private func retireText(_ buffer: MTLBuffer) {
        retiredTextBuffers.append((buffer, pending.submitted))
        if retiredTextBuffers.count > Self.maxRetiredTextBuffers {
            retiredTextBuffers.removeFirst(retiredTextBuffers.count - Self.maxRetiredTextBuffers)
        }
    }
    private func syncText(_ frame: TextFrame, grid: GridGeometry) throws {
        let capacity = Self.textRowCapacity(cols: grid.cols)
        let stride = MemoryLayout<TextInstance>.stride
        let length = max(1, frame.rows * capacity) * stride
        let needsBuffer = textInstances == nil || textRowLengths.count != frame.rows || textRowCapacity != capacity
            || textInstances?.length != length
        guard frame.dirtyRows.count == frame.content.count,
              frame.dirtyRows.allSatisfy({ (0..<frame.rows).contains($0) }) else {
            throw AkittyError.core("Invalid Metal text row")
        }
        guard frame.content.allSatisfy({ $0.count <= capacity }) else {
            throw AkittyError.core("Metal text row exceeds its instance capacity")
        }
        if needsBuffer {
            // A fresh buffer starts blank, so only a full frame can fill it. The composer re-encodes every row
            // whenever the grid or layout changes, which is the only time this can happen.
            guard frame.dirtyRows.elementsEqual(0..<frame.rows) else { throw AkittyError.core("Metal text frame is not a full repaint") }
        }
        if frame.resetAtlas || textAtlas == nil {
            // A reset reuses atlas coordinates, so a page must never be rewritten while an in-flight frame
            // samples it. With the GPU idle the current page is reused in place and nothing is allocated;
            // otherwise take a page no frame can still read, taking both *before* retiring either: a page
            // that has just finished being sampled must be found, not evicted by the pool's cap on the way
            // out. Only the page actually being replaced is retired.
            let coverage = pending.count == 0 && textAtlas != nil ? textAtlas : takeAtlas(.r8Unorm)
            let colour = frame.usesColourPage
                ? (pending.count == 0 && textColourAtlas != nil ? textColourAtlas : takeAtlas(.bgra8Unorm))
                : nil
            if coverage !== textAtlas { retireAtlas(textAtlas) }
            if colour !== textColourAtlas { retireAtlas(textColourAtlas) }
            textAtlas = coverage; textColourAtlas = colour
            // Both pages share one reset: a colour UV is as stale as a coverage UV after a rebuild. Dropping
            // the reference means an epoch with no colour tile never pays 16 MiB.
            textAtlasGenerations += 1
            guard coverage != nil, colour != nil || !frame.usesColourPage else {
                throw AkittyError.core("Metal text atlas allocation failed")
            }
        }
        // Driven by the frame rather than by what happens to be resident: a warm frame redraws cached tiles
        // and carries no uploads at all, so the uploads cannot be what decides this.
        if frame.usesColourPage, textColourAtlas == nil {
            guard let colour = takeAtlas(.bgra8Unorm) else { throw AkittyError.core("Metal colour atlas allocation failed") }
            textColourAtlas = colour
        }
        // A page nothing can still sample is dead weight, so prune once every take is done: the pool exists
        // to absorb one reset burst, not to keep a colour page alive after its last tile has gone.
        pruneRetiredAtlases()
        // New masks only ever take atlas coordinates that were never written before, so appending cannot
        // disturb a texture a frame in flight is sampling.
        for upload in frame.uploads {
            textAtlas?.replace(region: MTLRegionMake2D(upload.x, upload.y, upload.width, upload.height), mipmapLevel: 0,
                               withBytes: upload.coverage, bytesPerRow: upload.width)
            textAtlasUploads += 1
            onUpload?(upload.coverage.count, false, .atlasMask)
        }
        if !frame.colourUploads.isEmpty {
            for upload in frame.colourUploads {
                textColourAtlas?.replace(region: MTLRegionMake2D(upload.x, upload.y, upload.width, upload.height),
                                         mipmapLevel: 0, withBytes: upload.pixels, bytesPerRow: upload.width * 4)
                textAtlasUploads += 1
                onUpload?(upload.pixels.count, false, .colourTile)
            }
        }
        let idle = pending.count == 0
        let buffer: MTLBuffer
        if idle, !needsBuffer, let current = textInstances {
            buffer = current
        } else {
            // A busy frame gets a complete copy below. A fresh idle buffer starts blank.
            buffer = try makeTextBuffer(length: length, cleared: idle)
        }
        if needsBuffer {
            textRowLengths = Array(repeating: 0, count: frame.rows)
            textRowCapacity = capacity; textInstanceCount = frame.rows * capacity
            textShadow = Array(repeating: .zero, count: max(1, textInstanceCount))
        }
        let base = buffer.contents()
        var uploadedBytes = 0
        for (row, items) in zip(frame.dirtyRows, frame.content) {
            let offset = row * capacity
            let previous = textRowLengths[row]
            textShadow.replaceSubrange(offset..<(offset + items.count), with: items)
            // Clear quads left by a longer row. The remaining padding was already blank.
            if previous > items.count {
                for slot in items.count..<previous { textShadow[offset + slot] = .zero }
            }
            textRowLengths[row] = items.count
            if idle {
                let bytes = max(previous, items.count) * stride
                let start = offset * stride
                _ = textShadow.withUnsafeBytes { memcpy(base + start, $0.baseAddress! + start, bytes) }
                uploadedBytes += bytes
                textRowUploads += 1
            }
        }
        if !idle {
            _ = textShadow.withUnsafeBytes { memcpy(base, $0.baseAddress!, length) }
            if !needsBuffer, let current = textInstances { retireText(current) }
            textFullUploads += 1
        }
        textInstances = buffer
        if !idle || needsBuffer { onUpload?(length, true, .textRows) }
        else if !frame.dirtyRows.isEmpty { onUpload?(uploadedBytes, false, .textRows) }
    }
    /// A single R8 texture holds every mask, so the GPU never allocates a texture per glyph or per cell.
    /// Retires one page, keeping at most `maxRetiredAtlases` of them. The bound counts both formats
    /// together, so the worst pooled retention is 4 x 16 MiB when all four are colour pages. An evicted page
    /// that is still sampled is only lost as a reuse candidate; its command buffer retains its own reference.
    private func retireAtlas(_ texture: MTLTexture?) {
        guard let texture else { return }
        retiredAtlases.append((texture, pending.submitted))
        if retiredAtlases.count > Self.maxRetiredAtlases {
            retiredAtlases.removeFirst(retiredAtlases.count - Self.maxRetiredAtlases)
        }
    }
    /// A page no in-flight frame can still sample, reused whenever one exists, freshly allocated otherwise.
    /// Reuse is only safe under that condition: a reset reuses atlas coordinates, so a page the GPU is still
    /// reading could otherwise be overwritten with a different glyph.
    private func takeAtlas(_ pixelFormat: MTLPixelFormat) -> MTLTexture? {
        let completed = pending.completed
        if let index = retiredAtlases.firstIndex(where: { $0.frame <= completed && $0.texture.pixelFormat == pixelFormat }) {
            return retiredAtlases.remove(at: index).texture
        }
        let texture = pixelFormat == .r8Unorm ? Self.makeAtlasTexture(device: device) : Self.makeColourAtlasTexture(device: device)
        if texture != nil { atlasPageAllocations += 1 }
        return texture
    }
    /// Frees retired pages that no in-flight frame can still sample. Called once all takes for a frame are
    /// done, so pruning cannot evict a page this frame was about to reuse.
    private func pruneRetiredAtlases() {
        let completed = pending.completed
        retiredAtlases.removeAll { $0.frame <= completed }
    }
    static func makeAtlasTexture(device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: GlyphAtlas.textureSize,
                                                                  height: GlyphAtlas.textureSize, mipmapped: false)
        descriptor.usage = .shaderRead; descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }
    /// The colour page: 16 MiB of premultiplied BGRA, the byte order `rasterizeColour` already produces.
    static func makeColourAtlasTexture(device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: GlyphAtlas.textureSize,
                                                                  height: GlyphAtlas.textureSize, mipmapped: false)
        descriptor.usage = .shaderRead; descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }
    /// Test hook: commits a frame that blocks on a shared event and registers it exactly as `draw(in:)` does, so a
    /// test can hold a real frame in flight until `release` and prove the next upload never rewrites the instance
    /// buffer it may still read.
    func holdFrameInFlight() throws -> (command: MTLCommandBuffer, release: () -> Void) {
        guard let event = device.makeSharedEvent(), let command = queue.makeCommandBuffer() else {
            throw AkittyError.core("Metal command allocation failed")
        }
        command.encodeWaitForEvent(event, value: 1)
        pending.add(1)
        let pending = self.pending
        command.addCompletedHandler { _ in pending.add(-1) }
        command.commit()
        return (command, { event.signaledValue = 1 })
    }
    /// Drops the instance buffers when another path takes over. The atlas deliberately survives: the composer
    /// keeps its mask cache across such frames, so discarding the texture would leave later frames sampling empty
    /// texels. It lives and dies with that cache — only `releaseTextures`, paired with `TextComposer.releaseFrames`,
    /// drops it. In-flight command buffers retain whatever they still read, so dropping our references is safe.
    private func discardInstanceBuffers() {
        pruneRetiredAtlases()
        textInstances = nil; textShadow = []; retiredTextBuffers = []
        textInstanceCount = 0; textRowLengths = []; textRowCapacity = 0
    }
    /// Frees every texture while the pane is out of the window. A command buffer still in flight retains the textures it
    /// samples, so dropping our references is safe; the next `update`/`updateLayers` uploads a fresh full frame.
    func releaseTextures() {
        texture = nil; backgroundLayer = nil; foregroundLayer = nil; imageTextures = [:]; placements = []; retired = []
        textAtlas = nil; textColourAtlas = nil; textInstances = nil; textShadow = []; retiredTextBuffers = []
        // Leaving the window frees the pixels rather than parking them for reuse.
        retiredAtlases = []
        textInstanceCount = 0; textRowLengths = []; textRowCapacity = 0
        layerSize = nil; mode = .none; view.needsDisplay = true
    }
    /// Kitty z-index ties keep snapshot order, so sort with the original offset as the tie-break.
    nonisolated static func ordered(_ placements: [ImagePlacement]) -> [ImagePlacement] {
        placements.enumerated().sorted { ($0.element.z, $0.offset) < ($1.element.z, $1.offset) }.map(\.element)
    }
    /// Update the existing bitmap texture when no submitted frame can still sample it.
    private func upload(into current: MTLTexture?, bitmap: CGContext, damage: Range<Int>?) throws -> MTLTexture {
        guard let data = bitmap.data else { throw AkittyError.core("Render bitmap unavailable") }
        if let current, current.width == bitmap.width, current.height == bitmap.height, pending.count == 0 {
            let damage = damage ?? 0..<bitmap.height
            if !damage.isEmpty {
                current.replace(region: MTLRegionMake2D(0, damage.lowerBound, bitmap.width, damage.count), mipmapLevel: 0,
                                withBytes: data + damage.lowerBound * bitmap.bytesPerRow, bytesPerRow: bitmap.bytesPerRow)
            }
            onUpload?(damage.count * bitmap.width * 4, false, .bitmap)
            return current
        }
        // A frame still owns the current texture (or the size changed): give this one a free, fully uploaded texture.
        let next = try makeTexture(width: bitmap.width, height: bitmap.height)
        if let current { retire(current) }
        next.replace(region: MTLRegionMake2D(0, 0, bitmap.width, bitmap.height), mipmapLevel: 0, withBytes: data, bytesPerRow: bitmap.bytesPerRow)
        onUpload?(bitmap.width * bitmap.height * 4, true, .bitmap)
        return next
    }
    /// The theme background; layered frames clear to it, so it must match what the CPU bitmaps fill.
    var clearColor = MetalPresenter.clearColor(for: RenderAppearance.standard.backgroundColor) { didSet { view.clearColor = clearColor } }
    /// A colour as the CPU bitmaps store it (device RGB), so layered frames clear to the same bytes.
    static func clearColor(for color: CGColor) -> MTLClearColor {
        var pixel: [UInt8] = [0, 0, 0, 0]
        pixel.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.setFillColor(color); context?.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return MTLClearColor(red: Double(pixel[2]) / 255, green: Double(pixel[1]) / 255, blue: Double(pixel[0]) / 255, alpha: 1)
    }
    /// Largest 2D texture side Metal supports on every Mac AkiTTY runs on; a bigger image cannot be uploaded.
    static let maxTextureSide = 16384
    /// Kitty accepts images up to 8 Mi pixels, so one may be wider or taller than the texture side. Such an image
    /// is skipped; throwing here would fail the frame and drop the whole pane to software rendering.
    nonisolated static func imageFits(width: Int, height: Int, limit: Int) -> Bool {
        width > 0 && height > 0 && width <= limit && height <= limit
    }
    /// Uploads image textures whose generation changed and drops the ones no longer placed.
    private func syncImages(placements: [ImagePlacement], pixels: [UInt32: ImageStore.Entry]) {
        let limit = Self.maxTextureSide
        var wanted: Set<UInt32> = []
        for placement in placements {
            wanted.insert(placement.id)
            if let binding = imageTextures[placement.id], binding.generation == placement.gen { continue }
            // Pixels not yet fetched for this generation leave the previous texture up rather than a gap.
            guard let entry = pixels[placement.id], entry.generation == placement.gen else { continue }
            // One image that cannot be textured is skipped, never a reason to fail the whole pane. It is checked
            // before the pixel conversion, which would otherwise rerun for the skipped image on every frame.
            guard Self.imageFits(width: entry.width, height: entry.height, limit: limit) else { imageTextures[placement.id] = nil; continue }
            guard let bgra = entry.device ?? ImageStore.devicePixels(entry.rgba, width: entry.width, height: entry.height) else { continue }
            let region = MTLRegionMake2D(0, 0, entry.width, entry.height)
            // Rewrite in place only while no submitted frame can still be sampling the texture.
            if let binding = imageTextures[placement.id], binding.texture.width == entry.width, binding.texture.height == entry.height, pending.count == 0 {
                bgra.withUnsafeBytes { binding.texture.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: entry.width * 4) }
                imageTextures[placement.id] = ImageBinding(generation: placement.gen, texture: binding.texture)
                onUpload?(entry.width * entry.height * 4, false, .imageTexture)
                continue
            }
            guard let texture = try? makeTexture(width: entry.width, height: entry.height) else { imageTextures[placement.id] = nil; continue }
            if let old = imageTextures[placement.id]?.texture { retire(old) }
            bgra.withUnsafeBytes { texture.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: entry.width * 4) }
            imageTextures[placement.id] = ImageBinding(generation: placement.gen, texture: texture)
            onUpload?(entry.width * entry.height * 4, true, .imageTexture)
        }
        imageTextures = imageTextures.filter { wanted.contains($0.key) }
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard mode != .none else { return }
        let revision = frameRevision
        // Occluded windows legitimately have no drawable; no frame was submitted.
        guard let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor else { return }
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { onFailure?("Metal command allocation failed"); return }
        drawID &+= 1
        let frame = drawID
        onDrawStarted?(revision, frame, CACurrentMediaTime())
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = clearColor
        encode(encoder, width: drawable.texture.width, height: drawable.texture.height)
        encoder.endEncoding()
        pending.add(1)
        let pending = self.pending, onCompleted = self.onCompleted
        command.addCompletedHandler { [weak self] completed in
            pending.add(-1)
            if completed.status == .completed, let onCompleted {
                let time = CACurrentMediaTime()
                DispatchQueue.main.async { onCompleted(revision, frame, time) }
            }
            if completed.status == .error {
                let message = completed.error?.localizedDescription ?? "GPU command failed"
                DispatchQueue.main.async { self?.onFailure?(message) }
            }
        }
        if let onPresented {
            drawable.addPresentedHandler { displayed in
                let time = displayed.presentedTime
                DispatchQueue.main.async { onPresented(revision, frame, time) }
            }
        }
        let commitTime = CACurrentMediaTime()
        command.present(drawable); command.commit()
        onCommitted?(revision, frame, commitTime)
    }
    private func encode(_ encoder: MTLRenderCommandEncoder, width: Int, height: Int) {
        switch mode {
        case .text: encodeText(encoder, width: width, height: height)
        case .layered: encodeLayers(encoder, width: width, height: height)
        case .single:
            // Pre-layer composite frames (also used by tests).
            if let texture {
                encoder.setRenderPipelineState(pipeline); encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
        case .none: break
        }
    }
    /// The GPU text frame: one instanced draw over every row's fixed slot range. Unused slots are degenerate
    /// and cover no pixels, so a row that shrank needs no second draw call.
    private func encodeText(_ encoder: MTLRenderCommandEncoder, width: Int, height: Int) {
        guard let textAtlas, let textInstances, textInstanceCount > 0 else { return }
        scissor(to: grid?.rect, width: width, height: height, encoder: encoder)
        encoder.setRenderPipelineState(textPipeline)
        encoder.setVertexBuffer(textInstances, offset: 0, index: 0)
        var size = SIMD2<Float>(Float(width), Float(height))
        encoder.setVertexBytes(&size, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
        encoder.setFragmentTexture(textAtlas, index: 0)
        // The fragment shader always has a texture bound at index 1. A frame that draws a colour tile always
        // has the page (syncText allocates it from `usesColourPage`), so the coverage page is bound only where
        // no instance can select it -- it keeps the binding non-nil without allocating 16 MiB.
        encoder.setFragmentTexture(textColourAtlas ?? textAtlas, index: 1)
        encoder.setFragmentSamplerState(nearest, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: textInstanceCount)
    }
    /// The layered frame: clear to the default background, then z bands around the two text layers,
    /// everything after the first band clipped to the grid area in drawable pixels.
    private func encodeLayers(_ encoder: MTLRenderCommandEncoder, width: Int, height: Int) {
        scissor(to: grid?.rect, width: width, height: height, encoder: encoder)
        drawImages(where: { $0.z < GridRasterizer.underlayZ }, encoder: encoder, width: width, height: height)
        drawLayer(backgroundLayer, encoder: encoder)
        drawImages(where: { GridRasterizer.underlayZ <= $0.z && $0.z < 0 }, encoder: encoder, width: width, height: height)
        drawLayer(foregroundLayer, encoder: encoder)
        drawImages(where: { $0.z >= 0 }, encoder: encoder, width: width, height: height)
    }
    private func scissor(to rect: CGRect?, width: Int, height: Int, encoder: MTLRenderCommandEncoder) {
        guard let rect else { return }
        // Clamp to the attachment: Metal validation aborts on a scissor that reaches outside it.
        let x = max(0, Int(rect.minX)), y = max(0, Int(rect.minY))
        let w = min(width - x, Int(ceil(rect.maxX)) - x), h = min(height - y, Int(ceil(rect.maxY)) - y)
        if w > 0, h > 0 { encoder.setScissorRect(MTLScissorRect(x: x, y: y, width: w, height: h)) }
    }
    private func drawLayer(_ texture: MTLTexture?, encoder: MTLRenderCommandEncoder) {
        guard let texture else { return }
        encoder.setRenderPipelineState(pipeline); encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
    private func drawImages(where include: (ImagePlacement) -> Bool, encoder: MTLRenderCommandEncoder, width: Int, height: Int) {
        for placement in placements where include(placement) { drawImage(placement, encoder: encoder, width: width, height: height) }
    }
    /// One textured quad. The destination mirrors the CPU geometry exactly: device pixels, y downwards,
    /// ox/oy and dw/dh already in device pixels, points converted as px = point * scale.
    private func drawImage(_ placement: ImagePlacement, encoder: MTLRenderCommandEncoder, width: Int, height: Int) {
        guard let grid, let binding = imageTextures[placement.id] else { return }
        let source = placement.sourceRect
        guard source.width > 0, source.height > 0 else { return }
        let texture = binding.texture, scale = grid.scale
        let ox = CGFloat(placement.ox ?? 0), oy = CGFloat(placement.oy ?? 0)
        let x = (GridRasterizer.margin + CGFloat(placement.col) * grid.cell.width) * scale + ox
        let y = (GridRasterizer.margin + CGFloat(placement.row) * grid.cell.height) * scale + oy
        let boundW = CGFloat(placement.cols) * grid.cell.width * scale - ox, boundH = CGFloat(placement.rows) * grid.cell.height * scale - oy
        let w = placement.dw.map { CGFloat($0) } ?? boundW, h = placement.dh.map { CGFloat($0) } ?? boundH
        guard w > 0, h > 0 else { return }
        var quad = Quad(destX: Float(x / CGFloat(width) * 2 - 1), destY: Float(1 - y / CGFloat(height) * 2),
                        destW: Float(w / CGFloat(width) * 2), destH: Float(-h / CGFloat(height) * 2),
                        srcU: Float(source.minX / CGFloat(texture.width)), srcV: Float(source.minY / CGFloat(texture.height)),
                        srcW: Float(source.width / CGFloat(texture.width)), srcH: Float(source.height / CGFloat(texture.height)))
        encoder.setRenderPipelineState(imagePipeline); encoder.setFragmentTexture(texture, index: 0)
        // 1:1 images stay exact; everything else is resampled smoothly, like the CPU path's interpolation choice.
        let exact = Int(w.rounded()) == Int(source.width) && Int(h.rounded()) == Int(source.height)
        encoder.setFragmentSamplerState(exact ? nearest : linear, index: 0)
        encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }
    /// Renders the current layered frame into an offscreen texture and reads the BGRA bytes back; for equivalence tests.
    func renderOffscreen(width: Int, height: Int) throws -> Data {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]; descriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: descriptor), let command = queue.makeCommandBuffer() else { throw AkittyError.core("Metal offscreen allocation failed") }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clearColor
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw AkittyError.core("Metal command allocation failed") }
        encode(encoder, width: width, height: height)
        encoder.endEncoding()
        command.commit(); command.waitUntilCompleted()
        if command.status == .error { throw AkittyError.core(command.error?.localizedDescription ?? "GPU command failed") }
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            target.getBytes(raw.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return bytes
    }
}

/// Decoded Kitty graphics images, refreshed from the core when a placement's generation changes.
final class ImageStore: @unchecked Sendable {
    /// One image's pixels. The store keeps a single copy: `device` (premultiplied device-RGB BGRA, what both the
    /// Metal textures and the software layer bitmaps use) when conversion succeeds, leaving `rgba` empty; otherwise
    /// the core's straight-alpha RGBA. Keeping both, plus a CGImage, held each image three to four times over.
    struct Entry { let generation: UInt64; let width: Int; let height: Int; let rgba: Data; var image: CGImage? = nil; var device: Data? = nil }
    private let lock = NSLock()
    private var table: [UInt32: Entry] = [:]
    /// A copy of the raw pixels; the Metal path wraps these in textures and never needs a CGImage.
    var entries: [UInt32: Entry] { lock.lock(); defer { lock.unlock() }; return table }
    /// CGImages for the software path, created on first use and cached until the generation changes.
    var images: [UInt32: CGImage] {
        lock.lock(); defer { lock.unlock() }
        var result: [UInt32: CGImage] = [:]
        for (id, entry) in table {
            if let image = entry.image { result[id] = image; continue }
            let made = entry.device.flatMap { Self.makeDeviceImage($0, width: entry.width, height: entry.height) }
                ?? Self.makeImage(entry.rgba, width: entry.width, height: entry.height)
            guard let image = made else { continue }
            table[id]?.image = image; result[id] = image
        }
        return result
    }
    func sync(_ placements: [ImagePlacement], session: TerminalSession) {
        var wanted: [UInt32: ImagePlacement] = [:]
        for placement in placements { wanted[placement.id] = placement }
        for (id, placement) in wanted {
            lock.lock(); let current = table[id]?.generation; lock.unlock()
            guard current != placement.gen,
                  let pixels = session.imagePixels(id, width: placement.w, height: placement.h) else { continue }
            // Converted here, off the main thread, so the Metal path only uploads. The raw copy is dropped once converted.
            let device = Self.devicePixels(pixels, width: placement.w, height: placement.h)
            lock.lock()
            table[id] = Entry(generation: placement.gen, width: placement.w, height: placement.h, rgba: device == nil ? pixels : Data(), device: device)
            lock.unlock()
        }
        lock.lock(); table = table.filter { wanted[$0.key] != nil }; lock.unlock()
    }
    /// The pixels as the CPU path composites them: drawn into a device-RGB premultiplied BGRA bitmap, the format of the
    /// layer bitmaps, so a Metal texture made from them matches the software frame.
    static func devicePixels(_ rgba: Data, width: Int, height: Int) -> Data? {
        guard width > 0, height > 0, rgba.count >= width * height * 4, let image = makeImage(rgba, width: width, height: height) else { return nil }
        var out = Data(count: width * height * 4)
        let drawn: Bool = out.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? out : nil
    }
    /// A CGImage over pixels already in the layer bitmaps' format (see `devicePixels`), so drawing it needs no conversion.
    static func makeDeviceImage(_ pixels: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, pixels.count >= width * height * 4, let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
    static func makeImage(_ pixels: Data, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Rasterizes snapshots into a bitmap. An instance keeps its bitmap, fonts and glyph cache between frames so a frame
/// that only changed a few rows repaints just those rows. Use one instance from one queue; `make` is the stateless form.
final class GridRasterizer: @unchecked Sendable {
    struct Frame {
        let context: CGContext
        /// Bitmap pixel rows (top-down, as stored) that changed since the previous frame, or nil when everything may have.
        let damage: Range<Int>?
        /// Upward bitmap shift in grid rows; zero means the ordinary repaint path.
        var scrolledRows = 0
    }
    /// The layered Metal frame: same damage tracking, but the text is split into two transparent bitmaps.
    struct LayeredFrame {
        let background: CGContext
        let foreground: CGContext
        let damage: Range<Int>?
    }
    private struct Layout: Equatable {
        var width: Int, height: Int, scale: CGFloat, fontName: String, cjkFontName: String, fontSize: CGFloat, cell: CGSize, cols: Int, rows: Int
        var appearance: RenderAppearance
        /// Resolved CJK cascade preference; see `GlyphFonts.cascadeKey`. The text composer keys on the same
        /// value so a runtime language change rebuilds both font caches on the same frame.
        var cascadeKey: String
    }
    /// Lines take their colour from the context at draw time, so the key is colour-free: truecolor gradient output
    /// (one colour per cell) reuses one entry per character instead of flushing the whole cache every few frames.
    /// Hashed and compared by UTF-8 code unit rather than by `String`: Swift string equality is canonical,
    /// so a CJK compatibility ideograph (U+FA10) would otherwise collide with its unified form (U+585A) and
    /// draw the wrong glyph. The atlas keys its fitted masks by scalar for the same reason. UTF-8 is a Swift
    /// string's native encoding, so this iterates without transcoding.
    private struct GlyphKey: Hashable {
        var style: UInt8, text: String
        func hash(into hasher: inout Hasher) {
            hasher.combine(style)
            for unit in text.utf8 { hasher.combine(unit) }
        }
        static func == (left: Self, right: Self) -> Bool {
            left.style == right.style && left.text.utf8.elementsEqual(right.text.utf8)
        }
    }
    static let margin: CGFloat = 8
    private static let colorFromContext = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)
    private static let maxGlyphs = 8192
    /// Truecolor output can name any of 16.7M colours, so the colour cache is capped like the glyph cache.
    static let maxColors = 4096
    /// Kitty's lowest z layer: images below this draw under non-default cell backgrounds.
    static let underlayZ = -1_073_741_824
    /// The built-in default background; a theme replaces it per frame through `RenderAppearance`.
    static let defaultBackground: [UInt8] = RenderAppearance.standard.background

    private var context: CGContext?
    private var layout: Layout?
    private var base: CTFont?
    private var faces: [CTFont] = []
    /// What the faces and every cached line depend on. A line is shaped by its font alone, so a new window
    /// size, grid, scale or theme keeps them, as does a frame rendered without `reuse`.
    private struct FontKey: Equatable { let fontName: String, cjkFontName: String, fontSize: CGFloat, cascadeKey: String }
    private var fontKey: FontKey?
    /// Number of times the faces were created, for tests.
    private(set) var fontBuilds = 0
    /// `ink` is set only for lines with non-ASCII text, which are fitted into their cell box; ASCII keeps the plain path.
    /// `run` is the plain path's single font run, drawn in batches when its ink stays inside the cell (see `inside`).
    private struct Glyph { let line: CTLine; let ink: CGRect?; let run: Run? }
    private struct Run { let font: CTFont; let glyphs: [CGGlyph]; let positions: [CGPoint]; let bounds: CGRect }
    /// Glyphs of one font and colour gathered for a single `CTFontDrawGlyphs` call.
    private struct Batch {
        let font: CTFont; let color: CGColor; var glyphs: [CGGlyph] = []; var positions: [CGPoint] = []
        /// Appends a run placed at `origin` without building a temporary positions array.
        mutating func append(_ run: Run, at origin: CGPoint) {
            glyphs.append(contentsOf: run.glyphs)
            for position in run.positions { positions.append(CGPoint(x: position.x + origin.x, y: position.y + origin.y)) }
        }
    }
    private struct BatchKey: Hashable { let font: ObjectIdentifier; let fg: UInt32 }
    private var glyphs: [GlyphKey: Glyph] = [:]
    private var colors: [UInt32: CGColor] = [:]
    private var lastCursorRow: Int?
    private var lastComposition = ""
    private var lastHadImages = false
    /// What this instance paints: everything, or one of the two transparent layers of the Metal image path.
    enum Layer { case all, background, foreground }
    private let layer: Layer
    /// False draws every glyph through its own clipped `CTLineDraw`; tests compare the batched path against it.
    let batchesGlyphs: Bool
    /// Glyphs the last frame drew in batches rather than clipped one by one.
    private(set) var batchedGlyphs = 0
    init(layer: Layer = .all, batchesGlyphs: Bool = true) { self.layer = layer; self.batchesGlyphs = batchesGlyphs }
    /// The layer passes, created on first layered frame and kept for their bitmaps and damage state while images show.
    /// A single-bitmap frame drops them, so their two window-sized bitmaps do not outlive the last image.
    private var layerPasses: (background: GridRasterizer, foreground: GridRasterizer)?
    var hasLayerPasses: Bool { layerPasses != nil }
    var cachedColors: Int { colors.count }
    /// Drops the retained bitmaps (and the layer passes) so a pane out of view holds no window-sized pixels. The next
    /// frame is a full repaint, as after a size change; the glyph and colour caches are kept, they are small.
    func releaseFrames() { context = nil; layout = nil; layerPasses = nil; lastCursorRow = nil; lastHadImages = false }

    static func make(snapshot: Snapshot, size: CGSize, scale: CGFloat, fontName: String, fontSize: CGFloat, cellSize: CGSize, composition: String, cjkFontName: String = "", images: [UInt32: CGImage] = [:], appearance: RenderAppearance = .standard) throws -> CGContext {
        try GridRasterizer().render(snapshot: snapshot, damage: nil, size: size, scale: scale, fontName: fontName, fontSize: fontSize, cellSize: cellSize, composition: composition, cjkFontName: cjkFontName, images: images, reuse: false, appearance: appearance).context
    }

    /// `damage` lists the grid rows whose content changed since the last frame this instance rendered (nil: unknown, so
    /// repaint everything). With `reuse` false the bitmap is not kept, so the caller may hold it while the next frame renders.
    func render(snapshot: Snapshot, damage: Set<Int>?, scroll: Int = 0, size: CGSize, scale: CGFloat, fontName: String, fontSize: CGFloat, cellSize: CGSize, composition: String, cjkFontName: String = "", images: [UInt32: CGImage] = [:], reuse: Bool = true, appearance: RenderAppearance = .standard) throws -> Frame {
        if layer == .all { layerPasses = nil }
        let width = max(1, Int(ceil(size.width * scale))), height = max(1, Int(ceil(size.height * scale)))
        guard width <= 16384, height <= 16384, width * height <= 33_554_432 else {
            throw AkittyError.core("Terminal bitmap exceeds rendering limits")
        }
        let wanted = Layout(width: width, height: height, scale: scale, fontName: fontName, cjkFontName: cjkFontName, fontSize: fontSize, cell: cellSize, cols: snapshot.cols, rows: snapshot.rows, appearance: appearance, cascadeKey: GlyphFonts.cascadeKey())
        // Only the all-in-one bitmap draws images, so only it must repaint fully around them.
        let hasImages = layer == .all && !(snapshot.images ?? []).isEmpty
        var rows = damage
        if !reuse || context == nil || layout != wanted || hasImages || lastHadImages { rows = nil }

        let context: CGContext
        if reuse, let existing = self.context, layout == wanted { context = existing }
        else {
            guard let created = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
                throw AkittyError.core("Terminal bitmap exceeds rendering limits")
            }
            created.scaleBy(x: scale, y: scale)
            context = created
            rows = nil
        }
        let wantedFonts = FontKey(fontName: fontName, cjkFontName: cjkFontName, fontSize: fontSize, cascadeKey: wanted.cascadeKey)
        if fontKey != wantedFonts || base == nil {
            let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
            base = font
            // Every face gets a CJK-first cascade so unified Han characters use the regional shapes the user expects.
            let languages = Locale.preferredLanguages
            faces = [font,
                     CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .boldTrait, .boldTrait) ?? font,
                     CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .italicTrait, .italicTrait) ?? font,
                     CTFontCreateCopyWithSymbolicTraits(font, 0, nil, [.boldTrait, .italicTrait], [.boldTrait, .italicTrait]) ?? font]
                .map { GlyphFonts.cascadeFont(base: $0, cjkFontName: cjkFontName, languages: languages) }
            glyphs.removeAll()
            fontKey = wantedFonts; fontBuilds += 1
        }
        let base = self.base!
        if reuse { self.context = context; layout = wanted } else { self.context = nil; layout = nil }

        var scrolledRows = 0
        if scroll != 0 {
            let rowPixels = cellSize.height * scale, top = Self.margin * scale
            let bottom = top + CGFloat(snapshot.rows) * rowPixels
            // Integer device-pixel translations preserve glyph antialiasing. Cropped
            // grids, images, composition and non-retained frames repaint in full.
            if var dirty = rows, layer == .all, scroll > 0, scroll < snapshot.rows,
               !hasImages, !lastHadImages, composition.isEmpty, lastComposition.isEmpty, scale > 0,
               rowPixels > 0, rowPixels.rounded() == rowPixels, top.rounded() == top,
               size.height * scale == CGFloat(height), bottom <= CGFloat(height),
               let data = context.data {
                dirty.formUnion(snapshot.rows - scroll..<snapshot.rows)
                // Fitted glyphs and stroked decorations may round their fractional
                // positions differently at another row. Redraw those rows exactly.
                for cell in snapshot.cells where cell.italic || cell.underline || cell.strike == true
                    || cell.text.utf8.count != 1 || !(0x20...0x7e).contains(cell.text.utf8.first ?? 0) {
                    dirty.insert(cell.row)
                }
                if dirty.count < snapshot.rows {
                    let start = Int(top) * context.bytesPerRow
                    let delta = scroll * Int(rowPixels) * context.bytesPerRow
                    let count = (snapshot.rows - scroll) * Int(rowPixels) * context.bytesPerRow
                    memmove(data + start, data + start + delta, count)
                    rows = dirty
                    lastCursorRow = lastCursorRow.flatMap { $0 >= scroll ? $0 - scroll : nil }
                    scrolledRows = scroll
                } else { rows = nil }
            } else { rows = nil }
        }

        let cursorRow = snapshot.cursor.row
        if var set = rows {
            // The cursor and any composition text are drawn over the row, so both its old and new rows need repainting.
            // The background layer has no cursor; the foreground layer only repaints a cursor it draws.
            if layer != .background {
                if let last = lastCursorRow { set.insert(last) }
                if snapshot.cursor.visible { set.insert(cursorRow) }
            }
            rows = set.filter { (0..<snapshot.rows).contains($0) }
        }
        lastCursorRow = snapshot.cursor.visible ? cursorRow : nil
        lastComposition = composition
        lastHadImages = hasImages

        let gridTop = size.height - Self.margin
        func band(_ row: Int) -> CGRect { CGRect(x: 0, y: gridTop - CGFloat(row + 1) * cellSize.height, width: size.width, height: cellSize.height) }
        func rect(_ cell: Cell) -> CGRect {
            CGRect(x: Self.margin + CGFloat(cell.col) * cellSize.width, y: gridTop - CGFloat(cell.row + 1) * cellSize.height,
                   width: cellSize.width * (cell.wide ? 2 : 1), height: cellSize.height)
        }
        let background = appearance.backgroundColor

        if let rows, rows.isEmpty { return Frame(context: context, damage: 0..<0) }
        context.saveGState(); defer { context.restoreGState() }
        // Layer bitmaps start transparent, so the Metal clear colour and the images below them show through.
        if layer != .all { context.setBlendMode(.copy) }
        context.setFillColor(layer == .all ? background : CGColor(gray: 0, alpha: 0))
        let cells: [Cell]
        if let rows {
            context.clip(to: rows.map(band))
            context.fill(rows.map(band))
            cells = snapshot.cells(in: rows)
        } else {
            context.fill(CGRect(origin: .zero, size: size))
            cells = snapshot.cells
        }
        context.setBlendMode(.normal)
        // The background layer stops after the cell fills; the foreground layer skips them.
        let fills = layer == .foreground ? [] : cells, text = layer == .background ? [] : cells

        // Kitty z-index ties keep snapshot order, so sort with the original offset as the tie-break.
        let placements = (snapshot.images ?? []).enumerated().sorted { ($0.element.z, $0.offset) < ($1.element.z, $1.offset) }.map(\.element)
        let gridRect = CGRect(x: Self.margin, y: gridTop - CGFloat(snapshot.rows) * cellSize.height, width: CGFloat(snapshot.cols) * cellSize.width, height: CGFloat(snapshot.rows) * cellSize.height)
        func drawImages(_ include: (ImagePlacement) -> Bool) {
            guard layer == .all else { return }
            context.saveGState(); defer { context.restoreGState() }
            context.clip(to: gridRect)
            for placement in placements where include(placement) {
                guard let image = images[placement.id] else { continue }
                let source = placement.sourceRect
                guard source.width > 0, source.height > 0 else { continue }
                // Offsets and destination sizes are device pixels; the grid is drawn in points, so scale them down.
                let ox = CGFloat(placement.ox ?? 0) / scale, oy = CGFloat(placement.oy ?? 0) / scale
                let boundW = CGFloat(placement.cols) * cellSize.width - ox, boundH = CGFloat(placement.rows) * cellSize.height - oy
                let width = placement.dw.map { CGFloat($0) / scale } ?? boundW, height = placement.dh.map { CGFloat($0) / scale } ?? boundH
                guard width > 0, height > 0 else { continue }
                let full = source.minX == 0 && source.minY == 0 && source.width == CGFloat(image.width) && source.height == CGFloat(image.height)
                let cropped = full ? image : (image.cropping(to: source) ?? image)
                // 1:1 images stay exact; everything else is resampled smoothly.
                let exact = Int((width * scale).rounded()) == Int(source.width) && Int((height * scale).rounded()) == Int(source.height)
                context.interpolationQuality = exact ? .none : .high
                context.draw(cropped, in: CGRect(x: Self.margin + CGFloat(placement.col) * cellSize.width + ox,
                                                 y: gridTop - CGFloat(placement.row) * cellSize.height - oy - height,
                                                 width: width, height: height))
            }
        }
        // Images below z = -2^30 are drawn under every non-default cell background; default-background cells were
        // already painted by the fill above, so skipping them leaves those images visible.
        drawImages { $0.z < Self.underlayZ }
        for cell in fills where cell.selected || cell.search || cell.bg != appearance.background {
            let fill: CGColor = if cell.selected { CGColor(red: CGFloat(appearance.selection[0]) / 255, green: CGFloat(appearance.selection[1]) / 255, blue: CGFloat(appearance.selection[2]) / 255, alpha: 1) }
                else if cell.activeSearch { CGColor(red: 0.62, green: 0.46, blue: 0.12, alpha: 1) }
                else if cell.search { CGColor(red: 0.40, green: 0.32, blue: 0.10, alpha: 1) }
                else { color(cell.bg) }
            context.setFillColor(fill); context.fill(rect(cell))
        }
        // Remaining negative z-index images sit between the cell backgrounds and the text. Frames with images are always full.
        drawImages { $0.z >= Self.underlayZ && $0.z < 0 }
        // Draw glyphs after every background: a wide-cell spacer must never
        // paint over the second half of the preceding CJK/emoji glyph.
        let descent = CTFontGetDescent(base)
        var batches: [BatchKey: Batch] = [:]
        for item in GlyphClusters.merge(text) {
            let cell = item.cell, text = item.text
            if text.isEmpty || text == " " { continue }
            var box = rect(cell); box.size.width = cellSize.width * CGFloat(item.columns)
            // Box drawing, blocks and braille fill the cell exactly instead of going through the font, which leaves row gaps.
            if text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first, CellGlyphs.handles(scalar) {
                CellGlyphs.draw(scalar, in: box, scale: scale, color: color(cell.fg), context: context); continue
            }
            let style = (cell.bold ? 1 : 0) + (cell.italic ? 2 : 0)
            let key = GlyphKey(style: UInt8(style), text: text)
            let glyph: Glyph
            if let cached = glyphs[key] { glyph = cached }
            else {
                let attrs: [NSAttributedString.Key: Any] = [.font: faces[style], Self.colorFromContext: true, .ligature: 0]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
                let ascii = text.utf8.allSatisfy { $0 < 0x80 }
                glyph = Glyph(line: line, ink: ascii ? nil : CTLineGetBoundsWithOptions(line, .useGlyphPathBounds), run: ascii ? Self.run(of: line) : nil)
                if glyphs.count >= Self.maxGlyphs { glyphs.removeAll(keepingCapacity: true) }
                glyphs[key] = glyph
            }
            let origin = CGPoint(x: box.minX, y: box.minY + descent + 2)
            // The per-cell clip changes nothing for a glyph whose ink stays inside its cell, so those skip it and
            // are drawn together: the same bitmap at about half the cost of a full frame of text.
            if batchesGlyphs, glyph.ink == nil, let run = glyph.run, Self.inside(run.bounds.offsetBy(dx: origin.x, dy: origin.y), box, scale: scale) {
                let fg = Self.pack(cell.fg)
                let key = BatchKey(font: ObjectIdentifier(run.font), fg: fg)
                batches[key, default: Batch(font: run.font, color: color(cell.fg))].append(run, at: origin)
                continue
            }
            context.saveGState(); context.clip(to: box); context.setFillColor(color(cell.fg))
            if let ink = glyph.ink {
                let place = GlyphFonts.placement(ink: ink, box: box, baseline: box.minY + descent + 2, centre: item.columns == 2)
                context.translateBy(x: place.origin.x, y: place.origin.y); context.scaleBy(x: place.scale, y: place.scale); context.textPosition = .zero
            } else { context.textPosition = origin }
            CTLineDraw(glyph.line, context); context.restoreGState()
        }
        // Batched glyphs never leave their cells, so drawing them after the clipped ones changes no pixel.
        // Decorations still draw on top. Glyph positions are relative to the text position, so it is reset.
        context.textPosition = .zero
        batchedGlyphs = batches.values.reduce(0) { $0 + $1.glyphs.count }
        for batch in batches.values {
            context.setFillColor(batch.color)
            CTFontDrawGlyphs(batch.font, batch.glyphs, batch.positions, batch.glyphs.count, context)
        }
        // Decorations are drawn per cell so blank cells can still carry underlines and strikethrough.
        let baseline = descent + 2
        for cell in text where cell.underline || cell.strike == true {
            let box = rect(cell)
            let lineColor = color(cell.ucolor ?? cell.fg)
            if cell.underline { Self.underline(context, style: cell.ustyle ?? 1, rect: box, baseline: box.minY + baseline, color: lineColor) }
            if cell.strike == true { Self.strike(context, rect: box, baseline: box.minY + baseline, xHeight: CTFontGetXHeight(base), color: color(cell.fg)) }
        }
        drawImages { $0.z >= 0 }
        if layer != .background, snapshot.cursor.visible, rows == nil || rows!.contains(cursorRow) {
            let box = CGRect(x: Self.margin + CGFloat(snapshot.cursor.col) * cellSize.width, y: gridTop - CGFloat(cursorRow + 1) * cellSize.height, width: cellSize.width, height: cellSize.height)
            let cursor = appearance.cursorColor
            switch appearance.cursorStyle {
            case .outline: context.setStrokeColor(cursor); context.setLineWidth(1); context.stroke(box.insetBy(dx: 0.5, dy: 0.5))
            // Drawn over the glyph at partial opacity so the character under the cursor stays readable.
            case .block: context.setFillColor(cursor.copy(alpha: 0.55) ?? cursor); context.fill(box)
            case .bar: context.setFillColor(cursor); context.fill(CGRect(x: box.minX, y: box.minY, width: 2, height: box.height))
            case .underline: context.setFillColor(cursor); context.fill(CGRect(x: box.minX, y: box.minY, width: box.width, height: 2))
            }
            if !composition.isEmpty {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: composition, attributes: [.font: base, .foregroundColor: CGColor(red: CGFloat(appearance.foreground[0]) / 255, green: CGFloat(appearance.foreground[1]) / 255, blue: CGFloat(appearance.foreground[2]) / 255, alpha: 1), .underlineStyle: 1]))
                context.textPosition = CGPoint(x: box.minX, y: box.minY + descent + 2); CTLineDraw(line, context)
            }
        }

        var pixels: Range<Int>?
        if let rows, let first = rows.min(), let last = rows.max() {
            let top = Int(floor((Self.margin + CGFloat(first) * cellSize.height) * scale))
            let bottom = Int(ceil((Self.margin + CGFloat(last + 1) * cellSize.height) * scale))
            // A snapshot can still carry more rows than a just-shrunk view holds, so damaged rows may lie wholly below
            // the bitmap; clamp both bounds so the range stays valid (and empty there) instead of trapping.
            let lower = min(height, max(0, top))
            pixels = lower..<min(height, max(lower, bottom))
        } else if rows != nil { pixels = 0..<0 }
        // Moving pixels changes every grid row in the GPU texture even though the
        // CPU raster only repainted exposed rows and cursor damage.
        if scrolledRows > 0 {
            pixels = Int(Self.margin * scale)..<Int((Self.margin + CGFloat(snapshot.rows) * cellSize.height) * scale)
        }
        return Frame(context: context, damage: pixels, scrolledRows: scrolledRows)
    }

    /// The layered Metal frame: the drawing code and damage tracking of `render`, split into a transparent background
    /// bitmap (cell fills and selection) and a transparent foreground bitmap (glyphs, decorations, cursor) so the GPU can
    /// composite images between them. Images are never drawn here, so an image change needs no text repaint.
    func renderLayers(snapshot: Snapshot, damage: Set<Int>?, size: CGSize, scale: CGFloat, fontName: String, fontSize: CGFloat, cellSize: CGSize, composition: String, cjkFontName: String = "", reuse: Bool = true, appearance: RenderAppearance = .standard) throws -> LayeredFrame {
        let passes = layerPasses ?? (GridRasterizer(layer: .background, batchesGlyphs: batchesGlyphs), GridRasterizer(layer: .foreground, batchesGlyphs: batchesGlyphs))
        layerPasses = passes
        let back = try passes.background.render(snapshot: snapshot, damage: damage, size: size, scale: scale, fontName: fontName, fontSize: fontSize, cellSize: cellSize, composition: composition, cjkFontName: cjkFontName, reuse: reuse, appearance: appearance)
        let front = try passes.foreground.render(snapshot: snapshot, damage: damage, size: size, scale: scale, fontName: fontName, fontSize: fontSize, cellSize: cellSize, composition: composition, cjkFontName: cjkFontName, reuse: reuse, appearance: appearance)
        // Both layers upload the same rows, so the damage is the span covering both.
        var span: Range<Int>?
        if let a = back.damage, let b = front.damage {
            span = a.isEmpty ? b : b.isEmpty ? a : min(a.lowerBound, b.lowerBound)..<max(a.upperBound, b.upperBound)
        }
        return LayeredFrame(background: back.context, foreground: front.context, damage: span)
    }
    static func underline(_ context: CGContext, style: UInt8, rect: CGRect, baseline: CGFloat, color: CGColor) {
        context.saveGState(); defer { context.restoreGState() }
        context.setStrokeColor(color); context.setLineWidth(1); context.setLineDash(phase: 0, lengths: [])
        let y = baseline - 1.5
        switch style {
        case 2:
            for offset in [CGFloat(0), -2] { context.move(to: CGPoint(x: rect.minX, y: y + offset)); context.addLine(to: CGPoint(x: rect.maxX, y: y + offset)) }
        case 3:
            let steps = max(4, Int(rect.width))
            for step in 0...steps {
                let x = rect.minX + rect.width * CGFloat(step) / CGFloat(steps)
                let point = CGPoint(x: x, y: y - 1 + sin(CGFloat(step) / CGFloat(steps) * 2 * .pi) )
                if step == 0 { context.move(to: point) } else { context.addLine(to: point) }
            }
        case 4:
            context.setLineDash(phase: 0, lengths: [1, 2]); context.move(to: CGPoint(x: rect.minX, y: y)); context.addLine(to: CGPoint(x: rect.maxX, y: y))
        case 5:
            context.setLineDash(phase: 0, lengths: [3, 2]); context.move(to: CGPoint(x: rect.minX, y: y)); context.addLine(to: CGPoint(x: rect.maxX, y: y))
        default:
            context.move(to: CGPoint(x: rect.minX, y: y)); context.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        context.strokePath()
    }
    static func strike(_ context: CGContext, rect: CGRect, baseline: CGFloat, xHeight: CGFloat, color: CGColor) {
        context.saveGState(); defer { context.restoreGState() }
        context.setStrokeColor(color); context.setLineWidth(1); context.setLineDash(phase: 0, lengths: [])
        let y = baseline + xHeight / 2
        context.move(to: CGPoint(x: rect.minX, y: y)); context.addLine(to: CGPoint(x: rect.maxX, y: y)); context.strokePath()
    }
    /// The glyphs of a single-run line, with their ink bounds relative to the line origin; nil for anything else.
    private static func run(of line: CTLine) -> Run? {
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], runs.count == 1, let run = runs.first,
              let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { return nil }
        let count = CTRunGetGlyphCount(run)
        guard count > 0 else { return nil }
        var glyphs = [CGGlyph](repeating: 0, count: count), positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
        return Run(font: font as! CTFont, glyphs: glyphs, positions: positions, bounds: CTLineGetBoundsWithOptions(line, .useGlyphPathBounds))
    }
    /// Whether ink drawn at `ink` touches only device pixels that `box` covers completely. Antialiasing can reach one
    /// pixel past the outline, so the ink is widened by a pixel each way; any glyph nearer the edge keeps its clip.
    static func inside(_ ink: CGRect, _ box: CGRect, scale: CGFloat) -> Bool {
        guard !ink.isNull else { return false }
        return floor(ink.minX * scale) - 1 >= ceil(box.minX * scale) && floor(ink.minY * scale) - 1 >= ceil(box.minY * scale)
            && ceil(ink.maxX * scale) + 1 <= floor(box.maxX * scale) && ceil(ink.maxY * scale) + 1 <= floor(box.maxY * scale)
    }
    private static func pack<Bytes: RandomAccessCollection<UInt8>>(_ bytes: Bytes) -> UInt32 where Bytes.Index == Int {
        bytes.count == 3 ? UInt32(bytes[0]) << 16 | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) : 0x100_0000
    }
    private func color<Bytes: RandomAccessCollection<UInt8>>(_ bytes: Bytes) -> CGColor where Bytes.Index == Int {
        let key = Self.pack(bytes)
        if let cached = colors[key] { return cached }
        if colors.count >= Self.maxColors { colors.removeAll(keepingCapacity: true) }
        let made = bytes.count == 3 ? CGColor(red: CGFloat(bytes[0])/255, green: CGFloat(bytes[1])/255, blue: CGFloat(bytes[2])/255, alpha: 1) : CGColor(gray: 1, alpha: 1)
        colors[key] = made
        return made
    }
}
