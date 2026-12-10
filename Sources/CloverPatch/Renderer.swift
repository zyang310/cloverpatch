import AppKit
import Metal
import MetalKit
import QuartzCore

/// The Metal objects every screen shares.
final class GPU {
    static let shared = GPU()
    let device: MTLDevice
    let queue: MTLCommandQueue
    let sprite: MTLRenderPipelineState
    let glow: MTLRenderPipelineState      // sprites added on top (light: dew, fireflies)
    let ground: MTLRenderPipelineState
    let post: MTLRenderPipelineState
    let copy: MTLRenderPipelineState
    let grainPipe: MTLRenderPipelineState
    /// On Apple GPUs the light is applied in the same pass as the scene (no offscreen copy).
    let fetch: Bool
    let atlasSampler: MTLSamplerState
    let groundSampler: MTLSamplerState
    static let format = MTLPixelFormat.bgra8Unorm

    private init() {
        guard let d = MTLCreateSystemDefaultDevice() else { fatalError("Clover Patch needs a Metal GPU.") }
        device = d
        queue = d.makeCommandQueue()!
        let lib: MTLLibrary
        do { lib = try d.makeLibrary(source: shaderSource, options: nil) } catch { fatalError("Shaders failed to compile: \(error)") }
        func pipe(_ v: String, _ f: String, blend: Bool, add: Bool = false, format: MTLPixelFormat = GPU.format) -> MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = lib.makeFunction(name: v)
            p.fragmentFunction = lib.makeFunction(name: f)
            let a = p.colorAttachments[0]!
            a.pixelFormat = format
            if blend {
                a.isBlendingEnabled = true
                a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
                a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
                a.destinationRGBBlendFactor = add ? .one : .oneMinusSourceAlpha
                a.destinationAlphaBlendFactor = add ? .one : .oneMinusSourceAlpha
            }
            return try! d.makeRenderPipelineState(descriptor: p)
        }
        sprite = pipe("spriteV", "spriteF", blend: true)
        glow = pipe("spriteV", "spriteF", blend: true, add: true)
        ground = pipe("fullV", "groundF", blend: false)
        fetch = d.supportsFamily(.apple4)
        post = pipe("fullV", fetch ? "postFetch" : "postF", blend: false)
        copy = pipe("fullV", "copyF", blend: false)
        grainPipe = pipe("fullV", "grainF", blend: false, format: .r8Unorm)
        let s = MTLSamplerDescriptor()
        s.minFilter = .linear; s.magFilter = .linear; s.mipFilter = .linear
        s.sAddressMode = .clampToEdge; s.tAddressMode = .clampToEdge
        atlasSampler = d.makeSamplerState(descriptor: s)!
        groundSampler = d.makeSamplerState(descriptor: s)!
    }

    private var grains: [Float: MTLTexture] = [:]
    /// The film grain for screens of this many pixels per point: a 1024-pixel tile, made once.
    func grain(pixelsPerPoint ppp: Float) -> MTLTexture {
        if let g = grains[ppp] { return g }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1024, height: 1024, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .private
        let tex = device.makeTexture(descriptor: d)!
        var u = Uniforms(); u.view = SIMD4(1024 / ppp, 1024 / ppp, ppp, 0)
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].texture = tex; p.colorAttachments[0].loadAction = .dontCare; p.colorAttachments[0].storeAction = .store
        let cb = queue.makeCommandBuffer()!
        let e = cb.makeRenderCommandEncoder(descriptor: p)!
        e.setRenderPipelineState(grainPipe)
        e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
        cb.commit()
        grains[ppp] = tex
        return tex
    }
}

