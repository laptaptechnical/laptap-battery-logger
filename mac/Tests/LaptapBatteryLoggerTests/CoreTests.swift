// mac/Tests/LaptapBatteryLoggerTests/CoreTests.swift
// `swift test -Xswiftc -DTESTHOOKS` on CI (macOS). The shared rule fixtures (tests/fixtures/shared) are the same files the
// C# and node tests run, so all three platforms give the same numbers.
import XCTest
import CryptoKit
@testable import LaptapBatteryLoggerCore

let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func fixture(_ name: String) -> [String: Any] {
    let d = try! Data(contentsOf: repoRoot.appendingPathComponent("tests/fixtures/shared/" + name))
    return try! JSONSerialization.jsonObject(with: d) as! [String: Any]
}
func dbl(_ v: Any?) -> Double? { v is NSNull ? nil : (v as? NSNumber)?.doubleValue }
func tmpDir() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("lbl-test-" + UUID().uuidString, isDirectory: true)
    try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

final class RulesFixtureTests: XCTestCase {
    let F = fixture("rules.json")

    func near(_ a: Double?, _ b: Double?, _ m: String) {
        if a == nil || b == nil { XCTAssertEqual(a, b, m) } else { XCTAssertEqual(a!, b!, accuracy: 1e-9, m) }
    }

    func testIntervalsGapsCanStart() {
        for r in F["intervalFor"] as! [[Any]] {
            XCTAssertEqual(Rules.intervalFor(dbl(r[0]), (r[1] as! NSNumber).intValue, r[2] as! Bool), (r[3] as! NSNumber).intValue, "\(r)")
        }
        for r in F["detectGap"] as! [[Any]] {
            XCTAssertEqual(Rules.detectGap((r[0] as? NSNumber)?.int64Value, (r[1] as! NSNumber).int64Value, (r[2] as! NSNumber).intValue), r[3] as! Bool, "\(r)")
        }
        for r in F["canStart"] as! [[Any]] { XCTAssertEqual(Rules.canStart(dbl(r[0])), r[1] as! Bool, "\(r)") }
    }

    func testSegments() {
        for c in F["segmentCases"] as! [[String: Any]] {
            let evs = (c["events"] as! [[String: Any]]).map { Ev(($0["ms"] as! NSNumber).int64Value, $0["type"] as! String, dbl($0["pct"]), dbl($0["mwh"])) }
            let s = Rules.segments(evs)
            let name = c["name"] as! String
            XCTAssertEqual(s.count, (c["segments"] as! NSNumber).intValue, name)
            near(Rules.countedTime(s), dbl(c["countedTime"]), name + " countedTime")
            near(Rules.countedDrop(s), dbl(c["countedDrop"]), name + " countedDrop")
            near(Rules.countedEnergy(s), dbl(c["countedEnergy"]), name + " countedEnergy")
            near(Rules.estFull(s), dbl(c["estFull"]), name + " estFull")
            near(Rules.avgW(s), dbl(c["avgW"]), name + " avgW")
            near(Rules.estFullEnergy(dbl(c["fullMwh"]), Rules.avgW(s)), dbl(c["estFullEnergy"]), name + " estFullEnergy")
        }
    }

    func testHealthEtaFormats() {
        for r in F["health"] as! [[Any]] {
            let h = Rules.health(dbl(r[0]), dbl(r[1]))
            near(h.0, dbl(r[2]), "health raw \(r)"); near(h.1, dbl(r[3]), "health shown \(r)")
        }
        for c in F["etaToAlarm"] as! [[String: Any]] {
            let kind = c["points"] as! String
            var p: [[Double]] = []
            if kind.hasPrefix("linear") { for e in stride(from: 0, through: 900, by: 60) { p.append([Double(e), 50 - Double(e) / 120]) } }
            else if kind.hasPrefix("four") { for e in stride(from: 0, to: 240, by: 60) { p.append([Double(e), 90 - Double(e) / 60]) } }
            else { for e in stride(from: 0, through: 900, by: 60) { p.append([Double(e), 80]) } }
            near(Rules.etaToAlarm(p, (c["alarm"] as! NSNumber).intValue), dbl(c["expect"]), kind)
        }
        for r in F["fmtElapsed"] as! [[Any]] { XCTAssertEqual(Rules.fmtElapsed(dbl(r[0])!), r[1] as! String) }
        for r in F["fmtHm"] as! [[Any]] { XCTAssertEqual(Rules.fmtHm(dbl(r[0])!), r[1] as! String) }
        for r in F["isoLocal"] as! [[Any]] { XCTAssertEqual(Rules.isoLocal((r[0] as! NSNumber).int64Value, (r[1] as! NSNumber).intValue), r[2] as! String) }
    }

