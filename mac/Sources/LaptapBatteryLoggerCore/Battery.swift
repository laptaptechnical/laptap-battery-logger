// mac/Sources/LaptapBatteryLoggerCore/Battery.swift
// Mac battery data without admin:
//  - IOKit "AppleSmartBattery" (design / full / remaining mAh, voltage, amperage, cycles, temperature, serial);
//  - IOPSCopyPowerSourcesInfo for the % macOS shows, the power source and charging;
//  - IOPlatformExpertDevice for the unit serial (= the Finale lot), sysctl hw.model for the model.
// Every key is optional: a missing value is nil ("n/a"), never a guess. Key fallbacks for Intel vs Apple Silicon follow
// the in-house Laptap Diagnostics mac script and the ideas in exelban/stats (MIT; no code copied).
import Foundation
import IOKit
import IOKit.ps
import SystemConfiguration

public struct BatteryInfo: Codable, Equatable {
    public var id: String? = nil, manufacturer: String? = nil, chemistry: String? = nil, serial: String? = nil
    public var designMwh: Double? = nil, fullMwh: Double? = nil, cycles: Double? = nil
    public var relative = false
    public init() {}
}

public struct StaticInfo: Codable {
    public var manufacturer = "", model = "", serial = "", serialSource = "BIOS"
    public var batteries: [BatteryInfo] = []
    public var reportOk = false
    public var brightness: Double? = nil
    public var powerPlan = "n/a", windows = ""      // `windows` keeps the field name the page reads; on a Mac it is "macOS 12.7.6"
    public var saver = false
    public var criticalPct = 5                      // macOS forces sleep at a low level that isn't configurable (about 2–5%)
    public var lowPct: Int? = nil
    public var criticalAction: Int? = nil
    public init() {}

    public func totalFull() -> Double? {
        if batteries.isEmpty { return nil }
        var s = 0.0
        for b in batteries { guard let f = b.fullMwh, !b.relative else { return nil }; s += f }
        return s
    }
    public func totalDesign() -> Double? {
        if batteries.isEmpty { return nil }
        var s = 0.0
        for b in batteries { guard let d = b.designMwh, !b.relative else { return nil }; s += d }
        return s
    }
}

// One battery's live reading.
public struct BatLive: Codable {
    public var id = "", state = "idle"     // charging | discharging | idle
    public var mwh: Double? = nil, rateMw: Double? = nil, mv: Double? = nil, tempC: Double? = nil
    public init() {}
}

public struct Sample {
    public var ms: Int64 = 0
    public var rev: Int64 = 0
    public var elapsedS: Double = 0
    public var event = "reading"
    public var pct: Double? = nil, mwh: Double? = nil, fullMwh: Double? = nil, rateMw: Double? = nil, mv: Double? = nil
    public var rateSrc = ""
    public var ac = false, charging = false, saver = false
    public var per: [BatLive] = []
    public var note = ""
    public init() {}
}

// The power status macOS shows (IOPS): what the menu bar says.
public struct PowerStatus {
    public var ac = false, pct: Double? = nil, saver = false, present = true, charging = false
    public init() {}
}

public enum Battery {
    // ---------- pure mapping (tested with captured property dictionaries) ----------

    // Amperage keys are signed 64-bit values; IOKit can hand them over as a huge unsigned number
    // (18446744073709550xxx), which is the same bit pattern as a negative mA.
    public static func signedMa(_ v: Any?) -> Double? {
        guard let v = v else { return nil }
        if let n = v as? NSNumber {
            if CFNumberIsFloatType(n) { return n.doubleValue }
            let u = n.uint64Value
            return Double(Int64(bitPattern: u))
        }
        if let i = v as? Int { return Double(i) }
        if let i = v as? Int64 { return Double(i) }
        if let u = v as? UInt64 { return Double(Int64(bitPattern: u)) }
        return nil
    }

