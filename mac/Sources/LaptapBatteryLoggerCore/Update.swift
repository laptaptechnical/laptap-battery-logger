// mac/Sources/LaptapBatteryLoggerCore/Update.swift
// Signed self-update, the Mac port of src/Update.cs. A: check + download in the background while idle, unzip and check
// the new bundle next to the app (<app folder>/.lbl-update/). B: at the next start: repair, verify the staged copy again,
// swap (running app → hidden ".Laptap Battery Logger.old.app", new one in), launch the NEW bundle by its path with
// --updated <nonce>, wait for its alive/owner markers, roll back on failure. The same manifest rules and owner keys as
// Windows; the Mac reads update-mac.json (platform "mac", zip{asset, sha256, size}).
// Swap-by-rename idea from mitsuhiko/self-replace (Apache-2.0); no code copied.
import Foundation
import CryptoKit

public struct Manifest {
    public var format = 0, release = 0
    public var product = "", version = "", tag = "", published = "", platform = ""
    public var asset = "", sha256 = ""
    public var size: Int64 = 0
    public var raw = Data()
}

public struct UpdateProgress {
    public var phase = "idle"
    public var version: String? = nil, note: String? = nil
    public var bytes: Int64 = 0, total: Int64 = 0
    public var percent = 0, release = 0
    public var phaseSinceMs: Int64 = 0
    public func dict() -> [String: Any] {
        let dl = phase == "downloading"
        return ["phase": phase, "version": o(version), "bytes": dl ? bytes as Any : NSNull(), "total": dl ? total as Any : NSNull(),
                "percent": dl ? percent as Any : NSNull(), "note": phase == "failed" ? o(note) : NSNull()]
    }
}

public enum UpdateConfig {
    public static let releaseBaseUrl = "https://github.com/laptaptechnical/laptap-battery-logger"
    public static let product = "laptap-battery-logger"
    public static let assetName = "Laptap-Battery-Logger-mac.zip"
    public static let manifestName = "update-mac.json"
    public static let checkDeadline: TimeInterval = 6
    public static let offlineRetry: TimeInterval = 10
    public static let downloadIdleTimeout: TimeInterval = 60
    public static let maxReleaseJump = 1000
    public static let maxZipBytes: Int64 = 200 * 1024 * 1024
    public static var baseUrl: String {
        #if TESTHOOKS
        if let t = ProcessInfo.processInfo.environment["LAPTAP_BL_TEST_BASE"], !t.isEmpty { return String(t.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) }
        #endif
        return releaseBaseUrl
    }
    public static func urlAllowed(_ s: String) -> Bool {
        guard let u = URL(string: s), let scheme = u.scheme else { return false }
        if scheme == "https" { return true }
        #if TESTHOOKS
        if scheme == "http" && (u.host == "127.0.0.1" || u.host == "localhost") { return true }
        #endif
        return false
    }
}

public enum Updater {
    static let lock = NSLock()
    static var progressStore = UpdateProgress()
    static var noteStore: String? = nil
    public static var progress: UpdateProgress { lock.lock(); defer { lock.unlock() }; return progressStore }
    public static var note: String? {
        get { lock.lock(); defer { lock.unlock() }; return noteStore }
        set { lock.lock(); noteStore = newValue; lock.unlock() }
    }
    public static var changed: () -> Void = {}

    public static func log(_ line: String) { Log.update(line) }

