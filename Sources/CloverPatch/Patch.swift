import Foundation
import simd

// A port of the design's patch (design/patch.dc.html): the same layers, the same springs, the
// same window landings. Coordinates are points with y pointing down, like the design's canvas.

struct Rand {
    private var s: UInt32
    init(_ seed: UInt32) { s = UInt32(truncatingIfNeeded: UInt64(seed) &* 2654435761); if s == 0 { s = 1 } }
    mutating func next() -> Float {
        s ^= s << 13; s ^= s >> 17; s ^= s << 5
        return Float(Double(s) / 4294967296.0)
    }
    mutating func pick<T>(_ a: [T]) -> T { a[min(a.count - 1, Int(next() * Float(a.count)))] }
}

@inline(__always) func rnd() -> Float { Float.random(in: 0..<1) }

/// One sprite to draw: a textured quad. Must match `Instance` in Shaders.swift.
struct Instance {
    var pos: SIMD2<Float>
    var ax: SIMD2<Float>      // full width edge
    var ay: SIMD2<Float>      // full height edge
    var alpha: Float
    var cell: UInt32
    var tint: UInt32          // RGBA8, multiplied into the sprite
}

@inline(__always) func rgba8(_ r: Float, _ g: Float, _ b: Float) -> UInt32 {
    UInt32(max(0, min(255, r))) | UInt32(max(0, min(255, g))) << 8 | UInt32(max(0, min(255, b))) << 16 | 0xFF00_0000
}
let white: UInt32 = 0xFFFF_FFFF

struct Clover {
    enum Kind: UInt8 { case deep, mid, top, flower }
    var x: Float, y: Float, s: Float
    var kind: Kind
    var lucky = false
    var flowerKind: Int = 0
    var spr: UInt32, under: UInt32, sil: UInt32, shd: UInt32   // atlas cells (under/sil may be unused)
    var p: Float = 0, v: Float = 0, ft: Float = 0, fl: Float = 0, hold: Float = 0, pmax: Float = 0
    var lx: Float = 0, ly: Float = 0, tx: Float = 0, ty: Float = 0
    var ox: Float = 0, oy: Float = 0, ovx: Float = 0, ovy: Float = 0
    var ra: Float = 0, rv: Float = 0
    var rec: Float = 1   // recovery speed: >1 for grass a window has just left (it springs back quicker than a trail)
    var bounce: Double = 0, bloom: Double = 0, shedT: Double = -9
    var rate: Float, stiff: Float, shadeVar: Float
}

struct Petal { var x, y, vx, vy, a, va, h, vh, g, s: Float; var c: SIMD3<Float>; var leaf: Bool; var life: Float, max: Float }
struct Puff { var x, y, vx, vy, life, max, r: Float }
struct Mote { var x, y, vx, vy, r, tw, life: Float }
struct Dew { var obj: Int32; var dx, dy, speed, phase: Float }
struct Firefly { var x, y, vx, vy, phase, period, seed, r: Float }
struct Ripple { var rect: CGRect; var t0: Double; var hit: Set<Int32>; var str: Float }

/// A window on the desktop, in this screen's coordinates.
struct DeskWindow {
    var id: Int; var rect: CGRect; var moving: Bool
    var quiet = false     // moving without a drag (a Space sliding by): it settles without a wave
    var opened = true     // newly opened (not just come into view from another Space): it lands
}

final class Patch {
    let W: Float, H: Float
    private(set) var settings: Settings
    let meta: ArtMeta
    let calm: Bool

    var objs: [Clover] = []
    private var faded: [(x: Float, y: Float, s: Float, cell: UInt32)] = []
    private var grid: [[Int32]] = []
    private let C: Float = 48
    private var cols = 0, rows = 0
    private var sz: Float = 1

    private(set) var t: Double = 0
    // cursor
    private var last: SIMD2<Float>?
    private var lastT: Double = 0
    private(set) var cx: Float = 0, cy: Float = 0
    private var hx: Float = 0, hy: Float = 0
    private var spd: Float = 0, idle: Float = 9
    private(set) var pres: Float = 0
    private var hadCursor = false

    // windows
    private struct WinState {
        var rect: CGRect; var lift: Float; var moving: Bool
        var quiet = false          // its last move wasn't a drag: it settles without a wave
        var part: Float = 0        // 0..1: how far the grass along its edges has parted around it
        var still: Float = 0       // how long it has lain still
        var pinned = false         // its flattened grass is held in place without re-pressing every frame
    }
    private static let pin: Float = 1e9
    // the edge press: how far out from a resting window the grass is pressed, and how hard
    private static let rimM: Float = 24, rimK: Float = 0.45
    // the parting: grass along a resting window's edges leans away from it (seen, not flattened)
    private static let partR: Float = 46, partPush: Float = 17
    private var partGhosts: [(rect: CGRect, part: Float)] = []   // windows gone, their parting easing back
    private var wins: [Int: WinState] = [:]
    /// The windows as last reported (for snapshots and tests).
    var deskWindows: [DeskWindow] { wins.map { DeskWindow(id: $0.key, rect: $0.value.rect, moving: $0.value.moving) }.sorted { $0.id < $1.id } }
    private var firstWindows = true

    private var petals: [Petal] = []
    private var puffs: [Puff] = []
    private var motes: [Mote] = []
    private var ripples: [Ripple] = []
    // at Night
    private var dew: [Dew] = []
    private var flies: [Firefly] = []
    /// How far into Night it is (0–1), set by the renderer: the dew and fireflies fade in with it.
    var nightAmount: Float = 0

    var found = false
    var debugInfo = ""
    var onFound: (() -> Void)?
    /// How much is moving right now (used to pick the frame rate).
    private(set) var busy = 0
    /// Bumped whenever the bottom layer (the deep clover and faded flowers) could look different, so the
    /// renderer redraws its cached copy of it only then.
    private(set) var underVersion = 0
    private var lastEdges: [SIMD4<Float>] = []

    init(width: Float, height: Float, settings: Settings, meta: ArtMeta, calm: Bool) {
        W = width; H = height; self.settings = settings; self.meta = meta; self.calm = calm
        build()
    }

    /// Settings that don't change the layout (light, breeze, trail, wave, haze, grain) apply straight away.
    func update(settings s: Settings) { settings = s }

    // MARK: - layout

