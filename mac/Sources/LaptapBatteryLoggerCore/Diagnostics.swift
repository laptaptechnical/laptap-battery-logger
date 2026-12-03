// mac/Sources/LaptapBatteryLoggerCore/Diagnostics.swift
// The Execute Laptap Diagnostics button on a Mac: write <data>/run-diagnostics.command (fixed text, no page input;
// atomically, LF line endings, mode 0755, quarantine flag removed) and open it, so Terminal runs it.
// The .command downloads the in-house macOS script to a temp file and runs it with bash, instead of `curl | bash`
// (a piped script inside a Terminal .command can end without printing anything). It writes a status word to
// <data>/diagnostics.status ("downloading", then "running" or "download-failed", then "done <exit>"), so the app
// logs "Laptap Diagnostics opened" only once the script really started. Terminal stays open on the output until
// Return is pressed. The script may ask for the Mac's password (sudo). Both files are deleted when the app quits.
import Foundation

public enum Diagnostics {
    public static let scriptURL = "https://test.laptap.com.ph"
    public static var fileURL: URL { Paths.baseDir.appendingPathComponent("run-diagnostics.command") }
    public static var statusURL: URL { Paths.baseDir.appendingPathComponent("diagnostics.status") }

    // POSIX single quotes: 'it'\''s'.
    public static func shQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // The whole .command text (LF only). `status` is the status file's path.
    public static func commandText(status: String, url: String = scriptURL) -> String {
        let st = shQuote(status), u = shQuote(url)
        let lines = [
            "#!/bin/bash",
            "# Laptap Diagnostics, started by Laptap Battery Logger.",
            "ST=\(st)",
            "pause_close() { echo; { read -r -p \"Press Return to close this window. \" _ </dev/tty; } 2>/dev/null || true; }",
            "echo downloading > \"$ST\" 2>/dev/null",
            "echo \"Downloading Laptap Diagnostics...\"",
            "F=$(mktemp /tmp/laptap_XXXXXX) || { echo \"Couldn't make a temporary file.\"; echo download-failed > \"$ST\"; pause_close; exit 1; }",
            "if ! curl -fsSL \(u) -o \"$F\" || [ ! -s \"$F\" ]; then",
            "  echo \"Couldn't download Laptap Diagnostics. Check the internet connection, then press the button again.\"",
            "  echo download-failed > \"$ST\" 2>/dev/null; rm -f \"$F\"; pause_close; exit 1",
            "fi",
            "chmod +x \"$F\"",
            "echo running > \"$ST\" 2>/dev/null",
            "bash \"$F\"",
            "RC=$?",
            "rm -f \"$F\"",
            "echo \"done $RC\" > \"$ST\" 2>/dev/null",
            "echo",
            "echo \"Laptap Diagnostics finished.\"",
            "pause_close",
            "",
        ]
        return lines.joined(separator: "\n")
    }

    // Writes the file; nil = written, else why not.
    public static func write(to u: URL = fileURL, status: URL = statusURL) -> String? {
        do {
            Paths.ensure(u.deletingLastPathComponent())
            try JSON.writeAtomic(Data(commandText(status: status.path).utf8), to: u)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
            _ = removexattr(u.path, "com.apple.quarantine", 0)   // a quarantined app's files inherit the flag
            return nil
        } catch { return "\(error)" }
    }

    // open: the app's NSWorkspace call (true = Terminal was asked to open it).
    public static func launch(open: (URL) -> Bool) -> String? {
        try? FileManager.default.removeItem(at: statusURL)
        if let e = write() { Log.error("diagnostics file not written: " + e); return "Couldn't open Terminal." }
        return open(fileURL) ? nil : "Couldn't open Terminal."
    }

    // The status word the .command wrote, or nil.
    public static func status(at u: URL = statusURL) -> String? {
        guard let d = try? Data(contentsOf: u), let s = String(data: d, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    // Started = the script was downloaded and is running (or already done). Waits up to `timeout` seconds.
    // true = started, false = the download failed or nothing happened in time.
    public static func waitStarted(timeout: TimeInterval = 90, poll: TimeInterval = 0.5, at u: URL = statusURL,
                                   sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Bool {
        var waited: TimeInterval = 0
        while waited <= timeout {
            if let s = status(at: u) {
                if s == "running" || s.hasPrefix("done") { return true }
                if s == "download-failed" { return false }
            }
            sleep(poll); waited += poll
        }
        return false
    }

    public static func cleanup() {
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: statusURL)
    }
}