    public static func setPhase(_ phase: String, _ version: String?, _ n: String?) {
        lock.lock()
        var p = progressStore
        let was = p.phase != phase
        p.phase = phase; p.version = version ?? p.version; p.note = n; p.phaseSinceMs = Rules.nowMs()
        if phase == "downloading" { p.bytes = 0; p.percent = 0 }
        if phase == "idle" { p.version = nil; p.release = 0 }
        progressStore = p
        lock.unlock()
        if was { log("phase: " + phase + (version.map { " " + $0 } ?? "") + (n.map { " (" + $0 + ")" } ?? "")) }
        changed()
    }
    static func setDownload(_ bytes: Int64, _ total: Int64) {
        lock.lock()
        progressStore.bytes = bytes; progressStore.total = total
        progressStore.percent = total > 0 ? Int(min(100, max(0, Double(bytes) * 100 / Double(total)))) : 0
        lock.unlock()
        changed()
    }
    static func fail(_ v: String?, _ n: String) { note = n; setPhase("failed", v, n) }
    static func setNote(_ n: String) { note = n; log("note: " + n) }

    // ---------- manifest ----------
    static let verRe = try! NSRegularExpression(pattern: "^\\d+\\.\\d+\\.\\d+$")
    static let tagRe = try! NSRegularExpression(pattern: "^v\\d+\\.\\d+\\.\\d+$")
    static let assetRe = try! NSRegularExpression(pattern: "^[A-Za-z0-9._-]+$")
    static let hexRe = try! NSRegularExpression(pattern: "^[0-9a-fA-F]{64}$")
    static func m(_ re: NSRegularExpression, _ s: String) -> Bool { re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil }
    static func int(_ v: Any?) -> Int64 { (v as? NSNumber)?.int64Value ?? Int64((v as? String) ?? "") ?? 0 }

    public static func parse(_ raw: Data) -> Manifest? {
        guard let d = JSON.object(raw) else { return nil }
        var mf = Manifest()
        mf.raw = raw
        mf.format = Int(int(d["format"])); mf.release = Int(int(d["release"]))
        guard let p = d["product"] as? String, let v = d["version"] as? String, let t = d["tag"] as? String, let z = d["zip"] as? [String: Any] else { return nil }
        mf.product = p; mf.version = v; mf.tag = t
        mf.published = d["published"] as? String ?? ""; mf.platform = d["platform"] as? String ?? ""
        mf.asset = z["asset"] as? String ?? ""; mf.sha256 = z["sha256"] as? String ?? ""; mf.size = int(z["size"])
        return mf
    }

    // ECDSA P-256 over SHA-256 of the exact bytes (hashed once); signature = base64 of the 64-byte r‖s. keys = X‖Y (64 bytes).
    public static func verifySig(_ raw: Data, _ sigText: String, _ keys: [Data]) -> Bool {
        guard let sig = Data(base64Encoded: sigText.trimmingCharacters(in: .whitespacesAndNewlines)), sig.count == 64,
              let s = try? P256.Signing.ECDSASignature(rawRepresentation: sig) else { return false }
        let digest = SHA256.hash(data: raw)
        for k in keys {
            if let pk = try? P256.Signing.PublicKey(rawRepresentation: k), pk.isValidSignature(s, for: digest) { return true }
        }
        return false
    }

    public static func hex(_ h: String) -> Data? {
        let c = Array(h.trimmingCharacters(in: .whitespaces).utf8)
        guard c.count % 2 == 0 else { return nil }
        var d = Data()
        var i = 0
        while i < c.count {
            guard let b = UInt8(String(bytes: c[i..<i + 2], encoding: .ascii) ?? "", radix: 16) else { return nil }
            d.append(b); i += 2
        }
        return d
    }
    public static func keyData(_ x: String, _ y: String) -> Data? {
        guard let a = hex(x), let b = hex(y), a.count == 32, b.count == 32 else { return nil }
        return a + b
    }

    // The owner's keys (UpdateKeys.g.swift, generated from src/UpdateKeys.cs) + test keys in a TESTHOOKS build.
    public static func keys() -> [Data] {
        var l = UpdateKeys.keys.compactMap { keyData($0.0, $0.1) }
        #if TESTHOOKS
        if let t = ProcessInfo.processInfo.environment["LAPTAP_BL_TEST_PUBKEYS"] {
            for part in t.split(separator: ";") { let xy = part.split(separator: ":"); if xy.count == 2, let k = keyData(String(xy[0]), String(xy[1])) { l.append(k) } }
        }
        #endif
        return l
    }