    func testTextRules() {
        for r in F["csvRow"] as! [[Any]] {
            let cells = (r[0] as! [Any]).map { $0 is NSNull ? nil : $0 } as [Any?]
            XCTAssertEqual(Rules.csvRow(cells), r[1] as! String)
        }
        for r in F["escapeHtml"] as! [[String]] { XCTAssertEqual(Rules.escapeHtml(r[0]), r[1]) }
        for r in F["fillReport"] as! [[Any]] {
            let d = (r[1] as! [String: Any]).mapValues { $0 as Any? }
            XCTAssertEqual(Rules.fillReport(r[0] as! String, d), r[2] as! String)
        }
        for r in F["sanitizeSerial"] as! [[String]] { XCTAssertEqual(Rules.sanitizeSerial(r[0]), r[1]) }
        for r in F["isPlaceholderSerial"] as! [[Any]] { XCTAssertEqual(Rules.isPlaceholderSerial(r[0] as? String), r[1] as! Bool, "\(r)") }
        for r in F["validSample"] as! [[Any]] {
            let i = r[0] as! [String: Any], o = r[2] as! [String: Any]
            var rate = dbl(i["rateMw"]), mwh = dbl(i["mwh"]), pct = dbl(i["pct"])
            Rules.validSample(rateMw: &rate, mwh: &mwh, pct: &pct, fullMwh: dbl(r[1]))
            XCTAssertEqual(rate, dbl(o["rateMw"])); XCTAssertEqual(mwh, dbl(o["mwh"])); XCTAssertEqual(pct, dbl(o["pct"]))
        }
        for r in F["endReason"] as! [[Any]] { XCTAssertEqual(Rules.endReason(r[0] as? String, dbl(r[1]), dbl(r[2])!), r[3] as! String) }
        for r in F["powerState"] as! [[Any]] { XCTAssertEqual(Rules.powerState(r[0] as! Bool, r[1] as! Bool, dbl(r[2])), r[3] as! String) }
    }

    func testMacEndTexts() {
        XCTAssertEqual(Rules.endReason("battery_ran_out", 4, 18060, mac: true), "Battery ran out: macOS put the Mac to sleep at 4% after 5:01")
        XCTAssertEqual(Rules.endReason("session_end", 30, 3600, mac: true), "macOS shut down at 30% after 1:00")
    }
}

final class BatteryMappingTests: XCTestCase {
    // Intel MacBook Air (MaxCapacity in mAh, no raw keys), discharging; Amperage handed over as the u64 bit pattern.
    let intel: [String: Any] = ["DesignCapacity": 7150, "MaxCapacity": 5900, "CurrentCapacity": 4720, "Voltage": 7600,
        "Amperage": NSNumber(value: UInt64(bitPattern: -1200)), "CycleCount": 812, "Temperature": 3050,
        "ExternalConnected": false, "IsCharging": false, "BatterySerialNumber": "D86123", "Manufacturer": "SMP"]
    // Apple Silicon: MaxCapacity / CurrentCapacity are percentages; the raw keys hold mAh.
    let arm: [String: Any] = ["DesignCapacity": 4382, "MaxCapacity": 100, "CurrentCapacity": 87, "AppleRawMaxCapacity": 4100,
        "AppleRawCurrentCapacity": 3567, "NominalChargeCapacity": 4150, "Voltage": 12650, "InstantAmperage": -650,
        "CycleCount": 0, "Temperature": 2988, "ExternalConnected": false, "IsCharging": false]

    override func setUp() { Battery.resetCapacityMv() }