    private func build() {
        sz = min(1, max(0.6, settings.size / 100))
        let dens = settings.density / 100 / (sz * sz)
        let area = W * H / (1440 * 900)
        var r = Rand(7)
        let m = meta
        func obj(_ cells: [Int], _ x: Float, _ y: Float, _ s: Float, _ kind: Clover.Kind) -> Clover {
            Clover(x: x, y: y, s: s, kind: kind,
                   spr: UInt32(cells[0]), under: UInt32(cells.count > 1 ? cells[1] : 0), sil: UInt32(cells.count > 2 ? cells[2] : 0),
                   shd: UInt32(cells.count > 3 ? cells[3] : m.fshd),
                   rate: 0.6 + r.next() * 0.8, stiff: 0.6 + r.next() * 0.8, shadeVar: 0.8 + r.next() * 0.4)
        }
        var mid: [Clover] = [], top: [Clover] = [], flowers: [Clover] = []
        for _ in 0..<Int((520 * dens * area).rounded()) {
            let c = r.pick(m.mid), x = r.next() * (W + 60) - 30, y = r.next() * (H + 60) - 30, s = (52 + r.next() * 34) * sz
            mid.append(obj(c, x, y, s, .mid))
        }
        for _ in 0..<Int((230 * dens * area).rounded()) {
            let c = r.pick(m.top), x = r.next() * (W + 60) - 30, y = r.next() * (H + 60) - 30, s = (64 + r.next() * 40) * sz
            top.append(obj(c, x, y, s, .top))
        }
        var lucky = obj(m.lucky, W * (600 + r.next() * 120) / 1440, H * (560 + r.next() * 130) / 900, 80 * sz, .top)
        lucky.lucky = true
        top.insert(lucky, at: max(0, top.count - 30))
        if settings.blossoms {
            for _ in 0..<Int((70 * dens * sz * sz * area).rounded()) {
                let roll = r.next(), k = roll < 0.45 ? 0 : roll < 0.7 ? 1 : 2
                let s = (k == 2 ? 50 + r.next() * 16 : 34 + r.next() * 12) * (0.5 + 0.5 * sz)
                var f = obj([m.flowers[k]], r.next() * W, r.next() * H, s, .flower)
                f.shd = UInt32(m.fshd); f.flowerKind = k
                flowers.append(f)
            }
            for _ in 0..<Int((26 * dens * sz * sz * area).rounded()) {
                let s = (26 + r.next() * 14) * (0.5 + 0.5 * sz), x = r.next() * W, y = r.next() * H
                faded.append((x, y, s, UInt32(r.pick(m.flowers))))
            }
        }
        var rd = Rand(11)
        var deep: [Clover] = []
        for _ in 0..<Int((1150 * dens * area).rounded()) {
            let c = rd.pick(m.deep), x = rd.next() * (W + 60) - 30, y = rd.next() * (H + 60) - 30, s = (40 + rd.next() * 30) * sz
            deep.append(obj(c, x, y, s, .deep))
        }
        objs = deep + mid + top + flowers

        cols = Int(((W + 160) / C).rounded(.up)); rows = Int(((H + 160) / C).rounded(.up))
        grid = Array(repeating: [], count: cols * rows)
        for (i, o) in objs.enumerated() {
            let gx = min(cols - 1, max(0, Int((o.x + 48) / C))), gy = min(rows - 1, max(0, Int((o.y + 48) / C)))
            grid[gy * cols + gx].append(Int32(i))
        }
        // dew drops sit on some of the upper clover leaves (seen only at Night)
        var dr = Rand(19)
        let leafy = objs.indices.filter { objs[$0].kind == .top || objs[$0].kind == .mid }
        if !leafy.isEmpty {
            dew = (0..<Int((90 * area).rounded())).map { _ in
                let i = leafy[min(leafy.count - 1, Int(dr.next() * Float(leafy.count)))], o = objs[i]
                let a = dr.next() * .pi * 2, rr = o.s * 0.22 * dr.next().squareRoot()
                return Dew(obj: Int32(i), dx: cos(a) * rr, dy: sin(a) * rr, speed: 0.9 + dr.next() * 2.4, phase: dr.next() * 60)
            }
        }
        var mr = Rand(3)
        motes = (0..<Int(26 * area.squareRoot())).map { _ in
            Mote(x: mr.next() * W, y: mr.next() * H, vx: 6 + mr.next() * 8, vy: -3 - mr.next() * 5, r: 0.8 + mr.next() * 1.4, tw: 0.6 + mr.next() * 1.2, life: mr.next() * 10)
        }
    }

    @inline(__always) private func forCells(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float, _ fn: (Int) -> Void) {
        let c0 = max(0, Int(((x0 + 48) / C).rounded(.down))), c1 = min(cols - 1, Int(((x1 + 48) / C).rounded(.down)))
        let r0 = max(0, Int(((y0 + 48) / C).rounded(.down))), r1 = min(rows - 1, Int(((y1 + 48) / C).rounded(.down)))
        if c0 > c1 || r0 > r1 { return }
        for gy in r0...r1 { for gx in c0...c1 { for i in grid[gy * cols + gx] { fn(Int(i)) } } }
    }

    // MARK: - interaction

    @inline(__always) private func push(_ i: Int, _ f: Float, _ lx: Float, _ ly: Float, _ linger: Float) {
        if objs[i].fl <= 0 { objs[i].ft = 0 }
        objs[i].rec = 1
        if f >= objs[i].ft { objs[i].ft = f; objs[i].tx = lx; objs[i].ty = ly }
        objs[i].fl = max(objs[i].fl, linger)
    }

    private func pressAt(_ px: Float, _ py: Float, _ dx: Float, _ dy: Float, _ R: Float) {
        forCells(px - R, py - R, px + R, py + R) { i in
            let o = objs[i]
            let dd = hypotf(o.x - px, o.y - py)
            if dd > R { return }
            var f = 1 - dd / R; f = f * f * (3 - 2 * f)
            let fresh = o.fl <= 0 && o.p < 0.08
            push(i, f, dx, dy, 0.32)
            if !fresh { return }
            // first touch: a quick brush flicks the clover round
            let sp = min(1, spd / 900)
            if sp < 0.08 { return }
            let side: Float = dx * (o.y - py) - dy * (o.x - px) >= 0 ? 1 : -1
            objs[i].rv += side * sp * (1.6 + o.rate * 1.2) * (calm ? 0.3 : 1)
            if o.kind == .flower && sp > 0.3 && t - o.shedT > 1.4 { objs[i].shedT = t; shed(i, dx, dy, sp) }
        }
    }

