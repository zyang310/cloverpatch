import Foundation
import Metal
import CoreGraphics
import ImageIO

/// Where each baked sprite sits in a style's atlas (see tools/bake.js).
struct ArtMeta: Decodable {
    struct Info: Decodable { var silA: Float; var shdA: Float; var deepA: Float; var winA: Float }
    struct Particles: Decodable { var petal: Int; var leaflet: Int; var soft: Int; var disc: Int }
    var key: String
    var cell: Int
    var cols: Int
    var rows: Int
    var info: Info
    var mid: [[Int]]      // [spr, under, sil, shd]
    var top: [[Int]]
    var lucky: [Int]
    var flowers: [Int]    // white, pink, daisy
    var fshd: Int
    var deep: [[Int]]     // [spr, under, sil]
    var particles: Particles
}

/// A style's artwork, uploaded to the GPU: the sprite atlas and the ground.
final class StyleArt {
    let meta: ArtMeta
    let atlas: MTLTexture
    let ground: MTLTexture

    private static var cache: [String: StyleArt] = [:]

    static func load(_ key: String, device: MTLDevice) throws -> StyleArt {
        if let a = cache[key] { return a }
        let a = try StyleArt(key: key, device: device)
        cache = [key: a]   // keep only the style in use
        return a
    }

    static func resourcesURL() -> URL {
        // Inside the app bundle the styles live in Contents/Resources/styles; when running
        // from the repository (swift run) they are in ./Resources/styles.
        if let r = Bundle.main.resourceURL, FileManager.default.fileExists(atPath: r.appendingPathComponent("styles").path) {
            return r.appendingPathComponent("styles")
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/styles")
    }

    private init(key: String, device: MTLDevice) throws {
        let dir = StyleArt.resourcesURL().appendingPathComponent(key)
        meta = try JSONDecoder().decode(ArtMeta.self, from: Data(contentsOf: dir.appendingPathComponent("meta.json")))
        atlas = try StyleArt.texture(dir.appendingPathComponent("atlas.png"), device: device, mipmaps: true)
        // the ground is shown at about its own size (and only through gaps), so it needs no mipmaps
        ground = try StyleArt.texture(dir.appendingPathComponent("ground.jpg"), device: device, mipmaps: false)
        Footprint.log("artwork loaded")
    }

    /// Loads an image as premultiplied RGBA (so mipmaps don't get dark fringes), keeping its sRGB values as they are.
    static func texture(_ url: URL, device: MTLDevice, mipmaps: Bool) throws -> MTLTexture {
        // the decoded picture is big: let it go as soon as the upload is done
        try autoreleasepool { try load(url, device: device, mipmaps: mipmaps) }
    }

    private static func load(_ url: URL, device: MTLDevice, mipmaps: Bool) throws -> MTLTexture {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw NSError(domain: "CloverPatch", code: 1, userInfo: [NSLocalizedDescriptionKey: "Can't read \(url.path)"])
        }
        let w = img.width, h = img.height
        // decode straight into memory the GPU can read, so the picture is held once, not three times
        // (our own pages, handed back to the system the moment the GPU has copied them)
        let length = (w * h * 4 + Int(vm_page_size) - 1) / Int(vm_page_size) * Int(vm_page_size)
        var page: vm_address_t = 0
        guard vm_allocate(mach_task_self_, &page, vm_size_t(length), VM_FLAGS_ANYWHERE) == KERN_SUCCESS,
              let raw = UnsafeMutableRawPointer(bitPattern: page) else { throw NSError(domain: "CloverPatch", code: 2) }
        defer { vm_deallocate(mach_task_self_, page, vm_size_t(length)) }
        guard let staging = device.makeBuffer(bytesNoCopy: raw, length: length, options: .storageModeShared, deallocator: nil) else { throw NSError(domain: "CloverPatch", code: 2) }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: staging.contents(), width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw NSError(domain: "CloverPatch", code: 3) }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let levels = mipmaps ? Int(log2(Double(max(w, h)))) + 1 : 1
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: mipmaps)
        desc.mipmapLevelCount = levels
        desc.usage = [.shaderRead]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else { throw NSError(domain: "CloverPatch", code: 2) }

        // copy it into the GPU's own layout, then build the mip chain there
        let cb = GPU.shared.queue.makeCommandBuffer()!
        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: w * 4, sourceBytesPerImage: w * h * 4,
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: tex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        if mipmaps { blit.generateMipmaps(for: tex) }
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return tex
    }
}

/// Memory in use and the most it has been (MB), as Activity Monitor counts it. For CLOVER_DEBUG.
enum Footprint {
    static func now() -> (now: Double, peak: Double) {
        var info = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
        guard r == KERN_SUCCESS else { return (0, 0) }
        return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
    }
    static func log(_ what: String) {
        guard Renderer.debug else { return }
        let f = now(); print(String(format: "memory %@: %.0f MB (peak %.0f MB)", what, f.now, f.peak))
    }
}