    // MacBookAir8,2 test, 2026-12-22: 3,909 mAh read at 13,040 mV (unplugged) then 12,766 mV (3 s later), full 4,174 mAh,
    // 3,529 mAh after 1,514 s, draw 8.9–15.2 W. mAh × live V gave 17.9 W; the fixed 3 × 3.8 V gives a real figure.
    func testFixedVoltageNoReReportAndAverageInsideMinMax() {
        let at = { (mah: Int, mv: Int) -> [String: Any] in
            ["DesignCapacity": 4380, "MaxCapacity": 4174, "CurrentCapacity": mah, "Voltage": mv, "Amperage": -900,
             "ExternalConnected": false, "IsCharging": false] }
        XCTAssertEqual(Battery.nominalMv(13040, charge: 0.94), 11400, "3 cells × 3.8 V")
        XCTAssertEqual(Battery.nominalMv(16900, charge: 0.97), 15200, "4 cells")
        XCTAssertEqual(Battery.nominalMv(12100, charge: 0.5), 12100, "below 90%: the first voltage, kept")
        let unplugged = Battery.liveRow(at(3909, 13040), id: "AppleSmartBattery")
        let started = Battery.liveRow(at(3909, 12766), id: "AppleSmartBattery")
        XCTAssertEqual(unplugged.mwh, 44563); XCTAssertEqual(started.mwh, unplugged.mwh, "no re-report with no drain")
        let info = Battery.infoRow(at(3909, 12766), id: "AppleSmartBattery")
        XCTAssertEqual(info.fullMwh, 47584); XCTAssertEqual(info.designMwh, 49932, "Apple's rated 49.9 Wh")
        let end = Battery.liveRow(at(3529, 12311), id: "AppleSmartBattery")
        var g = Seg(); g.startMs = 0; g.endMs = 1_514_000; g.startPct = 99; g.endPct = 89; g.startMwh = unplugged.mwh; g.endMwh = end.mwh
        let w = Rules.avgW([g])!
        XCTAssertTrue(w > 8.894 && w < 15.198, "average \(w) W inside min / max")
        var old = g; old.startMwh = 50973; old.endMwh = 43446   // the 15.5.2 numbers
        XCTAssertEqual(Rules.withinMinMax(Rules.avgW([old]), 8.894, 15.198), 15.198, "guard: never above the max")
        XCTAssertEqual(Rules.withinMinMax(5, 8.894, 15.198), 8.894)
        XCTAssertNil(Rules.withinMinMax(nil, 8.894, 15.198))
    }

    func testIntelMapping() {
        let b = Battery.infoRow(intel, id: "AppleSmartBattery")
        XCTAssertEqual(b.designMwh, 54340); XCTAssertEqual(b.fullMwh, 44840); XCTAssertEqual(b.cycles, 812)
        XCTAssertEqual(b.serial, "D86123"); XCTAssertEqual(b.manufacturer, "SMP")
        let l = Battery.liveRow(intel, id: "AppleSmartBattery")
        XCTAssertEqual(l.state, "discharging"); XCTAssertEqual(l.mwh, 35872)
        XCTAssertEqual(l.rateMw, 9120, "positive amount from a negative (wrapped) amperage")
        XCTAssertEqual(l.tempC, 30.5)
    }

    func testAppleSiliconMapping() {
        XCTAssertEqual(Battery.fullMah(arm), 4100, "AppleRawMaxCapacity first; MaxCapacity 100 is a %")
        XCTAssertEqual(Battery.remainingMah(arm), 3567)
        let b = Battery.infoRow(arm, id: "AppleSmartBattery")
        XCTAssertNil(b.cycles, "CycleCount 0 = not reported")
        XCTAssertEqual(b.fullMwh, 51865)
        XCTAssertEqual(Battery.liveRow(arm, id: "x").rateMw, 8223)
    }

    func testBoundsAndMissingKeys() {
        XCTAssertEqual(Battery.signedMa(NSNumber(value: UInt64(18446744073709550616))), -1000)
        XCTAssertNil(Battery.rateMw(0, 12000)); XCTAssertNil(Battery.rateMw(30000, 12000), "over 300,000 mW")
        XCTAssertNil(Battery.tempC(12000)); XCTAssertNil(Battery.tempC(-3000)); XCTAssertEqual(Battery.tempC(2550), 25.5)
        let empty = Battery.liveRow([:], id: "x")
        XCTAssertNil(empty.mwh); XCTAssertNil(empty.rateMw); XCTAssertNil(empty.mv); XCTAssertNil(empty.tempC)
        XCTAssertNil(Battery.fullMah(["MaxCapacity": 100]))
        let ps = Battery.powerFromIOPS(["Current Capacity": 97, "Max Capacity": 100, "Power Source State": "AC Power", "Is Charging": true])
        XCTAssertEqual(ps.pct, 97); XCTAssertTrue(ps.ac); XCTAssertTrue(ps.charging)
        XCTAssertNil(Battery.powerFromIOPS(["Power Source State": "Battery Power"]).pct, "missing % is nil, never a guess")
        XCTAssertFalse(Battery.powerFromIOPS(nil).present)
    }
}

