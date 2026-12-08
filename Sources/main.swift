import Foundation
import Darwin

// jarvis-monitor: samples this Mac once a second and serves a live page on 127.0.0.1.
//
// Environment:
//   JARVIS_PORT  port to listen on (default 4777)
//   JARVIS_WEB   folder with the page's files (default: ../web next to the binary)

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

let env = ProcessInfo.processInfo.environment
let port = UInt16(env["JARVIS_PORT"] ?? "") ?? 4777

func defaultWebDir() -> URL {
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let candidates = [
        exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("web"),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("web"),
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("index.html").path) }
        ?? candidates[0]
}

let webDir = env["JARVIS_WEB"].map { URL(fileURLWithPath: $0) } ?? defaultWebDir()
if !FileManager.default.fileExists(atPath: webDir.appendingPathComponent("index.html").path) {
    logLine("warning: no index.html in \(webDir.path); set JARVIS_WEB")
}

// Low priority: a monitor should never compete with the work it is watching.
setpriority(PRIO_PROCESS, 0, 5)

let queue = DispatchQueue(label: "jarvis.collector", qos: .utility)
let collector = Collector(queue: queue)
let server = Server(queue: queue, port: port, webDir: webDir, collector: collector)
do {
    try server.start()
} catch {
    logLine("could not start server: \(error)")
    exit(1)
}
collector.start()
dispatchMain()
