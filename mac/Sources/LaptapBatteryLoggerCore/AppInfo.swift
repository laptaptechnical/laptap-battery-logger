// mac/Sources/LaptapBatteryLoggerCore/AppInfo.swift
// Version (from the bundle's Info.plist, which make-app.sh writes from VERSION), folders, logs, small JSON helpers.
import Foundation

public enum AppVersion {
    // CFBundleShortVersionString / LBLRelease / LBLBuildDateMs. `swift test` runs outside a bundle: 0.0.0, release 0.
    public static var version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    public static var release: Int = Int(Bundle.main.object(forInfoDictionaryKey: "LBLRelease") as? String ?? "") ?? 0
    public static var buildDateUtcMs: Int64 = Int64(Bundle.main.object(forInfoDictionaryKey: "LBLBuildDateMs") as? String ?? "") ?? 0
    public static var title: String { "Laptap Enterprises, Inc. - Battery Logger v" + version }
}

public enum Paths {
    // ~/Library/Application Support/LaptapBatteryLogger (the twin of %LOCALAPPDATA%\LaptapBatteryLogger).
    public static var baseDir: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LaptapBatteryLogger", isDirectory: true)
    public static var sessionsDir: URL { baseDir.appendingPathComponent("sessions", isDirectory: true) }
    public static func ensure(_ u: URL) { try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
}

public enum Log {
    static let lock = NSLock()
    static func stamp() -> String { Rules.local(Rules.nowMs(), "yyyy-MM-dd HH:mm:ss") }
    static func append(_ file: String, _ text: String, cap: Int = 256 * 1024) {
        lock.lock(); defer { lock.unlock() }
        Paths.ensure(Paths.baseDir)
        let u = Paths.baseDir.appendingPathComponent(file)
        if let a = try? FileManager.default.attributesOfItem(atPath: u.path), let n = a[.size] as? Int, n > cap { try? FileManager.default.removeItem(at: u) }
        guard let data = text.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: u) }
    }
    public static func error(_ what: String, _ err: Error? = nil) {
        append("error.txt", stamp() + "  " + what + "\n  " + Battery.macOSVersion() + "\n  Logger: " + AppVersion.version + "\n" + (err.map { "  \($0)\n" } ?? ""))
    }
    public static func update(_ line: String) { append("update.log", stamp() + "  " + line + "\n") }
}

// JSON helpers: nil → NSNull, so a [String: Any] always serialises.
@inline(__always) public func o(_ v: Double?) -> Any { v ?? NSNull() }
@inline(__always) public func o(_ v: Int64?) -> Any { v ?? NSNull() }
@inline(__always) public func o(_ v: Int?) -> Any { v ?? NSNull() }
@inline(__always) public func o(_ v: String?) -> Any { v ?? NSNull() }
@inline(__always) public func o(_ v: [String: Any]?) -> Any { v ?? NSNull() }

public enum JSON {
    public static func data(_ v: Any) -> Data { (try? JSONSerialization.data(withJSONObject: v, options: [])) ?? Data("{}".utf8) }
    public static func string(_ v: Any) -> String { String(decoding: data(v), as: UTF8.self) }
    public static func object(_ d: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }
    // Writes the whole file to a temp name, then swaps it in (a power cut mid-write leaves the previous copy).
    public static func writeAtomic(_ data: Data, to u: URL) throws {
        let tmp = u.appendingPathExtension("tmp")
        try data.write(to: tmp, options: [])
        if let h = try? FileHandle(forWritingTo: tmp) { h.synchronizeFile(); try? h.close() }
        if FileManager.default.fileExists(atPath: u.path) { _ = try FileManager.default.replaceItemAt(u, withItemAt: tmp) }
        else { try FileManager.default.moveItem(at: tmp, to: u) }
    }
}
