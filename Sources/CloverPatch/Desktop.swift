import AppKit
import MetalKit

/// Watches the other apps' windows, so they can press the grass and land on it with a gust.
/// Only window positions are read (no titles, no contents), which needs no permission.
final class WindowTracker {
    struct Win { var id: Int; var rect: CGRect; var moving: Bool }   // rect in global top-left coordinates
    private(set) var windows: [Win] = []
    private var lastSeen: [Int: (rect: CGRect, changed: CFTimeInterval)] = [:]
    private var timer: Timer?
    private let me = getpid()
    // a drag: the left button is held and windows that moved since it went down are "lifted"
    private var buttonDown = false
    private var dragged: Set<Int> = []
    private var lastPoll: CFTimeInterval = 0

    func start() {
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 12, repeats: true) { [weak self] _ in self?.poll() }
        timer?.tolerance = 0.02
    }
    func stop() { timer?.invalidate(); timer = nil }

    /// Called every frame. Watching the mouse button (no permission needed) means a dragged window
    /// lands the moment it is let go, instead of after it has been seen standing still.
    func tick() {
        let down = NSEvent.pressedMouseButtons & 1 != 0
        let now = CACurrentMediaTime()
        if down != buttonDown {
            buttonDown = down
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
        var out: [Win] = []
        var seen: [Int: (rect: CGRect, changed: CFTimeInterval)] = [:]
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? Int32) != me,
                  let id = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (w[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.05 else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.width < 60 || r.height < 40 { continue }
            var changed: CFTimeInterval = 0
            if let prev = lastSeen[id] {
                changed = prev.rect.origin == r.origin ? prev.changed : now
                if buttonDown && prev.rect.origin != r.origin { dragged.insert(id) }
            }
            seen[id] = (r, changed)
            // held by the mouse: lifted until the button is released, even if it pauses mid-drag;
            // moved some other way (keyboard, window tools): lifted while it keeps moving
            let moving = dragged.contains(id) || (!buttonDown && now - changed < 0.2)
            out.append(Win(id: id, rect: r, moving: moving))
        }
        lastSeen = seen
        windows = out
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
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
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
                return r.intersects(bounds) ? DeskWindow(id: w.id, rect: r, moving: w.moving) : nil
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
        if view.isPaused != stop {
            view.isPaused = stop
            if !stop { renderer.resetClock() }
        }
    }
}
