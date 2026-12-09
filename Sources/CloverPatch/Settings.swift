import Foundation

/// The patch's Tweaks, with the defaults taken from the design canvas.
struct Settings: Equatable {
    static let styles = ["Illustrated", "Paper sticker", "Botanical real"]
    static let lights = ["Morning", "Golden hour", "Dusk", "Night"]

    var style = "Botanical real"
    var light = "Dusk"
    var density: Float = 140      // % (60–140)
    var size: Float = 60          // % (60–100)
    var breeze: Float = 0.45      // 0–1
    var wave: Float = 0.9         // 0–2, strength of a landing window's gust
    var reach: Float = 60         // pt (60–320), how far that gust travels
    var trail: Float = 9          // s (2–15), how long the grass takes to recover
    var blossoms = true
    var haze: Float = 0.25        // 0–1
    var grain: Float = 0.36       // 0–0.4
    var fireflies = true          // at Night: a few fireflies drift and blink
    var dew = true                // at Night: dew drops on the leaves catch the moon
    var followTime = false        // the light follows local sunrise and sunset (see Sky)

    var styleKey: String {
        ["Paper sticker": "sticker", "Botanical real": "real"][style] ?? "illus"
    }

    /// Changing any of these means the patch has to be laid out again.
    func needsRebuild(from old: Settings) -> Bool {
        style != old.style || density != old.density || size != old.size || blossoms != old.blossoms
    }

    // MARK: persistence

    private static let key = "settings.v1"

    static func load() -> Settings {
        var s = Settings()
        guard let d = UserDefaults.standard.dictionary(forKey: key) else { return s }
        if let v = d["style"] as? String, styles.contains(v) { s.style = v }
        if let v = d["light"] as? String, lights.contains(v) { s.light = v }
        func f(_ k: String, _ lo: Float, _ hi: Float) -> Float? { (d[k] as? Double).map { min(hi, max(lo, Float($0))) } }
        s.density = f("density", 60, 140) ?? s.density
        s.size = f("size", 60, 100) ?? s.size
        s.breeze = f("breeze", 0, 1) ?? s.breeze
        s.wave = f("wave", 0, 2) ?? s.wave
        s.reach = f("reach", 60, 320) ?? s.reach
        s.trail = f("trail", 2, 15) ?? s.trail
        s.haze = f("haze", 0, 1) ?? s.haze
        s.grain = f("grain", 0, 0.4) ?? s.grain
        if let v = d["blossoms"] as? Bool { s.blossoms = v }
        if let v = d["fireflies"] as? Bool { s.fireflies = v }
        if let v = d["dew"] as? Bool { s.dew = v }
        if let v = d["followTime"] as? Bool { s.followTime = v }
        return s
    }

    func save() {
        UserDefaults.standard.set([
            "style": style, "light": light, "density": Double(density), "size": Double(size),
            "breeze": Double(breeze), "wave": Double(wave), "reach": Double(reach), "trail": Double(trail),
            "blossoms": blossoms, "haze": Double(haze), "grain": Double(grain), "fireflies": fireflies, "dew": dew, "followTime": followTime,
        ] as [String: Any], forKey: Settings.key)
    }
}

/// The lights from the design (Night has a look of its own: see `gradeNight` in the shaders).
struct Light {
    var sun: SIMD3<Float>
    var shade: SIMD3<Float>
    var haze: SIMD4<Float>   // rgb 0–1, alpha
    var tint: SIMD4<Float>

    static func named(_ name: String) -> Light {
        func c(_ r: Float, _ g: Float, _ b: Float) -> SIMD3<Float> { SIMD3(r, g, b) / 255 }
        func ca(_ r: Float, _ g: Float, _ b: Float, _ a: Float) -> SIMD4<Float> { SIMD4(r / 255, g / 255, b / 255, a) }
        switch name {
        case "Morning":
            return Light(sun: c(255, 250, 226), shade: c(118, 138, 168), haze: ca(222, 238, 236, 0.10), tint: ca(240, 248, 255, 0.04))
        case "Dusk":
            return Light(sun: c(255, 198, 190), shade: c(118, 98, 160), haze: ca(240, 214, 228, 0.12), tint: ca(196, 140, 200, 0.08))
        default:
            return Light(sun: c(255, 222, 168), shade: c(150, 128, 116), haze: ca(255, 232, 196, 0.12), tint: ca(255, 190, 130, 0.08))
        }
    }
}
