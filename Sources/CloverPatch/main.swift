import AppKit
import ImageIO
import UniformTypeIdentifiers

// Clover Patch: a live wallpaper of a clover patch seen from above.
//
//   CloverPatch                      run as a menu bar app, drawing on every screen's desktop
//   CloverPatch --snapshot out.png   render one frame to a PNG and quit (for checking the look)
//       [--size 1512x982] [--scale 2] [--style "Botanical real"] [--sweep] [--seconds 2]
//       [--saved: use your saved settings] [--land: the windows land as if just dropped]
//       [--release: a screen-sized window lies over it all, then goes away; --seconds counts from then]

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    exit(Snapshot.run(out: args[i + 1], args: args))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

// MARK: - app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var settings = Settings.load()
    private var screens: [ScreenPatch] = []
    private let tracker = WindowTracker()
    private var statusItem: NSStatusItem!
    private var paused = false
    private var asleep = false
    private var monitors: [Any] = []
    private var downAt: NSPoint?
    private var toast: NSPanel?

    func applicationDidFinishLaunching(_ n: Notification) {
        tracker.start()
        buildScreens()
        setUpMenu()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(sleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(sleep), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        ws.addObserver(self, selector: #selector(wake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(wake), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        // clicks on the desktop make clovers flower (mouse clicks can be watched without any permission)
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp], handler: { [weak self] e in self?.mouse(e) }) {
            monitors.append(m)
        }
    }

    private func buildScreens() {
        screens.forEach { $0.close() }
        screens = []
        for s in NSScreen.screens {
            do {
                let sp = try ScreenPatch(screen: s, settings: settings, tracker: tracker)
                sp.renderer.onFound = { [weak self] in self?.showToast() }
                sp.setPaused(paused || asleep)
                screens.append(sp)
            } catch {
                NSLog("Clover Patch: couldn't start on a screen: \(error)")
            }
        }
    }

    @objc private func screensChanged() { buildScreens() }
    @objc private func sleep() { asleep = true; screens.forEach { $0.setPaused(true) } }
    @objc private func wake() { asleep = false; screens.forEach { $0.setPaused(paused) } }

    private func mouse(_ e: NSEvent) {
        let p = NSEvent.mouseLocation
        if e.type == .leftMouseDown { downAt = p; return }
        guard let d = downAt, hypot(p.x - d.x, p.y - d.y) < 6 else { downAt = nil; return }
        downAt = nil
        screens.forEach { $0.click(at: p) }
    }

    private func change(_ edit: (inout Settings) -> Void) {
        let old = settings
        edit(&settings)
        guard settings != old else { return }
        settings.save()
        for s in screens {
            if settings.needsRebuild(from: old) {
                try? s.renderer.rebuild(size: s.screen.frame.size, settings: settings)
            } else {
                s.renderer.apply(settings: settings)
            }
        }
        refreshMenu()
    }

    // MARK: menu

    private var styleItems: [NSMenuItem] = []
    private var lightItems: [NSMenuItem] = []
    private var blossomItem: NSMenuItem!
    private var pauseItem: NSMenuItem!
    private var sliders: [(SliderView, WritableKeyPath<Settings, Float>)] = []

    private func setUpMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let b = statusItem.button {
            b.image = cloverGlyph()
            b.image?.accessibilityDescription = "Clover Patch"
        }
        let menu = NSMenu()
        menu.delegate = self

        let styleMenu = NSMenu()
        for s in Settings.styles {
            let it = NSMenuItem(title: s, action: #selector(pickStyle(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = s
            styleMenu.addItem(it); styleItems.append(it)
        }
        let styleRoot = NSMenuItem(title: "Style", action: nil, keyEquivalent: ""); styleRoot.submenu = styleMenu
        menu.addItem(styleRoot)

        let lightMenu = NSMenu()
        for l in Settings.lights {
            let it = NSMenuItem(title: l, action: #selector(pickLight(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = l
            lightMenu.addItem(it); lightItems.append(it)
        }
        let lightRoot = NSMenuItem(title: "Light", action: nil, keyEquivalent: ""); lightRoot.submenu = lightMenu
        menu.addItem(lightRoot)

        blossomItem = NSMenuItem(title: "Blossoms", action: #selector(toggleBlossoms), keyEquivalent: "")
        blossomItem.target = self
        menu.addItem(blossomItem)
        menu.addItem(.separator())

        func slider(_ title: String, _ key: WritableKeyPath<Settings, Float>, _ lo: Float, _ hi: Float, _ step: Float, _ fmt: @escaping (Float) -> String, live: Bool = true) {
            let v = SliderView(title: title, min: lo, max: hi, step: step, format: fmt, live: live)
            v.onChange = { [weak self] x in self?.change { $0[keyPath: key] = x } }
            let it = NSMenuItem(); it.view = v
            menu.addItem(it); sliders.append((v, key))
        }
        let pct = { (x: Float) in "\(Int(x))%" }, dec = { (x: Float) in String(format: "%.2f", x) }
        slider("Density", \.density, 60, 140, 10, pct, live: false)
        slider("Clover size", \.size, 60, 100, 5, pct, live: false)
        slider("Breeze", \.breeze, 0, 1, 0.05, dec)
        slider("Trail", \.trail, 2, 15, 1, { "\(Int($0))s" })
        slider("Wave", \.wave, 0, 2, 0.1, { String(format: "%.1f", $0) })
        slider("Reach", \.reach, 60, 320, 20, { "\(Int($0))pt" })
        slider("Haze", \.haze, 0, 1, 0.05, dec)
        slider("Film grain", \.grain, 0, 0.4, 0.02, dec)
        menu.addItem(.separator())

        pauseItem = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "p")
        pauseItem.target = self
        menu.addItem(pauseItem)
        let reset = NSMenuItem(title: "Reset to Defaults", action: #selector(resetDefaults), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Clover Patch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        refreshMenu()
    }

    func menuWillOpen(_ menu: NSMenu) { refreshMenu() }

    private func refreshMenu() {
        styleItems.forEach { $0.state = ($0.representedObject as? String) == settings.style ? .on : .off }
        lightItems.forEach { $0.state = ($0.representedObject as? String) == settings.light ? .on : .off }
        blossomItem?.state = settings.blossoms ? .on : .off
        pauseItem?.title = paused ? "Resume" : "Pause"
        sliders.forEach { $0.0.value = settings[keyPath: $0.1] }
    }

    @objc private func pickStyle(_ it: NSMenuItem) { if let s = it.representedObject as? String { change { $0.style = s } } }
    @objc private func pickLight(_ it: NSMenuItem) { if let s = it.representedObject as? String { change { $0.light = s } } }
    @objc private func toggleBlossoms() { change { $0.blossoms.toggle() } }
    @objc private func resetDefaults() { change { $0 = Settings() } }
    @objc private func togglePause() {
        paused.toggle()
        screens.forEach { $0.setPaused(paused || asleep) }
        refreshMenu()
    }

    // MARK: the four-leaf clover

    private func showToast() {
        toast?.close()
        guard let screen = NSScreen.main else { return }
        let label = NSTextField(labelWithString: "A four-leaf clover — pressed into your collection.")
        label.font = NSFontManager.shared.convert(NSFont(name: "Georgia", size: 17) ?? .systemFont(ofSize: 17), toHaveTrait: .italicFontMask)
        label.textColor = NSColor(srgbRed: 0.29, green: 0.35, blue: 0.24, alpha: 1)
        let size = label.intrinsicContentSize
        let w = size.width + 48, h: CGFloat = 46
        let panel = NSPanel(contentRect: NSRect(x: screen.frame.midX - w / 2, y: screen.visibleFrame.minY + 40, width: w, height: h),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        let box = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(srgbRed: 1, green: 0.984, blue: 0.95, alpha: 0.94).cgColor
        box.layer?.cornerRadius = h / 2
        label.frame = NSRect(x: 24, y: (h - size.height) / 2, width: size.width, height: size.height)
        box.addSubview(label)
        panel.contentView = box
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.5; panel.animator().alphaValue = 1 }
        toast = panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.8) { [weak self, weak panel] in
            guard let panel else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.6; panel.animator().alphaValue = 0 }, completionHandler: {
                panel.close(); if self?.toast === panel { self?.toast = nil }
            })
        }
    }
}

