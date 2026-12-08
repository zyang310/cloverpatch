// Bake: draws each style's artwork with the design's own canvas code and saves it as
// Resources/styles/<key>/{atlas.png, ground.jpg, meta.json}.
//
// Run from the repository root:  swift run Bake            (all styles)
//                                swift run Bake "Botanical real"

import AppKit
import WebKit

let allStyles = ["Illustrated", "Paper sticker", "Botanical real"]
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

func loadPage() -> String {
    guard let design = try? String(contentsOf: root.appendingPathComponent("design/patch.dc.html"), encoding: .utf8),
          let bake = try? String(contentsOf: root.appendingPathComponent("tools/bake.js"), encoding: .utf8)
    else { fail("Run from the repository root (needs design/patch.dc.html and tools/bake.js).") }
    guard let open = design.range(of: "<script type=\"text/x-dc\""),
          let start = design.range(of: ">", range: open.upperBound..<design.endIndex),
          let end = design.range(of: "</script>", range: start.upperBound..<design.endIndex)
    else { fail("Could not find the component script in design/patch.dc.html.") }
    let component = String(design[start.upperBound..<end.lowerBound])
    let stub = "class DCLogic { constructor(props) { this.props = props || {}; this.state = {}; } setState(s) { Object.assign(this.state, s); } }"
    return "<!doctype html><html><body><script>\(stub)</script><script>\(component)</script><script>\(bake)</script></body></html>"
}

func dataFromURL(_ s: String) -> Data {
    guard let comma = s.firstIndex(of: ","), let d = Data(base64Encoded: String(s[s.index(after: comma)...])) else { fail("Bad data URL") }
    return d
}

final class Baker: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    let styles: [String]
    var web: WKWebView!
    init(styles: [String]) { self.styles = styles }

    func applicationDidFinishLaunching(_ n: Notification) {
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        web.navigationDelegate = self
        web.loadHTMLString(loadPage(), baseURL: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            for style in styles {
                let t0 = Date()
                do {
                    let res = try await web.callAsyncJavaScript("return bakeStyle(name)", arguments: ["name": style], contentWorld: .page)
                    guard let dict = res as? [String: Any], let atlas = dict["atlas"] as? String,
                          let ground = dict["ground"] as? String, let meta = dict["meta"] as? [String: Any],
                          let key = meta["key"] as? String else { fail("Unexpected bake result for \(style)") }
                    let dir = root.appendingPathComponent("Resources/styles/\(key)")
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try dataFromURL(atlas).write(to: dir.appendingPathComponent("atlas.png"))
                    try dataFromURL(ground).write(to: dir.appendingPathComponent("ground.jpg"))
                    let json = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
                    try json.write(to: dir.appendingPathComponent("meta.json"))
                    print(String(format: "baked %@ → styles/%@ (%.1fs)", style, key, Date().timeIntervalSince(t0)))
                } catch {
                    fail("Baking \(style) failed: \(error)")
                }
            }
            NSApp.terminate(nil)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail("Load failed: \(error)") }
}

let args = Array(CommandLine.arguments.dropFirst())
let chosen = args.isEmpty ? allStyles : args
for s in chosen where !allStyles.contains(s) { fail("Unknown style \(s). Choose from: \(allStyles.joined(separator: ", "))") }

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let baker = Baker(styles: chosen)
app.delegate = baker
app.run()
