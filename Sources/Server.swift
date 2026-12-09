import Foundation
import Network

/// One browser connection. Plain requests are answered and closed; /events stays open as a
/// server-sent-events stream.
final class Client {
    let conn: NWConnection
    private var pending = 0
    private var closed = false
    var onClose: ((Client) -> Void)?

    init(conn: NWConnection) { self.conn = conn }

    func sendEvent(_ name: String, _ json: [UInt8]) {
        guard !closed else { return }
        // A stalled browser tab must not make the monitor buffer without bound.
        if pending > 10 { close(); return }
        var d = Data(capacity: json.count + 32)
        d.append(contentsOf: Array("event: \(name)\ndata: ".utf8))
        d.append(contentsOf: json)
        d.append(contentsOf: [10, 10])
        pending += 1
        conn.send(content: d, completion: .contentProcessed { [weak self] err in
            guard let self = self else { return }
            self.pending -= 1
            if err != nil { self.close() }
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        conn.cancel()
        onClose?(self)
    }
}

final class Server {
    let queue: DispatchQueue
    let port: UInt16
    let webDir: URL
    let collector: Collector
    private var listener: NWListener?
    private var allowedHosts: Set<String>

    // Remote viewing over Tailscale: a second listener on this Mac's Tailscale address, which only
    // accepts connections from the peers listed in remote-peers.conf. Tailscale authenticates
    // peer addresses, so the check cannot be spoofed from inside the tailnet.
    private let allowedPeers: Set<String>
    private var tailscaleListener: NWListener?
    private var tailscaleIP: String?
    private let shortName = ProcessInfo.processInfo.hostName.lowercased()
        .replacingOccurrences(of: ".local", with: "")

    init(queue: DispatchQueue, port: UInt16, webDir: URL, collector: Collector, allowedPeers: Set<String> = []) {
        self.allowedPeers = allowedPeers
        self.queue = queue
        self.port = port
        self.webDir = webDir
        self.collector = collector
        allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"]
    }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Bind to the loopback address only: the page is for this Mac, not the network.
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.stateUpdateHandler = { [port] state in
            switch state {
            case .ready:
                logLine("whats-my-mac-doing listening on http://127.0.0.1:\(port)")
            case .failed(let err):
                logLine("listener failed on port \(port): \(err)")
                exit(1)
            default: break
            }
        }
        l.start(queue: queue)
        listener = l
        if !allowedPeers.isEmpty {
            bindTailscale()
            // Tailscale may come up after us (at login) or change address: check every 30 seconds.
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 30, repeating: .seconds(30))
            t.setEventHandler { [weak self] in self?.bindTailscale() }
            t.resume()
            retryTimer = t
        }
    }

    private var retryTimer: DispatchSourceTimer?