    // Accept rules. nil = acceptable.
    public static func checkRules(_ mf: Manifest, _ ownRelease: Int) -> String? {
        if mf.product != UpdateConfig.product { return "wrong product" }
        if mf.platform != "mac" { return "wrong platform" }
        if mf.format != 1 { return "unknown format" }
        if mf.release <= ownRelease { return "not newer" }
        if mf.release > ownRelease + UpdateConfig.maxReleaseJump { return "release jump too big" }
        if !m(verRe, mf.version) { return "bad version" }
        if !m(tagRe, mf.tag) || mf.tag != "v" + mf.version { return "bad tag" }
        if !m(assetRe, mf.asset) { return "bad asset name" }
        if !m(hexRe, mf.sha256) { return "bad hash" }
        if mf.size <= 0 || mf.size > UpdateConfig.maxZipBytes { return "bad size" }
        return nil
    }

    public static func sha256Hex(_ u: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: u) else { return nil }
        defer { try? fh.close() }
        var h = SHA256()
        while true {
            let d = fh.readData(ofLength: 1 << 20)
            if d.isEmpty { break }
            h.update(data: d)
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public static func fileMatches(_ u: URL, _ mf: Manifest) -> Bool {
        guard let a = try? FileManager.default.attributesOfItem(atPath: u.path), let n = a[.size] as? NSNumber, n.int64Value == mf.size else { return false }
        return sha256Hex(u)?.lowercased() == mf.sha256.lowercased()
    }

    // ---------- where things are ----------
    public static var appURL: URL = Bundle.main.bundleURL
    public static var appDir: URL { appURL.deletingLastPathComponent() }
    public static var stageDir: URL { appDir.appendingPathComponent(".lbl-update", isDirectory: true) }
    public static var oldURL: URL { appDir.appendingPathComponent("." + appURL.deletingPathExtension().lastPathComponent + ".old.app", isDirectory: true) }
    public static var badURL: URL { appDir.appendingPathComponent("." + appURL.deletingPathExtension().lastPathComponent + ".bad.app", isDirectory: true) }
    public static var stagedApp: URL { stageDir.appendingPathComponent(appURL.lastPathComponent, isDirectory: true) }

    // D-M7: a quarantined copy run in place is translocated (read-only); never update it.
    public static func isTranslocated(_ path: String) -> Bool { path.contains("/AppTranslocation/") }
    public static func folderWritable(_ dir: URL) -> Bool {
        let f = dir.appendingPathComponent(".lbl-write-\(getpid())")
        guard FileManager.default.createFile(atPath: f.path, contents: Data()) else { return false }
        try? FileManager.default.removeItem(at: f); return true
    }

    // ---------- bad-release record, unfinished tests ----------
    static var badFile: URL { Paths.baseDir.appendingPathComponent("update-bad.json") }
    public static func isBad(_ release: Int) -> Bool {
        guard let d = FileManager.default.contents(atPath: badFile.path).flatMap(JSON.object) else { return false }
        return int(d["release"]) == Int64(release) && int(d["untilMs"]) > Rules.nowMs()
    }
    public static func markBad(_ release: Int) {
        Paths.ensure(Paths.baseDir)
        try? JSON.data(["release": release, "untilMs": Rules.nowMs() + 24 * 3600 * 1000]).write(to: badFile)
    }

    public static let staleSessionMs: Int64 = 48 * 3600 * 1000
    public static func anySessionNotDone() -> Bool {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: Paths.sessionsDir, includingPropertiesForKeys: nil) else { return false }
        for dir in dirs {
            let f = dir.appendingPathComponent("session.json")
            guard let attrs = try? fm.attributesOfItem(atPath: f.path) else { continue }
            if let mod = attrs[.modificationDate] as? Date, Date().timeIntervalSince(mod) * 1000 > Double(staleSessionMs) { log("ignoring a stale unfinished session: " + f.path); continue }
            guard let d = fm.contents(atPath: f.path).flatMap(JSON.object) else { return true }
            if (d["status"] as? String) != "done" { return true }
        }
        return false
    }

