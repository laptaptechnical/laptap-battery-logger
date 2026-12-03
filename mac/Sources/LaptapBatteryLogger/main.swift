// mac/Sources/LaptapBatteryLogger/main.swift
// Laptap Battery Logger for macOS: one app. Update lock → repair / staged swap → single instance → local server → the
// one window (WKWebView) → recovery → static read → background update check → main loop. The main thread owns
// keep-awake and the session (the Mac twin of src/Program.cs).
import AppKit
import WebKit
import LaptapBatteryLoggerCore

// ---------- arguments ----------
var qaAlarm = 0, afterExit: Int32 = 0
var qaNoWindow = false, noUpdate = false, selfTest = false, noWindow = false
var updatedNonce: String? = nil
var passOn: [String] = []          // QA switches handed to a swapped-in or restarted copy
do {
    let a = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < a.count {
        let next: String? = i + 1 < a.count ? a[i + 1] : nil
        switch a[i] {
        case "--qa-alarm-pct": if let v = next.flatMap({ Int($0) }), v >= 1 && v <= 95 { qaAlarm = v; passOn += [a[i], next!] }; i += 1
        case "--qa-no-window": qaNoWindow = true; passOn.append(a[i])
        case "--qa-out": if let d = next { var isDir: ObjCBool = false; if FileManager.default.fileExists(atPath: d, isDirectory: &isDir), isDir.boolValue { Report.qaOutDir = URL(fileURLWithPath: d) }; passOn += [a[i], d] }; i += 1
        case "--updated": updatedNonce = next; i += 1
        case "--no-update": noUpdate = true
        case "--self-test": selfTest = true
        case "--no-window": noWindow = true
        case "--after-exit": afterExit = Int32(next ?? "") ?? 0; i += 1
        default: break   // macOS may add -psn_… or -NSDocumentRevisionsDebugMode; ignored
        }
        i += 1
    }
}

#if TESTHOOKS
let channel = "test"
if let ns = ProcessInfo.processInfo.environment["LAPTAP_BL_TEST_NS"], !ns.isEmpty {
    Paths.baseDir = Paths.baseDir.deletingLastPathComponent().appendingPathComponent("LaptapBatteryLogger-test-" + ns, isDirectory: true)
}
#else
let channel = "stable"
#endif
Paths.ensure(Paths.baseDir)

// ---------- resources (inside the bundle: Contents/Resources/web, media) ----------
enum Res {
    static var dir: URL { Bundle.main.resourceURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent() }
    static func data(_ rel: String) -> Data? { FileManager.default.contents(atPath: dir.appendingPathComponent(rel).path) }
    static func text(_ rel: String) -> String? { data(rel).map { String(decoding: $0, as: UTF8.self) } }
    static var media: URL? { let u = dir.appendingPathComponent("media/loop.mp4"); return FileManager.default.fileExists(atPath: u.path) ? u : nil }
    static func page() -> String? {
        text("web/index.html")?.replacingOccurrences(of: "<meta name=\"laptap-channel\" content=\"stable\">", with: "<meta name=\"laptap-channel\" content=\"" + channel + "\">")
    }
}

// ---------- locks (flock: released by the OS if the app dies) ----------
func lockFile(_ name: String, wait: TimeInterval) -> Int32? {
    let fd = open(Paths.baseDir.appendingPathComponent(name).path, O_RDWR | O_CREAT, 0o600)
    if fd < 0 { return nil }
    let t0 = Date()
    repeat {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
        if wait > 0 { Thread.sleep(forTimeInterval: 0.1) }
    } while Date().timeIntervalSince(t0) < wait
    close(fd); return nil
}
func unlock(_ fd: inout Int32?) { if let f = fd { flock(f, LOCK_UN); close(f) }; fd = nil }

var mainLock: Int32? = nil, updateLock: Int32? = nil
var childNonce: String? = nil
let helperURL = Paths.baseDir.appendingPathComponent("helper.json")

func writeHelper(_ port: UInt16, _ token: String) {
    let d = JSON.data(["port": Int(port), "token": token, "pid": Int(getpid()), "version": AppVersion.version, "release": AppVersion.release])
    try? JSON.writeAtomic(d, to: helperURL)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: helperURL.path)
}
func deleteHelperIfOurs() {
    if let d = FileManager.default.contents(atPath: helperURL.path).flatMap(JSON.object), let pid = d["pid"] as? Int, pid != Int(getpid()) { return }
    try? FileManager.default.removeItem(at: helperURL)
}
func refusedByLaptop() { if let n = childNonce { Updater.announce(n, "refused") } }

