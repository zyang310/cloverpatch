import AppKit
import MetalKit

/// Watches the other apps' windows, so they can press the grass and land on it with a gust.
/// Only window positions are read (no titles, no contents), which needs no permission.
final class WindowTracker {
    struct Win {
        var id: Int; var rect: CGRect      // rect in global top-left coordinates
        var moving: Bool
        var quiet = false                  // moving, but not by a mouse drag (a Space sliding by, a window tool): no wave when it stops
        var opened = false                 // a window never seen before, anywhere: it lands as it opens
    }
    private(set) var windows: [Win] = []
    private var lastSeen: [Int: (rect: CGRect, changed: CFTimeInterval)] = [:]
    private var timer: Timer?
    private let me = getpid()
    // a drag: the left button is held and windows that moved since it went down are "lifted"
    private var buttonDown = false
    private var dragged: Set<Int> = []
    /// A window moved while the button was held (since it last went down): that press was a window drag.
    private(set) var movedDuringPress = false
    private var lastPoll: CFTimeInterval = 0
    // Mission Control / App Exposé: the Dock lays a screen-sized window over everything while it
    // shrinks the windows into thumbnails and back. None of that is a window moving on the desk.
    private var dock: NSRunningApplication?
    private var overviewUntil: CFTimeInterval = 0
    private var settleNext = false
    private var everSeen: Set<Int> = []    // every window id met so far, on any Space
    // screens whose desk can't be seen (covered, or a full-screen app's Space is showing)
    private var hiddenDesks: Set<ObjectIdentifier> = []
    func setDesk(_ owner: AnyObject, shown: Bool) {
        if shown { hiddenDesks.remove(ObjectIdentifier(owner)) } else { hiddenDesks.insert(ObjectIdentifier(owner)) }
    }

    // screens drawing right now; with none (paused, covered, asleep) the windows are checked only once a second
    private var drawing: Set<ObjectIdentifier> = []
    func setDrawing(_ owner: AnyObject, _ on: Bool) {
        let was = !drawing.isEmpty
        if on { drawing.insert(ObjectIdentifier(owner)) } else { drawing.remove(ObjectIdentifier(owner)) }
        if was != !drawing.isEmpty && timer != nil { schedule() }
    }
    private func schedule() {
        timer?.invalidate()
        let active = !drawing.isEmpty
        timer = Timer.scheduledTimer(withTimeInterval: active ? 1.0 / 12 : 1, repeats: true) { [weak self] _ in self?.poll() }
        timer?.tolerance = active ? 0.02 : 0.5
    }