    // ---------- HTTP ----------
    static func get(_ url: String, _ maxBytes: Int, _ deadline: TimeInterval) -> (Data?, Int, String?) {
        guard let u = URL(string: url) else { return (nil, 0, "bad url") }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = deadline; cfg.timeoutIntervalForResource = deadline
        cfg.httpAdditionalHeaders = ["User-Agent": "LaptapBatteryLogger/" + AppVersion.version]
        let s = URLSession(configuration: cfg)
        defer { s.finishTasksAndInvalidate() }
        let sem = DispatchSemaphore(value: 0)
        var out: (Data?, Int, String?) = (nil, 0, "deadline")
        s.dataTask(with: u) { d, r, e in
            let st = (r as? HTTPURLResponse)?.statusCode ?? 0
            if let e = e { out = (nil, st, "\(e)") }
            else if let d = d, d.count > maxBytes { out = (nil, st, "too big") }
            else { out = (st == 200 ? d : nil, st, st == 200 ? nil : "HTTP \(st)") }
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + deadline + 1) == .timedOut { return (nil, 0, "deadline") }
        return out
    }

    // Streams to <to>; each read may stall up to 60 s, no total time cap. Progress every 250 ms.
    final class DL: NSObject, URLSessionDataDelegate {
        let fh: FileHandle; let max: Int64; let onBytes: (Int64) -> Void
        var total: Int64 = 0, err: String? = nil, status = 0, lastTick = Date()
        let done = DispatchSemaphore(value: 0)
        init(_ fh: FileHandle, _ max: Int64, _ p: @escaping (Int64) -> Void) { self.fh = fh; self.max = max; self.onBytes = p }
        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            status = (r as? HTTPURLResponse)?.statusCode ?? 0
            completionHandler(status == 200 ? .allow : .cancel)
            if status != 200 { err = "HTTP \(status)" }
        }
        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            total += Int64(data.count)
            if total > max { err = "too big"; dataTask.cancel(); return }
            fh.write(data)
            if Date().timeIntervalSince(lastTick) >= 0.25 { lastTick = Date(); onBytes(total) }
        }
        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
            if let e = e, err == nil { err = "\(e)" }
            onBytes(total); done.signal()
        }
    }
    static func download(_ url: String, to: URL, _ maxBytes: Int64, _ progress: @escaping (Int64) -> Void) -> String? {
        guard let u = URL(string: url) else { return "bad url" }
        FileManager.default.createFile(atPath: to.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: to) else { return "not writable" }
        defer { try? fh.close() }
        let d = DL(fh, maxBytes, progress)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = UpdateConfig.downloadIdleTimeout
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.httpAdditionalHeaders = ["User-Agent": "LaptapBatteryLogger/" + AppVersion.version]
        let s = URLSession(configuration: cfg, delegate: d, delegateQueue: nil)
        s.dataTask(with: u).resume()
        d.done.wait()
        s.finishTasksAndInvalidate()
        fh.synchronizeFile()
        return d.err
    }

    // ---------- tools (ditto, codesign, lipo) ----------
    public static var runTool: (String, [String]) -> (Int32, String) = { exe, args in
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: out, as: UTF8.self))
    }

    // The unzipped bundle: right version, universal executable, intact signature. nil = good, else why not.
    public static func checkBundle(_ app: URL, _ version: String) -> String? {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let v = info["CFBundleShortVersionString"] as? String, let exe = info["CFBundleExecutable"] as? String else { return "no Info.plist" }
        if v != version { return "version \(v) is not \(version)" }
        let bin = app.appendingPathComponent("Contents/MacOS/" + exe).path
        let archs = runTool("/usr/bin/lipo", ["-archs", bin]).1
        if !(archs.contains("x86_64") && archs.contains("arm64")) { return "not universal (" + archs.trimmingCharacters(in: .whitespacesAndNewlines) + ")" }
        let cs = runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        if cs.0 != 0 { return "codesign: " + cs.1.trimmingCharacters(in: .whitespacesAndNewlines) }
        return nil
    }

    // ---------- A: background check + download ----------
    public struct CheckOptions {
        public var ownRelease = AppVersion.release
        public var buildDateUtcMs = AppVersion.buildDateUtcMs
        public var baseUrl = UpdateConfig.baseUrl
        public var updatedThisStart = false
        public var idle: () -> Bool = { true }
        public var stopping: () -> Bool = { false }
        public init() {}
    }

    public static func canReach(_ base: String) -> Bool {
        guard UpdateConfig.urlAllowed(base) else { return false }
        let r = get(base + "/releases/latest/download/" + UpdateConfig.manifestName, 64 * 1024, UpdateConfig.checkDeadline)
        if r.1 == 404 { return true }
        return r.0.flatMap(parse) != nil
    }

    public static func checkAndStage(_ o: CheckOptions) -> String {
        if o.baseUrl.isEmpty { log("skip: updater off"); return "off" }
        if !UpdateConfig.urlAllowed(o.baseUrl) { log("skip: base URL is not HTTPS"); return "not-https" }
        if o.updatedThisStart { log("skip: just updated"); return "just-updated" }
        if isTranslocated(appURL.path) || !folderWritable(appDir) { setNote("Folder is read-only"); return "read-only" }
        if anySessionNotDone() { setNote("Update waits: an unfinished test"); return "session" }
        while !o.idle() { if o.stopping() { return "stopping" }; Thread.sleep(forTimeInterval: 2) }
        if o.buildDateUtcMs > 0 && Rules.nowMs() < o.buildDateUtcMs - 86_400_000 {
            setNote("Clock is wrong (" + Rules.local(Rules.nowMs(), "yyyy-MM-dd") + "), update skipped"); return "clock"
        }
        let ks = keys()
        if ks.isEmpty { log("skip: no public keys in this build"); return "no-keys" }
        setPhase("checking", nil, nil)
        let r = checkNet(o, ks)
        if progress.phase == "checking" { setPhase("idle", nil, nil) }
        return r
    }

    static func checkNet(_ o: CheckOptions, _ ks: [Data]) -> String {
        let latest = o.baseUrl + "/releases/latest/download/"
        let man = get(latest + UpdateConfig.manifestName, 64 * 1024, UpdateConfig.checkDeadline)
        if man.1 == 404 { log("no Mac release yet (404)"); return "no-update" }
        guard let mb = man.0 else { setNote("Update check failed (no internet?)"); log("manifest: " + (man.2 ?? "")); return "check-failed" }
        let sig = get(latest + UpdateConfig.manifestName + ".sig", 4 * 1024, UpdateConfig.checkDeadline)
        guard let sb = sig.0 else { setNote("Update check failed (no internet?)"); log("sig: " + (sig.2 ?? "")); return "check-failed" }
        guard let mf = parse(mb) else { setNote("Update check failed (no internet?)"); log("manifest did not parse (captive portal?)"); return "check-failed" }
        if !verifySig(mb, String(decoding: sb, as: UTF8.self), ks) { setNote("Update refused: bad signature"); return "bad-signature" }
        let rule = checkRules(mf, o.ownRelease)
        if rule == "not newer" { log("up to date (release \(mf.release))"); return "no-update" }
        if let r = rule { log("refused: " + r); return "refused" }
        if isBad(mf.release) { log("skip: release \(mf.release) failed here in the last 24 h"); return "bad-release" }

        let fm = FileManager.default
        let staged = stageDir.appendingPathComponent(UpdateConfig.manifestName)
        if let sm = fm.contents(atPath: staged.path).flatMap(parse), sm.release == mf.release, checkBundle(stagedApp, mf.version) == nil {
            log("already staged " + mf.version); setReady(mf); return "staged"
        }
        try? fm.removeItem(at: stageDir)
        do { try fm.createDirectory(at: stageDir, withIntermediateDirectories: true) }
        catch { setNote("Folder is read-only"); log("not writable: \(error)"); return "read-only" }
        let zip = stageDir.appendingPathComponent("download.part")
        setPhase("downloading", mf.version, nil)
        setDownload(0, mf.size)
        let size = mf.size
        if let e = download(o.baseUrl + "/releases/download/" + mf.tag + "/" + mf.asset, to: zip, mf.size, { setDownload($0, size) }) {
            try? fm.removeItem(at: stageDir); log("download failed: " + e); fail(mf.version, "Update check failed (no internet?)"); return "download-failed"
        }
        setPhase("verifying", mf.version, nil)
        if !fileMatches(zip, mf) { try? fm.removeItem(at: stageDir); log("download failed: hash or size mismatch"); fail(mf.version, "Update refused: the download didn't match"); return "download-failed" }
        let unz = runTool("/usr/bin/ditto", ["-x", "-k", "--norsrc", "--noextattr", zip.path, stageDir.path])
        try? fm.removeItem(at: zip)
        if unz.0 != 0 { try? fm.removeItem(at: stageDir); log("unzip failed: " + unz.1); fail(mf.version, "Update failed its check"); return "stage-failed" }
        if let why = checkBundle(stagedApp, mf.version) { try? fm.removeItem(at: stageDir); log("staged bundle refused: " + why); fail(mf.version, "Update failed its check"); return "stage-failed" }
        do { try mb.write(to: staged); try sb.write(to: stageDir.appendingPathComponent(UpdateConfig.manifestName + ".sig")) }
        catch { try? fm.removeItem(at: stageDir); fail(mf.version, "Folder is read-only"); return "stage-failed" }
        log("staged \(mf.version) (release \(mf.release))")
        setReady(mf)
        return "staged"
    }

    static func setReady(_ mf: Manifest) {
        setPhase("ready", mf.version, nil)
        lock.lock(); progressStore.release = mf.release; lock.unlock()
    }

    // ---------- B: at the next start ----------
    // A lone hidden .old (power cut between the two renames) goes back; a stale .old / .bad beside a working app is deleted.
    public static func repair() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: appURL.path) && fm.fileExists(atPath: oldURL.path) {
            do { try fm.moveItem(at: oldURL, to: appURL); log("repaired: .old renamed back") } catch { log("repair: \(error)") }
            return
        }
        if fm.fileExists(atPath: appURL.path) {
            try? fm.removeItem(at: oldURL); try? fm.removeItem(at: badURL)
        }
    }

    // The staged copy, verified again. nil = nothing usable (deleteIt: throw it away).
    public static func stagedOk(_ ownRelease: Int) -> (Manifest?, Bool) {
        let fm = FileManager.default
        let mj = stageDir.appendingPathComponent(UpdateConfig.manifestName)
        guard fm.fileExists(atPath: stageDir.path) else { return (nil, false) }
        guard let raw = fm.contents(atPath: mj.path), let sig = try? String(contentsOf: stageDir.appendingPathComponent(UpdateConfig.manifestName + ".sig"), encoding: .utf8),
              let mf = parse(raw) else { return (nil, true) }
        if !verifySig(raw, sig, keys()) || checkRules(mf, ownRelease) != nil || isBad(mf.release) || checkBundle(stagedApp, mf.version) != nil { return (nil, true) }
        return (mf, false)
    }
    public static func deleteStaged() { try? FileManager.default.removeItem(at: stageDir) }

    // app → hidden .old, staged → app. A failed second move puts .old back. True = swapped.
    public static func swap() -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: oldURL)
        do { try fm.moveItem(at: appURL, to: oldURL) } catch { log("swap: could not move the running app: \(error)"); return false }
        do { try fm.moveItem(at: stagedApp, to: appURL) } catch {
            log("swap: could not move the new app in: \(error)")
            do { try fm.moveItem(at: oldURL, to: appURL) } catch { log("swap: restore failed: \(error)") }
            return false
        }
        deleteStaged()
        return true
    }

    public static func markerPath(_ n: String) -> URL { Paths.baseDir.appendingPathComponent("update-ok-" + n) }
    public static func pendingPath(_ n: String) -> URL { Paths.baseDir.appendingPathComponent("update-from-" + n) }
    public static func newNonce() -> String { (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined() }

    public static func announce(_ nonce: String, _ what: String) {
        Paths.ensure(Paths.baseDir)
        try? Data((what + " \(getpid())").utf8).write(to: markerPath(nonce))
    }

    // Starts the NEW bundle's executable by path (a new instance, never by bundle id) with --updated <nonce>.
    public static var launch: (URL, [String]) throws -> Process = { app, args in
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")), let exe = info["CFBundleExecutable"] as? String else {
            throw NSError(domain: "lbl", code: 1, userInfo: [NSLocalizedDescriptionKey: "no executable"])
        }
        let p = Process(); p.executableURL = app.appendingPathComponent("Contents/MacOS/" + exe); p.arguments = args
        try p.run()
        return p
    }

    // Old side: launch the new app and wait for its marker (matching nonce + pid). nil = success, else the failure note.
    public static func handOff(_ args: [String], releaseMain: () -> Void, waitMs: Int64, child: inout Process?) -> String? {
        let fm = FileManager.default
        if let l = try? fm.contentsOfDirectory(atPath: Paths.baseDir.path) { for f in l where f.hasPrefix("update-ok-") { try? fm.removeItem(at: Paths.baseDir.appendingPathComponent(f)) } }
        let nonce = newNonce()
        try? Data(AppVersion.version.utf8).write(to: pendingPath(nonce))
        if !fm.fileExists(atPath: appURL.path) { return "Update vanished" }
        do { child = try launch(appURL, ["--updated", nonce] + args) } catch { log("hand-off: start failed: \(error)"); return "Update failed to start" }
        let want = String(child!.processIdentifier)
        var released = false
        let t0 = Rules.nowMs()
        while Rules.nowMs() - t0 < waitMs {
            if let txt = try? String(contentsOf: markerPath(nonce), encoding: .utf8) {
                let p = txt.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
                if p.count == 2 && String(p[1]) == want {
                    if !released { released = true; releaseMain() }
                    if p[0] == "owner" { try? fm.removeItem(at: markerPath(nonce)); return nil }
                    if p[0] == "refused" { try? fm.removeItem(at: markerPath(nonce)); log("hand-off: the Mac refused (no battery / Desktop), not the release"); return nil }
                }
            }
            if !child!.isRunning { return "Update failed to start" }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return "Update failed to start"
    }

    public static func rollback(_ child: Process?, _ release: Int, _ n: String) {
        if let c = child, c.isRunning { c.terminate(); for _ in 0..<20 where c.isRunning { Thread.sleep(forTimeInterval: 0.1) } }
        let fm = FileManager.default
        if fm.fileExists(atPath: oldURL.path) {
            if fm.fileExists(atPath: appURL.path) { try? fm.removeItem(at: badURL); try? fm.moveItem(at: appURL, to: badURL) }
            do { try fm.moveItem(at: oldURL, to: appURL) } catch { log("rollback: \(error)") }
        }
        markBad(release)
        setNote(n)
    }

    public static func takeUpdatedFrom(_ nonce: String) -> String? {
        let f = pendingPath(nonce)
        guard let v = try? String(contentsOf: f, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: f)
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
