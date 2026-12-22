// mac/Sources/LaptapBatteryLoggerCore/Rules.swift
// Pure numeric rules: the Swift copy of src/Rules.cs and src/web/logic.js. tests/fixtures/shared/rules.json is run
// against all three (C#, node, Swift): same inputs, same answers.
import Foundation

public struct Seg: Codable, Equatable {
    public var startMs: Int64 = 0, endMs: Int64 = 0
    public var startPct: Double?, endPct: Double?, startMwh: Double?, endMwh: Double?
    public init() {}
}

public struct Ev {
    public var ms: Int64; public var type: String; public var pct: Double?; public var mwh: Double?
    public init(_ ms: Int64, _ type: String, _ pct: Double?, _ mwh: Double?) { self.ms = ms; self.type = type; self.pct = pct; self.mwh = mwh }
}

public enum Rules {
    public static func intervalFor(_ pct: Double?, _ alarmPct: Int, _ running: Bool) -> Int {
        guard running, let p = pct else { return 60 }
        if p <= Double(alarmPct + 3) { return 10 }
        if p <= 20 { return 30 }
        return 60
    }

    public static func detectGap(_ lastMs: Int64?, _ nowMs: Int64, _ intervalS: Int) -> Bool {
        guard let l = lastMs else { return false }
        return nowMs - l > Int64(intervalS + 90) * 1000
    }

    public static func canStart(_ pct: Double?) -> Bool { if let p = pct { return p >= 96 }; return false }

    // An open/close event while already open/closed is a no-op.
    static let open: Set<String> = ["unplugged", "charger_out", "gap_end", "resume", "wake"]
    static let close: Set<String> = ["charger_in", "gap", "pause", "sleep", "alarm", "stop", "end", "hibernated", "battery_ran_out"]

    public static func segments(_ evs: [Ev]) -> [Seg] {
        var out: [Seg] = []; var cur: Seg? = nil
        for e in evs {
            if open.contains(e.type) && cur == nil { var s = Seg(); s.startMs = e.ms; s.startPct = e.pct; s.startMwh = e.mwh; cur = s }
            else if close.contains(e.type), var c = cur { c.endMs = e.ms; c.endPct = e.pct; c.endMwh = e.mwh; out.append(c); cur = nil }
        }
        return out
    }

    public static func countedTime(_ segs: [Seg]) -> Double { segs.reduce(0) { $0 + Double($1.endMs - $1.startMs) / 1000 } }
    public static func countedDrop(_ segs: [Seg]) -> Double {
        var s = 0.0
        for g in segs { if let a = g.startPct, let b = g.endPct { s += a - b } }
        return s
    }
    public static func countedEnergy(_ segs: [Seg]) -> Double? {
        if segs.isEmpty { return nil }
        var s = 0.0
        for g in segs { guard let a = g.startMwh, let b = g.endMwh else { return nil }; s += a - b }
        return s
    }
    // JS Math.round for positive and negative halves: floor(x + 0.5).
    public static func jsRound(_ x: Double) -> Double { (x + 0.5).rounded(.down) }

    public static func estFull(_ segs: [Seg]) -> Double? {
        let d = countedDrop(segs)
        if d < 10 { return nil }
        return jsRound(countedTime(segs) * 100 / d)
    }
    public static func avgW(_ segs: [Seg]) -> Double? {
        let h = countedTime(segs) / 3600
        guard let e = countedEnergy(segs), h > 0 else { return nil }
        return e / 1000 / h
    }
    // The average always sits between the lowest and highest draw seen (see Rules.cs WithinMinMax).
    public static func withinMinMax(_ avg: Double?, _ lo: Double?, _ hi: Double?) -> Double? {
        guard var a = avg else { return nil }
        if let l = lo, let h = hi, l > h { return a }
        if let h = hi, a > h { a = h }
        if let l = lo, a < l { a = l }
        return a
    }
    public static func estFullEnergy(_ fullMwh: Double?, _ w: Double?) -> Double? {
        guard let f = fullMwh, let w = w, w > 0 else { return nil }
        return jsRound(f / 1000 / w * 3600)
    }