/// A labelled slider that lives inside the menu.
final class SliderView: NSView {
    private let slider: NSSlider
    private let valueLabel = NSTextField(labelWithString: "")
    private let format: (Float) -> String
    private let step: Float
    var onChange: ((Float) -> Void)?
    var value: Float {
        get { Float(slider.doubleValue) }
        set { slider.doubleValue = Double(newValue); valueLabel.stringValue = format(newValue) }
    }

    init(title: String, min: Float, max: Float, step: Float, format: @escaping (Float) -> String, live: Bool) {
        self.format = format; self.step = step
        slider = NSSlider(value: Double(min), minValue: Double(min), maxValue: Double(max), target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 30))
        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: 13)
        label.frame = NSRect(x: 20, y: 7, width: 82, height: 17)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right
        valueLabel.frame = NSRect(x: 206, y: 8, width: 44, height: 15)
        slider.frame = NSRect(x: 102, y: 5, width: 104, height: 20)
        slider.controlSize = .small
        slider.isContinuous = live
        slider.target = self
        slider.action = #selector(moved)
        [label, slider, valueLabel].forEach(addSubview)
        autoresizingMask = [.width]
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func moved() {
        let v = (Float(slider.doubleValue) / step).rounded() * step
        valueLabel.stringValue = format(v)
        onChange?(v)
    }
}

// MARK: - snapshots