final class ServerTests: XCTestCase {
    func testChecks() {
        let t = "abc"
        XCTAssertEqual(Server.checkRequest("GET", false, "localhost:47600", 47600, "/", nil, t), 403)
        XCTAssertEqual(Server.checkRequest("GET", true, "127.0.0.1:47600", 47600, "/", nil, t), 400)
        XCTAssertEqual(Server.checkRequest("OPTIONS", true, "localhost:47600", 47600, "/api/state", t, t), 403)
        XCTAssertEqual(Server.checkRequest("PUT", true, "localhost:47600", 47600, "/", nil, t), 405)
        XCTAssertEqual(Server.checkRequest("GET", true, "localhost:47600", 47600, "/api/state", "abd", t), 403)
        XCTAssertEqual(Server.checkRequest("GET", true, "LOCALHOST:47600", 47600, "/api/state", t, t), 0)
        XCTAssertEqual(Server.checkRequest("GET", true, "localhost:47600", 47600, "/media/loop.mp4", nil, t), 0)
        XCTAssertEqual(Server.checkRequest("GET", true, "localhost:47600", 47600, "/secret", nil, t), 404)
        XCTAssertFalse(Server.responseHeaders("x").contains { $0.0.lowercased().hasPrefix("access-control") })
    }

    func testRanges() {
        let mb = Server.mediaChunk
        XCTAssertEqual(Server.parseRange(nil, 3 * mb, mb).2, mb - 1, "a full GET is capped at 1 MB")
        XCTAssertEqual(Server.parseRange("bytes=100-", 3 * mb, mb).1, 100)
        XCTAssertEqual(Server.parseRange("bytes=-500", 1000, mb).1, 500)
        XCTAssertEqual(Server.parseRange("bytes=5000-", 1000, mb).0, 416)
        XCTAssertEqual(Server.parseRange("bytes=0-1,5-6", 1000, mb).0, 416)
    }

    func testLiveServer() throws {
        let dir = tmpDir()
        let media = dir.appendingPathComponent("loop.mp4")
        try Data(repeating: 7, count: 3 * 1024 * 1024).write(to: media)
        let s = Server()
        s.indexHtml = Data("<html>ok</html>".utf8)
        s.getSnapshot = { ["rev": 1, "samples": [["rev": 1], ["rev": 5]] as [[String: Any]]] }
        s.mediaExt = "mp4"; s.mediaURL = media
        s.runCommand = { name, _, _ in ["ok": true, "name": name] }
        XCTAssertTrue(s.start())
        defer { s.stop() }
        func req(_ path: String, method: String = "GET", token: String? = nil, range: String? = nil) -> (Int, Data, [AnyHashable: Any]) {
            var r = URLRequest(url: URL(string: "http://localhost:\(s.port)" + path)!, timeoutInterval: 5)
            r.httpMethod = method
            if let t = token { r.setValue(t, forHTTPHeaderField: "X-Laptap-Token") }
            if let g = range { r.setValue(g, forHTTPHeaderField: "Range") }
            let sem = DispatchSemaphore(value: 0); var out: (Int, Data, [AnyHashable: Any]) = (0, Data(), [:])
            URLSession.shared.dataTask(with: r) { d, resp, _ in
                let h = resp as? HTTPURLResponse
                out = (h?.statusCode ?? 0, d ?? Data(), h?.allHeaderFields ?? [:]); sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 6)
            return out
        }
        XCTAssertEqual(req("/").0, 200)
        XCTAssertEqual(req("/api/state").0, 403, "no token")
        let st = req("/api/state?since=1", token: s.token)
        XCTAssertEqual(st.0, 200)
        let j = try JSONSerialization.jsonObject(with: st.1) as! [String: Any]
        XCTAssertEqual((j["samples"] as! [Any]).count, 1, "only samples newer than since")
        XCTAssertFalse(st.2.keys.contains { "\($0)".lowercased().hasPrefix("access-control") })
        XCTAssertEqual(req("/api/state", method: "OPTIONS", token: s.token).0, 403)
        XCTAssertEqual(req("/api/nope", method: "POST", token: s.token).0, 404)
        XCTAssertEqual(req("/api/arm", method: "POST", token: s.token).0, 200)
        let m = req("/media/loop.mp4", range: "bytes=0-")
        XCTAssertEqual(m.0, 206); XCTAssertEqual(m.1.count, 1024 * 1024)
        XCTAssertEqual(req("/media/loop.webm").0, 404)
        // /api/state still answers fast while media reads run.
        for _ in 0..<4 { DispatchQueue.global().async { _ = req("/media/loop.mp4", range: "bytes=1048576-") } }
        let t0 = Date()
        XCTAssertEqual(req("/api/state", token: s.token).0, 200)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
    }
}

final class UpdateTests: XCTestCase {
    var key: P256.Signing.PrivateKey!
    override func setUp() { key = P256.Signing.PrivateKey() }

