// mac/Sources/LaptapBatteryLoggerCore/Engine.swift
// A test's life, the Mac port of src/Session.cs: start, counted segments, charger pauses, sleep pauses, alarm, end,
// recovery. The same events, statuses, texts and /api/state fields. Everything here runs on the MAIN thread only
// (it owns keep-awake and is the only writer of the session); the server and power callbacks hand it commands.
import Foundation

public struct GapInfo: Codable { public var fromMs: Int64 = 0, toMs: Int64 = 0; public var reason = "" }
public struct ManualStartInfo: Codable { public var pct: Double? = nil; public var ms: Int64 = 0 }
public struct PauseInfo: Codable { public var fromMs: Int64 = 0; public var toMs: Int64? = nil }

public struct EventRow: Codable {
    public var ms: Int64 = 0, rev: Int64 = 0
    public var seq = 0          // the event's id within its test: 1, 2, 3… in the order logged; kept in session.json, never reused
    public var type = "", label = "", kind = "ev"   // kind: ev | gap | alarm (table style in the report)
    public var pct: Double? = nil, mwh: Double? = nil, rateMw: Double? = nil
    public var elapsedS: Double = 0
    public var note = ""
    public var fromMs: Int64? = nil, toMs: Int64? = nil
}

public struct SessionData: Codable {
    public var id = "", status = "running", version = AppVersion.version
    public var alarmPct = 15
    public var eventSeq = 0
    public var startedMs: Int64 = 0
    public var unplugMs: Int64? = nil, endMs: Int64? = nil, lastSampleMs: Int64? = nil, alarmMs: Int64? = nil
    public var startPct: Double? = nil, startMwh: Double? = nil, endPct: Double? = nil, endMwh: Double? = nil, lastPct: Double? = nil, lastMwh: Double? = nil
    public var endKind: String? = nil, endText: String? = nil
    public var alarm = false, alarmAck = false
    public var preSaving = false
    public var segments: [Seg] = []
    public var openSeg: Seg? = nil
    public var gaps: [GapInfo] = []
    public var pauses: [PauseInfo] = []
    public var events: [EventRow] = []
    public var startInfo: StaticInfo? = nil
    public var endFull: [String: Double?]? = nil
    public var brightnessStart: Double? = nil, brightnessEnd: Double? = nil
    public var saverAtStart = false
    public var saverOnPct: Double? = nil
    public var saverOnMs: Int64? = nil
    public var execStart = "n/a", execEnd = "n/a"
    public var reportPath: String? = nil, csvPath: String? = nil
    public var minW: Double? = nil, maxW: Double? = nil
    public var manualStart: ManualStartInfo? = nil
    public var manualPaused = false, chargerIn = false, asleep = false
    public var sleepFromMs: Int64? = nil
    public var batteryMap: [String] = []
    public var batteriesSeen: [String] = []
    public var videoSource: String? = nil
    public var videoVisibleMs: Int64 = 0
    public var lowLogged = false, criticalLogged = false

    public init() {}
    public func countedNow(_ now: Int64) -> Double {
        var s = Rules.countedTime(segments)
        if let o = openSeg { s += Double(now - o.startMs) / 1000 }
        return s
    }
}

// ---------- hardware seam: the real Mac calls; tests swap in a fake battery ----------
open class Hardware {
    public init() {}
    open func powerStatus() -> PowerStatus { Battery.powerStatus() }
    open func readLive(_ fullMwh: Double?) -> Sample { Battery.readLive(fullMwh) }
    open func readStatic() -> StaticInfo { Battery.readStatic() }
    open func readFullByInstance() -> [String: Double?] { Battery.readFullByInstance() }
    open func lid() -> String? { Battery.lidState() }
    open func keepAwake(_ on: Bool) { KeepAwake.set(on) }
    open func execState() -> String { KeepAwake.text() }
    open func now() -> Int64 { Rules.nowMs() }
    open func beep() { Beeper.beep() }
}

// The one beep (the app target sets it to NSSound.beep; the core stays AppKit-free).
public enum Beeper { public static var beep: () -> Void = {} }

public final class Engine {
    public var S: SessionData? = nil
    public var samples: [Sample] = []
    public var info = StaticInfo()
    public var latest: Sample? = nil
    public var alarmPct = 15
    public var qaAlarmPct = 0
    public var qaNoWindow = false
    public var windowOwned = true          // the app's own window is the lifetime (no quiet exit)
    public var quitRequested = false
    public var quitStep: String? = nil
    public var suppressReportOpen = false
    public var openWindow: () -> Void = {}
    public var openFile: (String) throws -> Void = { _ in }
    public var launchDiagnostics: () -> String? = { "Laptap Diagnostics can't be opened here." }
    public var indexHtml = ""
    public var hw = Hardware()
    public var computerName = ""

    // ---- start flow: the app owns checks, arming and the countdown ----
    public var lastPollMs: () -> Int64 = { 0 }
    public var armed = true
    public var countdownEndsMs: Int64? = nil
    public static let countdownMs: Int64 = 3000
    var latch: Sample? = nil
    var latchUsable = false
    var latchExpired = false
    public static let latchMaxAgeMs: Int64 = 60000
    var cBattery = false, cPct96 = false, cUnplugged = false, cCapHint = false
    var capPct: Double? = nil; var capSinceMs: Int64 = 0
    var stateKey = ""
    public var updatedFrom: String? = nil
    public var requestPublish = false

    // ---- update hold, Restart now ----
    public static let holdCapMs: Int64 = 45000
    public var retryUpdate: () -> Void = {}
    public var spawnAfterExit: () -> String? = { "Restart is not available." }
    public var quitAtMs: Int64? = nil
    var holdSinceMs: Int64? = nil

    public var mediaInfo: [String: Any] = Engine.mediaNone()
    public static let wakeSettleMs: Int64 = 5000
    var wakeDueMs: Int64? = nil
    var asleepSinceTickMs: Int64 = 0
    public static func mediaNone() -> [String: Any] { ["packaged": NSNull(), "sizeBytes": NSNull()] }
    public func countdownDue() -> Bool { if let c = countdownEndsMs { return hw.now() >= c }; return false }

