// mac/Sources/LaptapBatteryLoggerCore/Diagnostics.swift
// The Execute Laptap Diagnostics button on a Mac: write <data>/run-diagnostics.command (a fixed command, no page input;
// atomically, mode 0755, in the user-only data folder) and open it, so Terminal runs the in-house macOS script. The
// script may ask for the Mac's password (sudo). The file is deleted when the app quits.
import Foundation

public enum Diagnostics {
    public static let command = "#!/bin/bash\ncurl -fsSL https://test.laptap.com.ph | bash\n"
    public static var fileURL: URL { Paths.baseDir.appendingPathComponent("run-diagnostics.command") }

    // Writes the file; nil = written, else why not.
    public static func write(to u: URL = fileURL) -> String? {
        do {
            Paths.ensure(u.deletingLastPathComponent())
            try JSON.writeAtomic(Data(command.utf8), to: u)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
            return nil
        } catch { return "\(error)" }
    }

    // open: the app's NSWorkspace call (true = Terminal was asked to open it).
    public static func launch(open: (URL) -> Bool) -> String? {
        if let e = write() { Log.error("diagnostics file not written: " + e); return "Couldn't open Terminal." }
        return open(fileURL) ? nil : "Couldn't open Terminal."
    }

    public static func cleanup() { try? FileManager.default.removeItem(at: fileURL) }
}