    static func numOrNil(_ v: Any?) -> Double? {
        guard let v = v else { return nil }
        if let n = v as? NSNumber { return n.doubleValue }
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        return nil
    }
    static func str(_ v: Any?) -> String? {
        guard let s = v as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
    static func bool(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        return nil
    }

    // Full charge in mAh: AppleRawMaxCapacity (Apple Silicon, where MaxCapacity is a %), else NominalChargeCapacity,
    // else MaxCapacity when it is a real mAh value (> 100).
    public static func fullMah(_ p: [String: Any]) -> Double? {
        if let v = numOrNil(p["AppleRawMaxCapacity"]), v > 100 { return v }
        if let v = numOrNil(p["NominalChargeCapacity"]), v > 100 { return v }
        if let v = numOrNil(p["MaxCapacity"]), v > 100 { return v }
        return nil
    }
    // Remaining in mAh: AppleRawCurrentCapacity, else CurrentCapacity when > 100 (on Apple Silicon it is a %).
    public static func remainingMah(_ p: [String: Any]) -> Double? {
        if let v = numOrNil(p["AppleRawCurrentCapacity"]), v >= 0 {
            if v > 100 || fullMah(p) != nil { return v }
        }
        if let v = numOrNil(p["CurrentCapacity"]), v > 100 { return v }
        return nil
    }
    // Capacities (design, full, remaining) turn mAh into mWh with ONE fixed voltage per battery, never the live one.
    // The live voltage sags under load and jumps when the charger is pulled, so mAh × live V made remaining mWh fall
    // faster than energy was really used (MacBookAir8,2: 17.9 W "average" with a 15.2 W max) and restated full/remaining
    // with no time to drain (50,973 → 49,902 mWh in 3 s at the same 3,909 mAh). The fixed voltage is the pack's nominal
    // voltage, cells × 3.8 V (Apple rates its batteries this way: 4,380 mAh × 11.4 V = 49.9 Wh), counted from the first
    // reading at 90%+ charge, where each cell sits at about 4.2 V. Below 90% the first voltage seen is kept instead.
    public static func nominalMv(_ mv: Double?, charge: Double?) -> Double? {
        guard let v = mv, v > 0 else { return nil }
        if let c = charge, c >= 0.9 {
            let cells = (v / 4200).rounded()
            if cells >= 1 { return cells * 3800 }
        }
        return v
    }
    private static let capLock = NSLock()
    private static var capMv: [String: Double] = [:]
    public static func capacityMv(_ p: [String: Any], id: String) -> Double? {
        capLock.lock(); defer { capLock.unlock() }
        if let v = capMv[id] { return v }
        var charge: Double? = nil
        if let r = remainingMah(p), let f = fullMah(p), f > 0 { charge = r / f }
        guard let v = nominalMv(numOrNil(p["Voltage"]), charge: charge) else { return nil }
        capMv[id] = v
        return v
    }
    public static func resetCapacityMv() { capLock.lock(); capMv = [:]; capLock.unlock() }

    public static func mwh(_ mah: Double?, _ mv: Double?) -> Double? {
        guard let a = mah, let v = mv, v > 0 else { return nil }
        return (a * v / 1000).rounded()
    }
    // Rate = |amperage mA| × V: a positive amount, nil when 0 or outside 0–300,000 mW (Windows' rule).
    public static func rateMw(_ ma: Double?, _ mv: Double?) -> Double? {
        guard let a = ma, let v = mv, v > 0, a != 0 else { return nil }
        let r = (abs(a) * v / 1000).rounded()
        return r > 0 && r <= 300000 ? r : nil
    }
    // Temperature is hundredths of a °C on Mac batteries (confirm on the test Mac against System Information).
    public static func tempC(_ raw: Double?) -> Double? {
        guard let r = raw, r != 0 else { return nil }
        let c = (r / 10).rounded() / 10
        return c >= -20 && c <= 90 ? c : nil
    }
    public static func currentMa(_ rateMw: Double?, _ mv: Double?) -> Double? {
        guard let r = rateMw, let v = mv, v > 0 else { return nil }
        return (r / v * 1000).rounded()
    }
    // charging | discharging | full | idle. "full" only on AC, not charging, and at 95%+ of its own full charge.
    public static func status(_ state: String, _ ac: Bool, _ pct: Double?) -> String {
        if state == "charging" || state == "discharging" { return state }
        return ac && (pct ?? 0) >= 95 ? "full" : "idle"
    }

    // The battery's own serial, raw: Apple Silicon and newer Intel Macs use "BatterySerialNumber"; older Intel Macs
    // (e.g. MacBook Air 7,2 on macOS 12) keep it as "Serial", top level or inside "BatteryData"/"LegacyBatteryInfo".
    public static func batterySerial(_ p: [String: Any]) -> String? {
        if let s = str(p["BatterySerialNumber"]) ?? str(p["Serial"]) { return s }
        for k in ["BatteryData", "LegacyBatteryInfo"] {
            if let d = p[k] as? [String: Any], let s = str(d["Serial"]) ?? str(d["BatterySerialNumber"]) { return s }
        }
        return nil
    }

    // One AppleSmartBattery entry → the static row (design / full in mWh at the fixed voltage, so health = full ÷ design).
    public static func infoRow(_ p: [String: Any], id: String) -> BatteryInfo {
        var b = BatteryInfo()
        b.id = id
        b.manufacturer = str(p["Manufacturer"]) ?? str(p["DeviceName"])
        b.chemistry = nil
        b.serial = batterySerial(p)   // the battery's own serial (shown in its row), never the unit identity
        let mv = capacityMv(p, id: id)
        if let d = numOrNil(p["DesignCapacity"]), d > 100 { b.designMwh = mwh(d, mv) }
        b.fullMwh = mwh(fullMah(p), mv)
        if let c = numOrNil(p["CycleCount"]), c > 0 { b.cycles = c }
        if let d = b.designMwh, d <= 0 { b.designMwh = nil }
        if let f = b.fullMwh, f <= 0 { b.fullMwh = nil }
        return b
    }

    // One AppleSmartBattery entry → its live reading.
    public static func liveRow(_ p: [String: Any], id: String) -> BatLive {
        var b = BatLive()
        b.id = id
        let mv = numOrNil(p["Voltage"]).flatMap { $0 > 0 ? $0 : nil }
        let ma = signedMa(p["InstantAmperage"]) ?? signedMa(p["Amperage"])
        let ext = bool(p["ExternalConnected"]) ?? false
        let charging = bool(p["IsCharging"]) ?? false
        b.state = charging ? "charging" : (!ext && (ma ?? 0) < 0 ? "discharging" : "idle")
        b.mv = mv
        b.mwh = mwh(remainingMah(p), capacityMv(p, id: id))
        b.rateMw = b.state == "idle" ? nil : rateMw(ma, mv)
        b.tempC = tempC(numOrNil(p["Temperature"]))
        return b
    }

    // IOPS power source description → the % macOS shows, AC, charging. pct nil when missing (never a guess).
    public static func powerFromIOPS(_ d: [String: Any]?) -> PowerStatus {
        var s = PowerStatus()
        guard let d = d else { s.present = false; return s }
        s.present = bool(d["Is Present"]) ?? true
        if let cur = numOrNil(d["Current Capacity"]) {
            let mx = numOrNil(d["Max Capacity"]) ?? 100
            s.pct = mx > 0 ? min(100, max(0, (cur * 100 / mx).rounded())) : nil
        }
        s.ac = (d["Power Source State"] as? String) == "AC Power"
        s.charging = bool(d["Is Charging"]) ?? false
        return s
    }

    // ---------- live reads (IOKit) ----------

    // Every AppleSmartBattery entry's properties (one on current Macs).
    public static func smartBatteries() -> [[String: Any]] {
        var out: [[String: Any]] = []
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"), &it) == KERN_SUCCESS else { return out }
        defer { IOObjectRelease(it) }
        var svc = IOIteratorNext(it)
        while svc != 0 {
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS, let d = props?.takeRetainedValue() as? [String: Any] { out.append(d) }
            IOObjectRelease(svc)
            svc = IOIteratorNext(it)
        }
        return out
    }
    static func batteryId(_ i: Int) -> String { i == 0 ? "AppleSmartBattery" : "AppleSmartBattery\(i)" }

    // The internal battery's IOPS description (nil = no battery).
    public static func iopsBattery() -> [String: Any]? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            if (d["Type"] as? String) == "InternalBattery" { return d }
        }
        return nil
    }

    public static func lowPowerMode() -> Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    public static func powerStatus() -> PowerStatus {
        let d = iopsBattery()
        var s = powerFromIOPS(d)
        s.saver = lowPowerMode()
        if d == nil {
            // No internal battery source (a desktop Mac, or a CI runner): AC when a power adapter is reported.
            if let info = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] { s.ac = !info.isEmpty } else { s.ac = true }
        }
        return s
    }

    public static func readLive(_ fullMwh: Double?) -> Sample {
        var s = Sample()
        s.ms = Rules.nowMs()
        let ps = powerStatus()
        s.ac = ps.ac; s.pct = ps.pct; s.saver = ps.saver
        let bats = smartBatteries()
        var total = 0.0, rate = 0.0, mv = 0.0; var anyMwh = false, anyRate = false, charging = ps.charging; var mvN = 0
        for (i, p) in bats.enumerated() {
            let b = liveRow(p, id: batteryId(i))
            s.per.append(b)
            if let m = b.mwh { total += m; anyMwh = true }
            if let r = b.rateMw { rate += r; anyRate = true }
            if let v = b.mv { mv += v; mvN += 1 }
            if b.state == "charging" { charging = true }
        }
        s.charging = charging
        var m: Double? = anyMwh ? total : nil, rt: Double? = anyRate ? rate : nil, p = s.pct
        Rules.validSample(rateMw: &rt, mwh: &m, pct: &p, fullMwh: fullMwh)
        s.mwh = m; s.rateMw = rt; s.pct = p; s.fullMwh = fullMwh
        s.rateSrc = rt != nil ? "iokit" : ""
        s.mv = mvN > 0 ? mv / Double(mvN) : nil
        return s
    }

    public static func readFullByInstance() -> [String: Double?] {
        var d: [String: Double?] = [:]
        for (i, p) in smartBatteries().enumerated() { d[batteryId(i)] = mwh(fullMah(p), capacityMv(p, id: batteryId(i))) }
        return d
    }

    // ---------- static read ----------
    public static func platformSerial() -> String {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard svc != 0 else { return "" }
        defer { IOObjectRelease(svc) }
        let v = IORegistryEntryCreateCFProperty(svc, "IOPlatformSerialNumber" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    public static func hwModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }
    public static func computerName() -> String {
        if let cf = SCDynamicStoreCopyComputerName(nil, nil) { let n = cf as String; if !n.isEmpty { return n } }
        return ProcessInfo.processInfo.hostName
    }
    public static func macOSVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
    }

    public static func readStatic() -> StaticInfo {
        var si = StaticInfo()
        si.manufacturer = "Apple"
        si.model = hwModel()
        si.serial = platformSerial()
        if Rules.isPlaceholderSerial(si.serial) { si.serial = computerName(); si.serialSource = "computer name" }
        let bats = smartBatteries()
        si.batteries = bats.enumerated().map { infoRow($0.element, id: batteryId($0.offset)) }
        si.reportOk = !bats.isEmpty
        si.brightness = nil
        si.powerPlan = "n/a"
        si.windows = macOSVersion()
        si.saver = lowPowerMode()
        si.criticalPct = 5
        return si
    }

    // "macOS puts the Mac to sleep at about 5%".
    public static func criticalLine(_ critPct: Int) -> String { "macOS puts the Mac to sleep at about \(critPct)%" }

    // The lid (AppleClamshellState on IOPMrootDomain): "0" closed, "1" open, nil when the Mac has no lid.
    public static func lidState() -> String? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard let v = IORegistryEntryCreateCFProperty(svc, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else { return nil }
        return (bool(v) ?? false) ? "0" : "1"
    }
}
