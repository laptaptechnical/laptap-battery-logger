// mac/Sources/LaptapBatteryLoggerCore/Report.swift
// The end-of-test result, the Mac port of src/Report.cs: summary numbers (segment-based), the one-page HTML report filled
// from the <template id="report"> inside the shared index.html, and the CSV. Saved to the Desktop; if macOS refuses the
// Desktop, to ~/Documents/Laptap Battery Logger, else the data folder (the Done screen shows the real path).
import Foundation

public enum Report {
    static func wh(_ mwh: Double?) -> String { mwh.map { String(format: "%.1f", $0 / 1000) } ?? "n/a" }
    static func w(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) + " W" } ?? "n/a" }
    static func p(_ v: Double?) -> String { v.map { Rules.numD($0) + "%" } ?? "n/a" }
    static func r2(_ v: Double?) -> Any { v.map { ($0 * 100).rounded() / 100 } ?? NSNull() }

    public static func template(_ indexHtml: String) -> String {
        let open = "<template id=\"report\">"
        guard let a = indexHtml.range(of: open), let b = indexHtml.range(of: "</template>", range: a.upperBound..<indexHtml.endIndex) else {
            return "<html><body><pre>{{reason}}\n{{runtime}}</pre></body></html>"
        }
        return macLabels(String(indexHtml[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // The same template, with the Mac's own labels: Low Power Mode, no power plan, System, "macOS data".
    public static func macLabels(_ t: String) -> String {
        t.replacingOccurrences(of: "<div><span>Battery saver</span>", with: "<div><span>Low Power Mode</span>")
            .replacingOccurrences(of: "<div><span>Power plan</span><span>{{plan}}</span></div>\n", with: "")
            .replacingOccurrences(of: "<div><span>Power plan</span><span>{{plan}}</span></div>", with: "")
            .replacingOccurrences(of: "<div><span>Windows</span><span>{{windows}}</span></div>", with: "<div><span>System</span><span>{{windows}}</span></div>")
            .replacingOccurrences(of: "· Windows data", with: "· macOS data")
    }

    // result {…}: the same keys as Windows, plus files.folder (where the files really went).
    public static func summary(_ en: Engine) -> [String: Any] {
        guard let S = en.S else { return [:] }
        var d: [String: Any] = [:]
        let segs = segsNow(S)
        let run = Rules.countedTime(segs)
        let avg = Rules.withinMinMax(Rules.avgW(segs), S.minW, S.maxW)
        let si = S.startInfo ?? en.info
        let full = si.totalFull(), design = si.totalDesign()
        let h = Rules.health(full, design)
        let done = S.status == "done"
        d["kind"] = o(S.endKind)
        d["reason"] = done ? (S.endText ?? "") : "Still logging · saved " + Rules.local(S.lastSampleMs ?? Rules.nowMs(), "HH:mm:ss")
            + " at " + p(S.lastPct) + " after " + Rules.fmtHm(run) + " · " + Battery.criticalLine(si.criticalPct)
        d["startEnd"] = p(S.startPct) + " → " + p(done ? S.endPct : S.lastPct)
        d["alarmAck"] = !S.alarm || S.alarmAck
        d["runtimeS"] = run
        d["startPct"] = o(S.startPct); d["endPct"] = o(S.endPct)
        let est = Rules.estFull(segs)
        d["estFullS"] = o(est)
        d["estFullEnergyS"] = o(Rules.estFullEnergy(full, avg))
        d["avgW"] = r2(avg); d["minW"] = r2(S.minW); d["maxW"] = r2(S.maxW)
        d["healthPct"] = o(h.0)
        if let ef = endFullTotal(S), let f = full, abs(ef - f) > f * 0.005 { d["fullChangedMwh"] = ["from": f, "to": ef] }
        else { d["fullChangedMwh"] = NSNull() }
        let gapS = S.gaps.reduce(0.0) { $0 + Double($1.toMs - $1.fromMs) / 1000 }
        let pauseS = S.pauses.reduce(0.0) { $0 + Double(($1.toMs ?? (S.endMs ?? $1.fromMs)) - $1.fromMs) / 1000 }
        d["gapCount"] = S.gaps.count; d["gapS"] = gapS.rounded()
        d["pauseCount"] = S.pauses.count; d["pauseS"] = pauseS.rounded()
        d["saver"] = saverText(S)
        d["brightnessStart"] = o(S.brightnessStart); d["brightnessEnd"] = o(S.brightnessEnd)
        d["plan"] = si.powerPlan; d["windows"] = si.windows
        var files: [String: Any] = ["html": o(S.reportPath), "csv": o(S.csvPath)]
        files["folder"] = S.reportPath.map { (($0 as NSString).deletingLastPathComponent) as Any } ?? NSNull()
        d["files"] = files
        d["manualStart"] = S.manualStart.map { ["pct": o($0.pct), "ms": $0.ms] as Any } ?? NSNull()
        d["manualNote"] = manualNote(S)
        d["sleepCount"] = S.gaps.count; d["sleepS"] = gapS.rounded()
        d["video"] = videoDict(S, run) ?? NSNull()
        d["videoText"] = videoText(S, run)
        d["estFullText"] = estFullText(S, est)
        return d
    }

    public static func manualNote(_ S: SessionData) -> String { S.manualStart.map { "Manual start at " + p($0.pct) + " (below 96%)" } ?? "" }

    public static func estFullText(_ S: SessionData, _ est: Double?) -> String {
        if let e = est { return Rules.fmtHm(e) }
        return Rules.countedDrop(segsNow(S)) < 10 ? "n/a (too short to estimate)" : "n/a"
    }

    static func onScreen(_ S: SessionData, _ runS: Double) -> Double { min(100, (Double(S.videoVisibleMs) / 10 / runS).rounded()) }
    public static func videoDict(_ S: SessionData, _ runS: Double) -> [String: Any]? {
        guard let src = S.videoSource, !src.isEmpty else { return nil }
        return ["source": src, "visibleMs": S.videoVisibleMs, "onScreenPct": runS > 0 ? onScreen(S, runS) as Any : NSNull()]
    }
    public static func videoText(_ S: SessionData, _ runS: Double) -> String {
        guard let src = S.videoSource, !src.isEmpty else { return "Video: none" }
        let name = src == "packaged" ? "packaged loop" : src
        return "Video: " + name + (runS > 0 ? " · on screen " + Rules.numD(onScreen(S, runS)) + "% of the test" : "")
    }

    // The real logo inlined in the saved report (the page itself uses /brand/logo.svg).
    public static var logoSvg: Data? = nil
    public static func logoImgHtml() -> String {
        guard let b = logoSvg, !b.isEmpty else { return "" }
        return "<img class=\"logo\" alt=\"Laptap\" src=\"data:image/svg+xml;base64," + b.base64EncodedString() + "\">"
    }

    static func endFullTotal(_ S: SessionData) -> Double? {
        guard let ef = S.endFull, !ef.isEmpty else { return nil }
        var s = 0.0
        for v in ef.values { guard let x = v, x > 100 else { return nil }; s += x }
        return s
    }

    static func saverText(_ S: SessionData) -> String {
        if S.saverAtStart { return "on from the start" }
        if let e = S.events.first(where: { $0.type == "saver_on" }) { return "on from " + p(e.pct) + " at " + Rules.fmtHm(e.elapsedS) }
        return "off"
    }

    static func hm(_ sec: Double?) -> String { sec.map { Rules.fmtHm($0) } ?? "n/a" }

    public static func reportData(_ en: Engine) -> [String: Any?] {
        let S = en.S!
        let si = S.startInfo ?? en.info
        let r = summary(en)
        var d: [String: Any?] = [:]
        let startMs = S.unplugMs ?? S.startedMs, endMs = S.endMs ?? Rules.nowMs()
        d["unitModel"] = si.model.isEmpty ? si.manufacturer : si.model
        d["unitSerial"] = si.serialSource == "BIOS" ? si.serial : ""
        d["computerName"] = en.computerName
        d["date"] = Rules.local(startMs, "yyyy-MM-dd")
        d["startTime"] = Rules.local(startMs, "HH:mm")
        d["endTime"] = Rules.local(endMs, "HH:mm")
        d["reason"] = r["reason"]; d["startEnd"] = r["startEnd"]
        d["runtime"] = hm(r["runtimeS"] as? Double)
        d["estFull"] = r["estFullText"]; d["estFullEnergy"] = hm(r["estFullEnergyS"] as? Double)
        d["logoHtml"] = logoImgHtml(); d["manualNote"] = r["manualNote"]; d["video"] = r["videoText"]
        let segs = segsNow(S)
        d["avgW"] = w(segs.isEmpty ? nil : Rules.withinMinMax(Rules.avgW(segs), S.minW, S.maxW)); d["minW"] = w(S.minW); d["maxW"] = w(S.maxW)
        let h = Rules.health(si.totalFull(), si.totalDesign())
        d["healthPct"] = h.1.map { String(format: "%.1f", $0) + "%" } ?? "n/a"
        let ends: [Double?] = S.endFull.map { Array($0.values) } ?? []
        var bat = ""
        for (i, b) in si.batteries.enumerated() {
            let bh: (Double?, Double?) = b.relative ? (nil, nil) : Rules.health(b.fullMwh, b.designMwh)
            var fullTxt = b.relative ? "n/a" : wh(b.fullMwh)
            var e: Double? = nil
            if let ef = S.endFull, let id = b.id, let v = ef[id] { e = v } else if ends.count == si.batteries.count { e = ends[i] }
            if !b.relative, let ev = e, let f = b.fullMwh, abs(ev - f) > f * 0.005 { fullTxt += " → " + wh(ev) }
            let lv = en.latest?.per.first(where: { $0.id == b.id })
            let ma = lv.flatMap { Battery.currentMa($0.rateMw, $0.mv) }
            var endTxt = "n/a"
            if let l = lv {
                endTxt = (l.mv.map { String(format: "%.2f", $0 / 1000) + " V" } ?? "n/a V") + " · "
                    + (ma.map { Rules.numD($0) + " mA (calc.)" } ?? "n/a mA") + " · " + (l.tempC.map { String(format: "%.1f", $0) + " °C" } ?? "n/a °C")
            }
            bat += "<tr><td title=\"" + Rules.escapeHtml(b.id) + "\">Battery \(i + 1)</td><td>" + Rules.escapeHtml(b.manufacturer)
                + "</td><td>" + Rules.escapeHtml((b.serial ?? "").isEmpty ? "n/a" : b.serial) + "</td><td>" + Rules.escapeHtml(b.chemistry)
                + "</td><td class=\"n\">" + (b.relative ? "n/a" : wh(b.designMwh)) + "</td><td class=\"n\">" + fullTxt
                + "</td><td class=\"n\">" + (b.cycles.map { Rules.numD($0) } ?? "n/a")
                + "</td><td class=\"n\">" + (bh.1.map { String(format: "%.1f", $0) + "%" } ?? "n/a")
                + "</td><td class=\"n\">" + Rules.escapeHtml(endTxt) + "</td></tr>"
        }
        d["batteryRowsHtml"] = bat
        d["gapsPauses"] = gapsPauses(S)
        d["saver"] = r["saver"]
        d["brightness"] = (S.brightnessStart != nil || S.brightnessEnd != nil) ? p(S.brightnessStart) + " → " + p(S.brightnessEnd) : "n/a"
        d["plan"] = si.powerPlan; d["windows"] = si.windows
        d["alarmNote"] = S.alarm && !S.alarmAck ? "Alarm not acknowledged" : ""
        d["chartSvgHtml"] = chart(en.samples, S, 1000, 220)
        var ev = ""
        for x in S.events.prefix(25) {
            ev += "<tr class=\"" + x.kind + "\"><td>" + Rules.local(x.ms, "HH:mm:ss") + "</td><td>" + Rules.escapeHtml(x.label)
                + "</td><td class=\"n\">" + (x.pct.map { Rules.numD($0) } ?? "") + "</td><td class=\"n\">" + (x.mwh != nil ? wh(x.mwh) : "")
                + "</td><td class=\"n\">" + (x.rateMw.map { String(format: "%.1f", $0 / 1000) } ?? "") + "</td><td class=\"n\">"
                + Rules.fmtElapsed(x.elapsedS) + "</td></tr>"
        }
        d["eventRowsHtml"] = ev
        d["eventsMore"] = S.events.count > 25 ? "\(S.events.count - 25) more in the CSV" : ""
        d["version"] = AppVersion.version
        return d
    }

    // "1 sleep pause · 0:30 (slept) · 2 pauses · 1:00" or "None".
    public static func gapsPauses(_ S: SessionData) -> String {
        var parts: [String] = []
        if !S.gaps.isEmpty {
            var gs = 0.0; var why: [String] = []
            for g in S.gaps { gs += Double(g.toMs - g.fromMs) / 1000; if !why.contains(g.reason) { why.append(g.reason) } }
            parts.append("\(S.gaps.count)" + (S.gaps.count == 1 ? " sleep pause" : " sleep pauses"))
            parts.append(Rules.fmtHm(gs) + " (" + why.joined(separator: ", ") + ")")
        }
        if !S.pauses.isEmpty {
            let ps = S.pauses.reduce(0.0) { $0 + Double(($1.toMs ?? (S.endMs ?? $1.fromMs)) - $1.fromMs) / 1000 }
            parts.append("\(S.pauses.count)" + (S.pauses.count == 1 ? " pause" : " pauses"))
            parts.append(Rules.fmtHm(ps))
        }
        return parts.isEmpty ? "None" : parts.joined(separator: " · ")
    }

    // "{0:0.#}" as C# prints it.
    static func f1(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        return r == r.rounded() ? String(Int64(r)) : String(format: "%.1f", r)
    }

    // Static SVG chart: % (area + line), W (thin line, right axis), alarm line, sleep shaded, pauses hatched.
    public static func chart(_ samples: [Sample], _ S: SessionData, _ Wd: Int, _ Ht: Int) -> String {
        let L = 34.0, R = 40.0, T = 8.0, B = 20.0, W = Double(Wd), H = Double(Ht)
        let t0 = S.unplugMs ?? S.startedMs
        let tEnd = S.endMs ?? samples.last?.ms ?? t0
        let span = max(3600, Double(tEnd - t0) / 1000)
        var maxW = 20.0
        for s in samples where !s.ac { if let r = s.rateMw, r / 1000 > maxW { maxW = (r / 10000).rounded(.up) * 10 } }
        func x(_ sec: Double) -> Double { L + max(0, sec) / span * (W - L - R) }
        func y(_ pc: Double) -> Double { T + (1 - pc / 100) * (H - T - B) }
        func yw(_ v: Double) -> Double { T + (1 - v / maxW) * (H - T - B) }
        func sx(_ ms: Int64) -> Double { x(Double(ms - t0) / 1000) }
        var g = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(Wd) \(Ht)\" width=\"100%\" role=\"img\" aria-label=\"Charge and power over time\">"
        g += "<defs><pattern id=\"hatch\" width=\"6\" height=\"6\" patternUnits=\"userSpaceOnUse\" patternTransform=\"rotate(45)\"><line x1=\"0\" y1=\"0\" x2=\"0\" y2=\"6\" stroke=\"#9aa3ad\" stroke-width=\"2\"/></pattern></defs>"
        for pc in [0, 25, 50, 75, 100] {
            g += "<line x1=\"\(f1(L))\" x2=\"\(f1(W - R))\" y1=\"\(f1(y(Double(pc))))\" y2=\"\(f1(y(Double(pc))))\" stroke=\"#dfe3e8\"/><text x=\"\(f1(L - 6))\" y=\"\(f1(y(Double(pc)) + 4))\" font-size=\"10\" text-anchor=\"end\" fill=\"#6b737c\">\(pc)</text>"
        }
        for v in [0, maxW / 2, maxW] {
            g += "<text x=\"\(f1(W - R + 6))\" y=\"\(f1(yw(v) + 4))\" font-size=\"10\" fill=\"#b86e00\">\(Int64(v.rounded()))W</text>"
        }
        let hours = Int((span / 3600).rounded(.up)), step = hours > 12 ? 2 : 1
        var hh = 0
        while hh <= hours { g += "<text x=\"\(f1(x(Double(hh * 3600))))\" y=\"\(f1(H - 5))\" font-size=\"10\" text-anchor=\"middle\" fill=\"#6b737c\">\(hh)h</text>"; hh += step }
        for gp in S.gaps {
            g += "<rect x=\"\(f1(sx(gp.fromMs)))\" y=\"\(f1(T))\" width=\"\(f1(max(2, sx(gp.toMs) - sx(gp.fromMs))))\" height=\"\(f1(H - T - B))\" fill=\"#eef1f4\"/>"
        }
        for pp in S.pauses {
            let to = pp.toMs ?? tEnd
            g += "<rect x=\"\(f1(sx(pp.fromMs)))\" y=\"\(f1(T))\" width=\"\(f1(max(2, sx(to) - sx(pp.fromMs))))\" height=\"\(f1(H - T - B))\" fill=\"url(#hatch)\" opacity=\".5\"/>"
        }
        g += "<line x1=\"\(f1(L))\" x2=\"\(f1(W - R))\" y1=\"\(f1(y(Double(S.alarmPct))))\" y2=\"\(f1(y(Double(S.alarmPct))))\" stroke=\"#c23934\" stroke-dasharray=\"4 4\"/>"
        var pl: [String] = [], wl: [String] = []
        var firstX = -1.0, lastX = 0.0
        for s in samples {
            guard s.ms >= t0, let pc = s.pct else { continue }
            let xx = sx(s.ms)
            if firstX < 0 { firstX = xx }
            lastX = xx
            pl.append(f1(xx) + "," + f1(y(pc)))
            if !s.ac, let r = s.rateMw { wl.append(f1(xx) + "," + f1(yw(r / 1000))) }
        }
        if !pl.isEmpty {
            g += "<path d=\"M\(f1(firstX)),\(f1(y(0))) L" + pl.joined(separator: " L") + " L\(f1(lastX)),\(f1(y(0))) Z\" fill=\"#053299\" opacity=\".08\"/>"
            g += "<polyline fill=\"none\" stroke=\"#053299\" stroke-width=\"2\" points=\"" + pl.joined(separator: " ") + "\"/>"
        }
        if let si = S.startInfo, si.batteries.count > 1 {
            let cols = ["#4a6fd1", "#8a8f99", "#2e844a", "#7a4fd1"]
            for (bi, bt) in si.batteries.prefix(4).enumerated() {
                guard let f = bt.fullMwh, f > 100 else { continue }
                var bl: [String] = []
                for s in samples where s.ms >= t0 {
                    for pr in s.per where (pr.id == bt.id || pr.id == "b\(bi + 1)") { if let m = pr.mwh { bl.append(f1(sx(s.ms)) + "," + f1(y(min(100, m * 100 / f)))) } }
                }
                if !bl.isEmpty { g += "<polyline fill=\"none\" stroke=\"" + cols[bi] + "\" stroke-width=\"1\" stroke-dasharray=\"3 2\" points=\"" + bl.joined(separator: " ") + "\"/>" }
            }
        }
        if !wl.isEmpty { g += "<polyline fill=\"none\" stroke=\"#b86e00\" stroke-width=\"1.2\" points=\"" + wl.joined(separator: " ") + "\"/>" }
        return g + "</svg>"
    }

    // ---------- where the files go ----------
    public static var qaOutDir: URL? = nil
    public static var desktop: URL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    public static var documentsFallback: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Laptap Battery Logger", isDirectory: true)
    public static var desktopOk = true

    // D-M1: at every start, create and delete a hidden file on the Desktop, so any macOS question comes while staff are there.
    @discardableResult
    public static func checkDesktop() -> Bool {
        let f = desktop.appendingPathComponent(".laptap-write-check-\(getpid())")
        do { try Data().write(to: f); try? FileManager.default.removeItem(at: f); desktopOk = true }
        catch { desktopOk = false; Log.error("Desktop not writable; reports go to Documents", error) }
        return desktopOk
    }

    // The folders to try, in order.
    static func folders() -> [URL] {
        if let q = qaOutDir { return [q] }
        return desktopOk ? [desktop, documentsFallback, Paths.baseDir] : [documentsFallback, Paths.baseDir]
    }

    static func baseName(_ en: Engine) -> String {
        let si = en.S!.startInfo ?? en.info
        return "Battery " + Rules.sanitizeSerial(si.serial) + " " + Rules.local(en.S!.unplugMs ?? en.S!.startedMs, "yyyy-MM-dd HHmm")
    }

    public static func freeBase(_ dir: URL, _ base: String, _ exts: [String]) -> String {
        for i in 1..<1000 {
            let b = dir.appendingPathComponent(i == 1 ? base : base + " (\(i))").path
            if !exts.contains(where: { FileManager.default.fileExists(atPath: b + $0) }) { return b }
        }
        return dir.appendingPathComponent(base + " " + String(UUID().uuidString.prefix(6))).path
    }

    public static func csvText(_ en: Engine) -> String {
        let f = Paths.sessionsDir.appendingPathComponent(en.S!.id).appendingPathComponent("samples.csv")
        if let t = try? String(contentsOf: f, encoding: .utf8) { return t }
        var sb = en.csvHeader() + "\r\n"
        for s in en.samples { sb += Engine.csvLine(s, en.S?.batteryMap) + "\r\n" }
        return sb
    }

    static let bom = Data([0xEF, 0xBB, 0xBF])
    public static var lastError: Error? = nil

    public static func saveCsv(_ en: Engine) -> String? {
        for dir in folders() {
            do {
                Paths.ensure(dir)
                let b = freeBase(dir, baseName(en), [".csv"])
                try writeWhole(b + ".csv", csvText(en), bom: true)
                return b + ".csv"
            } catch { lastError = error }
        }
        return nil
    }

    public static func html(_ en: Engine) -> String { "<!DOCTYPE html>\n" + Rules.fillReport(template(en.indexHtml), reportData(en)) }

    // The report + CSV. A report already saved for this test is overwritten in place; if that fails, a fresh name is
    // used in the next folder that takes it. Each file is written whole, then swapped in.
    public static func saveAll(_ en: Engine) -> (String, String)? {
        let h = html(en), c = csvText(en)
        if let old = en.S?.reportPath, old.lowercased().hasSuffix(".html") {
            let b0 = String(old.dropLast(5))
            do { try writeWhole(b0 + ".html", h, bom: false); try writeWhole(b0 + ".csv", c, bom: true); return (b0 + ".html", b0 + ".csv") }
            catch { lastError = error }
        }
        for dir in folders() {
            do {
                Paths.ensure(dir)
                let b = freeBase(dir, baseName(en), [".html", ".csv"])
                try writeWhole(b + ".html", h, bom: false)
                try writeWhole(b + ".csv", c, bom: true)
                return (b + ".html", b + ".csv")
            } catch { lastError = error }
        }
        return nil
    }

    static func writeWhole(_ path: String, _ text: String, bom: Bool) throws {
        var d = bom ? Report.bom : Data()
        d.append(Data(text.utf8))
        try JSON.writeAtomic(d, to: URL(fileURLWithPath: path))
    }

    public static func segsNow(_ S: SessionData) -> [Seg] {
        var l = S.segments
        if let os = S.openSeg, let last = S.lastSampleMs, last >= os.startMs {
            var g = Seg(); g.startMs = os.startMs; g.startPct = os.startPct; g.startMwh = os.startMwh
            g.endMs = last; g.endPct = S.lastPct; g.endMwh = S.lastMwh; l.append(g)
        }
        return l
    }

    // After OK, rewrite the same report so it no longer says "Alarm not acknowledged".
    public static func resave(_ en: Engine) -> Bool {
        guard let p = en.S?.reportPath, !p.isEmpty else { return false }
        do { try writeWhole(p, html(en), bom: false); return true } catch { lastError = error; return false }
    }
}