    // points: [counted seconds, pct], oldest first.
    public static func etaToAlarm(_ points: [[Double]], _ alarmPct: Int) -> Double? {
        guard points.count >= 5 else { return nil }
        let last = points[points.count - 1][0]
        let w = points.filter { $0[0] >= last - 900 }
        if w.count < 5 { return nil }
        let n = Double(w.count); var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
        for p in w { sx += p[0]; sy += p[1]; sxx += p[0] * p[0]; sxy += p[0] * p[1] }
        let den = n * sxx - sx * sx
        if den == 0 { return nil }
        let slope = (n * sxy - sx * sy) / den
        if slope >= 0 { return nil }
        let left = (w[w.count - 1][1] - Double(alarmPct)) / -slope
        return left < 0 ? 0 : jsRound(left)
    }

    // Time to the alarm from the energy left (see Rules.cs EtaSmart): (seconds, stable) or nil.
    public static func etaSmart(_ counted: [Sample], _ alarmPct: Int) -> (Double, Bool)? {
        guard let last = counted.last, let lastMwh = last.mwh else { return nil }
        var alarmMwh: Double? = nil
        if let f = last.fullMwh, f > 100 { alarmMwh = f * Double(alarmPct) / 100 }
        else if let p = last.pct, p > 0 { alarmMwh = lastMwh * Double(alarmPct) / p }
        guard let am = alarmMwh else { return nil }
        let left = lastMwh - am
        if left <= 0 { return (0, true) }
        var drop = 0.0, dt = 0.0
        var i = counted.count - 1
        while i > 0 {
            let b = counted[i], a = counted[i - 1]
            if last.elapsedS - b.elapsedS > 600 { break }
            i -= 1
            guard let am2 = a.mwh, let bm = b.mwh else { continue }
            let de = b.elapsedS - a.elapsedS, wall = Double(b.ms - a.ms) / 1000
            if de <= 0 || wall > de + 120 || bm > am2 { continue }
            drop += am2 - bm; dt += de
        }
        let rateMw: Double
        if dt >= 90 && drop > 0 { rateMw = drop / dt * 3600 }
        else if let r = last.rateMw, r > 0 { rateMw = r }
        else { return nil }
        return (jsRound(left / rateMw * 3600), dt >= 300 && drop > 0)
    }

    public static func round1(_ x: Double) -> Double { (x * 10 + 0.5).rounded(.down) / 10 }

    // (raw, shown); relative-capacity batteries (≤ 100) → nils.
    public static func health(_ full: Double?, _ design: Double?) -> (Double?, Double?) {
        guard let f = full, let d = design, f > 100, d > 100 else { return (nil, nil) }
        let raw = round1(f / d * 100)
        return (raw, min(100, raw))
    }

    static func p2(_ n: Int64) -> String { n < 10 ? "0\(n)" : "\(n)" }
    public static func fmtElapsed(_ sec: Double) -> String {
        let s = Int64(max(0, jsRound(sec)))
        return "\(s / 3600):\(p2(s % 3600 / 60)):\(p2(s % 60))"
    }
    public static func fmtHm(_ sec: Double) -> String {
        let s = Int64(max(0, jsRound(sec)))
        return "\(s / 3600):\(p2(s % 3600 / 60))"
    }