    func manifest(release: Int = 17, version: String = "15.5.0", platform: String = "mac") -> Data {
        Data("{\"format\":1,\"product\":\"laptap-battery-logger\",\"platform\":\"\(platform)\",\"release\":\(release),\"version\":\"\(version)\",\"tag\":\"v\(version)\",\"published\":\"2026-12-03\",\"zip\":{\"asset\":\"Laptap-Battery-Logger-mac.zip\",\"sha256\":\"\(String(repeating: "ab", count: 32))\",\"size\":15000000}}".utf8)
    }
    func sign(_ d: Data) -> String { try! key.signature(for: SHA256.hash(data: d)).rawRepresentation.base64EncodedString() }

    func testVerifyAndRules() {
        let raw = manifest(), pub = key.publicKey.rawRepresentation
        XCTAssertTrue(Updater.verifySig(raw, sign(raw), [pub]))
        XCTAssertFalse(Updater.verifySig(raw + Data(" ".utf8), sign(raw), [pub]), "one byte changed")
        XCTAssertFalse(Updater.verifySig(raw, sign(raw), [P256.Signing.PrivateKey().publicKey.rawRepresentation]), "other key")
        XCTAssertFalse(Updater.verifySig(raw, "not base64", [pub]))
        let m = Updater.parse(raw)!
        XCTAssertNil(Updater.checkRules(m, 16))
        XCTAssertEqual(Updater.checkRules(m, 17), "not newer")
        XCTAssertEqual(Updater.checkRules(Updater.parse(manifest(platform: "windows"))!, 16), "wrong platform")
        XCTAssertEqual(Updater.checkRules(Updater.parse(manifest(release: 2000))!, 16), "release jump too big")
        var big = m; big.size = UpdateConfig.maxZipBytes + 1
        XCTAssertEqual(Updater.checkRules(big, 16), "bad size")
        var tag = m; tag.tag = "v15.5.1"
        XCTAssertEqual(Updater.checkRules(tag, 16), "bad tag")
        XCTAssertNil(Updater.parse(Data("{\"product\":\"x\"}".utf8)))
    }

    // A manifest signed by tools/KeyTools.cs (Windows CNG, P1363) verifies with CryptoKit.
    func testCrossLanguageVector() {
        let v = fixture("update-vector.json")
        let k = Updater.keyData(v["x"] as! String, v["y"] as! String)!
        XCTAssertTrue(Updater.verifySig(Data((v["manifest"] as! String).utf8), v["sig"] as! String, [k]))
        XCTAssertEqual(Updater.parse(Data((v["manifest"] as! String).utf8))?.platform, "mac")
    }

    func testOwnerKeysBuiltIn() { XCTAssertEqual(Updater.keys().count >= 2, true, "both owner keys from src/UpdateKeys.cs") }

    func testTranslocatedAndReadOnly() {
        XCTAssertTrue(Updater.isTranslocated("/private/var/folders/xy/T/AppTranslocation/1234/d/Laptap Battery Logger.app"))
        XCTAssertFalse(Updater.isTranslocated("/Volumes/LAPTAP/Laptap Battery Logger.app"))
        XCTAssertFalse(Updater.folderWritable(URL(fileURLWithPath: "/System")))
    }

    func fakeApp(_ dir: URL, _ name: String, _ version: String) -> URL {
        let app = dir.appendingPathComponent(name, isDirectory: true)
        try! FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let plist: NSDictionary = ["CFBundleShortVersionString": version, "CFBundleExecutable": "LaptapBatteryLogger"]
        plist.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true)
        try! Data("#!/bin/sh\nexit 0\n".utf8).write(to: app.appendingPathComponent("Contents/MacOS/LaptapBatteryLogger"))
        return app
    }

    func testSwapRepairAndCodesignGate() {
        let dir = tmpDir()
        Updater.appURL = fakeApp(dir, "Laptap Battery Logger.app", "15.4.1")
        try! FileManager.default.createDirectory(at: Updater.stageDir, withIntermediateDirectories: true)
        _ = fakeApp(Updater.stageDir, "Laptap Battery Logger.app", "15.5.0")
        XCTAssertNotNil(Updater.checkBundle(Updater.stagedApp, "15.5.0"), "an unsigned, non-universal bundle never swaps")
        XCTAssertNotNil(Updater.checkBundle(Updater.stagedApp, "15.6.0"))
        XCTAssertTrue(Updater.swap())
        XCTAssertEqual(NSDictionary(contentsOf: Updater.appURL.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String, "15.5.0")
        XCTAssertTrue(FileManager.default.fileExists(atPath: Updater.oldURL.path), "the old app is kept hidden")
        XCTAssertTrue(Updater.oldURL.lastPathComponent.hasPrefix("."))
        Updater.repair()
        XCTAssertFalse(FileManager.default.fileExists(atPath: Updater.oldURL.path), "the next start deletes the hidden old copy")
    }

    // The new bundle is launched BY PATH as a new instance while the old one still runs, and its owner marker ends the hand-off.
    func testHandOffLaunchesByPath() {
        let dir = tmpDir()
        Paths.baseDir = dir.appendingPathComponent("data", isDirectory: true); Paths.ensure(Paths.baseDir)
        Updater.appURL = fakeApp(dir, "Laptap Battery Logger.app", "15.5.0")
        var launchedAt: URL? = nil
        let saved = Updater.launch
        defer { Updater.launch = saved }
        Updater.launch = { app, args in
            launchedAt = app
            let nonce = args[1]
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "echo \"owner $$\" > \"\(Updater.markerPath(nonce).path)\"; sleep 3"]
            try p.run(); return p
        }
        var released = false
        var child: Process? = nil
        XCTAssertNil(Updater.handOff([], releaseMain: { released = true }, waitMs: 5000, child: &child))
        XCTAssertEqual(launchedAt, Updater.appURL)
        XCTAssertTrue(released)
        child?.terminate()
    }
}