/// Draws one screen's patch.
final class Renderer: NSObject, MTKViewDelegate {
    private let gpu = GPU.shared
    private(set) var settings: Settings
    private(set) var art: StyleArt
    private(set) var patch: Patch
    private var scene: MTLTexture?
    /// The bottom layer (ground, deep clover, faded flowers) as last drawn, redrawn only when it changes.
    private var under: MTLTexture?
    private var underDrawn = -1
    private var buffers: [MTLBuffer] = []
    private var bufIndex = 0
    private let inflight = DispatchSemaphore(value: 3)
    private var lastTime: CFTimeInterval = 0
    private let calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    /// Which light it is now (fixed, or following the time of day), checked at most once a second.
    private(set) var sky = Sky.fixed("Dusk")
    private var skyChecked: CFTimeInterval = -1
    /// The time of day to follow (snapshots can set another).
    static var clock: () -> Date = { Date() }
    private func refreshSky(force: Bool = false) {
        let now = CACurrentMediaTime()
        guard force || now - skyChecked > 1 else { return }
        skyChecked = now
        sky = settings.followTime ? Sky.now(Renderer.clock()) : Sky.fixed(settings.light)
        patch.nightAmount = sky.night
    }

    /// Called at the start of every frame to feed in the cursor and windows.
    var input: ((Patch) -> Void)?
    var onFound: (() -> Void)? { didSet { patch.onFound = onFound } }

    init(size: CGSize, settings: Settings) throws {
        self.settings = settings
        art = try StyleArt.load(settings.styleKey, device: GPU.shared.device)
        patch = Patch(width: Float(size.width), height: Float(size.height), settings: settings, meta: art.meta, calm: calm)
        Footprint.log("patch")
        super.init()
        refreshSky(force: true)
    }

    /// Lays the patch out again (new screen size, style, density, size or blossoms).
    func rebuild(size: CGSize, settings s: Settings) throws {
        settings = s
        art = try StyleArt.load(s.styleKey, device: gpu.device)
        let found = patch.found
        patch = Patch(width: Float(size.width), height: Float(size.height), settings: s, meta: art.meta, calm: calm)
        patch.found = found
        patch.onFound = onFound
        buffers = []
        underDrawn = -1
        refreshSky(force: true)
    }

    /// Lets go of what can be made again (while paused or hidden): the cached layer and the sprite buffers.
    func releaseCaches() {
        // marked empty first, so the memory goes back at once instead of waiting in Metal's cache
        under?.setPurgeableState(.empty); scene?.setPurgeableState(.empty); buffers.forEach { $0.setPurgeableState(.empty) }
        under = nil; scene = nil; buffers = []; underDrawn = -1
    }

    func apply(settings s: Settings) {
        settings = s
        patch.update(settings: s)
        refreshSky(force: true)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = lastTime == 0 ? 1.0 / 60 : now - lastTime
        lastTime = now
        input?(patch)
        refreshSky()
        patch.step(Float(dt))
        guard let drawable = view.currentDrawable else { return }
        inflight.wait()
        guard let cb = gpu.queue.makeCommandBuffer() else { inflight.signal(); return }
        cb.addCompletedHandler { [inflight, weak self] c in
            inflight.signal()
            if Renderer.debug { let g = c.gpuEndTime - c.gpuStartTime; DispatchQueue.main.async { self?.gpuTime += g } }
        }
        encode(cb, target: drawable.texture)
        cb.present(drawable)
        cb.commit()
        // smooth while something moves; at rest only the breeze, light and pollen drift, slowly
        let fps = patch.busy > 0 ? 60 : 24
        if view.preferredFramesPerSecond != fps { view.preferredFramesPerSecond = fps }
        if Renderer.debug {
            frames += 1; cpuTime += CACurrentMediaTime() - now
            if now - statStart > 5 {
                print(String(format: "[clover] %.1f fps, %.2f ms/frame CPU, %.2f ms/frame GPU, busy %d, %d clovers, paused %@",
                             Double(frames) / (now - statStart), cpuTime / Double(max(1, frames)) * 1000, gpuTime / Double(max(1, frames)) * 1000,
                             patch.busy, patch.objs.count, view.isPaused ? "yes" : "no"))
                print("         " + patch.debugInfo)
                fflush(stdout)
                frames = 0; cpuTime = 0; gpuTime = 0; statStart = now
            }
        }
    }
    static let debug = ProcessInfo.processInfo.environment["CLOVER_DEBUG"] != nil
    /// Snapshots without the light (CLOVER_RAW=1): the bare scene, for trying out a new light elsewhere.
    static let raw = ProcessInfo.processInfo.environment["CLOVER_RAW"] != nil
    private var frames = 0, cpuTime: CFTimeInterval = 0, gpuTime: CFTimeInterval = 0, statStart = CACurrentMediaTime()

