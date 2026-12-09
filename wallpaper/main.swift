import AppKit
import WebKit
import ObjectiveC

// whats-my-mac-doing wallpaper: shows the live wallpaper page behind the desktop icons on every
// screen and every Space. It never takes clicks or focus and has no Dock icon.
//
//   whats-my-mac-doing-wallpaper [URL]     default http://127.0.0.1:4777/wall
//
// If the page cannot load (collector not running yet), it retries every 10 seconds.

let url = URL(string: CommandLine.arguments.dropFirst().first ?? ProcessInfo.processInfo.environment["WMMD_WALL_URL"]
    ?? "http://127.0.0.1:4777/wall")!

/// A borderless window that sits between the system wallpaper and the desktop icons.
final class WallpaperWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) - 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        ignoresMouseEvents = true
        isOpaque = true
        hasShadow = false
        backgroundColor = NSColor(red: 0.008, green: 0.024, blue: 0.039, alpha: 1)
        isReleasedWhenClosed = false
    }
}

final class Wallpaper: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    private var windows: [WallpaperWindow] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        build()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // After sleep the page may have lost its stream; reload to be sure.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(reloadAll),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
    }

    private var builtFor: [NSRect] = []
    private var pending: DispatchWorkItem?

    /// macOS sends this for real display changes, but also whenever the Dock or menu bar changes
    /// size: opening an app or restoring a minimized window adds or removes a Dock icon. Rebuilding
    /// the windows then made the wallpaper flash and reload. Now: wait for things to settle, rebuild
    /// only if the screens themselves changed, and otherwise just tell the page the new insets.
    @objc private func screensChanged() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if NSScreen.screens.map(\.frame) != self.builtFor {
                log("screens changed: rebuilding")
                self.build()
            } else {
                self.updateInsets()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func updateInsets() {
        for w in windows {
            guard let web = w.contentView as? WKWebView, let screen = w.screen else { continue }
            let i = Wallpaper.insets(for: screen)
            web.evaluateJavaScript("window.setInsets && setInsets(\(i.t), \(i.r), \(i.b), \(i.l))")
        }
    }

    @objc private func reloadAll() {
        for w in windows { if let web = w.contentView as? WKWebView, let screen = w.screen { web.load(URLRequest(url: Wallpaper.pageURL(for: screen))) } }
    }

    private func build() {
        windows.forEach { $0.orderOut(nil) }
        builtFor = NSScreen.screens.map(\.frame)
        windows = NSScreen.screens.map { screen in
            let w = WallpaperWindow(screen: screen)
            let web = WKWebView(frame: NSRect(origin: .zero, size: screen.frame.size), configuration: WKWebViewConfiguration())
            web.setValue(false, forKey: "drawsBackground")   // no white flash while loading
            web.navigationDelegate = self
            web.autoresizingMask = [.width, .height]
            Wallpaper.keepDrawingWhenCovered(web)
            web.load(URLRequest(url: Wallpaper.pageURL(for: screen)))
            w.contentView = web
            w.orderFront(nil)
            return w
        }
    }

    /// Where the menu bar and Dock sit on this screen, in points.
    static func insets(for screen: NSScreen) -> (t: Int, r: Int, b: Int, l: Int) {
        let f = screen.frame, v = screen.visibleFrame
        return (Int((f.maxY - v.maxY).rounded()), Int((f.maxX - v.maxX).rounded()),
                Int((v.minY - f.minY).rounded()), Int((v.minX - f.minX).rounded()))
    }

    /// The page URL plus the menu bar and Dock insets, so the page keeps clear of them.
    static func pageURL(for screen: NSScreen) -> URL {
        let i = insets(for: screen)
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.queryItems = [("t", i.t), ("r", i.r), ("b", i.b), ("l", i.l)].map { URLQueryItem(name: $0.0, value: String($0.1)) }
        return c.url!
    }

    /// WebKit stops drawing a page whose window is fully covered and redraws it a moment late when
    /// the window is uncovered, which shows as a flash on the desktop. A wallpaper is covered most
    /// of the time, so turn that off (private WebKit setting; skipped if a macOS update removes it).
    static func keepDrawingWhenCovered(_ web: WKWebView) {
        let sel = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard web.responds(to: sel), let m = class_getInstanceMethod(type(of: web), sel) else {
            log("occlusion setting not available")
            return
        }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(m), to: Setter.self)(web, sel, false)
    }

    private func retry(_ web: WKWebView) {
        let target = web.url ?? url
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { web.load(URLRequest(url: target)) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { retry(webView) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { retry(webView) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }
}

func log(_ s: String) { FileHandle.standardError.write(("\(Date()) \(s)\n").data(using: .utf8)!) }

let app = NSApplication.shared
let delegate = Wallpaper()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