// A small synchronous request to a running logger (reconnect / takeover).
func ask(_ port: Int, _ token: String, _ path: String, post: Bool) -> [String: Any]? {
    guard let u = URL(string: "http://localhost:\(port)" + path) else { return nil }
    var rq = URLRequest(url: u, timeoutInterval: 5)
    rq.httpMethod = post ? "POST" : "GET"
    rq.setValue(token, forHTTPHeaderField: "X-Laptap-Token")
    if post { rq.httpBody = Data("{}".utf8); rq.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    let sem = DispatchSemaphore(value: 0); var out: [String: Any]? = nil
    URLSession.shared.dataTask(with: rq) { d, _, _ in out = d.flatMap(JSON.object); sem.signal() }.resume()
    _ = sem.wait(timeout: .now() + 6)
    return out
}

// A second launch: an idle OLDER copy is asked to quit and this one takes over; otherwise the running one comes forward.
func reconnectOrTakeOver() -> Bool {
    guard let h = FileManager.default.contents(atPath: helperURL.path).flatMap(JSON.object),
          let port = h["port"] as? Int, let token = h["token"] as? String, let pid = h["pid"] as? Int else { return false }
    let rel = h["release"] as? Int ?? 0
    if rel < AppVersion.release, let st = ask(port, token, "/api/state", post: false) {
        let sess = st["session"] as? [String: Any]
        if sess == nil || (sess?["status"] as? String) == "done" {
            Updater.log("taking over from an idle older copy (release \(rel))")
            _ = ask(port, token, "/api/quit", post: true)
            return true
        }
    }
    NSRunningApplication(processIdentifier: pid_t(pid))?.activate(options: [.activateIgnoringOtherApps])
    return false
}

func waitForExit(_ pid: Int32, _ seconds: TimeInterval) {
    let t0 = Date()
    while kill(pid, 0) == 0 && Date().timeIntervalSince(t0) < seconds { Thread.sleep(forTimeInterval: 0.2) }
}

// ---------- self-test: resources, engine and server answer (CI smoke + the release script) ----------
func runSelfTest() -> Int32 {
    guard let index = Res.page(), let logic = Res.data("web/logic.js"), index.contains("<template id=\"report\">"), Res.data("web/brand/favicon.ico") != nil else { return 2 }
    let en = Engine(); en.indexHtml = index; en.qaNoWindow = true
    en.publish()
    let s = Server()
    s.indexHtml = Data(index.utf8); s.logicJs = logic
    s.getSnapshot = { en.snapshot }
    if !s.start() { return 3 }
    defer { s.stop() }
    guard let st = ask(Int(s.port), s.token, "/api/state", post: false), (st["version"] as? String) == AppVersion.version,
          ((st["app"] as? [String: Any])?["platform"] as? String) == "mac" else { return 4 }
    guard let u = URL(string: "http://localhost:\(s.port)/") else { return 5 }
    let sem = DispatchSemaphore(value: 0); var page = ""
    URLSession.shared.dataTask(with: u) { d, _, _ in page = d.map { String(decoding: $0, as: UTF8.self) } ?? ""; sem.signal() }.resume()
    _ = sem.wait(timeout: .now() + 10)
    if !page.contains("<script src=\"logic.js\"></script>") { return 5 }
    if Res.media == nil { return 6 }
    return 0
}

// ---------- start ----------
if afterExit > 0 { waitForExit(afterExit, 30) }
if selfTest { exit(runSelfTest()) }

var updatedFrom: String? = nil
if let n = updatedNonce {
    Updater.announce(n, "alive")
    updatedFrom = Updater.takeUpdatedFrom(n)
} else {
    updateLock = lockFile("update.lock", wait: 30)
}
mainLock = lockFile("logger.lock", wait: updatedNonce != nil ? 30 : 0)
if updatedNonce != nil {
    if mainLock == nil { Updater.log("updated child: main lock not free in 30 s"); exit(1) }
    childNonce = updatedNonce
}
if mainLock == nil {
    let takeOver = reconnectOrTakeOver()
    if !takeOver { unlock(&updateLock); exit(0) }
    mainLock = lockFile("logger.lock", wait: 15)
    if mainLock == nil { unlock(&updateLock); exit(0) }
}

// Staged swap (the update downloaded last time), holding both locks.
if updatedNonce == nil && !noUpdate && updateLock != nil {
    Updater.repair()
    let (m, del) = Updater.stagedOk(AppVersion.release)
    if m == nil && del { Updater.deleteStaged(); Updater.log("staged copy refused and deleted") }
    if let mf = m {
        if Updater.anySessionNotDone() { Updater.log("staged \(mf.version) waits: a test is not finished") }
        else if Updater.swap() {
            Updater.log("swapped to \(mf.version); handing off")
            var child: Process? = nil
            let fail = Updater.handOff(passOn, releaseMain: { unlock(&mainLock) }, waitMs: 60000, child: &child)
            if fail == nil { unlock(&updateLock); exit(0) }
            Updater.log("hand-off failed: " + fail!)
            Updater.rollback(child, mf.release, fail!)
            unlock(&mainLock); unlock(&updateLock)
            _ = try? Updater.launch(Updater.appURL, ["--no-update"] + passOn)
            exit(0)
        }
    }
}
unlock(&updateLock)
try? FileManager.default.removeItem(at: helperURL)   // never hand out a stale token
Report.checkDesktop()                                  // D-M1: any macOS question comes now, while staff are here

// ---------- the app ----------
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate, WKNavigationDelegate, WKDownloadDelegate, WKScriptMessageHandler {
    let en = Engine()
    let server = Server()
    let power = PowerWatch()
    var window: NSWindow? = nil
    var web: WKWebView? = nil
    var popups: [NSWindow] = []
    var url: URL!
    var lastTick = Date.distantPast
    var quitting = false, finished = false, asking = false, powerOff = false
    var stopping = false

    func testRunning() -> Bool { if let s = en.S { return s.status != "done" }; return false }

    func fail(_ why: String) -> Never {
        Log.error("could not start: " + why)
        if !qaNoWindow {
            let a = NSAlert(); a.messageText = "Battery Logger could not start"; a.informativeText = why; a.runModal()
        }
        exit(1)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        guard let index = Res.page(), let logic = Res.data("web/logic.js") else { fail("the page is missing from the app") }
        en.qaAlarmPct = qaAlarm; en.qaNoWindow = qaNoWindow; en.updatedFrom = updatedFrom
        if qaAlarm > 0 { en.alarmPct = qaAlarm }
        en.indexHtml = index
        en.computerName = Battery.computerName()
        Report.logoSvg = Res.data("web/brand/logo.svg")
        Beeper.beep = { NSSound.beep() }

        server.indexHtml = Data(index.utf8); server.logicJs = logic
        server.logoSvg = Report.logoSvg; server.iconIco = Res.data("web/brand/favicon.ico")
        if let m = Res.media {
            server.mediaExt = "mp4"; server.mediaURL = m
            let size = ((try? FileManager.default.attributesOfItem(atPath: m.path))?[.size] as? NSNumber)?.int64Value ?? 0
            en.mediaInfo = ["packaged": "mp4", "sizeBytes": size]
        }
        server.getSnapshot = { [en] in en.snapshot }
        server.getApp = { [en] in en.appDict() }
        server.runCommand = { [weak self] name, body, wait in self?.onMain(name, body, wait) }
        server.onFirstState = { if let n = childNonce { Updater.announce(n, "owner") } }
        Updater.changed = { [weak self] in DispatchQueue.main.async { self?.en.requestPublish = true } }
        en.lastPollMs = { [server] in server.lastStateGetMs }
        en.spawnAfterExit = {
            do { _ = try Updater.launch(Updater.appURL, ["--after-exit", String(getpid())] + passOn); return nil }
            catch { Log.error("restart now", error); return "Could not restart the logger." }
        }
        if !server.start() { fail("no free local port between \(Server.firstPort) and \(Server.lastPort)") }
        writeHelper(server.port, server.token)
        url = URL(string: "http://localhost:\(server.port)/#t=" + server.token)

        en.windowOwned = true
        en.openWindow = { [weak self] in self?.showWindow() }
        en.openFile = { p in if !NSWorkspace.shared.open(URL(fileURLWithPath: p)) { throw NSError(domain: "lbl", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not open the report."]) } }
        en.launchDiagnostics = { [weak self] in
            let err = Diagnostics.launch(open: { NSWorkspace.shared.open($0) })
            if err == nil {   // wait (off the main thread) for the .command to say the script started
                DispatchQueue.global(qos: .utility).async {
                    let ok = Diagnostics.waitStarted()
                    _ = self?.onMain(ok ? "diagnostics-started" : "diagnostics-failed", nil, 5)
                }
            }
            return err
        }
        en.publish()
        if !qaNoWindow && !noWindow { makeWindow(); installEsc() }

        en.recover()
        power.run = { [weak self] name, body, wait in _ = self?.onMain(name, body, wait) }
        power.start()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            self?.powerOff = true
            _ = self?.en.command("session-ending", ["phase": "end"])
        }
        if en.S == nil || en.S!.status == "done" { let si = Battery.readStatic(); if en.S == nil || en.S!.startInfo == nil { en.info = si } }
        en.tick(); en.publish()
        startUpdateCheck()
        loop()
    }

    // A command from the server thread or a power callback, run here on the main thread. nil = no answer in time.
    func onMain(_ name: String, _ body: [String: Any]?, _ wait: TimeInterval) -> [String: Any]? {
        if Thread.isMainThread { return run(name, body) }
        let sem = DispatchSemaphore(value: 0); var r: [String: Any]? = nil
        DispatchQueue.main.async { r = self.run(name, body); sem.signal() }
        return sem.wait(timeout: .now() + wait) == .success ? r : nil
    }
    func run(_ name: String, _ body: [String: Any]?) -> [String: Any] {
        let r = en.command(name, body)
        if en.quitRequested && !quitting { DispatchQueue.main.async { self.runQuit() } }
        return r
    }

    // The main loop: tick every ~1 s (or at the countdown's end), publish, exit when due.
    func loop() {
        if finished { return }
        if Date().timeIntervalSince(lastTick) >= 0.95 || en.countdownDue() { lastTick = Date(); en.tick() }
        if en.requestPublish { en.requestPublish = false; en.publish() }
        if en.quitRequested && !quitting { runQuit() }
        if en.shouldExit() { finish(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(en.waitMs())) { [weak self] in self?.loop() }
    }

    func startUpdateCheck() {
        if noUpdate { return }
        var o = Updater.CheckOptions()
        o.updatedThisStart = updatedNonce != nil
        let en = self.en
        o.idle = { var idle = false; DispatchQueue.main.sync { idle = en.S == nil || en.S!.status == "done" }; return idle }
        o.stopping = { [weak self] in self?.stopping ?? true }
        let check: () -> Void = { [weak self] in
            while !(self?.stopping ?? true) {
                let r = Updater.checkAndStage(o)
                Updater.log("check: " + r)
                DispatchQueue.main.async { self?.en.requestPublish = true }
                if r != "check-failed" { return }
                while !(self?.stopping ?? true) {
                    if !o.idle() { Thread.sleep(forTimeInterval: 1); continue }
                    if Updater.canReach(o.baseUrl) { Updater.note = nil; break }
                    Thread.sleep(forTimeInterval: UpdateConfig.offlineRetry)
                }
            }
        }
        var retried = false
        en.retryUpdate = { if retried { return }; retried = true; Thread.detachNewThread(check) }
        let t = Thread(block: check); t.qualityOfService = .utility; t.start()
    }

    // Quit: the page shows each step. A running test ends as "Stopped early" and its report + CSV are saved (not opened).
    func runQuit() {
        if quitting { return }
        quitting = true
        en.suppressReportOpen = true
        func closing() { en.setQuitStep("Closing…"); en.publish(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { self.finish() } }
        if testRunning() {
            en.setQuitStep("Stopping the test…"); en.publish()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.en.setQuitStep(Report.desktopOk ? "Saving the report to the Desktop…" : "Saving the report…"); self.en.publish()
                self.en.end("stop", live: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { closing() }
            }
        } else { closing() }
    }

    func finish() {
        if finished { return }
        finished = true; stopping = true
        power.stop()
        KeepAwake.set(false)
        server.stop()
        deleteHelperIfOurs()
        Diagnostics.cleanup()
        unlock(&mainLock)
        exit(0)
    }

    // ---------- the window ----------
    func makeWindow() {
        let cfg = WKWebViewConfiguration()
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.userContentController.add(self, name: "lblPrint")
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = AppVersion.title
        w.minSize = NSSize(width: 1024, height: 600)
        w.isReleasedWhenClosed = false
        w.delegate = self
        let v = WKWebView(frame: w.contentView!.bounds, configuration: cfg)
        v.autoresizingMask = [.width, .height]
        v.uiDelegate = self; v.navigationDelegate = self
        w.contentView!.addSubview(v)
        w.center()
        w.setFrameAutosaveName("LaptapBatteryLoggerMain")
        window = w; web = v
        v.load(URLRequest(url: url))
        showWindow()
    }

    func showWindow() {
        guard let w = window else { return }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }

    // Close: no test → quit. During a test → "Test still running. Keep logging in the background?"
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender !== window { return true }
        askClose()
        return false
    }

    func askClose() {
        if quitting { return }
        if !testRunning() { runQuit(); return }
        guard let w = window, !asking else { return }
        asking = true
        let a = NSAlert()
        a.messageText = "Test still running. Keep logging in the background?"
        a.addButton(withTitle: "Keep logging").keyEquivalent = "\r"   // the default; Esc also picks it (escMonitor)
        a.addButton(withTitle: "Stop test").keyEquivalent = ""
        a.beginSheetModal(for: w) { [weak self] r in
            guard let self = self else { return }
            self.asking = false
            if r == .alertFirstButtonReturn { w.orderOut(nil) } else { self.runQuit() }
        }
    }

    // NSAlert gives Esc only to a button titled "Cancel"; on the close question Esc = Keep logging (the safe answer).
    var escMonitor: Any? = nil
    func installEsc() {
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53, let s = self, s.asking, let w = s.window, let sheet = w.attachedSheet { w.endSheet(sheet, returnCode: .alertFirstButtonReturn); return nil }
            return e
        }
    }

    // Cmd-Q asks the same question during a test; shutdown / log out saves the final report and lets go.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if finished || powerOff { return .terminateNow }
        showWindow()
        askClose()
        return .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // ---------- page plumbing: popups (print), file picker, downloads ----------
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let v = WKWebView(frame: w.contentView!.bounds, configuration: configuration)
        v.autoresizingMask = [.width, .height]
        v.uiDelegate = self; v.navigationDelegate = self
        w.contentView!.addSubview(v)
        w.center(); w.makeKeyAndOrderFront(nil)
        popups.append(w)
        // WKWebView has no window.print(); route it to the native print sheet (the page asks for print 300 ms later).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            v.evaluateJavaScript("window.print = function () { window.webkit.messageHandlers.lblPrint.postMessage(1); }; 1", completionHandler: nil)
        }
        return v
    }
    func webViewDidClose(_ webView: WKWebView) { webView.window?.close() }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "lblPrint", let v = message.webView, let w = v.window else { return }
        let op = v.printOperation(with: NSPrintInfo.shared)
        op.view?.frame = v.bounds
        op.runModal(for: w, delegate: nil, didRun: nil, contextInfo: nil)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = parameters.allowsMultipleSelection
        p.canChooseDirectories = false
        if let w = webView.window { p.beginSheetModal(for: w) { r in completionHandler(r == .OK ? p.urls : nil) } }
        else { completionHandler(p.runModal() == .OK ? p.urls : nil) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload { decisionHandler(.download); return }
        if let u = navigationAction.request.url, u.host != "localhost", u.scheme == "http" || u.scheme == "https" {
            NSWorkspace.shared.open(u); decisionHandler(.cancel); return   // outside links open in the browser
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    // The page's CSV export lands where the reports go (Desktop, else Documents/Laptap Battery Logger).
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let dir = Report.desktopOk ? Report.desktop : Report.documentsFallback
        Paths.ensure(dir)
        let ext = (suggestedFilename as NSString).pathExtension
        let base = Report.freeBase(dir, (suggestedFilename as NSString).deletingPathExtension, ["." + ext])
        completionHandler(URL(fileURLWithPath: base + "." + ext))
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(qaNoWindow || noWindow ? .accessory : .regular)

// Menu: app menu (Quit = the same close question), Edit (copy/paste), File › Print.
do {
    let main = NSMenu()
    let appItem = NSMenuItem(); main.addItem(appItem)
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Hide Battery Logger", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "Quit Battery Logger", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    let editItem = NSMenuItem(); main.addItem(editItem)
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editItem.submenu = edit
    let winItem = NSMenuItem(); main.addItem(winItem)
    let win = NSMenu(title: "Window")
    win.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
    win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    winItem.submenu = win
    app.mainMenu = main
}
app.run()
