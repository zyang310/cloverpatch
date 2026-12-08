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
    let ground: MTLRenderPipelineState
    let post: MTLRenderPipelineState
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
        func pipe(_ v: String, _ f: String, blend: Bool) -> MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = lib.makeFunction(name: v)
            p.fragmentFunction = lib.makeFunction(name: f)
            let a = p.colorAttachments[0]!
            a.pixelFormat = GPU.format
            if blend {
                a.isBlendingEnabled = true
                a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
                a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
                a.destinationRGBBlendFactor = .oneMinusSourceAlpha; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try! d.makeRenderPipelineState(descriptor: p)
        }
        sprite = pipe("spriteV", "spriteF", blend: true)
        ground = pipe("fullV", "groundF", blend: false)
        fetch = d.supportsFamily(.apple4)
        post = pipe("fullV", fetch ? "postFetch" : "postF", blend: false)
        let s = MTLSamplerDescriptor()
        s.minFilter = .linear; s.magFilter = .linear; s.mipFilter = .linear
        s.sAddressMode = .clampToEdge; s.tAddressMode = .clampToEdge
        atlasSampler = d.makeSamplerState(descriptor: s)!
        groundSampler = d.makeSamplerState(descriptor: s)!
    }
}

/// Draws one screen's patch.
final class Renderer: NSObject, MTKViewDelegate {
    private let gpu = GPU.shared
    private(set) var settings: Settings
    private(set) var art: StyleArt
    private(set) var patch: Patch
    private var scene: MTLTexture?
    private var buffers: [MTLBuffer] = []
    private var bufIndex = 0
    private let inflight = DispatchSemaphore(value: 3)
    private var lastTime: CFTimeInterval = 0
    private let calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    /// Called at the start of every frame to feed in the cursor and windows.
    var input: ((Patch) -> Void)?
    var onFound: (() -> Void)? { didSet { patch.onFound = onFound } }

    init(size: CGSize, settings: Settings) throws {
        self.settings = settings
        art = try StyleArt.load(settings.styleKey, device: GPU.shared.device)
        patch = Patch(width: Float(size.width), height: Float(size.height), settings: settings, meta: art.meta, calm: calm)
        super.init()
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
    }

    func apply(settings s: Settings) {
        settings = s
        patch.update(settings: s)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = lastTime == 0 ? 1.0 / 60 : now - lastTime
        lastTime = now
        input?(patch)
        patch.step(Float(dt))
        guard let drawable = view.currentDrawable else { return }
        inflight.wait()
        guard let cb = gpu.queue.makeCommandBuffer() else { inflight.signal(); return }
        cb.addCompletedHandler { [inflight] _ in inflight.signal() }
        encode(cb, target: drawable.texture)
        cb.present(drawable)
        cb.commit()
        let fps = patch.busy > 0 ? 60 : 30
        if view.preferredFramesPerSecond != fps { view.preferredFramesPerSecond = fps }
        if Renderer.debug {
            frames += 1; cpuTime += CACurrentMediaTime() - now
            if now - statStart > 5 {
                print(String(format: "[clover] %.1f fps, %.2f ms/frame on the CPU, busy %d, %d clovers, paused %@",
                             Double(frames) / (now - statStart), cpuTime / Double(max(1, frames)) * 1000, patch.busy, patch.objs.count, view.isPaused ? "yes" : "no"))
                print("         " + patch.debugInfo)
                fflush(stdout)
                frames = 0; cpuTime = 0; statStart = now
            }
        }
    }
    static let debug = ProcessInfo.processInfo.environment["CLOVER_DEBUG"] != nil
    private var frames = 0, cpuTime: CFTimeInterval = 0, statStart = CACurrentMediaTime()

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
        let W = patch.W
        if !gpu.fetch && (scene == nil || scene!.width != target.width || scene!.height != target.height) {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.format, width: target.width, height: target.height, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            scene = gpu.device.makeTexture(descriptor: d)
        }
        let buf = instanceBuffer()
        let count = patch.emit(into: buf.contents().bindMemory(to: Instance.self, capacity: patch.instanceCapacity), capacity: patch.instanceCapacity)

        var u = uniforms(pixelsPerPoint: Float(target.width) / W)

        let p1 = MTLRenderPassDescriptor()
        p1.colorAttachments[0].texture = gpu.fetch ? target : scene
        p1.colorAttachments[0].loadAction = .dontCare
        p1.colorAttachments[0].storeAction = .store
        if let e = cb.makeRenderCommandEncoder(descriptor: p1) {
            e.setRenderPipelineState(gpu.ground)
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.setFragmentTexture(art.ground, index: 0)
            e.setFragmentSamplerState(gpu.groundSampler, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            if count > 0 {
                e.setRenderPipelineState(gpu.sprite)
                e.setVertexBuffer(buf, offset: 0, index: 0)
                e.setFragmentTexture(art.atlas, index: 0)
                e.setFragmentSamplerState(gpu.atlasSampler, index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
            }
            if gpu.fetch {
                e.setRenderPipelineState(gpu.post)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            e.endEncoding()
        }
        if gpu.fetch { return }

        let p2 = MTLRenderPassDescriptor()
        p2.colorAttachments[0].texture = target
        p2.colorAttachments[0].loadAction = .dontCare
        p2.colorAttachments[0].storeAction = .store
        if let e = cb.makeRenderCommandEncoder(descriptor: p2) {
            e.setRenderPipelineState(gpu.post)
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.setFragmentTexture(scene, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            e.endEncoding()
        }
    }

    private func uniforms(pixelsPerPoint: Float) -> Uniforms {
        let W = patch.W, H = patch.H, t = Float(patch.t)
        let L = Light.named(settings.light)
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