    public static func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }
    public static func localOffsetMin(_ ms: Int64) -> Int { TimeZone.current.secondsFromGMT(for: date(ms)) / 60 }
    public static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    static func utcFormatter(_ f: String) -> DateFormatter {
        let d = DateFormatter(); d.locale = Locale(identifier: "en_US_POSIX"); d.timeZone = TimeZone(identifier: "UTC"); d.dateFormat = f; return d
    }
    static let isoBody = utcFormatter("yyyy-MM-dd'T'HH:mm:ss")

    public static func isoLocal(_ ms: Int64, _ offsetMin: Int) -> String {
        let a = abs(offsetMin)
        return isoBody.string(from: date(ms + Int64(offsetMin) * 60000)) + (offsetMin < 0 ? "-" : "+") + p2(Int64(a / 60)) + ":" + p2(Int64(a % 60))
    }
    public static func isoLocal(_ ms: Int64) -> String { isoLocal(ms, localOffsetMin(ms)) }

    // Local wall-clock text, e.g. local(ms, "HH:mm:ss").
    public static func local(_ ms: Int64, _ format: String) -> String {
        let d = DateFormatter(); d.locale = Locale(identifier: "en_US_POSIX"); d.timeZone = TimeZone.current; d.dateFormat = format
        return d.string(from: date(ms))
    }

    // Numbers as JavaScript / C# "R" print them: 98 (not 98.0), 4.5, 0.1.
    public static func num(_ v: Any?) -> String {
        guard let v = v else { return "" }
        if v is NSNull { return "" }
        if let s = v as? String { return s }
        if type(of: v) == Bool.self, let b = v as? Bool { return b ? "True" : "False" }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "True" : "False" }
            if CFNumberIsFloatType(n) { return numD(n.doubleValue) }
            return String(n.int64Value)
        }
        return "\(v)"
    }
    public static func numD(_ d: Double) -> String {
        if d.isNaN || d.isInfinite { return "\(d)" }
        if d == d.rounded() && abs(d) < 1e15 { return String(Int64(d)) }
        return "\(d)"
    }

    public static func csvRow(_ cells: [Any?]) -> String {
        cells.map { c -> String in
            var s = num(c)
            if s.contains("\"") || s.contains(",") || s.contains("\r") || s.contains("\n") { s = "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            return s
        }.joined(separator: ",")
    }

    public static func escapeHtml(_ s: String?) -> String {
        guard let s = s else { return "" }
        return s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }

    static let slot = try! NSRegularExpression(pattern: "\\{\\{(\\w+)\\}\\}")
    public static func fillReport(_ tpl: String, _ data: [String: Any?]) -> String {
        let ns = tpl as NSString
        var out = ""; var at = 0
        for m in slot.matches(in: tpl, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            let k = ns.substring(with: m.range(at: 1))
            if let vv = data[k], let v = vv, !(v is NSNull) { out += k.hasSuffix("Html") ? num(v) : escapeHtml(num(v)) }
            at = m.range.location + m.range.length
        }
        out += ns.substring(from: at)
        return out
    }

    // Same list as Laptap Diagnostics' Test-BiosPlaceholder.
    static let placeholder = try! NSRegularExpression(pattern: "^(to be filled by o\\.?e\\.?m\\.?|default string|system (product name|manufacturer|version|serial number)|not (applicable|specified|available)|none|n/?a|unknown|oem|0+|1234567890?)$", options: [.caseInsensitive])
    public static func isPlaceholderSerial(_ s: String?) -> Bool {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return true }
        return placeholder.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) != nil
    }
    public static func sanitizeSerial(_ s: String?) -> String {
        let up = (s ?? "").uppercased()
        let t = String(up.unicodeScalars.filter { ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "-" }.map(Character.init))
        return t.isEmpty ? "UNKNOWN" : t
    }

    // Sanity bounds (idea from oucdc/Power-Sentinel, MIT; no code copied). Bad values → nil, never a guess.
    public static func validSample(rateMw: inout Double?, mwh: inout Double?, pct: inout Double?, fullMwh: Double?) {
        if let r = rateMw, r < 0 || r > 300000 { rateMw = nil }
        if let m = mwh, m < 0 || (fullMwh.map { $0 > 0 && m > 1.5 * $0 } ?? false) { mwh = nil }
        if let p = pct, p < 0 || p > 100 { pct = nil }
    }

    // The end texts. On a Mac the "battery_ran_out" and "session_end" texts name macOS (the page shows them as given).
    public static func endReason(_ kind: String?, _ pct: Double?, _ sec: Double, mac: Bool = false) -> String {
        let at = (pct.map { numD($0) + "%" } ?? "n/a") + " after " + fmtHm(sec)
        switch kind ?? "" {
        case "alarm": return "Ended at alarm"
        case "stop": return "Stopped early"
        case "hibernated": return "Hibernated at " + at
        case "battery_ran_out": return mac ? "Battery ran out: macOS put the Mac to sleep at " + at : "Battery ran out at " + at
        case "critical_action": return "Windows critical battery action (hibernate/shut down) at " + at
        case "session_end": return mac ? "macOS shut down at " + at : "Windows shut down at " + at
        case "shutdown": return "Shut down at " + at
        case "shutdown_user": return "Shut down by user at " + at
        case "logger_stopped": return "Logger stopped at " + at
        default: return "Stopped early"
        }
    }

    public static func powerState(_ ac: Bool, _ charging: Bool, _ pct: Double?) -> String {
        if !ac { return "Draining" }
        if charging || (pct.map { $0 < 100 } ?? false) { return "Plugged in, charging" }
        return "Plugged in, full"
    }
}