final class FakeHW: Hardware {
    var pct: Double = 99, ac = false, t: Int64 = 1_800_000_000_000
    var mwh: Double { pct * 500 }
    override func powerStatus() -> PowerStatus { var p = PowerStatus(); p.ac = ac; p.pct = pct; p.present = true; return p }
    override func readLive(_ f: Double?) -> Sample {
        var s = Sample(); s.ms = t; s.pct = pct; s.mwh = mwh; s.fullMwh = 50000; s.rateMw = ac ? nil : 8000; s.mv = 12000; s.ac = ac; s.rateSrc = "iokit"
        return s
    }
    override func readStatic() -> StaticInfo {
        var si = StaticInfo(); si.manufacturer = "Apple"; si.model = "MacBookAir7,2"; si.serial = "C02TEST1"; si.windows = "macOS 12.7.6"
        var b = BatteryInfo(); b.id = "AppleSmartBattery"; b.designMwh = 54000; b.fullMwh = 50000; si.batteries = [b]
        return si
    }
    override func readFullByInstance() -> [String: Double?] { ["AppleSmartBattery": 50000] }
    override func lid() -> String? { "1" }
    override func keepAwake(_ on: Bool) {}
    override func execState() -> String { "test" }
    override func now() -> Int64 { t }
    override func beep() {}
}

final class EngineSleepTests: XCTestCase {
    var en: Engine!, hw: FakeHW!
    override func setUp() {
        let dir = tmpDir()
        Paths.baseDir = dir.appendingPathComponent("data", isDirectory: true); Paths.ensure(Paths.baseDir)
        Report.qaOutDir = dir
        hw = FakeHW(); en = Engine(); en.hw = hw; en.qaNoWindow = true
        en.indexHtml = "<template id=\"report\"><div><span>Battery saver</span><span>{{saver}}</span></div><div>{{reason}}</div></template>"
        hw.pct = 90; hw.ac = false
        en.tick()
        XCTAssertNil(en.command("start-anyway", nil)["error"])
        XCTAssertEqual(en.S?.status, "running")
    }
    func advance(_ s: Int64) { hw.t += s * 1000 }

    func testSleepThenWakeResumes() {
        advance(60); hw.pct = 80; en.tick()
        en.onSuspend(hw.t)
        XCTAssertEqual(en.S?.status, "paused"); XCTAssertEqual(en.pauseReasons(), ["sleep"])
        advance(600); en.onResume(hw.t)
        advance(5); hw.pct = 78; en.tick()
        XCTAssertEqual(en.S?.status, "running")
        XCTAssertEqual(en.S?.gaps.first?.reason, "slept")
        XCTAssertTrue(en.S!.events.contains { $0.type == "wake" })
    }

    func testWakeBeforeSuspendOrderIsHarmless() {
        en.onResume(hw.t)                     // a stray wake with no sleep: nothing happens
        XCTAssertEqual(en.S?.status, "running")
        en.onSuspend(hw.t); en.onSuspend(hw.t + 10)   // the second suspend is ignored
        XCTAssertEqual(en.S!.events.filter { $0.type == "sleep" }.count, 1)
    }

