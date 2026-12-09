import Foundation
import Darwin

// whats-my-mac-doing: samples this Mac once a second and serves a live page on 127.0.0.1.
//
// Environment:
//   WMMD_PORT  port to listen on (default 4777)
//   WMMD_WEB   folder with the page's files (default: ../web next to the binary)
//   WMMD_PEERS file listing Tailscale peers allowed to open the page remotely
//                (default: remote-peers.conf next to the web folder; none listed = local only)

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

let env = ProcessInfo.processInfo.environment
let port = UInt16(env["WMMD_PORT"] ?? "") ?? 4777

func defaultWebDir() -> URL {
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let candidates = [
        exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("web"),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("web"),
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("index.html").path) }
        ?? candidates[0]
}

let webDir = env["WMMD_WEB"].map { URL(fileURLWithPath: $0) } ?? defaultWebDir()
if !FileManager.default.fileExists(atPath: webDir.appendingPathComponent("index.html").path) {
    logLine("warning: no index.html in \(webDir.path); set WMMD_WEB")
}

// Low priority: a monitor should never compete with the work it is watching.
setpriority(PRIO_PROCESS, 0, 5)

/// Tailscale IPs from remote-peers.conf: one per line, anything after the address is a comment.
func loadPeers() -> Set<String> {
    let url = env["WMMD_PEERS"].map { URL(fileURLWithPath: $0) }
        ?? webDir.deletingLastPathComponent().appendingPathComponent("remote-peers.conf")
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    var peers = Set<String>()
    for line in text.split(separator: "\n") {
        let first = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        let octets = first.split(separator: ".").compactMap { UInt8($0) }
        // Only Tailscale addresses (100.64.0.0/10): never the home network or the internet.
        if octets.count == 4, octets[0] == 100, octets[1] & 0xC0 == 64 { peers.insert(first) }
    }
    return peers
}

let queue = DispatchQueue(label: "whats-my-mac-doing.collector", qos: .utility)
let collector = Collector(queue: queue)
let server = Server(queue: queue, port: port, webDir: webDir, collector: collector, allowedPeers: loadPeers())
do {
    try server.start()
} catch {
    logLine("could not start server: \(error)")
    exit(1)
}
collector.start()
dispatchMain()
