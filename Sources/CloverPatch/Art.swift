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
    }

    /// Loads an image as premultiplied RGBA (so mipmaps don't get dark fringes), keeping its sRGB values as they are.
    static func texture(_ url: URL, device: MTLDevice, mipmaps: Bool) throws -> MTLTexture {
        // the decoded picture and the staging copy are big: let them go as soon as the upload is done
        try autoreleasepool { try load(url, device: device, mipmaps: mipmaps) }
    }

    private static func load(_ url: URL, device: MTLDevice, mipmaps: Bool) throws -> MTLTexture {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw NSError(domain: "CloverPatch", code: 1, userInfo: [NSLocalizedDescriptionKey: "Can't read \(url.path)"])
        }
        let w = img.width, h = img.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        bytes.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let levels = mipmaps ? Int(log2(Double(max(w, h)))) + 1 : 1
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: mipmaps)
        desc.mipmapLevelCount = levels
        desc.usage = [.shaderRead]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else { throw NSError(domain: "CloverPatch", code: 2) }

        // upload through a shared staging texture, then build the mip chain on the GPU
        let sdesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        sdesc.storageMode = .shared
        let staging = device.makeTexture(descriptor: sdesc)!
        bytes.withUnsafeBytes { staging.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
        let cb = GPU.shared.queue.makeCommandBuffer()!
        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: staging, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: tex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        if mipmaps { blit.generateMipmaps(for: tex) }
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        staging.setPurgeableState(.empty)   // give its memory back now, not when Metal gets round to it
        return tex
    }
}