    /// This Mac's Tailscale IPv4 address (100.64.0.0/10 on a utun interface), if Tailscale is up.
    static func findTailscaleIP() -> String? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cur {
            defer { cur = ifa.pointee.ifa_next }
            guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ifa.pointee.ifa_name).hasPrefix("utun") else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let b = withUnsafeBytes(of: addr) { Array($0) }
            if b[0] == 100 && (b[1] & 0xC0) == 64 { return "\(b[0]).\(b[1]).\(b[2]).\(b[3])" }
        }
        return nil
    }

    private func bindTailscale() {
        let ip = Server.findTailscaleIP()
        if ip == tailscaleIP, tailscaleListener != nil { return }
        tailscaleListener?.cancel()
        tailscaleListener = nil
        tailscaleIP = ip
        guard let ip = ip else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!)
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.stateUpdateHandler = { [weak self, port, peers = allowedPeers] state in
            switch state {
            case .ready:
                logLine("also listening on http://\(ip):\(port) for \(peers.sorted().joined(separator: ", "))")
            case .failed(let err):
                logLine("tailscale listener failed: \(err); retrying in 30 s")
                self?.tailscaleListener = nil
            default: break
            }
        }
        l.start(queue: queue)
        tailscaleListener = l
    }

    /// Loopback always; otherwise only an allowed Tailscale peer.
    private func peerAllowed(_ conn: NWConnection) -> Bool {
        guard case let .hostPort(host, _) = conn.endpoint else { return false }
        var h = "\(host)"
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
        if h == "127.0.0.1" || h == "::1" { return true }
        return allowedPeers.contains(h)
    }

    /// Host header check (protects against DNS rebinding): this Mac's own names only.
    private func hostAllowed(_ host: String) -> Bool {
        if allowedHosts.contains(host) { return true }
        guard !allowedPeers.isEmpty else { return false }
        let name = host.hasSuffix(":\(port)") ? String(host.dropLast(":\(port)".count)) : host
        if let ip = tailscaleIP, name == ip { return true }
        if name == shortName { return true }
        return name.hasPrefix(shortName + ".") && name.hasSuffix(".ts.net")
    }

    private func accept(_ conn: NWConnection) {
        guard peerAllowed(conn) else {
            logLine("refused connection from \(conn.endpoint)")
            conn.cancel()
            return
        }
        let c = Client(conn: conn)
        conn.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: c.close()
            default: break
            }
        }
        conn.start(queue: queue)
        readRequest(c, buffer: Data())
    }

    private func readRequest(_ c: Client, buffer: Data) {
        c.conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, err in
            guard let self = self else { return }
            var buf = buffer
            if let data = data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.handle(c, head: buf.subdata(in: 0..<end.lowerBound))
            } else if err != nil || done || buf.count > 32768 {
                c.close()
            } else {
                self.readRequest(c, buffer: buf)
            }
        }
    }

    private func respond(_ c: Client, status: String, type: String, body: Data, extra: String = "") {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\(extra)\r\n"
        var d = Data(head.utf8)
        d.append(body)
        c.conn.send(content: d, completion: .contentProcessed { _ in c.close() })
    }

    private func handle(_ c: Client, head: Data) {
        let text = String(decoding: head, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return respond(c, status: "400 Bad Request", type: "text/plain", body: Data("bad request".utf8)) }
        let method = String(parts[0])
        var path = String(parts[1])
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }

        // Refuse requests addressed to any other host name (protects against DNS rebinding).
        let host = lines.dropFirst().first { $0.lowercased().hasPrefix("host:") }
            .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        guard hostAllowed(host) else {
            return respond(c, status: "403 Forbidden", type: "text/plain", body: Data("forbidden host".utf8))
        }
        guard method == "GET" || method == "HEAD" else {
            return respond(c, status: "405 Method Not Allowed", type: "text/plain", body: Data("GET only".utf8))
        }

        switch path {
        case "/events":
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\nretry: 1500\n\n"
            c.conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            c.onClose = { [weak self] client in self?.collector.removeClient(client) }
            collector.addClient(c)
            watchForClose(c)
        case "/api/snapshot":
            respond(c, status: "200 OK", type: "application/json", body: Data(collector.snapshot()))
        case "/api/version":
            // Newest modification time of the page's files: open pages reload when it changes.
            respond(c, status: "200 OK", type: "text/plain", body: Data(webVersion().utf8))
        case "/wall":
            serveStatic(c, path: "/index.html")   // the page switches to wallpaper mode itself
        case "/api/health":
            let body = "{\"ok\":true,\"clients\":\(collector.clientCount),\"live\":\(collector.live)}"
            respond(c, status: "200 OK", type: "application/json", body: Data(body.utf8))
        default:
            serveStatic(c, path: path == "/" ? "/index.html" : path)
        }
    }

    /// An SSE client never sends again; a finished read means the tab went away.
    private func watchForClose(_ c: Client) {
        c.conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, done, err in
            if done || err != nil { c.close() } else { self?.watchForClose(c) }
        }
    }

    private func webVersion() -> String {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: webDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let newest = files.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            .max()?.timeIntervalSince1970 ?? 0
        return String(Int(newest * 1000))
    }

    private static let types: [String: String] = [
        "html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "css": "text/css; charset=utf-8",
        "svg": "image/svg+xml", "png": "image/png", "json": "application/json", "webmanifest": "application/manifest+json",
        "woff2": "font/woff2",
    ]

    private func serveStatic(_ c: Client, path: String) {
        let rel = path.drop { $0 == "/" }
        guard !rel.isEmpty, !rel.contains(".."), !rel.hasPrefix(".") else {
            return respond(c, status: "404 Not Found", type: "text/plain", body: Data("not found".utf8))
        }
        let url = webDir.appendingPathComponent(String(rel))
        guard let body = try? Data(contentsOf: url) else {
            return respond(c, status: "404 Not Found", type: "text/plain", body: Data("not found".utf8))
        }
        let type = Server.types[url.pathExtension.lowercased()] ?? "application/octet-stream"
        respond(c, status: "200 OK", type: type, body: body)
    }
}