    func start() {
        // windows that already exist (on other Spaces too) aren't "opened" when they first come into view
        if let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for w in all where (w[kCGWindowLayer as String] as? Int) == 0 { if let id = w[kCGWindowNumber as String] as? Int { everSeen.insert(id) } }
        }
        poll()
        schedule()
    }
    func stop() { timer?.invalidate(); timer = nil }

    /// Called every frame. Watching the mouse button (no permission needed) means a dragged window
    /// lands the moment it is let go, instead of after it has been seen standing still.
    func tick() {
        let down = NSEvent.pressedMouseButtons & 1 != 0
        let now = CACurrentMediaTime()
        if down != buttonDown {
            buttonDown = down
            if down { movedDuringPress = false }
            if !down {
                poll()                                  // where the windows ended up
                for id in dragged { lastSeen[id]?.changed = 0 }
                dragged = []
                windows = windows.map { var w = $0; if w.moving { w.moving = now - (lastSeen[w.id]?.changed ?? 0) < 0.2 }; return w }
            }
        } else if down && now - lastPoll > 1.0 / 30 {
            poll()                                      // follow drags closely
        }
    }

    func poll() {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
        let now = CACurrentMediaTime()
        lastPoll = now
        if overview(list) {
            if now >= overviewUntil {
                // opened from where the desk was out of sight (a full-screen app): what was last seen
                // there isn't lying on the desk, so hold an empty one
                let blind = !hiddenDesks.isEmpty
                if blind { windows = [] }
                if Renderer.debug { print("[clover] overview (Mission Control) up: holding \(blind ? "an empty desk" : "the windows as they were")") }
            }
            overviewUntil = now + 0.3
        }
        if now < overviewUntil {
            // hold the desk as it was; windows shown only in the overview (hidden apps) don't land
            dragged = []
            windows = windows.map { var w = $0; w.moving = false; return w }
            settleNext = true
            return
        }
        let settle = settleNext
        settleNext = false
        var out: [Win] = []
        var seen: [Int: (rect: CGRect, changed: CFTimeInterval)] = [:]
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let screens = NSScreen.screens.map { CGRect(x: $0.frame.minX, y: primaryH - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? Int32) != me,
                  let id = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (w[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.05 else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.width < 60 || r.height < 40 { continue }
            // a full-screen app has a Space of its own: it never lies on the desk
            if screens.contains(where: { abs($0.minX - r.minX) < 1 && abs($0.minY - r.minY) < 1 && abs($0.width - r.width) < 1 && abs($0.height - r.height) < 1 }) { continue }
            var changed: CFTimeInterval = 0
            if let prev = lastSeen[id], !settle {   // just out of an overview: wherever they are now is where they lie
                changed = prev.rect.origin == r.origin ? prev.changed : now
                if buttonDown && prev.rect.origin != r.origin { dragged.insert(id); movedDuringPress = true }
            }
            seen[id] = (r, changed)
            // held by the mouse: lifted until the button is released, even if it pauses mid-drag;
            // moved some other way (keyboard, window tools): lifted while it keeps moving
            let held = dragged.contains(id)
            let moving = held || (!buttonDown && now - changed < 0.2)
            out.append(Win(id: id, rect: r, moving: moving, quiet: moving && !held, opened: !everSeen.contains(id)))
            everSeen.insert(id)
        }
        lastSeen = seen
        if Renderer.debug {
            let d = out.map { "#\($0.id)\($0.moving ? ($0.quiet ? "~" : "↑") : "")\($0.opened ? "+" : "")[\(Int($0.rect.minX)),\(Int($0.rect.minY)) \(Int($0.rect.width))x\(Int($0.rect.height))]" }.joined(separator: " ")
            if d != lastDebug { print(String(format: "[clover] %.2f windows: ", now), d); lastDebug = d }
        }
        windows = out
    }
    private var lastDebug = ""

    /// True while Mission Control or App Exposé is up. The Dock then puts a screen-sized window on
    /// layer 18 (its layer-20 one lingers after a full-screen app comes or goes, so it doesn't count).
    private func overview(_ list: [[String: Any]]) -> Bool {
        if dock == nil || dock!.isTerminated {
            dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        }
        guard let pid = dock?.processIdentifier else { return false }
        let sizes = NSScreen.screens.map(\.frame.size)
        for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int ?? 0) == 18 {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let ww = b["Width"] ?? 0, hh = b["Height"] ?? 0
            if sizes.contains(where: { ww >= $0.width - 1 && hh >= $0.height - 1 }) { return true }
        }
        return false
    }
}

/// A borderless window that sits at the desktop level: above the wallpaper picture, below the icons.
final class WallpaperWindow: NSWindow {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        // (.ignoresCycle or .fullScreenNone keep a desktop-level window off screen on macOS 26)
        collectionBehavior = [.canJoinAllSpaces, .stationary]
        ignoresMouseEvents = true
        isOpaque = true
        hasShadow = false
        backgroundColor = .black
        isReleasedWhenClosed = false
        setFrame(screen.frame, display: false)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// One screen: its wallpaper window, Metal view and patch.
final class ScreenPatch: NSObject {
    let screen: NSScreen
    let window: WallpaperWindow
    let view: MTKView
    let renderer: Renderer
    private weak var tracker: WindowTracker?
    private var paused = false