    /// Forget the last frame time, so the first frame after a pause doesn't jump.
    func resetClock() { lastTime = 0 }

    private func instanceBuffer() -> MTLBuffer {
        let need = patch.instanceCapacity * MemoryLayout<Instance>.stride
        if buffers.count < 3 || buffers[0].length < need {
            buffers = (0..<3).map { _ in gpu.device.makeBuffer(length: need, options: .storageModeShared)! }
        }
        bufIndex = (bufIndex + 1) % 3
        return buffers[bufIndex]
    }

    func encode(_ cb: MTLCommandBuffer, target: MTLTexture) {
        let W = patch.W, pw = target.width, ph = target.height
        func texture(_ t: MTLTexture?) -> MTLTexture {
            if let t, t.width == pw, t.height == ph { return t }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.format, width: pw, height: ph, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            return gpu.device.makeTexture(descriptor: d)!
        }
        if !gpu.fetch { scene = texture(scene) }
        let u0 = under
        under = texture(under)
        if under !== u0 { underDrawn = -1 }
        let buf = instanceBuffer()
        let cap = patch.instanceCapacity
        let base = buf.contents().bindMemory(to: Instance.self, capacity: cap)
        let ppp = Float(pw) / W
        var u = uniforms(pixelsPerPoint: ppp)
        let stride = MemoryLayout<Instance>.stride

        func sprites(_ e: MTLRenderCommandEncoder, from: Int, count: Int, pipe: MTLRenderPipelineState? = nil) {
            guard count > 0 else { return }
            e.setRenderPipelineState(pipe ?? gpu.sprite)
            e.setVertexBuffer(buf, offset: from * stride, index: 0)
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.setFragmentTexture(art.atlas, index: 0)
            e.setFragmentSamplerState(gpu.atlasSampler, index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
        }
        func pass(_ t: MTLTexture) -> MTLRenderCommandEncoder? {
            let p = MTLRenderPassDescriptor()
            p.colorAttachments[0].texture = t
            p.colorAttachments[0].loadAction = .dontCare
            p.colorAttachments[0].storeAction = .store
            return cb.makeRenderCommandEncoder(descriptor: p)
        }

        // 1. the bottom layer, only when it has changed
        var nu = 0
        if underDrawn != patch.underVersion {
            nu = patch.emit(into: base, capacity: cap, layer: .under)
            if let e = pass(under!) {
                e.setRenderPipelineState(gpu.ground)
                e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                e.setFragmentTexture(art.ground, index: 0)
                e.setFragmentSamplerState(gpu.groundSampler, index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                sprites(e, from: 0, count: nu)
                e.endEncoding()
            }
            underDrawn = patch.underVersion
        }
        // 2. the frame: that layer, everything over it, then the light (in the same pass on Apple GPUs)
        let no = patch.emit(into: base + nu, capacity: cap - nu, layer: .over)
        let ng = patch.emitGlow(into: base + nu + no, capacity: cap - nu - no)
        let grain = gpu.grain(pixelsPerPoint: ppp)
        if let e = pass(gpu.fetch ? target : scene!) {
            e.setRenderPipelineState(gpu.copy)
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.setFragmentTexture(under, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            sprites(e, from: nu, count: no)
            if gpu.fetch && !Renderer.raw {
                e.setRenderPipelineState(gpu.post)
                e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                e.setFragmentTexture(grain, index: 1)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                sprites(e, from: nu + no, count: ng, pipe: gpu.glow)
            }
            e.endEncoding()
        }
        if gpu.fetch { return }

        if let e = pass(target) {
            e.setRenderPipelineState(Renderer.raw ? gpu.copy : gpu.post)
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.setFragmentTexture(scene, index: 0)
            e.setFragmentTexture(grain, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            if !Renderer.raw { sprites(e, from: nu + no, count: ng, pipe: gpu.glow) }
            e.endEncoding()
        }
    }

    private func uniforms(pixelsPerPoint: Float) -> Uniforms {
        let W = patch.W, H = patch.H, t = Float(patch.t)
        // following the time of day, the light can be part way from one to the next
        let A = Light.named(sky.from), B = Light.named(sky.to), k = sky.k
        let L = Light(sun: A.sun + (B.sun - A.sun) * k, shade: A.shade + (B.shade - A.shade) * k,
                      haze: A.haze + (B.haze - A.haze) * k, tint: A.tint + (B.tint - A.tint) * k)
        var u = Uniforms()
        u.view = SIMD4(W, H, pixelsPerPoint, t)
        u.sun = SIMD4(L.sun, 1)
        u.shade = SIMD4(L.shade, 1)
        u.haze = SIMD4(L.haze.x, L.haze.y, L.haze.z, L.haze.w * min(1, settings.haze * 2))
        u.tint = L.tint
        u.fx = SIMD4(max(0, settings.haze - 0.5) * 0.24, settings.grain, 0, 0)
        u.cursor = patch.cursorShadow
        // the design's dapples and cloud were laid out on a 1440×900 canvas
        let kx = W / 1440, ky = H / 900, kr = (kx * ky).squareRoot()
        func dapple(_ x: Float, _ y: Float, _ r: Float, _ a: Float, _ f: Float, _ ph: Float) -> SIMD4<Float> {
            SIMD4((x + sin(t * f + ph) * 40) * kx, (y + cos(t * f * 0.8 + ph) * 26) * ky, r * kr, a)
        }
        u.d0 = dapple(360, 240, 380, 0.42, 0.11, 0)
        u.d1 = dapple(1120, 640, 440, 0.36, 0.08, 2)
        u.d2 = dapple(820, 70, 320, 0.3, 0.13, 4)
        let ccx = Float(fmod(Double(t) * 16, 2600)) - 600, ccy = 260 + sin(t * 0.04) * 160
        u.cloud = SIMD4(ccx * kx, ccy * ky, 560 * kr, 0.5)
        // Night: the "Moonlit" design
        u.fx.z = sky.night
        u.moon = SIMD4(0.6, 0.8, 1.0, 1)
        u.deep = SIMD4(0.02, 0.04, 0.09, 1)
        u.nightA = SIMD4(0.78, 0.26, 0.42, 0.55)
        u.nightB = SIMD4(1.3, 1.5, 0.32, 0)
        u.pool = SIMD4((1120 + sin(t * 0.07) * 40) * kx, (170 + cos(t * 0.05) * 30) * ky, 760 * kr, 0.34)
        let s = max(W / 1440, H / 900), gw = 1440 * s, gh = 900 * s
        u.ground = SIMD4(1 / gw, 1 / gh, -(W - gw) / 2 / gw, -(H - gh) / 2 / gh)
        u.atlas = SIMD4(Float(art.meta.cols), Float(art.meta.rows), Float(art.meta.cell), 0)
        return u
    }

    // MARK: - snapshots (for checking the look without a desktop)

    func snapshot(pixelWidth: Int, pixelHeight: Int) -> CGImage? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.format, width: pixelWidth, height: pixelHeight, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        guard let tex = gpu.device.makeTexture(descriptor: d),
              let out = gpu.device.makeBuffer(length: pixelWidth * pixelHeight * 4, options: .storageModeShared),
              let cb = gpu.queue.makeCommandBuffer() else { return nil }
        encode(cb, target: tex)
        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: pixelWidth, height: pixelHeight, depth: 1),
                  to: out, destinationOffset: 0, destinationBytesPerRow: pixelWidth * 4, destinationBytesPerImage: pixelWidth * pixelHeight * 4)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        let data = Data(bytes: out.contents(), count: pixelWidth * pixelHeight * 4)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pixelWidth * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
