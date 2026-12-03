// mac/Sources/LaptapBatteryLoggerCore/Server.swift
// Loopback HTTP server, the Mac port of src/Server.cs: Network.framework NWListener bound to 127.0.0.1 on the first free
// port in 47600–47619 (loopback only: no firewall or local-network question). The same checks on every request:
// loopback peer (else 403), Host localhost:<port> (else 400), OPTIONS → 403, /api/* needs the per-launch X-Laptap-Token
// (else 403). No CORS headers, ever. One request per connection (Connection: close). Media ranges are capped at 1 MB and
// read on their own queue, so a stalled media read never blocks /api/state.
import Foundation
import Network
import Security

public final class Server {
    public static let firstPort: UInt16 = 47600, lastPort: UInt16 = 47619
    public static let mediaChunk: Int64 = 1_048_576
    public private(set) var port: UInt16 = 0
    public let token: String
    public var getSnapshot: () -> [String: Any] = { [:] }
    public var getApp: (() -> [String: Any])? = nil
    // Runs a command on the engine's (main) thread; nil = it didn't answer in time.
    public var runCommand: (String, [String: Any]?, TimeInterval) -> [String: Any]? = { _, _, _ in nil }
    public var indexHtml = Data(), logicJs = Data()
    public var logoSvg: Data? = nil, iconIco: Data? = nil
    public var mediaExt: String? = nil          // "mp4" on the Mac; nil → /media/* 404
    public var mediaURL: URL? = nil
    public var onFirstState: () -> Void = {}
    let stateLock = NSLock()
    var lastStateGet: Int64 = 0, firstStateDone = false
    public var lastStateGetMs: Int64 { stateLock.lock(); defer { stateLock.unlock() }; return lastStateGet }

    var listener: NWListener? = nil
    let queue = DispatchQueue(label: "lbl.http", attributes: .concurrent)
    let mediaQueue = DispatchQueue(label: "lbl.media", attributes: .concurrent)

    public init() { token = Server.newToken() }