    init(screen: NSScreen, settings: Settings, tracker: WindowTracker) throws {
        self.screen = screen
        self.tracker = tracker
        window = WallpaperWindow(screen: screen)
        view = MTKView(frame: NSRect(origin: .zero, size: screen.frame.size), device: GPU.shared.device)
        view.colorPixelFormat = GPU.format
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 30
        view.autoResizeDrawable = true
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        (view.layer as? CAMetalLayer)?.maximumDrawableCount = 2
        renderer = try Renderer(size: screen.frame.size, settings: settings)
        super.init()
        view.delegate = renderer
        renderer.input = { [weak self] patch in self?.feed(patch) }
        window.contentView = view
        window.orderFrontRegardless()
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        // switching Spaces (into or out of a full-screen app) can change what's visible
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(occlusionChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        tracker?.setDrawing(self, false)
        view.isPaused = true
        window.orderOut(nil)
        window.close()
    }

    /// Local coordinates of this screen: points from its top-left corner, y down.
    private var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? screen.frame.height }
    private var topLeftInGlobal: CGPoint { CGPoint(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY) }

    func local(fromCocoa p: NSPoint) -> SIMD2<Float> {
        SIMD2(Float(p.x - screen.frame.minX), Float(screen.frame.maxY - p.y))
    }

    /// True when a click or cursor at this Cocoa point is over the grass of this screen.
    func isOverGrass(_ p: NSPoint) -> Bool {
        guard screen.frame.contains(p), screen.visibleFrame.contains(p) else { return false }
        return !renderer.patch.covered(local(fromCocoa: p))
    }

    private func feed(_ patch: Patch) {
        if let tracker {
            tracker.tick()
            let o = topLeftInGlobal
            let bounds = CGRect(origin: .zero, size: screen.frame.size)
            patch.setWindows(tracker.windows.compactMap { w in
                let r = w.rect.offsetBy(dx: -o.x, dy: -o.y)
                return r.intersects(bounds) ? DeskWindow(id: w.id, rect: r, moving: w.moving, quiet: w.quiet, opened: w.opened) : nil
            })
        }
        // like pointer events in the design: only report the cursor when it moves
        let m = NSEvent.mouseLocation
        if isOverGrass(m) {
            if !inside || m != lastMouse { patch.pointerMove(local(fromCocoa: m), now: CACurrentMediaTime()) }
            inside = true
        } else {
            if inside { patch.pointerLeave() }
            inside = false
        }
        lastMouse = m
    }
    private var inside = false
    private var lastMouse = NSPoint(x: -1, y: -1)

    /// A rectangle dragged out on the desktop from `a` to `b` (Cocoa points) was let go.
    func stamp(from a: NSPoint, to b: NSPoint) {
        let p = local(fromCocoa: a), q = local(fromCocoa: b)
        let r = CGRect(x: CGFloat(min(p.x, q.x)), y: CGFloat(min(p.y, q.y)), width: CGFloat(abs(p.x - q.x)), height: CGFloat(abs(p.y - q.y)))
        guard r.intersects(CGRect(origin: .zero, size: screen.frame.size)) else { return }
        renderer.patch.stamp(r)
    }

    func click(at p: NSPoint) {
        guard isOverGrass(p) else { return }
        renderer.patch.click(local(fromCocoa: p))
    }

    func setPaused(_ p: Bool) {
        paused = p
        updatePause()
    }

    @objc private func occlusionChanged() { updatePause() }

    private func updatePause() {
        let hidden = !window.occlusionState.contains(.visible)
        let stop = paused || hidden
        if !paused { tracker?.setDesk(self, shown: !hidden) }
        tracker?.setDrawing(self, !stop)
        if Renderer.debug { print("[clover] screen \(screen.localizedName): \(stop ? "paused" : "drawing") (paused \(paused), hidden \(hidden))"); fflush(stdout) }
        if view.isPaused != stop {
            view.isPaused = stop
            if stop {
                // nothing to show: give back the screen-sized buffers until it is seen again
                view.releaseDrawables()
                renderer.releaseCaches()
            } else { renderer.resetClock() }
        }
    }
}