    func testCriticalSleepEndsAsBatteryRanOut() {
        hw.pct = 4; advance(30); en.tick()
        en.onSuspend(hw.t)
        XCTAssertEqual(en.S?.status, "done")
        XCTAssertEqual(en.S?.endKind, "battery_ran_out")
        XCTAssertTrue(en.S!.endText!.hasPrefix("Battery ran out: macOS put the Mac to sleep at 4%"))
        let html = try! String(contentsOfFile: en.S!.reportPath!, encoding: .utf8)
        XCTAssertTrue(html.contains("Low Power Mode"), "the Mac's own report label")
    }

    func testDiagnosticsLoggedOnlyOnceStarted() {
        en.launchDiagnostics = { nil }
        _ = en.command("diagnostics", nil)
        XCTAssertFalse(en.S!.events.contains { $0.type == "diagnostics" }, "Terminal asked, not yet started")
        XCTAssertEqual((en.appDict()["diagnostics"] as? [String: Any])?["state"] as? String, "starting")
        _ = en.command("diagnostics-started", nil)
        XCTAssertEqual(en.S!.events.filter { $0.type == "diagnostics" }.count, 1)
        _ = en.command("diagnostics", nil); _ = en.command("diagnostics-failed", nil)
        XCTAssertEqual(en.S!.events.filter { $0.type == "diagnostics" }.count, 1, "a failed start logs nothing")
        XCTAssertEqual((en.appDict()["diagnostics"] as? [String: Any])?["state"] as? String, "failed")
    }

    func testPlatformAndMedia() {
        en.mediaInfo = ["packaged": "mp4", "sizeBytes": 12_056_564]
        let app = en.appDict()
        XCTAssertEqual(app["platform"] as? String, "mac")
        XCTAssertEqual((app["media"] as? [String: Any])?["packaged"] as? String, "mp4")
        en.publish()
        XCTAssertNotNil(JSONSerialization.isValidJSONObject(en.snapshot) ? en.snapshot : nil, "the snapshot serialises")
    }
}

final class PowerAndDiagnosticsTests: XCTestCase {
    // will-sleep: the engine flushes first, then macOS is allowed to sleep; can-sleep is allowed at once.
    func testWillSleepFlushesThenAllows() {
        let w = PowerWatch()
        var order: [String] = []
        w.run = { name, _, _ in order.append(name) }
        w.allow = { _ in order.append("allow") }
        w.handle(SleepMessage.systemWillSleep, 1)
        XCTAssertEqual(order, ["suspend", "allow"])
        order = []
        w.handle(SleepMessage.canSystemSleep, 1)
        XCTAssertEqual(order, ["allow"])
        order = []
        w.handle(SleepMessage.systemHasPoweredOn, 0)
        XCTAssertEqual(order, ["resume-power"])
    }

    // 15.5.1: the .command downloads to a temp file and runs it (no `curl | bash`), writes its status, keeps Terminal open.
    func testCommandTextBuilder() {
        let t = Diagnostics.commandText(status: "/Users/x/Library/Application Support/LaptapBatteryLogger/it's.status")
        XCTAssertTrue(t.hasPrefix("#!/bin/bash\n"), "shebang first")
        XCTAssertFalse(t.contains("\r"), "LF line endings only")
        XCTAssertFalse(t.contains("| bash"), "never a piped script")
        XCTAssertTrue(t.contains("curl -fsSL 'https://test.laptap.com.ph' -o \"$F\""))
        XCTAssertTrue(t.contains("F=$(mktemp /tmp/laptap_XXXXXX)"), "the server script's own /tmp/laptap_* clean-up applies")
        XCTAssertTrue(t.contains("ST='/Users/x/Library/Application Support/LaptapBatteryLogger/it'\\''s.status'"), "single-quoted path")
        XCTAssertTrue(t.contains("echo running > \"$ST\""))
        XCTAssertTrue(t.contains("echo download-failed > \"$ST\""))
        XCTAssertTrue(t.contains("echo \"done $RC\" > \"$ST\""))
        XCTAssertTrue(t.hasSuffix("pause_close\n"), "Terminal stays open on the output")
        XCTAssertEqual(Diagnostics.shQuote("a'b"), "'a'\\''b'")
    }

    func testCommandFileWrittenExecutable() throws {
        let d = tmpDir(), u = d.appendingPathComponent("run-diagnostics.command"), st = d.appendingPathComponent("diagnostics.status")
        XCTAssertNil(Diagnostics.write(to: u, status: st))
        XCTAssertEqual(try String(contentsOf: u, encoding: .utf8), Diagnostics.commandText(status: st.path))
        let mode = try FileManager.default.attributesOfItem(atPath: u.path)[.posixPermissions] as! NSNumber
        XCTAssertEqual(mode.intValue & 0o777, 0o755)
    }

