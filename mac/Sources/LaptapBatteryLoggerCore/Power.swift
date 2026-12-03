// mac/Sources/LaptapBatteryLoggerCore/Power.swift
// Keep-awake (IOPMAssertion), sleep/wake (IORegisterForSystemPower, the API that can hold sleep until the CSV and
// session are flushed), charger changes (IOPS run-loop source) and Low Power Mode (NSProcessInfoPowerStateDidChange).
// The callbacks hand commands to the engine on the main thread; nothing here touches the session itself.
import Foundation
import IOKit
import IOKit.pwr_mgt
import IOKit.ps

public enum KeepAwake {
    static var ids: [IOPMAssertionID] = []
    static let reason = "Laptap Battery Logger test running" as CFString

    // While a test runs or is paused: no idle system sleep and no display sleep. Released at the end and on quit.
    public static func set(_ on: Bool) {
        if on {
            if !ids.isEmpty { return }
            for t in [kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertPreventUserIdleDisplaySleep] {
                var id: IOPMAssertionID = 0
                if IOPMAssertionCreateWithName(t as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &id) == kIOReturnSuccess { ids.append(id) }
            }
        } else {
            for id in ids { IOPMAssertionRelease(id) }
            ids = []
        }
    }
    // The text kept in session.json (execStart / execEnd), like Windows' execution-state flags.
    public static func text() -> String { ids.isEmpty ? "none" : "PreventUserIdleSystemSleep+PreventUserIdleDisplaySleep" }
}

// Message values from IOKit/IOMessage.h (iokit_common_msg(0x270 / 0x280 / 0x300)).
public enum SleepMessage {
    public static let canSystemSleep: UInt32 = 0xe0000270
    public static let systemWillSleep: UInt32 = 0xe0000280
    public static let systemHasPoweredOn: UInt32 = 0xe0000300

    // What the engine is told for each message (nil = nothing). Will-sleep is answered only after the flush.
    public static func command(_ msg: UInt32) -> String? {
        switch msg {
        case systemWillSleep: return "suspend"
        case systemHasPoweredOn: return "resume-power"
        default: return nil
        }
    }
}

public final class PowerWatch {
    // Runs a command on the engine thread and waits up to `wait` seconds (the server's runner).
    public var run: (String, [String: Any], TimeInterval) -> Void = { _, _, _ in }
    // Test seam: what answers macOS (IOAllowPowerChange in the app).
    public var allow: (Int) -> Void = { _ in }
    var rootPort: io_connect_t = 0
    var notifyPort: IONotificationPortRef? = nil
    var notifier: io_object_t = 0
    var psSource: CFRunLoopSource? = nil
    var lpm: NSObjectProtocol? = nil

    public init() {}

    // One power message (also called by the tests). canSystemSleep is allowed at once (never vetoed); willSleep first
    // flushes through the engine (≤ 20 s; macOS waits up to 30 s), then allows.
    public func handle(_ msg: UInt32, _ arg: Int) {
        if msg == SleepMessage.canSystemSleep { allow(arg); return }
        if let c = SleepMessage.command(msg) { run(c, ["ms": Rules.nowMs()], c == "suspend" ? 20 : 1) }
        if msg == SleepMessage.systemWillSleep { allow(arg) }
    }

    public func start() {
        let me = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(me, &notifyPort, { refcon, _, type, arg in
            guard let r = refcon else { return }
            let w = Unmanaged<PowerWatch>.fromOpaque(r).takeUnretainedValue()
            let a = Int(bitPattern: arg)
            // Off the main thread: the engine runs on main, and this callback must wait for it.
            DispatchQueue.global(qos: .userInitiated).async { w.handle(type, a) }
        }, &notifier)
        if rootPort != 0 {
            let root = rootPort
            allow = { arg in IOAllowPowerChange(root, arg) }
            if let p = notifyPort { CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(p).takeUnretainedValue(), .commonModes) }
        }
        // Charger in/out: the engine's tick reads the new state at once.
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let c = ctx else { return }
            let w = Unmanaged<PowerWatch>.fromOpaque(c).takeUnretainedValue()
            DispatchQueue.global().async { w.run("power-tick", [:], 1) }
        }, me)?.takeRetainedValue() {
            psSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }
        lpm = NotificationCenter.default.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.global().async { self?.run("power-tick", [:], 1) }
        }
    }

    public func stop() {
        if let s = psSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .defaultMode); psSource = nil }
        if let l = lpm { NotificationCenter.default.removeObserver(l); lpm = nil }
        if rootPort != 0 {
            IODeregisterForSystemPower(&notifier)
            IOServiceClose(rootPort); rootPort = 0
            if let p = notifyPort { IONotificationPortDestroy(p); notifyPort = nil }
        }
    }
}