    var rev: Int64 = 0
    public let boot = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12))
    var lastAc: Bool? = nil
    var lastSaver = false
    var lastDisplay: String? = nil, lastLid: String? = nil
    var lastFullMs: Int64 = 0, lastTickMs: Int64 = 0
    public var launchMs: Int64
    var keepAwakeOn = false, reopened = false
    var curAc = false, curCharging = false; var curPct: Double? = nil
    var csv: FileHandle? = nil
    var sampleDicts: [[String: Any]] = []
    var eventDicts: [[String: Any]] = []
    let snapLock = NSLock()
    var snapshotStore: [String: Any] = [:]
    public var snapshot: [String: Any] {
        get { snapLock.lock(); defer { snapLock.unlock() }; return snapshotStore }
        set { snapLock.lock(); snapshotStore = newValue; snapLock.unlock() }
    }

    public init() { launchMs = Rules.nowMs() }

    var active: Bool { if let s = S { return s.status != "done" }; return false }

    // ---------- 1 s tick ----------
    public func tick() {
        let now = hw.now()
        let ps = hw.powerStatus()
        let ac = ps.ac, pct = ps.pct, saver = ps.saver, present = ps.present
        var changed = false

        if active && lastTickMs > 0 {
            if S!.asleep {
                // A suspend was seen. The wake callback normally ends it; if it was lost, a tick gap (the Mac slept) or
                // 30 s of steady ticks (it never slept) ends it here, once.
                if wakeDueMs == nil && (now - lastTickMs > 120000 || (asleepSinceTickMs > 0 && now - asleepSinceTickMs > 30000)) { wakeDueMs = now + Engine.wakeSettleMs; changed = true }
                if asleepSinceTickMs == 0 { asleepSinceTickMs = now }
            } else if S!.status == "running" && Rules.detectGap(lastFullMs, now, Rules.intervalFor(S!.lastPct, fastFromPct, true)) {
                handleGap(lastTickMs, now, ac); changed = true
            } else if S!.status != "running" && now - lastTickMs > 120000 {
                addEvent("gap", gapLabel(lastTickMs, now, "unknown"), "gap", nil, "unknown", lastTickMs, now); changed = true
            }
        }
        lastTickMs = now
        if active && S!.asleep, let w = wakeDueMs, now >= w { finishWake(now); changed = true }
        curPct = pct

        if let la = lastAc, ac != la { lastAc = ac; curAc = ac; onAcChange(ac); changed = true }
        lastAc = ac; curAc = ac

        if active && saver != lastSaver {
            let s = fullSample(nil)
            if saver && S!.saverOnPct == nil { S!.saverOnPct = s.pct; S!.saverOnMs = s.ms }
            addEvent(saver ? "saver_on" : "saver_off", saver ? "Low Power Mode on" : "Low Power Mode off", "ev", s)
            changed = true
        }
        lastSaver = saver
        if let lid = hw.lid() { onPowerSetting("lid", lid) }
        if active && !S!.asleep && !ac, let p = pct { changed = thresholds(p) || changed }

        if active && !S!.asleep {
            let iv = Rules.intervalFor(pct, fastFromPct, S!.status == "running")
            if now - lastFullMs >= Int64(iv) * 1000 {
                let s = fullSample(nil); changed = true
                if let st = S, st.status == "running", !s.ac, let p = s.pct, p <= Double(critPct + 3) { preSave() }
            }
        } else if now - lastFullMs >= 60000 { displaySample(); changed = true }

        changed = startFlow(now, ac, pct, present) || changed
        alarmFallback(now)
        if changed { publish() }
    }

    var planInfo: StaticInfo { S?.startInfo ?? info }
    public var critPct: Int { planInfo.criticalPct }
    // 10 s readings from 3% above the higher of the alarm and the critical level.
    var fastFromPct: Int { max(S?.alarmPct ?? alarmPct, critPct) }

    // Near the critical level the Desktop report + CSV are rewritten after every reading, so a sudden power cut still
    // leaves a report at most one reading old. The same files are overwritten at the end.
    public func preSave() {
        guard active else { return }
        if !S!.preSaving {
            S!.preSaving = true
            addEvent("presave", "Near the Mac's critical level: report kept saved", "ev", nil)
        }
        if let p = Report.saveAll(self), p.0 != S!.reportPath || p.1 != S!.csvPath { S!.reportPath = p.0; S!.csvPath = p.1; saveSession() }
    }

    // A sleep now ends the test as "battery ran out": on battery and at (or one point above) the critical level, or
    // below the alarm (D-M2). macOS forces that sleep and the Mac may never wake, so the report is written first.
    func criticalSleep() -> Bool {
        guard let st = S else { return false }
        let ps = hw.powerStatus()
        let p = ps.pct ?? st.lastPct
        guard !ps.ac, let v = p else { return false }
        return v <= Double(critPct + 1) || v < Double(st.alarmPct)
    }

    // Shut down / log out: the final report before macOS closes the app.
    func sessionEnding(_ phase: String) {
        guard active else { return }
        if phase != "end" { saveSession(); return }
        end("session_end", live: true, fast: true)
    }

    // The critical level, crossed while on battery: logged once per test.
    func thresholds(_ pct: Double) -> Bool {
        let si = S?.startInfo ?? info
        if !S!.criticalLogged && pct <= Double(si.criticalPct) {
            S!.criticalLogged = true; S!.lowLogged = true
            let t = "Battery critical (\(si.criticalPct)% level)"
            addEvent("critical_battery", t, "ev", fullSample(nil), t, nil, nil)
            return true
        }
        if !S!.lowLogged, let low = si.lowPct, pct <= Double(low) {
            S!.lowLogged = true
            let t = "Battery low (\(low)% level)"
            addEvent("low_battery", t, "ev", fullSample(nil), t, nil, nil)
            return true
        }
        return false
    }

    // Lid and display changes: the first notice is the current state, not a change. Logged only while a test runs.
    public func onPowerSetting(_ kind: String, _ value: String) {
        if kind == "lid" {
            let first = lastLid == nil, same = value == lastLid; lastLid = value
            if first || same || !active { return }
            addEvent(value == "0" ? "lid_closed" : "lid_opened", value == "0" ? "Lid closed" : "Lid opened", "ev", nil)
            publish()
        } else if kind == "display" {
            let first = lastDisplay == nil, same = value == lastDisplay; lastDisplay = value
            if first || same || !active { return }
            addEvent(value == "0" ? "display_off" : "display_on", value == "0" ? "Display off" : "Display on", "ev", nil)
            publish()
        }
    }

    public var isReady: Bool { S == nil }

    // Checks, latch, countdown. True if anything the page shows changed.
    func startFlow(_ now: Int64, _ ac: Bool, _ pct: Double?, _ present: Bool) -> Bool {
        cBattery = present
        cUnplugged = !ac
        if ac {
            cPct96 = Rules.canStart(pct)
            // Plugged in below 96% with a flat % for 10 min → hint at Optimized Battery Charging.
            if let p = pct, p < 96 {
                if capPct == nil || capPct! != p { capPct = p; capSinceMs = now }
                cCapHint = now - capSinceMs >= 10 * 60000
            } else { capPct = nil; cCapHint = false }
        } else {
            // Judged at the unplug moment; a latch is only good for 60 s before the countdown begins.
            if let l = latch, isReady, countdownEndsMs == nil, now - l.ms > Engine.latchMaxAgeMs { latch = nil; latchUsable = false; latchExpired = true }
            if latch == nil && !latchExpired && isReady && pct != nil { var l = hw.readLive(fullMwh()); if l.pct == nil { l.pct = pct }; latch = l; latchUsable = true }
            cPct96 = latch != nil ? Rules.canStart(latch!.pct) : Rules.canStart(pct)
            capPct = nil; cCapHint = false
        }
        let all = cBattery && cPct96 && cUnplugged
        if isReady {
            let watched = now - lastPollMs() <= 3000
            if let c = countdownEndsMs {
                if !all || !armed || now - lastContactMs() > 15000 { countdownEndsMs = nil }
                else if now >= c { countdownEndsMs = nil; startTest(fromLatch: latchUsable && latch != nil) }
            } else if armed && all && watched && !updateHoldsCountdown(now) { countdownEndsMs = now + Engine.countdownMs }
        } else { countdownEndsMs = nil }
        let key = "\(cBattery)|\(cPct96)|\(cUnplugged)|\(cCapHint)|\(armed)|\(countdownEndsMs.map(String.init) ?? "")|\(pct.map { Rules.numD($0) } ?? "")|\(ac)|\(S?.status ?? "-")"
        let changed = key != stateKey
        stateKey = key
        return changed
    }

    // How long the main loop may sleep: wake for the countdown's end or the wake settle.
    public func waitMs() -> Int {
        if let w = wakeDueMs { return Int(max(20, min(1000, w - hw.now()))) }
        guard let c = countdownEndsMs else { return 1000 }
        return Int(max(20, min(1000, c - hw.now())))
    }

    // The app quits only by the window (Quit / Stop test) or Restart now; never while a test runs.
    public func shouldExit() -> Bool {
        if active { return false }
        if let q = quitAtMs, hw.now() >= q { return true }
        return false
    }

    public func lastContactMs() -> Int64 { lastPollMs() }

    // Downloading and verifying hold the countdown for at most 45 s from when the hold began.
    public func updateHoldsCountdown(_ now: Int64) -> Bool {
        let ph = Updater.progress.phase
        if ph != "downloading" && ph != "verifying" { holdSinceMs = nil; return false }
        if holdSinceMs == nil { holdSinceMs = now }
        return now - holdSinceMs! < Engine.holdCapMs
    }

    // Restart now only when idle.
    public func restartIdle() -> Bool {
        if active { return false }
        let band = (isReady && countdownEndsMs == nil) || (S != nil && S!.status == "done" && (!S!.alarm || S!.alarmAck))
        return band && !Updater.anySessionNotDone()
    }

    // The one next step before a test: battery → charge → wait-update → unplug → nil.
    public func nextStep(_ now: Int64) -> String? {
        if !isReady { return nil }
        if !cBattery { return "battery" }
        if !cPct96 { return "charge" }
        if updateHoldsCountdown(now) { return "wait-update" }
        if !cUnplugged { return "unplug" }
        return nil
    }

    // Live numbers from the counted segments (the same rules as the result).
    public func liveDict() -> [String: Any] {
        var d: [String: Any] = ["avgW": NSNull(), "etaToAlarmS": NSNull(), "etaStable": false, "healthPct": NSNull()]
        guard let st = S else { return d }
        let si = st.startInfo ?? info
        let counted = samples.filter { !$0.ac && $0.pct != nil }
        if st.status == "running" {
            var eta = Rules.etaSmart(counted, st.alarmPct)
            if eta == nil && counted.count >= 5 {
                if let old = Rules.etaToAlarm(counted.map { [$0.elapsedS, $0.pct!] }, st.alarmPct) { eta = (old, true) }
            }
            if let e = eta { d["etaToAlarmS"] = e.0; d["etaStable"] = e.1 }
        }
        if counted.count < 5 { return d }
        var segs = st.segments
        if let o = st.openSeg, let l = latest, l.ms >= o.startMs {
            var x = Seg(); x.startMs = o.startMs; x.startPct = o.startPct; x.startMwh = o.startMwh
            x.endMs = l.ms; x.endPct = l.pct; x.endMwh = l.mwh; segs.append(x)
        }
        d["avgW"] = o(Rules.withinMinMax(Rules.avgW(segs), st.minW, st.maxW).map { ($0 * 100).rounded() / 100 })
        d["healthPct"] = o(Rules.health(si.totalFull(), si.totalDesign()).0)
        return d
    }

    // app.* (also read at serve time by the server, so the download % is current between publishes)
    let appLock = NSLock()
    public func appDict() -> [String: Any] {
        appLock.lock(); let qs = quitStep, owned = windowOwned, media = mediaInfo, uf = updatedFrom, diag = self.diag; appLock.unlock()
        return ["version": AppVersion.version, "release": AppVersion.release, "updatedFrom": o(uf), "updateNote": o(Updater.note),
                "update": Updater.progress.dict(), "media": media, "quitting": qs.map { ["step": $0] as Any } ?? NSNull(),
                "ownWindow": owned, "platform": "mac", "diagnostics": diag.map { ["state": $0.0, "ms": $0.1] as Any } ?? NSNull()]
    }
    // The Diagnostics button's state for the page: starting → started | failed (a failure shows a Try again toast).
    var diag: (String, Int64)? = nil
    func setDiag(_ state: String) { appLock.lock(); diag = (state, hw.now()); appLock.unlock() }
    public func setQuitStep(_ s: String?) { appLock.lock(); quitStep = s; appLock.unlock() }

    func alarmFallback(_ now: Int64) {
        guard let st = S, st.alarm, !st.alarmAck, let am = st.alarmMs else { return }
        let since = now - am
        if since < 60000 || since > 30 * 60000 { return }
        // Not acknowledged after a minute: bring the window up and beep once. The test keeps logging either way.
        if reopened { return }
        reopened = true
        if !qaNoWindow { openWindow() }
        hw.beep()
    }

    func triggerAlarm(_ s: Sample) {
        guard let st = S, st.status != "done", !st.alarm else { return }
        S!.alarm = true; S!.alarmAck = false; S!.alarmMs = s.ms
        let t = "Low battery (alarm level \(st.alarmPct)%)"   // logging continues until macOS puts the Mac to sleep
        addEvent("alarm", t, "alarm", s, t, nil, nil)
    }

    // ---------- samples ----------
    func fullMwh() -> Double? {
        if let si = S?.startInfo, let f = si.totalFull() { return f }
        return info.totalFull()
    }

    func displaySample() {
        let l = hw.readLive(fullMwh())
        latest = l; lastFullMs = l.ms; curCharging = l.charging
    }

    @discardableResult
    func fullSample(_ ev: String?) -> Sample {
        var s = hw.readLive(fullMwh())
        lastFullMs = s.ms; curCharging = s.charging
        if !s.ac && s.rateMw == nil, let st = S, let os = st.openSeg, let sm = s.mwh {
            // Rate missing while discharging: ΔmWh/Δt over the last ≥ 5 min of this segment.
            for o in samples {
                if o.ms >= os.startMs, let om = o.mwh, s.ms - o.ms >= 300000 {
                    let mw = (om - sm) / (Double(s.ms - o.ms) / 3600000)
                    if mw >= 0 && mw <= 300000 { s.rateMw = mw.rounded(); s.rateSrc = "calc" }
                } else if o.ms >= os.startMs { break }
            }
        }
        latest = s
        guard S != nil else { return s }
        s.elapsedS = S!.countedNow(s.ms).rounded()
        s.event = ev ?? "reading"
        rev += 1; s.rev = rev
        samples.append(s)
        sampleDicts.append(Engine.sampleDict(s))
        latest = s
        S!.lastSampleMs = s.ms; S!.lastPct = s.pct; S!.lastMwh = s.mwh
        if S!.openSeg != nil && !s.ac, let r = s.rateMw {
            let w = r / 1000
            if S!.minW == nil || w < S!.minW! { S!.minW = w }
            if S!.maxW == nil || w > S!.maxW! { S!.maxW = w }
        }
        trackBatteries(s)
        if ev == nil || ev == "gap_end" { appendCsv(s) }
        if (S!.status == "running" || S!.manualPaused) && !s.ac, let p = s.pct, p <= Double(S!.alarmPct) { triggerAlarm(s) }
        return s
    }

    public static func sampleDict(_ s: Sample) -> [String: Any] {
        ["rev": s.rev, "ms": s.ms, "elapsedS": s.elapsedS, "pct": o(s.pct), "mwh": o(s.mwh), "fullMwh": o(s.fullMwh),
         "rateMw": o(s.rateMw), "rateSrc": s.rateSrc.isEmpty ? NSNull() : s.rateSrc, "voltageMv": o(s.mv.map { $0.rounded() }),
         "ac": s.ac, "saver": s.saver]
    }

    // CSV: the same columns and names as Windows (b{n}_* per battery found at the start, up to 4).
    public static let maxCsvBatteries = 4
    public func csvHeader() -> String { Engine.csvHeaderFor(S?.batteryMap) }
    public static func csvHeaderFor(_ map: [String]?) -> String {
        var h = "time,elapsed_s,event,windows_pct,remaining_mwh,full_mwh,rate_mw,rate_src,voltage_mv,ac,saver"
        let n = min(maxCsvBatteries, map?.count ?? 0)
        if n > 0 { for i in 1...n { h += ",b\(i)_mwh,b\(i)_rate_mw,b\(i)_state,b\(i)_mv,b\(i)_ma_calc,b\(i)_temp_c" } }
        return h + ",note"
    }
    public static func csvLine(_ s: Sample, _ map: [String]?) -> String {
        var c: [Any?] = [Rules.isoLocal(s.ms), s.elapsedS.rounded(), s.event, s.pct, s.mwh, s.fullMwh, s.rateMw, s.rateSrc,
                         s.mv.map { $0.rounded() }, s.ac ? 1 : 0, s.saver ? 1 : 0]
        let n = min(maxCsvBatteries, map?.count ?? 0)
        for i in 0..<n {
            if let b = s.per.first(where: { $0.id == map![i] }) {
                c += [b.mwh, b.rateMw, b.state, b.mv.map { $0.rounded() }, Battery.currentMa(b.rateMw, b.mv), b.tempC]
            } else { c += [nil, nil, nil, nil, nil, nil] }
        }
        c.append(s.note)
        return Rules.csvRow(c)
    }

    func appendCsv(_ s: Sample) {
        guard let h = csv else { return }
        h.write(Data((Engine.csvLine(s, S?.batteryMap) + "\r\n").utf8))
        h.synchronizeFile()   // write-through: a dying battery keeps the last line
    }

    func openCsv(_ dir: URL, header: Bool) {
        let f = dir.appendingPathComponent("samples.csv")
        if !FileManager.default.fileExists(atPath: f.path) { FileManager.default.createFile(atPath: f.path, contents: nil) }
        csv = try? FileHandle(forWritingTo: f)
        csv?.seekToEndOfFile()
        if header { csv?.write(Data((csvHeader() + "\r\n").utf8)); csv?.synchronizeFile() }
    }
    func closeCsv() { try? csv?.close(); csv = nil }

    // ---------- events ----------
    func addEvent(_ type: String, _ label: String, _ kind: String, _ s: Sample?) { addEvent(type, label, kind, s, "", nil, nil) }
    func addEvent(_ type: String, _ label: String, _ kind: String, _ s: Sample?, _ note: String, _ fromMs: Int64?, _ toMs: Int64?) {
        addEventAt(nil, type, label, kind, s, note, fromMs, toMs)
    }

    func addEventAt(_ at: Int64?, _ type: String, _ label: String, _ kind: String, _ s: Sample?, _ note: String, _ fromMs: Int64?, _ toMs: Int64?) {
        guard S != nil else { return }
        let now = at ?? s?.ms ?? hw.now()
        var e = EventRow()
        rev += 1
        e.ms = now; e.type = type; e.label = label; e.kind = kind; e.rev = rev; e.note = note; e.fromMs = fromMs; e.toMs = toMs
        S!.eventSeq += 1; e.seq = S!.eventSeq
        if let os = S!.openSeg, now < os.startMs { e.elapsedS = Rules.countedTime(S!.segments).rounded() } else { e.elapsedS = S!.countedNow(now).rounded() }
        if let s = s { e.pct = s.pct; e.mwh = s.mwh; e.rateMw = s.rateMw }
        S!.events.append(e)
        eventDicts.append(Engine.eventDict(e))
        var c = Sample()
        c.ms = now; c.elapsedS = e.elapsedS; c.event = type; c.note = label
        if let s = s {
            // The event row also goes into the CSV (same reading, its own event name).
            c.pct = s.pct; c.mwh = s.mwh; c.fullMwh = s.fullMwh; c.rateMw = s.rateMw
            c.rateSrc = s.rateSrc; c.mv = s.mv; c.ac = s.ac; c.saver = s.saver; c.per = s.per
        }
        appendCsv(c)
        saveSession()
    }

    public static func eventDict(_ e: EventRow) -> [String: Any] {
        ["id": e.seq, "rev": e.rev, "ms": e.ms, "elapsedS": e.elapsedS, "type": e.type, "pct": o(e.pct), "mwh": o(e.mwh),
         "rateMw": o(e.rateMw), "note": e.note, "fromMs": o(e.fromMs), "toMs": o(e.toMs)]
    }

    public func saveSession() {
        guard let st = S else { return }
        let dir = Paths.sessionsDir.appendingPathComponent(st.id, isDirectory: true)
        Paths.ensure(dir)
        if let d = try? JSONEncoder().encode(st) { try? JSON.writeAtomic(d, to: dir.appendingPathComponent("session.json")) }
    }

    // ---------- segments ----------
    func openSegment(_ s: Sample) { var g = Seg(); g.startMs = s.ms; g.startPct = s.pct; g.startMwh = s.mwh; S!.openSeg = g }
    func closeSegment(_ ms: Int64, _ pct: Double?, _ mwh: Double?) {
        guard var g = S!.openSeg else { return }
        g.endMs = max(ms, g.startMs); g.endPct = pct; g.endMwh = mwh
        S!.segments.append(g); S!.openSeg = nil
    }

    func onAcChange(_ ac: Bool) {
        if !active {
            displaySample()
            if isReady {
                if !ac { latch = latest; latchUsable = true; latchExpired = false }
                else { latch = nil; latchUsable = false; latchExpired = false }
            }
            return
        }
        if !ac {
            S!.chargerIn = false
            if S!.status == "paused" && !S!.manualPaused && !S!.asleep {
                let s = fullSample("charger_out")
                _ = resumeLogging(s, "charger_out", "Unplugged · resumed")
            } else { addEvent("ac_out", "Charger unplugged · still paused", "ev", fullSample(nil)) }
        } else {
            S!.chargerIn = true
            if S!.status == "running" {
                let s = fullSample("charger_in")
                if S!.status != "running" { return }
                pauseLogging(s, "charger_in", "Charger plugged in · paused")
            } else { addEvent("ac_in", "Charger plugged in", "ev", fullSample(nil)) }
        }
    }

    // ---------- one place that pauses and resumes logging ----------
    func pauseLogging(_ s: Sample, _ evType: String, _ label: String) {
        if S!.status == "running" {
            closeSegment(s.ms, s.pct, s.mwh)
            S!.pauses.append(PauseInfo(fromMs: s.ms, toMs: nil))
            S!.status = "paused"
        }
        addEvent(evType, label, "ev", s)
    }

    // Opens the next segment only when every pause flag is clear; the opening event is logged only then.
    func resumeLogging(_ s: Sample, _ evType: String, _ label: String) -> Bool {
        if S!.status != "paused" || S!.manualPaused || S!.chargerIn || S!.asleep { return false }
        if let last = S!.pauses.indices.last, S!.pauses[last].toMs == nil { S!.pauses[last].toMs = s.ms }
        S!.status = "running"
        openSegment(s)
        addEvent(evType, label, "ev", s)
        return true
    }

    public func pauseReasons() -> [String] {
        guard let st = S, st.status != "done" else { return [] }
        var r: [String] = []
        if st.manualPaused { r.append("manual") }
        if st.chargerIn && st.status == "paused" { r.append("charger") }
        if st.asleep { r.append("sleep") }
        return r
    }

    // ---------- sleep and wake (always on the main thread) ----------
    public func onSuspend(_ ms: Int64) {
        guard active, !S!.asleep else { return }                // idempotent, keyed by the first suspend
        if criticalSleep() { end("battery_ran_out", live: true, fast: true); return }
        let last: Sample? = (latest != nil && S!.lastSampleMs != nil && latest!.ms >= S!.lastSampleMs!) ? latest : nil
        let at = last?.ms ?? S!.lastSampleMs ?? ms
        if S!.status == "running" {
            closeSegment(at, S!.lastPct, S!.lastMwh)
            S!.pauses.append(PauseInfo(fromMs: at, toMs: nil))
            S!.status = "paused"
        }
        S!.asleep = true; S!.sleepFromMs = ms
        wakeDueMs = nil; asleepSinceTickMs = 0
        lastFullMs = ms
        var row = Sample(); row.ms = ms; row.pct = S!.lastPct; row.mwh = S!.lastMwh
        addEventAt(ms, "sleep", "Mac going to sleep · paused", "ev", row, "", nil, nil)   // flushes samples.csv + session.json
    }

    public func onResume(_ ms: Int64) {
        guard active, S!.asleep, wakeDueMs == nil else { return }
        wakeDueMs = ms + Engine.wakeSettleMs
    }

    // 5 s after the wake: a fresh sample, then resume (or the battery ran out).
    func finishWake(_ now: Int64) {
        wakeDueMs = nil; asleepSinceTickMs = 0
        let from = S!.sleepFromMs ?? S!.lastSampleMs ?? now
        let g = GapInfo(fromMs: from, toMs: now - Engine.wakeSettleMs > from ? now - Engine.wakeSettleMs : now, reason: "slept")
        S!.gaps.append(g)
        csvCompatGap(g)
        if let lp = S!.lastPct, lp <= Double(critPct) {
            S!.asleep = false
            end("battery_ran_out", live: false)
            return
        }
        S!.asleep = false; S!.sleepFromMs = nil
        let s = fullSample("wake")
        if S!.status == "done" { return }
        let label = "Woke · " + Rules.fmtHm(Double(g.toMs - g.fromMs) / 1000) + " asleep, not counted"
        if !resumeLogging(s, "wake", label) { addEvent("wake_paused", label + " · still paused", "ev", s) }
    }

    // Old CSV readers still get a "gap" row beside the sleep (no maths uses it).
    func csvCompatGap(_ g: GapInfo) {
        var c = Sample(); c.ms = g.toMs; c.elapsedS = Rules.countedTime(S!.segments).rounded(); c.event = "gap"
        c.note = gapLabel(g.fromMs, g.toMs, g.reason)
        appendCsv(c)
    }

    // ---------- batteries added / removed ----------
    func trackBatteries(_ s: Sample) {
        guard S != nil, !s.per.isEmpty else { return }
        let now = s.per.map { $0.id }
        if S!.batteriesSeen.isEmpty { S!.batteriesSeen = now; return }
        for id in S!.batteriesSeen where !now.contains(id) { addEvent("battery_removed", "Battery " + batteryNumber(id) + " removed", "ev", nil, id, nil, nil) }
        for id in now where !S!.batteriesSeen.contains(id) { addEvent("battery_added", "Battery added", "ev", nil, id, nil, nil) }
        S!.batteriesSeen = now
    }
    public func batteryNumber(_ id: String) -> String {
        if let i = S?.batteryMap.firstIndex(of: id) { return String(i + 1) }
        return "?"
    }

    func gapLabel(_ from: Int64, _ to: Int64, _ why: String) -> String {
        "Gap " + Rules.fmtHm(Double(to - from) / 1000) + " · " + (why == "unknown" ? "unknown" : "Mac " + why)
    }

    // Backstop: a gap no "sleep" event covers is written as the same pair: "sleep" stamped at the gap's real start +
    // "wake" at its end, in time order.
    func handleGap(_ fromMs: Int64, _ toMs: Int64, _ acNow: Bool) {
        let segEnd = S!.lastSampleMs ?? fromMs
        closeSegment(segEnd, S!.lastPct, S!.lastMwh)
        S!.pauses.append(PauseInfo(fromMs: segEnd, toMs: nil))
        S!.status = "paused"
        var row = Sample(); row.ms = segEnd; row.pct = S!.lastPct; row.mwh = S!.lastMwh
        addEventAt(segEnd, "sleep", "Mac asleep · paused (seen afterwards)", "ev", row, "unknown", nil, nil)
        let g = GapInfo(fromMs: segEnd, toMs: toMs, reason: "unknown")
        S!.gaps.append(g)
        csvCompatGap(g)
        if let lp = S!.lastPct, lp <= Double(critPct) { end("battery_ran_out", live: false); return }
        S!.chargerIn = acNow
        let s = fullSample("wake")
        if S!.status == "done" { return }
        let label = "Woke · " + Rules.fmtHm(Double(toMs - segEnd) / 1000) + " asleep, not counted"
        if !resumeLogging(s, "wake", label) { addEvent("wake_paused", label + " · still paused", "ev", s) }
    }

    // ---------- commands (from the HTTP thread or a power callback, run here on the main thread) ----------
    public func command(_ name: String, _ body: [String: Any]?) -> [String: Any] {
        var r: [String: Any] = ["ok": true]
        func fail(_ m: String) { r["ok"] = false; r["error"] = m }
        func num(_ k: String) -> Int64? {
            guard let v = body?[k] else { return nil }
            if let n = v as? NSNumber { return n.int64Value }
            if let s = v as? String { return Int64(s) }
            return nil
        }
        switch name {
        case "quit":
            quitRequested = true
            if quitStep == nil { setQuitStep(active ? "Stopping the test…" : "Closing…") }
        case "heartbeat":
            break   // the own window is the lifetime; kept as a route for the page
        case "update-restart":
            if quitAtMs != nil { break }
            if Updater.progress.phase != "ready" { fail("No update is ready."); break }
            if !restartIdle() { fail("Finish the test first."); break }
            if let err = spawnAfterExit() { fail(err); break }
            Updater.log("restart now: quitting; the next start installs " + (Updater.progress.version ?? "?"))
            quitAtMs = hw.now() + 500
        case "update-retry":
            if Updater.progress.phase != "failed" { fail("Nothing to retry."); break }
            Updater.setPhase("idle", nil, nil)
            retryUpdate()
        case "open-report":
            guard let st = S, st.status == "done", let p = st.reportPath, FileManager.default.fileExists(atPath: p) else { fail("No report to open."); break }
            do { try openFile(p) } catch { fail("\(error)") }
        #if TESTHOOKS
        case "start":
            if let err = startNow() { fail(err) }
        #endif
        case "start-anyway":
            if let err = startAnyway() { fail(err) }
        case "pause":
            guard let st = S, st.status != "done" else { fail("No test is running."); break }
            if st.manualPaused { break }
            S!.manualPaused = true
            let s = st.status == "running" ? fullSample("pause") : (latest ?? Sample())
            if S!.status == "done" { break }
            pauseLogging(s, "pause", "Paused by you")
        case "resume":
            guard let st = S, st.status != "done" else { fail("No test is running."); break }
            if !st.manualPaused { break }
            if curAc { fail("Unplug the charger to resume."); break }
            S!.manualPaused = false
            if S!.asleep { saveSession(); break }
            let s = fullSample("resume")
            if S!.status == "done" { break }
            if !resumeLogging(s, "resume", "Resumed") { saveSession() }
        case "suspend":
            onSuspend(num("ms") ?? hw.now())
        case "resume-power":
            onResume(num("ms") ?? hw.now())
        case "power-tick":
            tick()   // charger or Low Power Mode changed: read it now, not at the next 1 s tick
        case "diagnostics":
            // Terminal was asked to open the .command; "opened" is logged only once it reports it started.
            if let err = launchDiagnostics() { setDiag("failed"); fail(err); break }
            setDiag("starting")
        case "diagnostics-started":
            setDiag("started")
            if active { addEvent("diagnostics", "Laptap Diagnostics opened", "ev", nil) }
        case "diagnostics-failed":
            setDiag("failed")
        case "session-ending":
            sessionEnding((body?["phase"] as? String) ?? "end")
        case "power-setting":
            if let k = body?["kind"] as? String, let v = body?["value"] as? String { onPowerSetting(k, v) }
        case "video":
            guard S != nil else { break }
            if let src = body?["source"] as? String { let t = String(src.prefix(120)); S!.videoSource = t.isEmpty ? nil : t }
            if let ms = num("visibleMs"), ms > S!.videoVisibleMs, ms < 7 * 24 * 3600000 { S!.videoVisibleMs = ms }
            saveSession()
        case "arm":
            if !isReady { fail(active ? "A test is already running." : "Press New test first."); break }
            armed = true; countdownEndsMs = nil
        case "cancel":
            if !isReady || countdownEndsMs == nil { fail(active ? "A test is already running." : "No countdown is running."); break }
            countdownEndsMs = nil; armed = false; latch = nil; latchUsable = false; latchExpired = true
        case "new":
            guard let st = S, st.status == "done" else { fail(active ? "A test is already running." : "No finished test is showing."); break }
            S = nil; samples = []; sampleDicts = []; eventDicts = []; armed = true; countdownEndsMs = nil
            latch = nil; latchUsable = false; latchExpired = false
        case "stop":
            if active { end("stop", live: true) } else { fail("No test is running.") }
        case "ack-alarm":
            ackAlarm()
        case "alarm-pct":
            let p = Int(num("pct") ?? 0)
            if (p >= 1 && p <= alarmPctMax) || (qaAlarmPct > 0 && p == qaAlarmPct) {
                alarmPct = p
                if active {
                    S!.alarmPct = p
                    let s = fullSample(nil)
                    if !s.ac, let sp = s.pct, sp <= Double(S!.alarmPct) { triggerAlarm(s) }
                    saveSession()
                }
            } else { fail("Alarm must be from 1% up to the current battery level (\(alarmPctMax)%).") }
        case "save-csv":
            guard S != nil else { fail("No test yet."); break }
            if let path = Report.saveCsv(self) { r["file"] = path } else { fail("Could not save the CSV."); Log.error("CSV not saved", Report.lastError) }
        default:
            fail("Unknown command.")
        }
        publish()
        return r
    }

    public func ackAlarm() {
        guard S != nil else { return }
        let was = S!.alarmAck
        S!.alarmAck = true
        saveSession()
        if !was && S!.alarm && S!.status == "done" { _ = Report.resave(self) }
    }

    #if TESTHOOKS
    func startNow() -> String? {
        if active { return "A test is already running." }
        if S != nil { return "Press New test first." }
        let ps = hw.powerStatus()
        if !ps.present { return "No battery found on this computer." }
        if ps.ac { return "Unplug the charger first." }
        if !Rules.canStart(latch?.pct ?? ps.pct) { return "Charge to at least 96% first." }
        startTest(fromLatch: latchUsable && latch != nil)
        return nil
    }
    #endif

    // Unplugged and below 96%: the app's own reading decides; marked manual; no 3-2-1.
    public func startAnywayOffered(_ pct: Double?, _ ac: Bool, _ present: Bool) -> Bool {
        guard let p = pct else { return false }
        return isReady && present && !ac && p > 0 && p < 96
    }
    func startAnyway() -> String? {
        if active { return "A test is already running." }
        if S != nil { return "Press New test first." }
        let ps = hw.powerStatus()
        if !ps.present { return "No battery found on this computer." }
        if ps.ac { return "Unplug the charger first." }
        guard let p = ps.pct else { return "macOS gives no battery %." }
        if p >= 96 { return "Charged to 96% or more: the test starts by itself." }
        if p <= 0 { return "Battery is too low to start logging." }
        countdownEndsMs = nil
        var l = hw.readLive(fullMwh()); if l.pct == nil { l.pct = p }
        latch = l; latchUsable = true
        startTest(fromLatch: true, manual: true)
        return nil
    }

    // The countdown reached 0 with every check met. fromLatch: segment 1 begins at the unplug reading.
    func startTest(fromLatch: Bool, manual: Bool = false) {
        let ps = hw.powerStatus()
        let si = hw.readStatic()
        info = si
        closeCsv()
        var st = SessionData()
        st.id = Rules.local(hw.now(), "yyyyMMdd-HHmmss")
        st.startedMs = hw.now(); st.alarmPct = alarmPct; st.startInfo = si; st.status = "running"
        st.brightnessStart = si.brightness; st.saverAtStart = si.saver
        for b in si.batteries where st.batteryMap.count < Engine.maxCsvBatteries { if let id = b.id, !id.isEmpty { st.batteryMap.append(id) } }
        S = st
        samples = []; sampleDicts = []; eventDicts = []; reopened = false
        let dir = Paths.sessionsDir.appendingPathComponent(st.id, isDirectory: true)
        Paths.ensure(dir)
        openCsv(dir, header: true)

        hw.keepAwake(true)
        keepAwakeOn = true
        S!.execStart = hw.execState()

        if fromLatch, var first = latch {
            // Segment 1 starts at the latched unplug reading; it goes into the log and CSV as the "unplugged" row.
            first.elapsedS = 0; first.event = "unplugged"; rev += 1; first.rev = rev
            samples.append(first); sampleDicts.append(Engine.sampleDict(first))
            S!.lastSampleMs = first.ms; S!.lastPct = first.pct; S!.lastMwh = first.mwh
            S!.unplugMs = first.ms; S!.startPct = first.pct; S!.startMwh = first.mwh
            openSegment(first)
            addEvent("unplugged", "Unplugged", "ev", first)
            if manual {
                S!.manualStart = ManualStartInfo(pct: first.pct, ms: first.ms)
                addEvent("manual_start", "Manual start at " + Rules.num(first.pct) + "% (below 96%)", "ev", first)
            }
            let now = fullSample("start")
            addEvent("start", "Test started", "ev", now)
        } else {
            let first = fullSample("start")
            S!.unplugMs = first.ms; S!.startPct = first.pct; S!.startMwh = first.mwh
            openSegment(first)
            addEvent("start", "Test started", "ev", first)
        }
        if si.saver { S!.saverOnPct = S!.startPct }
        latch = nil; latchUsable = false
        lastSaver = ps.saver
        saveSession()
    }

    // fast: macOS is about to sleep or shut down. One last reading, the report is not opened.
    public func end(_ kind: String, live: Bool, fast: Bool = false) {
        guard S != nil, S!.status != "done" else { return }
        if fast && S!.status == "running" { fullSample(nil) }
        if S!.status == "done" { return }
        let now = live ? hw.now() : (S!.lastSampleMs ?? hw.now())
        if let os = S!.openSeg {
            if live, let l = latest, l.ms >= os.startMs { closeSegment(l.ms, l.pct, l.mwh) }
            else { closeSegment(S!.lastSampleMs ?? now, S!.lastPct, S!.lastMwh) }
        }
        if let last = S!.pauses.indices.last, S!.pauses[last].toMs == nil { S!.pauses[last].toMs = now }
        S!.endMs = now
        S!.endPct = live && latest != nil ? latest!.pct : S!.lastPct
        S!.endMwh = live && latest != nil ? latest!.mwh : S!.lastMwh
        if S!.startPct == nil { S!.startPct = S!.endPct }
        S!.endKind = kind
        S!.endText = Rules.endReason(kind, S!.endPct, Rules.countedTime(S!.segments), mac: true)
        let newAlarm = kind == "alarm" && !S!.alarm
        if newAlarm { S!.alarm = true; S!.alarmMs = now }
        S!.status = "done"
        if newAlarm { addEvent("alarm", "Alarm at " + Rules.num(S!.endPct) + "%", "alarm", latest) }
        else if kind == "stop" { addEvent("stop", "Stopped by tech", "ev", latest) }
        else if live || kind == "battery_ran_out" { addEvent(kind, S!.endText!, kind == "battery_ran_out" ? "alarm" : "ev", nil, S!.endText!, nil, nil) }
        else { addEvent("recovered", S!.endText!, "ev", nil, kind, nil, nil) }

        if keepAwakeOn {
            hw.keepAwake(false)
            keepAwakeOn = false
            S!.execEnd = hw.execState()
        }
        if live && !fast { S!.endFull = hw.readFullByInstance() }
        if let p = Report.saveAll(self) {
            S!.reportPath = p.0; S!.csvPath = p.1
            addEvent("report_saved", "Report saved", "ev", nil)
            if !qaNoWindow && !suppressReportOpen && !fast { try? openFile(p.0) }
        } else {
            addEvent("report_failed", "Report not saved", "alarm", nil, Report.lastError.map { "\($0)" } ?? "", nil, nil)
            Log.error("report not saved", Report.lastError)
        }
        saveSession()
        closeCsv()
        publish()
    }

    // ---------- recovery ----------
    public func recover() {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: Paths.sessionsDir, includingPropertiesForKeys: nil) else { return }
        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let f = dir.appendingPathComponent("session.json")
            guard let data = fm.contents(atPath: f.path) else { continue }
            guard let d = try? JSONDecoder().decode(SessionData.self, from: data) else {
                // An unreadable session.json is set aside, so it can't block updates forever.
                try? fm.moveItem(at: f, to: dir.appendingPathComponent("session.json.bad"))
                Updater.log("unreadable " + f.path + " renamed .bad")
                continue
            }
            if d.status == "done" { continue }
            S = d
            samples = Engine.readSamplesCsv(dir.appendingPathComponent("samples.csv"))
            sampleDicts = []
            for i in samples.indices { rev += 1; samples[i].rev = rev; sampleDicts.append(Engine.sampleDict(samples[i])) }
            eventDicts = []
            for i in S!.events.indices {
                if S!.events[i].seq <= 0 { S!.eventSeq += 1; S!.events[i].seq = S!.eventSeq }
                rev += 1; S!.events[i].rev = rev; eventDicts.append(Engine.eventDict(S!.events[i]))
            }
            if let last = samples.last, S!.lastSampleMs == nil || last.ms > S!.lastSampleMs! { S!.lastSampleMs = last.ms; S!.lastPct = last.pct; S!.lastMwh = last.mwh }
            var kind = "logger_stopped"
            // Last seen on battery within 3% of the critical level: the battery ran out.
            if let lastS = samples.last, !lastS.ac, let lp = S!.lastPct, lp <= Double((S!.startInfo?.criticalPct ?? 5) + 3) { kind = "battery_ran_out" }
            openCsv(dir, header: false)
            end(kind, live: false)
            closeCsv()
        }
    }

    public static func readSamplesCsv(_ url: URL) -> [Sample] {
        var l: [Sample] = []
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return l }
        let lines = text.components(separatedBy: "\n")
        guard let headLine = lines.first else { return l }
        let head = parseCsvLine(headLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\u{FEFF}")))
        var ix: [String: Int] = [:]
        for (i, h) in head.enumerated() { let k = h.trimmingCharacters(in: .whitespaces); if ix[k] == nil { ix[k] = i } }
        guard ix["time"] != nil else { return l }
        func col(_ row: [String], _ name: String) -> String { if let k = ix[name], k < row.count { return row[k] }; return "" }
        func n(_ s: String) -> Double? { Double(s) }
        for line in lines.dropFirst() {
            let c = parseCsvLine(line.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
            if c.count < 3 { continue }
            guard let ms = parseIsoMs(col(c, "time")) else { continue }
            var s = Sample()
            s.ms = ms
            s.elapsedS = Double(col(c, "elapsed_s")) ?? 0
            s.event = col(c, "event"); s.pct = n(col(c, "windows_pct")); s.mwh = n(col(c, "remaining_mwh"))
            s.fullMwh = n(col(c, "full_mwh")); s.rateMw = n(col(c, "rate_mw")); s.rateSrc = col(c, "rate_src")
            s.mv = n(col(c, "voltage_mv")); s.ac = col(c, "ac") == "1"; s.saver = col(c, "saver") == "1"
            s.note = col(c, "note")
            var bn = 1
            while bn <= maxCsvBatteries && ix["b\(bn)_mwh"] != nil {
                let st = col(c, "b\(bn)_state")
                if !(st.isEmpty && col(c, "b\(bn)_mwh").isEmpty) {
                    var b = BatLive(); b.id = "b\(bn)"; b.state = st.isEmpty ? "idle" : st
                    b.mwh = n(col(c, "b\(bn)_mwh")); b.rateMw = n(col(c, "b\(bn)_rate_mw")); b.mv = n(col(c, "b\(bn)_mv")); b.tempC = n(col(c, "b\(bn)_temp_c"))
                    s.per.append(b)
                }
                bn += 1
            }
            if s.pct != nil || s.mwh != nil { l.append(s) }
        }
        return l
    }

    // "2026-11-26T09:00:00+08:00" → ms.
    public static func parseIsoMs(_ t: String) -> Int64? {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
        guard let d = f.date(from: t) else { return nil }
        return Int64((d.timeIntervalSince1970 * 1000).rounded())
    }

    public static func parseCsvLine(_ line: String) -> [String] {
        var out: [String] = []; var cur = ""; var q = false
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if q {
                if ch == "\"" { if i + 1 < chars.count && chars[i + 1] == "\"" { cur.append("\""); i += 1 } else { q = false } }
                else { cur.append(ch) }
            } else if ch == "\"" { q = true }
            else if ch == "," { out.append(cur); cur = "" }
            else { cur.append(ch) }
            i += 1
        }
        out.append(cur)
        return out
    }

    // ---------- snapshot for GET /api/state ----------
    public var alarmPctMax: Int { curPct.map { Int(max(0, min(100, $0)).rounded(.down)) } ?? 100 }

    public func publish() {
        var d: [String: Any] = ["rev": rev, "version": AppVersion.version, "boot": boot]
        d["checks"] = ["battery": cBattery, "pct96": cPct96, "unplugged": cUnplugged, "chargeLimitHint": cCapHint,
                       "startAnyway": startAnywayOffered(curPct, curAc, cBattery), "alarmPct": alarmPct,
                       "criticalPct": critPct, "criticalAction": NSNull(), "criticalLine": Battery.criticalLine(critPct)] as [String: Any]
        d["armed"] = armed
        d["countdownEndsMs"] = o(countdownEndsMs)
        d["app"] = appDict()
        d["nextStep"] = o(nextStep(hw.now()))
        d["live"] = liveDict()
        let si = S?.startInfo ?? info
        d["unit"] = ["maker": si.manufacturer, "model": si.model, "serial": si.serialSource == "BIOS" ? si.serial as Any : NSNull(),
                     "computerName": computerName] as [String: Any]
        d["batteries"] = Engine.batteryList(si, S, latest, shownPct: curPct ?? latest?.pct)
        d["now"] = ["pct": o(curPct ?? latest?.pct), "mwh": o(latest?.mwh), "fullMwh": o(fullMwh()),
                    "rateMw": o(latest != nil && !curAc ? latest!.rateMw : nil), "ac": curAc, "charging": curCharging, "saver": lastSaver] as [String: Any]
        if let st = S {
            var ss: [String: Any] = ["id": st.id, "status": st.status, "startedMs": st.startedMs, "alarmPct": st.alarmPct,
                                     "alarmPctMax": alarmPctMax, "alarm": st.alarm, "alarmAck": st.alarmAck]
            var segs: [Any] = st.segments.map { Engine.segDict($0, true) }
            if let os = st.openSeg { segs.append(Engine.segDict(os, false)) }
            ss["segments"] = segs
            var pausedSince: Int64? = nil
            if st.status == "paused", let last = st.pauses.last, last.toMs == nil { pausedSince = last.fromMs }
            ss["pausedSinceMs"] = o(pausedSince)
            ss["pauseReasons"] = pauseReasons()
            ss["manualStart"] = st.manualStart.map { ["pct": o($0.pct), "ms": $0.ms] as Any } ?? NSNull()
            ss["sleepMs"] = sleepMs()
            ss["preSaving"] = st.preSaving
            d["session"] = ss
            d["samples"] = sampleDicts
            d["events"] = eventDicts
            d["result"] = st.status == "done" ? Report.summary(self) as Any : NSNull()
        } else {
            d["session"] = NSNull(); d["samples"] = [[String: Any]](); d["events"] = [[String: Any]](); d["result"] = NSNull()
        }
        snapshot = d
    }

    static func segDict(_ g: Seg, _ closed: Bool) -> [String: Any] {
        ["startMs": g.startMs, "endMs": closed ? g.endMs as Any : NSNull(), "startPct": o(g.startPct), "endPct": closed ? o(g.endPct) : NSNull(),
         "startMwh": o(g.startMwh), "endMwh": closed ? o(g.endMwh) : NSNull()]
    }

    // batteries[]: cycles nil when 0 or missing; fullEndMwh = re-read at the end.
    public static func batteryList(_ si: StaticInfo, _ s: SessionData?, _ live: Sample?, shownPct: Double? = nil) -> [[String: Any]] {
        var bats: [[String: Any]] = []
        let ends: [Double?] = s?.endFull.map { Array($0.values) } ?? []
        for (i, b) in si.batteries.enumerated() {
            var x: [String: Any] = ["id": o(b.id), "maker": o(b.manufacturer), "chemistry": o(b.chemistry),
                                    "designMwh": b.relative ? NSNull() : o(b.designMwh), "fullMwh": b.relative ? NSNull() : o(b.fullMwh)]
            var end: Double? = nil
            if let ef = s?.endFull, let id = b.id, let v = ef[id] { end = v } else if ends.count == si.batteries.count { end = ends[i] }
            x["fullEndMwh"] = b.relative || end == nil || end! <= 100 ? NSNull() : o(end)
            x["cycles"] = o(b.cycles)
            let l = live?.per.first(where: { $0.id == b.id })
            x["nowMwh"] = o(l?.mwh); x["rateMw"] = o(l?.rateMw); x["state"] = o(l?.state); x["voltageMv"] = o(l?.mv.map { $0.rounded() })
            x["serial"] = (b.serial ?? "").isEmpty ? NSNull() : b.serial!
            // One battery (every Mac): its Charge is the % macOS shows (the Charge tile, the log and the report use the
            // same number). The raw remaining ÷ full ratio can differ by several % on a Mac, so it is never shown.
            var bp: Double? = nil
            if si.batteries.count == 1 { bp = shownPct }
            else if let lm = l?.mwh, !b.relative, let f = b.fullMwh, f > 0 { bp = min(100, (lm / f * 100).rounded()) }
            x["pct"] = o(bp)
            x["energyNote"] = "remaining, from the battery"
            x["currentMa"] = o(l.flatMap { Battery.currentMa($0.rateMw, $0.mv) })
            x["tempC"] = o(l?.tempC)
            x["status"] = l.map { Battery.status($0.state, live!.ac, bp) as Any } ?? NSNull()
            bats.append(x)
        }
        return bats
    }

    public func sleepMs() -> Int64 { S?.gaps.reduce(0) { $0 + max(0, $1.toMs - $1.fromMs) } ?? 0 }
}
