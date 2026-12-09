import AppKit
import WebKit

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

    @objc private func screensChanged() { build() }

    @objc private func reloadAll() {
        for w in windows { if let web = w.contentView as? WKWebView, let screen = w.screen { web.load(URLRequest(url: Wallpaper.pageURL(for: screen))) } }
    }

    private func build() {
        windows.forEach { $0.orderOut(nil) }
        windows = NSScreen.screens.map { screen in
            let w = WallpaperWindow(screen: screen)
            let web = WKWebView(frame: NSRect(origin: .zero, size: screen.frame.size), configuration: WKWebViewConfiguration())
            web.setValue(false, forKey: "drawsBackground")   // no white flash while loading
            web.navigationDelegate = self
            web.autoresizingMask = [.width, .height]
            web.load(URLRequest(url: Wallpaper.pageURL(for: screen)))
            w.contentView = web
            w.orderFront(nil)
            return w
        }
    }

    /// The page URL plus where the menu bar and Dock sit on this screen, so the page keeps clear of them.
    static func pageURL(for screen: NSScreen) -> URL {
        let f = screen.frame, v = screen.visibleFrame
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.queryItems = [("t", f.maxY - v.maxY), ("r", f.maxX - v.maxX), ("b", v.minY - f.minY), ("l", v.minX - f.minX)]
            .map { URLQueryItem(name: $0.0, value: String(Int($0.1.rounded()))) }
        return c.url!
    }

    private func retry(_ web: WKWebView) {
        let target = web.url ?? url
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { web.load(URLRequest(url: target)) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { retry(webView) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { retry(webView) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }
}

let app = NSApplication.shared
let delegate = Wallpaper()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