    // Runs the real .command with bash against a local fake script (file:// URL), as Terminal would.
    func testCommandRunsTheDownloadedScript() throws {
        let d = tmpDir(), st = d.appendingPathComponent("diagnostics.status"), out = d.appendingPathComponent("ran.txt")
        let fake = d.appendingPathComponent("fake.sh")
        try "echo ran > '\(out.path)'\nexit 3\n".write(to: fake, atomically: true, encoding: .utf8)
        func run(_ url: String) throws -> Int32 {
            let cmd = d.appendingPathComponent("t.command")
            try Diagnostics.commandText(status: st.path, url: url).write(to: cmd, atomically: true, encoding: .utf8)
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/bash"); p.arguments = [cmd.path]
            p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit(); return p.terminationStatus
        }
        XCTAssertEqual(try run(fake.absoluteString), 0)
        XCTAssertEqual(Diagnostics.status(at: st), "done 3")
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.path), "the downloaded script ran")
        XCTAssertTrue(Diagnostics.waitStarted(timeout: 0, at: st, sleep: { _ in }))
        XCTAssertEqual(try run(d.appendingPathComponent("missing.sh").absoluteString), 1)
        XCTAssertEqual(Diagnostics.status(at: st), "download-failed")
        XCTAssertFalse(Diagnostics.waitStarted(timeout: 5, at: st, sleep: { _ in }))
    }

    func testWaitStarted() throws {
        let st = tmpDir().appendingPathComponent("diagnostics.status")
        var n = 0
        XCTAssertFalse(Diagnostics.waitStarted(timeout: 2, poll: 0.5, at: st, sleep: { _ in n += 1 }), "nothing written in time")
        XCTAssertEqual(n, 5)
        try "downloading\n".write(to: st, atomically: true, encoding: .utf8)
        XCTAssertFalse(Diagnostics.waitStarted(timeout: 1, at: st, sleep: { _ in }), "still downloading is not started")
        try "running\n".write(to: st, atomically: true, encoding: .utf8)
        XCTAssertTrue(Diagnostics.waitStarted(timeout: 1, at: st, sleep: { _ in }))
    }

    // Older Intel Macs (MacBook Air 7,2) keep the battery serial as "Serial", sometimes inside BatteryData.
    func testBatterySerialKeys() {
        XCTAssertEqual(Battery.batterySerial(["BatterySerialNumber": "D86123"]), "D86123")
        XCTAssertEqual(Battery.batterySerial(["Serial": " C01234 "]), "C01234")
        XCTAssertEqual(Battery.batterySerial(["BatteryData": ["Serial": "F5D7"]]), "F5D7")
        XCTAssertEqual(Battery.batterySerial(["LegacyBatteryInfo": ["Serial": "AB12"]]), "AB12")
        XCTAssertNil(Battery.batterySerial(["Serial": "  "]))
        XCTAssertEqual(Battery.infoRow(["Serial": "C01234", "Manufacturer": "DP"], id: "x").serial, "C01234")
        XCTAssertEqual(Battery.infoRow(["Serial": "C01234", "Manufacturer": "DP"], id: "x").manufacturer, "DP", "raw maker kept")
    }

    // The battery row's Charge is the % macOS shows (the Charge tile), never remaining ÷ full.
    func testBatteryRowChargeIsTheShownPercent() {
        var si = StaticInfo(); var b = BatteryInfo(); b.id = "AppleSmartBattery"; b.designMwh = 54400; b.fullMwh = 54400; si.batteries = [b]
        var live = Sample(); live.pct = 86; var per = BatLive(); per.id = "AppleSmartBattery"; per.mwh = 44200; per.state = "discharging"
        live.per = [per]
        let row = Engine.batteryList(si, nil, live, shownPct: 86)[0]
        XCTAssertEqual(row["pct"] as? Double, 86, "not 81 (44.2 ÷ 54.4)")
        XCTAssertEqual(row["nowMwh"] as? Double, 44200)
        XCTAssertNotNil(row["energyNote"] as? String)
    }

    func testReportLabelsForMac() {
        let t = "<div><span>Battery saver</span><span>{{saver}}</span></div>\n<div><span>Power plan</span><span>{{plan}}</span></div>\n<div><span>Windows</span><span>{{windows}}</span></div>\nBattery Logger v1 · Windows data"
        let m = Report.macLabels(t)
        XCTAssertTrue(m.contains("Low Power Mode")); XCTAssertFalse(m.contains("Power plan"))
        XCTAssertTrue(m.contains("<span>System</span>")); XCTAssertTrue(m.contains("macOS data"))
    }
}