    /// The cursor moved to `p` (points, y down) while over the grass.
    func pointerMove(_ p: SIMD2<Float>, now: Double) {
        let prev = last
        last = p; idle = 0
        if !hadCursor || prev == nil { cx = p.x; cy = p.y; hadCursor = true }
        if let l = prev {
            let v = simd_distance(p, l) / Float(max(8, (now - lastT) * 1000)) * 1000
            spd = spd * 0.6 + min(3000, v) * 0.4
        }
        lastT = now
        guard let l = prev else { return }
        let len = simd_distance(p, l)
        if len < 0.5 { return }
        // smoothed heading: tiny slow moves barely turn it, and slow moves lean the grass less
        let a = min(1, len / 30), m = 0.35 + 0.65 * min(1, len / 16)
        hx = hx * (1 - a) + ((p.x - l.x) / len) * m * a
        hy = hy * (1 - a) + ((p.y - l.y) / len) * m * a
        let steps = Int((len / 12).rounded(.up))
        for k in 1...max(1, steps) {
            let u = Float(k) / Float(steps)
            pressAt(l.x + (p.x - l.x) * u, l.y + (p.y - l.y) * u, hx, hy, 54)
        }
    }

    /// The cursor left the grass (went over a window, the Dock or another screen).
    func pointerLeave() { last = nil }

    /// A click on the grass: makes a clover flower, or finds the four-leaf one.
    func click(_ p: SIMD2<Float>) {
        var best = -1, bd: Float = 1e9
        for i in objs.indices where objs[i].kind == .top {
            let dd = hypotf(objs[i].x - p.x, objs[i].y - p.y)
            if dd < objs[i].s * 0.42 && dd <= bd { bd = dd; best = i }
        }
        guard best >= 0 else { return }
        if objs[best].lucky {
            if !found { found = true; onFound?() }
            return
        }
        objs[best].bloom = objs[best].bloom != 0 ? 0 : max(t, 0.001)
    }

    private func shed(_ i: Int, _ dx: Float, _ dy: Float, _ sp: Float) {
        let cols: [SIMD3<Float>] = [SIMD3(250, 244, 232), SIMD3(236, 178, 200), SIMD3(255, 252, 244)]
        let o = objs[i], c = cols[o.flowerKind]
        let n = sp > 0.7 ? 3 : 2
        for _ in 0..<n where petals.count < 90 {
            let a = rnd() * .pi * 2, r = o.s * 0.18 * rnd()
            petals.append(Petal(x: o.x + cos(a) * r, y: o.y + sin(a) * r,
                                vx: dx * sp * (160 + rnd() * 140) + (rnd() - 0.5) * 70,
                                vy: dy * sp * (160 + rnd() * 140) + (rnd() - 0.5) * 70,
                                a: rnd() * .pi * 2, va: (rnd() - 0.5) * 14, h: 1, vh: 0, g: 0,
                                s: o.s * (0.1 + rnd() * 0.04), c: c, leaf: false, life: 0, max: 2.6 + rnd() * 1.6))
        }
    }

    // MARK: - windows

    /// The windows covering this screen, refreshed a few times a second.
    func setWindows(_ list: [DeskWindow]) {
        var next: [Int: WinState] = [:]
        let fresh = list.filter { wins[$0.id] == nil }.count
        var released: [CGRect] = []
        for w in list {
            if var s = wins[w.id] {
                if s.pinned && (w.moving || w.rect != s.rect) { released.append(s.rect); s.pinned = false; s.still = 0 }
                s.rect = w.rect; s.moving = w.moving
                if w.moving { s.quiet = w.quiet }
                next[w.id] = s
            } else {
                // a window that opens lands on the grass, unless lots appear at once (a Space switch, launch)
                let lands = !firstWindows && fresh <= 2 && w.opened
                next[w.id] = WinState(rect: w.rect, lift: lands ? 1 : 0, moving: w.moving, quiet: w.quiet || !lands)
            }
        }
        for (id, s) in wins where next[id] == nil {   // closed or minimised
            if s.pinned { released.append(s.rect) }
            if s.part > 0.01 { partGhosts.append((s.rect, s.part)) }
        }
        wins = next
        firstWindows = false
        for r in released { unpin(r) }
    }

    /// The window has lain still long enough: hold its flattened grass as it is.
    private func pinWin(_ r: CGRect) {
        let M: Float = 42
        let (x0, y0, x1, y1) = edges(r, inset: 4)
        forCells(x0 - M, y0 - M, x1 + M, y1 + M) { i in
            let o = objs[i]
            guard o.p > 0 || o.hold > 0 else { return }
            if o.x > x0 && o.x < x1 && o.y > y0 && o.y < y1 { objs[i].hold = Patch.pin; objs[i].fl = 0; objs[i].v = 0; return }
            // the rim: hold only as much as this window's own edge presses; grass flattened by something
            // else (a trail, a wave, a window that just left) is left to spring back, not frozen around it
            let d = rimDir(o, x0, y0, x1, y1).2
            if d >= Patch.rimM { return }
            let f = (1 - d / Patch.rimM) * (1 - d / Patch.rimM), own = max(0, (Patch.rimK * f - 0.14) / 0.86)
            if o.p <= own + 0.04 { objs[i].hold = Patch.pin; objs[i].fl = 0; objs[i].v = 0 } else { objs[i].rec = 2.5 }
        }
    }

    /// Let held grass recover (the window moved, resized or closed). Other still windows over the same
    /// grass press it again for a moment, then hold it again.
    private func unpin(_ r: CGRect) {
        let M: Float = 42
        let (x0, y0, x1, y1) = edges(r, inset: 4)
        forCells(x0 - M, y0 - M, x1 + M, y1 + M) { i in
            guard objs[i].hold > 1e8 else { return }
            let o = objs[i]
            let ix = min(o.x - x0, x1 - o.x), iy = min(o.y - y0, y1 - o.y)
            // the middle springs back last, but never more than about two seconds after the edge
            objs[i].hold = ix > 0 && iy > 0 ? 0.3 + min(min(ix, iy), 120) / 90 + o.rate * 0.35 : 0.15
            objs[i].rec = 2.5
        }
        let grown = r.insetBy(dx: -CGFloat(M), dy: -CGFloat(M))
        for (id, var w) in wins where w.pinned && w.rect.intersects(grown) { w.pinned = false; w.still = 0; wins[id] = w }
    }