enum Snapshot {
    static func run(out: String, args: [String]) -> Int32 {
        func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        var size = CGSize(width: 1512, height: 982)
        if let s = arg("--size"), let x = s.firstIndex(of: "x"), let w = Double(s[..<x]), let h = Double(s[s.index(after: x)...]) { size = CGSize(width: w, height: h) }
        let scale = Double(arg("--scale") ?? "2") ?? 2
        var settings = args.contains("--saved") ? Settings.load() : Settings()
        if let st = arg("--style") { settings.style = st }
        if let l = arg("--light") { settings.light = l }
        let seconds = Double(arg("--seconds") ?? "2") ?? 2
        do {
            let r = try Renderer(size: size, settings: settings)
            let p = r.patch
            // two windows, where the design had them
            let kx = size.width / 1440, ky = size.height / 900
            if args.contains("--land") { p.setWindows([]) }   // the windows then land, as if just let go
            p.setWindows([
                DeskWindow(id: 1, rect: CGRect(x: 790 * kx, y: 130 * ky, width: 500, height: 330), moving: false),
                DeskWindow(id: 2, rect: CGRect(x: 160 * kx, y: 520 * ky, width: 330, height: 220), moving: false),
            ])
            let dt: Float = 1.0 / 60
            if args.contains("--release") {
                // a big window (an app filling the screen) lies over everything, then goes away
                let big = DeskWindow(id: 3, rect: CGRect(x: 0, y: 33, width: size.width, height: size.height - 33), moving: false)
                p.setWindows(p.deskWindows + [big])
                for _ in 0..<180 { p.step(dt) }
                p.setWindows(p.deskWindows.filter { $0.id != 3 })
            }
            for _ in 0..<Int(seconds * 60) { p.step(dt) }
            if args.contains("--idle-report") {
                for k in 0..<600 { p.step(dt); if k % 60 == 0 { print(String(format: "t=%.1fs busy %d  ", Float(k) / 60 + Float(seconds), p.busy) + p.debugInfo) } }
            }
            if args.contains("--sweep") {
                var now = 0.0
                for k in 0...50 {
                    let u = Float(k) / 50
                    p.pointerMove(SIMD2(Float(size.width) * (0.12 + 0.5 * u), Float(size.height) * (0.42 + 0.12 * u)), now: now)
                    now += 1.0 / 60
                    p.step(dt)
                }
                for _ in 0..<12 { p.step(dt) }
            }
            let t0 = CACurrentMediaTime()
            guard let img = r.snapshot(pixelWidth: Int(size.width * scale), pixelHeight: Int(size.height * scale)) else { return 1 }
            let ms = (CACurrentMediaTime() - t0) * 1000
            let url = URL(fileURLWithPath: out)
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return 1 }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
            print(String(format: "wrote %@ — %d clovers, first frame %.1f ms", out, p.objs.count, ms))
            return 0
        } catch {
            FileHandle.standardError.write("snapshot failed: \(error)\n".data(using: .utf8)!)
            return 1
        }
    }
}

/// The menu bar mark, matching the app icon and the website: a four-leaf clover tilted a little,
/// with leaves of slightly different sizes and a curved stem, so it never reads as a plus sign.
/// Drawn in a 42-unit box centred on the clover; a template image, so macOS tints it.
func cloverGlyph(size: CGFloat = 18) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
        let toRect = NSAffineTransform()
        toRect.translateX(by: rect.midX, yBy: rect.midY)
        toRect.scale(by: rect.width / 42)
        NSColor.black.setFill()

        // one leaflet: heart-shaped, its notch outward and its tip at the centre
        func leaf(_ degrees: CGFloat, _ scale: CGFloat) {
            let p = NSBezierPath()
            p.move(to: .zero)
            p.curve(to: NSPoint(x: -10, y: -15), controlPoint1: NSPoint(x: -4, y: -2), controlPoint2: NSPoint(x: -11, y: -8))
            p.curve(to: NSPoint(x: 0, y: -18), controlPoint1: NSPoint(x: -9, y: -20), controlPoint2: NSPoint(x: -3, y: -20.5))
            p.curve(to: NSPoint(x: 10, y: -15), controlPoint1: NSPoint(x: 3, y: -20.5), controlPoint2: NSPoint(x: 9, y: -20))
            p.curve(to: .zero, controlPoint1: NSPoint(x: 11, y: -8), controlPoint2: NSPoint(x: 4, y: -2))
            p.close()
            let t = NSAffineTransform()
            t.append(toRect as AffineTransform)
            t.translateX(by: -1.5, yBy: -2)
            t.rotate(byDegrees: -14 + degrees)
            t.scale(by: scale)
            p.transform(using: t as AffineTransform)
            p.fill()
        }
        leaf(30, 0.9); leaf(118, 0.84); leaf(212, 0.93); leaf(298, 0.86)

        let stem = NSBezierPath()
        stem.move(to: NSPoint(x: -2.4, y: -1.2))
        stem.curve(to: NSPoint(x: 7.4, y: 16.6), controlPoint1: NSPoint(x: -0.8, y: 5.2), controlPoint2: NSPoint(x: 1.6, y: 11.2))
        stem.line(to: NSPoint(x: 9.1, y: 15))
        stem.curve(to: NSPoint(x: 0.3, y: -1.6), controlPoint1: NSPoint(x: 3.9, y: 10.3), controlPoint2: NSPoint(x: 1.6, y: 5))
        stem.close()
        stem.transform(using: toRect as AffineTransform)
        stem.fill()
        return true
    }
    image.isTemplate = true
    return image
}