    public static func newToken() -> String {
        var b = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, b.count, &b) != errSecSuccess { for i in b.indices { b[i] = UInt8.random(in: 0...255) } }
        return b.map { String(format: "%02x", $0) }.joined()
    }

    // Pure request check (tested). 0 = allowed, else the HTTP status to answer.
    public static func checkRequest(_ method: String, _ remoteIsLoopback: Bool, _ host: String?, _ port: Int, _ path: String?, _ token: String?, _ expected: String) -> Int {
        if !remoteIsLoopback { return 403 }
        if (host ?? "").lowercased() != "localhost:\(port)" { return 400 }
        if method == "OPTIONS" { return 403 }
        if method != "GET" && method != "POST" { return 405 }
        if let p = path, p.hasPrefix("/api/") {
            guard let t = token, !t.isEmpty, fixedEquals(t, expected) else { return 403 }
            return 0
        }
        if method == "GET" && (path == "/" || path == "/index.html" || path == "/logic.js") { return 0 }
        if method == "GET" && (path == "/brand/logo.svg" || path == "/brand/favicon.ico" || path == "/media/loop.webm" || path == "/media/loop.mp4") { return 0 }
        return 404
    }

    static func fixedEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        if x.count != y.count { return false }
        var d: UInt8 = 0
        for i in x.indices { d |= x[i] ^ y[i] }
        return d == 0
    }

    public static func responseHeaders(_ type: String) -> [(String, String)] {
        [("Content-Type", type), ("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff"), ("Referrer-Policy", "no-referrer"),
         ("Content-Security-Policy", "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' data:; media-src 'self' blob:; connect-src 'self'; frame-ancestors 'none'")]
    }

    // A Range header → (206, start, end inclusive, capped) or (416, 0, -1). No header = "bytes=0-".
    public static func parseRange(_ header: String?, _ length: Int64, _ cap: Int64) -> (Int, Int64, Int64) {
        if length <= 0 { return (416, 0, -1) }
        var h = (header ?? "").trimmingCharacters(in: .whitespaces)
        if h.isEmpty { h = "bytes=0-" }
        guard h.lowercased().hasPrefix("bytes="), !h.contains(",") else { return (416, 0, -1) }
        let spec = String(h.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        guard let dash = spec.firstIndex(of: "-") else { return (416, 0, -1) }
        let a = spec[..<dash].trimmingCharacters(in: .whitespaces), b = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        func digits(_ s: String) -> Int64? { s.isEmpty || !s.allSatisfy({ $0.isASCII && $0.isNumber }) ? nil : Int64(s) }
        var start: Int64, end: Int64
        if a.isEmpty {
            guard let y = digits(b), y > 0 else { return (416, 0, -1) }
            start = max(0, length - y); end = length - 1
        } else {
            guard let x = digits(a), x < length else { return (416, 0, -1) }
            start = x
            if b.isEmpty { end = length - 1 } else if let y = digits(b) { end = min(y, length - 1) } else { end = -1 }
            if end < start { return (416, 0, -1) }
        }
        if end - start + 1 > cap { end = start + cap - 1 }
        return (206, start, end)
    }

    public static func isCommand(_ name: String) -> Bool {
        #if TESTHOOKS
        if name == "start" { return true }
        #endif
        return ["heartbeat", "stop", "ack-alarm", "alarm-pct", "save-csv", "arm", "cancel", "new", "update-restart", "update-retry",
                "open-report", "start-anyway", "pause", "resume", "video", "quit", "diagnostics"].contains(name)
    }

    // Only samples/events newer than `since` are sent.
    public static func filter(_ snap: [String: Any], _ since: Int64) -> [String: Any] {
        var d = snap
        d["nowMs"] = Rules.nowMs()
        for k in ["samples", "events"] {
            guard let l = snap[k] as? [[String: Any]] else { continue }
            d[k] = l.filter { (($0["rev"] as? Int64) ?? (($0["rev"] as? NSNumber)?.int64Value ?? 0)) > since }
        }
        return d
    }

    // ---------- listener ----------
    public func start() -> Bool {
        for p in Server.firstPort...Server.lastPort {
            guard let np = NWEndpoint.Port(rawValue: p) else { continue }
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: np)
            params.allowLocalEndpointReuse = false
            guard let l = try? NWListener(using: params) else { continue }
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            l.stateUpdateHandler = { st in
                switch st {
                case .ready: ok = true; sem.signal()
                case .failed, .cancelled: sem.signal()
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.start(queue: queue)
            if sem.wait(timeout: .now() + 3) == .success && ok {
                l.stateUpdateHandler = nil
                listener = l; port = p
                return true
            }
            l.cancel()
        }
        return false
    }

    public func stop() { listener?.cancel(); listener = nil }

    static func isLoopback(_ e: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = e else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback
        case .ipv6(let a): return a.isLoopback || "\(a)".hasPrefix("::ffff:127.")
        case .name(let n, _): return n == "localhost" || n == "127.0.0.1" || n == "::1"
        @unknown default: return false
        }
    }

    struct Request { var method = "", path = "", query: [String: String] = [:], headers: [String: String] = [:], body = Data() }

    func accept(_ c: NWConnection) {
        let loop = Server.isLoopback(c.endpoint)
        c.start(queue: queue)
        receive(c, Data(), loop)
    }

    // Reads the head (≤ 16 KB) and a body of at most 4 KB, then answers once.
    func receive(_ c: NWConnection, _ acc: Data, _ loop: Bool) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self = self else { c.cancel(); return }
            var buf = acc
            if let d = data { buf.append(d) }
            if err != nil { c.cancel(); return }
            if let r = Server.parse(buf) {
                if r.1 { self.handle(c, r.0, loop) } else if done { c.cancel() } else { self.receive(c, buf, loop) }
            } else if buf.count > 16384 + 4096 || done { c.cancel() }
            else { self.receive(c, buf, loop) }
        }
    }

    // (request, complete). nil while the head isn't in yet.
    static func parse(_ buf: Data) -> (Request, Bool)? {
        guard let sep = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buf[buf.startIndex..<sep.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        var r = Request()
        guard first.count >= 2 else { return (r, true) }
        r.method = String(first[0])
        let target = String(first[1])
        if let q = target.firstIndex(of: "?") {
            r.path = String(target[..<q])
            for kv in target[target.index(after: q)...].split(separator: "&") {
                let p = kv.split(separator: "=", maxSplits: 1)
                r.query[String(p[0])] = p.count > 1 ? String(p[1]).removingPercentEncoding ?? String(p[1]) : ""
            }
        } else { r.path = target }
        r.path = r.path.removingPercentEncoding ?? r.path
        for l in lines { if let c = l.firstIndex(of: ":") { r.headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces) } }
        let len = Int(r.headers["content-length"] ?? "0") ?? 0
        if len > 4096 { return (r, true) }                       // too big: answered without a body
        let bodyStart = sep.upperBound
        if buf.count - (bodyStart - buf.startIndex) < len { return (r, false) }
        r.body = buf[bodyStart..<buf.index(bodyStart, offsetBy: len)]
        return (r, true)
    }

    func send(_ c: NWConnection, _ status: Int, _ type: String, _ body: Data, extra: [(String, String)] = [], headersOverride: [(String, String)]? = nil) {
        var h = "HTTP/1.1 \(status) \(Server.reason(status))\r\n"
        var hs = headersOverride ?? Server.responseHeaders(type)
        hs += extra
        for (k, v) in hs { h += k + ": " + v + "\r\n" }
        h += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(h.utf8); out.append(body)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    static func reason(_ s: Int) -> String {
        [200: "OK", 206: "Partial Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
         416: "Range Not Satisfiable", 503: "Service Unavailable"][s] ?? "Status"
    }

    func text(_ c: NWConnection, _ code: Int) { send(c, code, "text/plain; charset=utf-8", Data(String(code).utf8)) }
    func sendJson(_ c: NWConnection, _ code: Int, _ o: [String: Any]) { send(c, code, "application/json; charset=utf-8", JSON.data(o)) }

    func handle(_ c: NWConnection, _ q: Request, _ loop: Bool) {
        let code = Server.checkRequest(q.method, loop, q.headers["host"], Int(port), q.path, q.headers["x-laptap-token"], token)
        if code != 0 { text(c, code); return }
        switch q.path {
        case "/", "/index.html": send(c, 200, "text/html; charset=utf-8", indexHtml); return
        case "/logic.js": send(c, 200, "text/javascript; charset=utf-8", logicJs); return
        case "/brand/logo.svg": if let l = logoSvg { send(c, 200, "image/svg+xml", l) } else { text(c, 404) }; return
        case "/brand/favicon.ico": if let i = iconIco { send(c, 200, "image/x-icon", i) } else { text(c, 404) }; return
        case "/media/loop.webm", "/media/loop.mp4":
            guard let ext = mediaExt, q.path == "/media/loop." + ext else { text(c, 404); return }
            mediaQueue.async { self.serveMedia(c, q) }
            return
        default: break
        }
        if q.method == "GET" && q.path == "/api/state" {
            stateLock.lock(); lastStateGet = Rules.nowMs(); let first = !firstStateDone; firstStateDone = true; stateLock.unlock()
            var st = Server.filter(getSnapshot(), Int64(q.query["since"] ?? "0") ?? 0)
            if let g = getApp { st["app"] = g() }
            sendJson(c, 200, st)
            if first { onFirstState() }
            return
        }
        if q.method == "POST" && q.path.hasPrefix("/api/") {
            let name = String(q.path.dropFirst(5))
            if !Server.isCommand(name) { sendJson(c, 404, ["ok": false, "error": "Unknown command."]); return }
            let body = q.body.isEmpty ? nil : JSON.object(q.body)
            guard let r = runCommand(name, body, name == "stop" ? 30 : 5) else { sendJson(c, 503, ["ok": false, "error": "Busy, try again."]); return }
            sendJson(c, 200, r)
            return
        }
        text(c, 404)
    }

    func serveMedia(_ c: NWConnection, _ q: Request) {
        guard let u = mediaURL, let fh = try? FileHandle(forReadingFrom: u) else { text(c, 404); return }
        defer { try? fh.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber
        let len = size?.int64Value ?? 0
        let (code, a, b) = Server.parseRange(q.headers["range"], len, Server.mediaChunk)
        var hs = Server.responseHeaders(mediaExt == "mp4" ? "video/mp4" : "video/webm").map { $0.0 == "Cache-Control" ? ("Cache-Control", "private, max-age=3600") : $0 }
        hs.append(("Accept-Ranges", "bytes"))
        if code == 416 { send(c, 416, "", Data(), extra: [("Content-Range", "bytes */\(len)")], headersOverride: hs); return }
        fh.seek(toFileOffset: UInt64(a))
        let data = fh.readData(ofLength: Int(b - a + 1))
        send(c, 206, "", data, extra: [("Content-Range", "bytes \(a)-\(a + Int64(data.count) - 1)/\(len)")], headersOverride: hs)
    }
}