    /// A selection rectangle dragged out on the desktop was let go: it settles on the grass like a
    /// sheet of glass, pressing everything under it flat (the middle springs back last), with a small gust.
    func stamp(_ r: CGRect) {
        let r = r.intersection(CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H)))
        guard r.width >= 10, r.height >= 10 else { return }
        let (x0, y0, x1, y1) = edges(r, inset: 0)
        let cx = (x0 + x1) / 2, cy = (y0 + y1) / 2
        forCells(x0, y0, x1, y1) { i in
            let o = objs[i]
            let ix = min(o.x - x0, x1 - o.x), iy = min(o.y - y0, y1 - o.y)
            guard ix > 0 && iy > 0 else { return }
            let nx = o.x - cx, ny = o.y - cy, nl = max(hypotf(nx, ny), 1)
            push(i, 1, nx / nl * 0.7, ny / nl * 0.7, 0.28)
            objs[i].hold = max(o.hold, 0.4 + min(min(ix, iy), 120) / 100 + o.rate * 0.35)
        }
        drop(r, scale: 0.55)
    }

    /// True if the point is under a window.
    func covered(_ p: SIMD2<Float>) -> Bool {
        for (_, w) in wins where w.rect.contains(CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))) { return true }
        return false
    }

    private func rimDir(_ o: Clover, _ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float) -> (Float, Float, Float) {
        let nx: Float = o.x < x0 ? -1 : o.x > x1 ? 1 : 0, ny: Float = o.y < y0 ? -1 : o.y > y1 ? 1 : 0
        let l = hypotf(nx, ny) > 0 ? hypotf(nx, ny) : 1
        return (nx / l, ny / l, hypotf(max(x0 - o.x, 0, o.x - x1), max(y0 - o.y, 0, o.y - y1)))
    }

    private func edges(_ r: CGRect, inset: Float) -> (Float, Float, Float, Float) {
        (Float(r.minX) + inset, Float(r.minY) + inset, Float(r.maxX) - inset, Float(r.maxY) - inset)
    }

    private func pressRim(_ r: CGRect, _ d0: Float, _ d1: Float, _ strength: Float, _ hold: Float) {
        let (x0, y0, x1, y1) = edges(r, inset: 4)
        if d1 <= 0 { return }
        forCells(x0 - d1, y0 - d1, x1 + d1, y1 + d1) { i in
            let (nx, ny, d) = rimDir(objs[i], x0, y0, x1, y1)
            if d <= 0 || d < d0 || d > d1 { return }
            push(i, strength, nx * 1.3, ny * 1.3, 0.12); objs[i].hold = max(objs[i].hold, hold)
        }
    }

    private func pressWin(_ r: CGRect) {
        let M: Float = 42
        let (x0, y0, x1, y1) = edges(r, inset: 4)
        let cx = (x0 + x1) / 2, cy = (y0 + y1) / 2
        forCells(x0 - M, y0 - M, x1 + M, y1 + M) { i in
            let o = objs[i]
            let ix = min(o.x - x0, x1 - o.x), iy = min(o.y - y0, y1 - o.y)
            if ix > 0 && iy > 0 {
                let din = min(ix, iy), nx = o.x - cx, ny = o.y - cy, nl = hypotf(nx, ny) > 0 ? hypotf(nx, ny) : 1
                push(i, 1, nx / nl * 0.7, ny / nl * 0.7, 0.06)
                objs[i].hold = max(o.hold, 0.3 + din / 90 + o.rate * 0.35)
                return
            }
            let (nx, ny, d) = rimDir(o, x0, y0, x1, y1)
            if d >= Patch.rimM { return }
            let f = (1 - d / Patch.rimM) * (1 - d / Patch.rimM), target = Patch.rimK * f
            push(i, target, nx * 1.4, ny * 1.4, 0.06); objs[i].hold = max(objs[i].hold, 0.15)
        }
    }

    /// A window was let go: a ring of pressure runs out from under it, with dust, leaflets and petals.
    private var drops = 0
    private func drop(_ r: CGRect, scale: Float = 1) {
        drops += 1
        let str = settings.wave * scale, R = settings.reach
        if str <= 0 { return }
        ripples.append(Ripple(rect: r, t0: t, hit: [], str: str))
        let w = Float(r.width), h = Float(r.height), x = Float(r.minX), y = Float(r.minY)
        let per = 2 * (w + h), cm = min(1.6, str), vs = (0.6 + 0.4 * str) * (R / 160).squareRoot()
        func edge() -> (Float, Float, Float, Float) {
            var u = rnd() * per
            if u < w { return (x + u, y, 0, -1) }
            u -= w; if u < h { return (x + w, y + u, 1, 0) }
            u -= h; if u < w { return (x + w - u, y + h, 0, 1) }
            u -= w; return (x, y + h - u, -1, 0)
        }
        for _ in 0..<Int((per * cm / 60).rounded()) where puffs.count < 160 {
            let (ex, ey, nx, ny) = edge(), sp = (50 + rnd() * 110) * vs
            puffs.append(Puff(x: ex + nx * 4, y: ey + ny * 4, vx: nx * sp + ny * (rnd() - 0.5) * 60, vy: ny * sp + nx * (rnd() - 0.5) * 60,
                              life: 0, max: 0.9 + rnd() * 0.7, r: 7 + rnd() * 9))
        }
        let greens: [SIMD3<Float>] = [SIMD3(128, 176, 78), SIMD3(143, 187, 91), SIMD3(155, 195, 100), SIMD3(122, 171, 76), SIMD3(166, 202, 112)]
        for _ in 0..<Int((per * cm / 120).rounded()) where petals.count < 140 {
            let (ex, ey, nx, ny) = edge(), sp = (70 + rnd() * 130) * vs
            let g = greens[Int(rnd() * Float(greens.count))], under = rnd() < 0.5
            petals.append(Petal(x: ex + nx * 6, y: ey + ny * 6, vx: nx * sp + ny * (rnd() - 0.5) * 90, vy: ny * sp + nx * (rnd() - 0.5) * 90,
                                a: rnd() * .pi * 2, va: (rnd() - 0.5) * 18, h: 0, vh: 1.6 + rnd() * 1.2, g: 5,
                                s: (6 + rnd() * 3) * (0.5 + 0.5 * sz), c: under ? g + (SIMD3(repeating: 236) - g) * 0.45 : g * 1.08,
                                leaf: true, life: 0, max: 2.8 + rnd() * 1.6))
        }
        let M = 46 * (R / 160).squareRoot()
        forCells(x - M, y - M, x + w + M, y + h + M) { i in
            guard objs[i].kind == .flower else { return }
            let (nx, ny, d) = rimDir(objs[i], x, y, x + w, y + h)
            if d <= 0 || d > M || rnd() > 0.7 * min(1.3, str) { return }
            objs[i].shedT = t; shed(i, nx, ny, 0.9 - d / M * 0.4)
        }
    }

    private func gust(_ k: Int, _ d0: Float, _ d1: Float, _ imp: Float) {
        let r = ripples[k].rect
        let x0 = Float(r.minX), y0 = Float(r.minY), x1 = Float(r.maxX), y1 = Float(r.maxY)
        forCells(x0 - d1, y0 - d1, x1 + d1, y1 + d1) { i in
            if ripples[k].hit.contains(Int32(i)) { return }
            let (nx, ny, d) = rimDir(objs[i], x0, y0, x1, y1)
            if d <= 0 || d < d0 || d > d1 { return }
            ripples[k].hit.insert(Int32(i))
            let j = 0.75 + rnd() * 0.5
            objs[i].ovx += nx * imp * j; objs[i].ovy += ny * imp * j
            objs[i].rv += (rnd() - 0.5) * imp * 0.025 * (calm ? 0.3 : 1)
        }
    }

    // MARK: - stepping

    @inline(__always) func wind(_ x: Float, _ y: Float) -> Float {
        let B = settings.breeze * (calm ? 0.2 : 1)
        let tt = t
        let a = sin(tt * 1.1 - Double(x) * 0.0065 + Double(y) * 0.002) * 0.65
        let b = sin(tt * 0.43 - Double(x) * 0.0021 - Double(y) * 0.003 + 1.7) * 0.35
        return B * 0.075 * Float(a + b)
    }

    private func stepObj(_ i: Int, _ dt: Float, _ mem: Float) {
        var o = objs[i]
        let ke = min(1, dt * 5)
        o.lx += (o.tx - o.lx) * ke; o.ly += (o.ty - o.ly) * ke
        if o.fl > 0 {
            o.fl -= dt
            let tgt = max(0, (o.ft - 0.14) / 0.86)
            if tgt > o.p - 0.06 || o.v > 0 {
                let k = 30 * o.stiff, c = 2 * 0.78 * k.squareRoot()
                o.v += (k * (tgt - o.p) - c * o.v) * dt
                o.p = min(1.04, max(0, o.p + o.v * dt))
                o.pmax = max(o.pmax, o.p)
            } else { o.v = 0 }
        } else if o.hold > 0 { o.hold -= dt; o.v = 0 }
        else if o.p > 0 {
            o.v = 0
            o.p = max(0, o.p - (dt / mem) * o.rate * o.rec * (0.5 + o.p) * 1.4)
            if o.p == 0 { if o.pmax > 0.45 { o.bounce = t }; o.pmax = 0; o.rec = 1 }
        }
        // grass parts around the cursor and swishes back when it passes
        var gx: Float = 0, gy: Float = 0
        if last != nil {
            let ex = o.x - cx, ey = o.y - cy, R: Float = 76
            if ex > -R && ex < R && ey > -R && ey < R {
                let dd = hypotf(ex, ey)
                if dd < R && dd > 0.001 {
                    let q = 1 - dd / R, m = q * q * (4 + 12 * min(1, spd / 700)) * min(1, dd / 22) * pres
                    gx = ex / dd * m; gy = ey / dd * m
                    // a quick pass also shoves the grass outward (the bow wave in front of the cursor)
                    let shove = q * q * min(1, dd / 14) * min(1.4, spd / 700) * 4000 * pres * dt
                    o.ovx += ex / dd * shove; o.ovy += ey / dd * shove
                }
            }
        }
        if gx != 0 || gy != 0 || o.ox != 0 || o.oy != 0 || o.ovx != 0 || o.ovy != 0 {
            let k = 110 * (0.8 + 0.4 * o.stiff), c = 2 * (calm ? 1 : 0.36) * k.squareRoot()
            o.ovx += (k * (gx - o.ox) - c * o.ovx) * dt; o.ovy += (k * (gy - o.oy) - c * o.ovy) * dt
            o.ox += o.ovx * dt; o.oy += o.ovy * dt
            if gx == 0 && gy == 0 && abs(o.ox) + abs(o.oy) + abs(o.ovx) * 0.05 + abs(o.ovy) * 0.05 < 0.03 { o.ox = 0; o.oy = 0; o.ovx = 0; o.ovy = 0 }
        }
        if o.ra != 0 || o.rv != 0 {
            let k: Float = 170, c = 2 * (calm ? 1 : 0.2) * k.squareRoot()
            o.rv += (-k * o.ra - c * o.rv) * dt; o.ra += o.rv * dt
            if abs(o.ra) < 0.002 && abs(o.rv) < 0.02 { o.ra = 0; o.rv = 0 }
        }
        if o.bounce != 0 && t - o.bounce > 1.4 { o.bounce = 0 }
        objs[i] = o
    }

    func step(_ dtIn: Float) {
        let dt = min(0.1, dtIn)
        t += Double(dt)
        let mem = settings.trail
        if let l = last {
            let kc = min(1, dt * 22); cx += (l.x - cx) * kc; cy += (l.y - cy) * kc
        }
        spd *= exp(-dt * 5)
        idle += dt
        let presT: Float = last != nil && idle < 1.6 ? 1 : 0
        pres += (presT - pres) * min(1, dt * (presT > 0 ? 7 : 1.6))

        var moving = 0, parting = 0
        for k in partGhosts.indices { partGhosts[k].part *= exp(-dt * 9) }
        partGhosts.removeAll { $0.part < 0.01 }
        parting += partGhosts.count
        for (id, var w) in wins {
            // a real window has no lowering animation: it lands the frame it is let go
            let was = w.lift
            w.lift = w.moving ? 1 : 0
            if was > 0.3 && w.lift <= 0.3 && !w.quiet { drop(w.rect) }
            if w.lift <= 0.3 {
                if !w.pinned {
                    pressWin(w.rect)
                    w.still += dt
                    if w.still > 1.5 { pinWin(w.rect); w.pinned = true }
                }
            } else { moving += 1; w.still = 0 }
            let pt: Float = w.lift <= 0.3 ? 1 : 0
            if abs(w.part - pt) > 0.002 { w.part += (pt - w.part) * min(1, dt * (pt > 0 ? 7 : 12)); parting += 1 } else { w.part = pt }
            wins[id] = w
        }

        let R = settings.reach, D = Double(0.3 + R / 530)
        var k = 0
        while k < ripples.count {
            let age = t - ripples[k].t0, str = ripples[k].str
            if age > D || str <= 0 { ripples.remove(at: k); continue }
            let u = Float(age / D), rad = 0.55 * R * u, amp = min(0.9, 0.5 * str) * (1 - u)
            pressRim(ripples[k].rect, rad - 14, rad + 14, amp * 0.7, 0.1)
            gust(k, 0, R * u + 6, 150 * str * pow(1 - u, 1.5))
            k += 1
        }

        var stepped = 0, deepStepped = 0
        let on = last != nil && pres > 0.01, ncx = cx, ncy = cy   // a cursor resting still stops counting
        for i in objs.indices {
            let o = objs[i]
            let near = on && abs(o.x - ncx) < 82 && abs(o.y - ncy) < 82
            let resting = (o.p <= 0 && o.hold <= 0) || o.hold > 1e8   // untouched, or held under a still window
            if !near && resting && o.fl <= 0 && o.bounce == 0 && o.ox == 0 && o.oy == 0 && o.ovx == 0 && o.ovy == 0 && o.ra == 0 && o.rv == 0 { continue }
            stepObj(i, dt, mem)
            stepped += 1
            if o.kind == .deep { deepStepped += 1 }
        }
        // the parting around resting windows moves the deep clover too
        var es: [SIMD4<Float>] = []
        for w in wins.values where w.part > 0.01 { es.append(SIMD4(Float(w.rect.minX + w.rect.maxX * 3), Float(w.rect.minY + w.rect.maxY * 3), w.part, 0)) }
        for g in partGhosts { es.append(SIMD4(Float(g.rect.minX + g.rect.maxX * 3), Float(g.rect.minY + g.rect.maxY * 3), g.part, 1)) }
        es.sort { ($0.x, $0.y, $0.w) < ($1.x, $1.y, $1.w) }
        if deepStepped > 0 || es != lastEdges { underVersion &+= 1; lastEdges = es }

        // particles
        petals.removeAll { p in p.life + dt > p.max }
        for i in petals.indices {
            var m = petals[i]
            m.life += dt
            let drag = exp(-dt * 2.4)
            m.vx *= drag; m.vy *= drag; m.va *= exp(-dt * 1.6)
            m.x += m.vx * dt; m.y += m.vy * dt; m.a += m.va * dt
            if m.g > 0 {
                m.vh -= m.g * dt; m.h = max(0, m.h + m.vh * dt)
                if m.h == 0 { let f = exp(-dt * 7); m.vx *= f; m.vy *= f; m.va *= f }
            } else { m.h = max(0, m.h - dt * 0.9) }
            petals[i] = m
        }
        puffs.removeAll { p in p.life + dt > p.max }
        for i in puffs.indices {
            let drag = exp(-dt * 4)
            puffs[i].life += dt; puffs[i].vx *= drag; puffs[i].vy *= drag
            puffs[i].x += puffs[i].vx * dt; puffs[i].y += puffs[i].vy * dt
        }
        for i in motes.indices {
            motes[i].x += motes[i].vx * dt; motes[i].y += motes[i].vy * dt; motes[i].life += dt
            if motes[i].x > W + 20 || motes[i].y < -20 { motes[i].x = -10; motes[i].y = H * (120 + rnd() * 800) / 900 }
        }
        if nightAmount > 0.01 && settings.fireflies { stepFlies(dt) } else if !flies.isEmpty { flies = [] }
        busy = stepped + petals.count + puffs.count + ripples.count * 50 + moving * 50 + parting * 50 + (on ? 100 : 0)
        if Renderer.debug {
            debugInfo = "stepped \(stepped), windows \(wins.count) (pinned \(wins.values.filter { $0.pinned }.count), lifted \(moving)), cursor \(on), particles \(petals.count + puffs.count), ripples \(ripples.count), landings so far \(drops)"
        }
    }

    /// Fireflies wander slowly, and veer away from the cursor.
    private func stepFlies(_ dt: Float) {
        let want = Int((7 * (W * H / (1440 * 900))).rounded())
        while flies.count < want {
            flies.append(Firefly(x: rnd() * W, y: H * 0.12 + rnd() * H * 0.78, vx: 0, vy: 0,
                                 phase: rnd() * 9, period: 2.4 + rnd() * 3, seed: rnd() * 99, r: 7 + rnd() * 5))
        }
        let tt = Float(t.truncatingRemainder(dividingBy: 10000)), on = last != nil
        for i in flies.indices {
            var f = flies[i]
            let ax = sin(tt * 0.37 + f.seed) * 14 + sin(tt * 0.91 + f.seed * 2) * 8
            let ay = cos(tt * 0.29 + f.seed * 3) * 10 + sin(tt * 0.73 + f.seed) * 6
            var fx = (ax - f.vx) * 0.8, fy = (ay - f.vy) * 0.8
            if on {
                let dx = f.x - cx, dy = f.y - cy, d = hypotf(dx, dy)
                if d < 160 && d > 1 { let k = (1 - d / 160) * 260 * pres; fx += dx / d * k; fy += dy / d * k }
            }
            f.vx += fx * dt; f.vy += fy * dt; f.x += f.vx * dt; f.y += f.vy * dt
            if f.x < -30 { f.x = W + 30 } else if f.x > W + 30 { f.x = -30 }
            if f.y < -30 { f.y = H + 30 } else if f.y > H + 30 { f.y = -30 }
            flies[i] = f
        }
    }

    /// The night's own light, drawn after the grade (added on, so it glows): dew catching the moon,
    /// and fireflies. Returns how many sprites were written.
    func emitGlow(into out: UnsafeMutablePointer<Instance>, capacity: Int) -> Int {
        guard nightAmount > 0.01, settings.dew || settings.fireflies else { return 0 }
        var n = 0
        let night = nightAmount
        @inline(__always) func put(_ pos: SIMD2<Float>, _ w: Float, _ h: Float, _ a0: Float, _ cell: Int, _ tint: UInt32) {
            let a = a0 * night
            if n < capacity && a > 0.004 { out[n] = Instance(pos: pos, ax: SIMD2(w, 0), ay: SIMD2(0, h), alpha: min(1, a), cell: UInt32(cell), tint: tint); n += 1 }
        }
        let pc = meta.particles, tt = Float(t.truncatingRemainder(dividingBy: 10000))
        if settings.dew {
            let moon = rgba8(226, 238, 255)
            for d in dew {
                let o = objs[Int(d.obj)]
                let shaken = 1 - min(1, o.p * 2.5)             // pressed clover loses its dew for a while
                guard shaken > 0 else { continue }
                var tw = 0.5 + 0.5 * sin(tt * d.speed + d.phase); tw = tw * tw * tw * shaken
                guard tw > 0.02 else { continue }
                let pp = min(1, o.p), w = wind(o.x, o.y) * (1 - 0.8 * pp)
                let at = SIMD2(o.x + w * 30 + o.lx * 11 * sz * pp + o.ox + d.dx, o.y + o.ly * 11 * sz * pp + o.oy + d.dy)
                put(at, 11, 11, tw * 0.22, pc.soft, moon)               // halo
                put(at, 15, 1.3, tw * 0.3, pc.soft, moon)               // a faint four-point star
                put(at, 1.3, 15, tw * 0.3, pc.soft, moon)
                put(at, 2.6, 2.6, tw * 0.95, pc.disc, white)            // the bead
            }
        }
        if settings.fireflies {
            for f in flies {
                let u = (tt + f.phase).truncatingRemainder(dividingBy: f.period) / f.period
                let glow = u < 0.28 ? sin(u / 0.28 * .pi) : 0, g = glow * glow * 0.9
                guard g > 0.01 else { continue }
                let at = SIMD2(f.x, f.y)
                put(at, f.r * 9, f.r * 9, g * 0.35, pc.soft, rgba8(110, 150, 50))    // the grass it lights
                put(at, f.r * 2.6, f.r * 2.6, g * 0.6, pc.soft, rgba8(200, 255, 107))
                put(at, 3.2, 3.2, g, pc.disc, rgba8(236, 255, 190))
            }
        }
        return n
    }

    // MARK: - drawing

    private static func backOut(_ k0: Float) -> Float { let s: Float = 1.9, k = k0 - 1; return k * k * ((s + 1) * k + s) + 1 }

    enum Layer { case under, over }

    /// Writes this frame's sprites of one layer, back to front. Returns how many were written.
    /// `.under` is the deep clover and the faded flowers; `.over` is everything drawn on top of them.
    func emit(into out: UnsafeMutablePointer<Instance>, capacity: Int, layer: Layer) -> Int {
        var n = 0
        @inline(__always) func put(_ pos: SIMD2<Float>, _ ax: SIMD2<Float>, _ ay: SIMD2<Float>, _ a: Float, _ cell: UInt32, _ tint: UInt32 = white) {
            if n < capacity && a > 0.003 { out[n] = Instance(pos: pos, ax: ax, ay: ay, alpha: min(1, a), cell: cell, tint: tint); n += 1 }
        }
        @inline(__always) func rot(_ ang: Float) -> (SIMD2<Float>, SIMD2<Float>) {
            let c = cos(ang), s = sin(ang); return (SIMD2(c, s), SIMD2(-s, c))
        }
        let info = meta.info
        let shdA = info.shdA, silA = info.silA, deepA = info.deepA
        var fadedDone = layer == .over
        // resting windows: the grass along their edges leans away (pushed aside, slightly shaded)
        var edges: [SIMD4<Float>] = [], amts: [Float] = []
        for w in wins.values where w.part > 0.01 { edges.append(SIMD4(Float(w.rect.minX), Float(w.rect.minY), Float(w.rect.maxX), Float(w.rect.maxY))); amts.append(w.part) }
        for g in partGhosts { edges.append(SIMD4(Float(g.rect.minX), Float(g.rect.minY), Float(g.rect.maxX), Float(g.rect.maxY))); amts.append(g.part) }
        let R = Patch.partR, push = Patch.partPush * (0.6 + 0.4 * sz)
        /// offset, squash along the push (0..1) and shade (0..1) for a clover at (x, y)
        @inline(__always) func part(_ x: Float, _ y: Float) -> (Float, Float, Float, Float, Float) {
            var dx: Float = 0, dy: Float = 0, k: Float = 0
            for i in edges.indices {
                let e = edges[i]
                if x < e.x - R || x > e.z + R || y < e.y - R || y > e.w + R { continue }
                let ox = max(e.x - x, 0, x - e.z), oy = max(e.y - y, 0, y - e.w), d = hypotf(ox, oy)
                if d <= 0 || d >= R { continue }      // under the window (unseen), or beyond the reach
                let f = (1 - d / R) * (1 - d / R) * amts[i]
                dx += ox / d * (x < e.x ? -1 : 1) * f; dy += oy / d * (y < e.y ? -1 : 1) * f
                k = max(k, f)
            }
            if k == 0 { return (0, 0, 0, 0, 0) }
            let l = max(hypotf(dx, dy), 0.0001)
            return (dx / l * push * k, dy / l * push * k, dx / l, dy / l, k)
        }
        @inline(__always) func shade(_ k: Float) -> UInt32 { let v = 1 - 0.3 * k; return rgba8(255 * v, 255 * v, 255 * v) }
        // squash a clover's axes along unit direction (nx, ny) by factor q
        @inline(__always) func squash(_ a: SIMD2<Float>, _ nx: Float, _ ny: Float, _ q: Float) -> SIMD2<Float> {
            let along = a.x * nx + a.y * ny
            return a - SIMD2(nx, ny) * along * q
        }

        for o in objs {
            let pc = min(1, o.p), p = pc * pc * (3 - 2 * pc) + max(0, o.p - 1)
            var bump: Float = 0
            if o.bounce != 0 { let bt = Float(t - o.bounce); bump = 0.1 * sin(bt * 12) * exp(-bt * 3.2) }

            if o.kind == .deep {
                if layer == .over { continue }
                let clampD = { (v: Float) in max(-12, min(12, v)) }
                let (px, py, pnx, pny, pk) = edges.isEmpty ? (0, 0, 0, 0, 0) : part(o.x, o.y)
                let X = o.x + clampD(o.lx * 9 * sz * p + o.ox) + px * 0.7, Y = o.y + clampD(o.ly * 9 * sz * p + o.oy) + py * 0.7
                let sc = o.s * (1 - 0.24 * p) * (1 + bump)
                let ang = (o.lx * 0.25 - o.ly * 0.1) * p + bump * 0.8 + o.ra
                var (ux, uy) = ang == 0 ? (SIMD2<Float>(1, 0), SIMD2<Float>(0, 1)) : rot(ang)
                if pk > 0 { ux = squash(ux, pnx, pny, 0.15 * pk); uy = squash(uy, pnx, pny, 0.15 * pk) }
                let so = 1 - 0.85 * p
                put(SIMD2(X + 2 * so, Y + 3 * so), ux * sc, uy * sc, 0.35 * shdA, o.sil)
                put(SIMD2(X, Y), ux * sc, uy * sc, deepA, o.spr, pk > 0 ? shade(pk) : white)
                if p > 0.01 { put(SIMD2(X, Y), ux * sc, uy * sc, min(0.9, p * o.shadeVar * 0.95) * deepA, o.under) }
                continue
            }
            if !fadedDone {
                fadedDone = true
                for f in faded { put(SIMD2(f.x, f.y), SIMD2(f.s, 0), SIMD2(0, f.s), 0.5, f.cell) }
            }
            if layer == .under { return n }
            if o.lucky && found {
                let rr = o.s * 0.9, a = 0.5 + 0.15 * sin(Float(t) * 2)
                put(SIMD2(o.x, o.y), SIMD2(rr * 2, 0), SIMD2(0, rr * 2), a, UInt32(meta.particles.soft), rgba8(255, 236, 168))
            }
            let flower = o.kind == .flower
            let w = wind(o.x, o.y) * (1 - 0.8 * p)
            let sc = o.s * (flower ? 1 - 0.35 * p : 1 - 0.26 * p) * (1 + bump)
            let (px, py, pnx, pny, pk) = edges.isEmpty ? (0, 0, 0, 0, 0) : part(o.x, o.y)
            let X = o.x + w * 30 + o.lx * 11 * sz * p + o.ox + px, Y = o.y + o.ly * 11 * sz * p + o.oy + py
            let ang = w + (o.lx * 0.25 - o.ly * 0.1) * p + bump * 0.8 + o.ra
            var (ux, uy) = rot(ang)
            // leaning away from a window's edge: foreshortened along the lean
            if pk > 0 { ux = squash(ux, pnx, pny, 0.3 * pk); uy = squash(uy, pnx, pny, 0.3 * pk) }
            let so = 1 - 0.85 * p
            put(SIMD2(X - o.ox * 0.55 + 4 * so, Y - o.oy * 0.55 + 6 * so), ux * sc, uy * sc, 0.9 * so * shdA, o.shd)
            let pressed = !flower && p > 0.01
            if !flower && p > 0.02 {
                // the soft dent it is pressed into
                put(SIMD2(X + 1, Y + 1.5), ux * sc * 0.94, uy * sc * 0.94, 0.5 * p * shdA, o.shd)
            }
            var ax = ux * sc, ay = uy * sc
            if pressed {
                // lying over: stretched along the way it was pushed, narrower across it
                let m = min(1, hypotf(o.lx, o.ly)), th = atan2(o.ly, o.lx), c1 = cos(th), s1 = sin(th)
                let ka = 1 + 0.16 * p * m, kb = 1 - 0.14 * p * m
                let a11 = ka * c1 * c1 + kb * s1 * s1, a12 = (ka - kb) * c1 * s1, a22 = ka * s1 * s1 + kb * c1 * c1
                let cs = cos(ang), sn = sin(ang)
                ax = SIMD2(a11 * cs + a12 * sn, a12 * cs + a22 * sn) * sc
                ay = SIMD2(-a11 * sn + a12 * cs, -a12 * sn + a22 * cs) * sc
            }
            put(SIMD2(X, Y), ax, ay, 1, o.spr, pk > 0 ? shade(pk) : white)
            if pressed {
                put(SIMD2(X, Y), ax, ay, min(0.9, p * o.shadeVar * 0.95), o.under)
                put(SIMD2(X, Y), ax, ay, min(0.3, 0.12 * p * silA), o.sil)
            }
            if o.bloom != 0 {
                let k = Patch.backOut(min(1, Float(t - o.bloom) / 0.5)), fs = o.s * 0.5 * k
                let f0 = UInt32(meta.flowers[0])
                put(SIMD2(X, Y) + ux * 2 + uy * 3, ux * fs, uy * fs, 0.5, f0)
                put(SIMD2(X, Y), ux * fs, uy * fs, 1, f0)
            }
        }

        // petals and leaflets
        let pc = meta.particles
        for m in petals {
            let fade = min(1, (m.max - m.life) / 0.8), lift = 1 + m.h * 0.5
            let (ux, uy) = rot(m.a)
            let shadowAt = SIMD2(m.x, m.y) + ux * (1.5 + m.h * 9) + uy * (2 + m.h * 12)
            put(shadowAt, ux * (m.s * 2.03), uy * (m.s * 2.03), 0.28 * fade, UInt32(pc.petal), rgba8(20, 32, 12))
            let tint = rgba8(m.c.x, m.c.y, m.c.z)
            if m.leaf {
                let k = m.s * lift * 2.5
                put(SIMD2(m.x, m.y), ux * k, uy * k, fade, UInt32(pc.leaflet), tint)
            } else {
                let k = m.s * lift * 2.03
                put(SIMD2(m.x, m.y), ux * k, uy * k, fade, UInt32(pc.petal), tint)
            }
        }
        // dust puffs from a landing window
        for m in puffs {
            let u = m.life / m.max, rr = m.r * (1 + u * 1.6), a = 0.24 * min(1, m.life / 0.08) * (1 - u) * (1 - u)
            put(SIMD2(m.x, m.y), SIMD2(rr * 2, 0), SIMD2(0, rr * 2), a, UInt32(pc.soft), rgba8(226, 212, 172))
        }
        // drifting motes of pollen
        for m in motes {
            let a = (0.45 + 0.4 * sin(m.life * m.tw)) * 0.7
            put(SIMD2(m.x, m.y), SIMD2(m.r * 6, 0), SIMD2(0, m.r * 6), a * 0.25, UInt32(pc.disc), rgba8(255, 250, 225))
            put(SIMD2(m.x, m.y), SIMD2(m.r * 2, 0), SIMD2(0, m.r * 2), a, UInt32(pc.disc), rgba8(255, 250, 225))
        }
        return n
    }

    /// The soft shadow the cursor casts while it hovers over the grass: x, y, radius, alpha.
    var cursorShadow: SIMD4<Float> {
        guard hadCursor, pres > 0.01 else { return .zero }
        return SIMD4(cx + 9, cy + 13, 38 + 10 * min(1, spd / 900), 0.2 * pres)
    }

    /// Upper bound on sprites per frame.
    var instanceCapacity: Int { objs.count * 5 + faded.count + 300 * 3 + 200 + motes.count * 2 + dew.count * 4 + 64 * 3 + 64 }
}
