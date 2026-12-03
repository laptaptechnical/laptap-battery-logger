// src/Power.cs
// v16 §4 (C1): suspend / resume notifications without SystemEvents (Main is an STA thread that never pumps messages,
// so SystemEvents would never fire). RegisterSuspendResumeNotification with a DEVICE_NOTIFY_CALLBACK needs no window
// (Windows 8+). The callback never touches the session: it hands a command to the main thread (I6).
// Fallback when registration fails: a background thread with its own hidden window and message loop for
// WM_POWERBROADCAST. (A message-only window gets no broadcasts, so it is a hidden top-level window.)
using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

public static class PowerNotify
{
    public const int PBT_APMSUSPEND = 4, PBT_APMRESUMESUSPEND = 7, PBT_APMRESUMEAUTOMATIC = 18;
    const int DEVICE_NOTIFY_CALLBACK = 2, WM_POWERBROADCAST = 0x218;

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate uint DeviceNotifyCallbackRoutine(IntPtr context, uint type, IntPtr setting);

    [StructLayout(LayoutKind.Sequential)]
    struct DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS { public DeviceNotifyCallbackRoutine Callback; public IntPtr Context; }

    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr RegisterSuspendResumeNotification(IntPtr hRecipient, int flags);
    [DllImport("user32.dll", SetLastError = true)]
    static extern bool UnregisterSuspendResumeNotification(IntPtr handle);

    // Rooted for the process lifetime: the OS holds a pointer to them.
    static DeviceNotifyCallbackRoutine callback;
    static IntPtr paramsMem = IntPtr.Zero, handle = IntPtr.Zero;
    static Thread fallbackThread;
    static Action<int> onEvent = delegate { };
    public static string Mode = "off";   // "callback" | "window" | "off" (for error.txt / tests)

    // Maps a power broadcast to the command the main thread runs: "suspend" | "resume-power" | null.
    public static string CommandFor(int pbt)
    {
        if (pbt == PBT_APMSUSPEND) return "suspend";
        if (pbt == PBT_APMRESUMESUSPEND || pbt == PBT_APMRESUMEAUTOMATIC) return "resume-power";   // both, idempotent
        return null;
    }

    public static void Start(Action<int> handler)
    {
        onEvent = handler ?? delegate { };
        try
        {
            callback = delegate(IntPtr ctx, uint type, IntPtr setting) { try { onEvent((int)type); } catch { } return 0; };
            DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS p = new DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS();
            p.Callback = callback; p.Context = IntPtr.Zero;
            paramsMem = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS)));
            Marshal.StructureToPtr(p, paramsMem, false);
            handle = RegisterSuspendResumeNotification(paramsMem, DEVICE_NOTIFY_CALLBACK);
            if (handle != IntPtr.Zero) { Mode = "callback"; return; }
        }
        catch { }
        try { if (paramsMem != IntPtr.Zero) Marshal.FreeHGlobal(paramsMem); } catch { }
        paramsMem = IntPtr.Zero;
        StartWindow();
    }

    // ---- power-setting notices (no window, no polling): the active power plan and the display on/off/dimmed ----
    // PowerSettingRegisterNotification with DEVICE_NOTIFY_CALLBACK (Windows 8+). Each GUID gets its own callback; the
    // first notice after registering is the current value (the engine treats it as a baseline, not a change).
    public static readonly Guid ActiveScheme = new Guid("31F9F286-5084-42FE-B720-2B0264993763");
    public static readonly Guid ConsoleDisplay = new Guid("6FE69556-704A-47A0-8F24-C28D936FDA47");
    public static readonly Guid LidSwitch = new Guid("BA3E0F4D-B817-4094-A2D1-D56570E6EB2B");   // DWORD: 0 closed, 1 open
    const uint PBT_POWERSETTINGCHANGE = 0x8013;

    [DllImport("powrprof.dll")]
    static extern uint PowerSettingRegisterNotification(ref Guid settingGuid, int flags, IntPtr recipient, out IntPtr handle);
    [DllImport("powrprof.dll")]
    static extern uint PowerSettingUnregisterNotification(IntPtr handle);

    static readonly System.Collections.Generic.List<object> settingRoots = new System.Collections.Generic.List<object>();
    static readonly System.Collections.Generic.List<IntPtr> settingHandles = new System.Collections.Generic.List<IntPtr>(), settingMem = new System.Collections.Generic.List<IntPtr>();

    // POWERBROADCAST_SETTING: GUID (16) + DataLength (4) + Data. Display data is a DWORD (0 off, 1 on, 2 dimmed);
    // the active scheme's data is the plan's GUID.
    public static string SettingValue(Guid g, byte[] data)
    {
        if (data == null) return null;
        if ((g == ConsoleDisplay || g == LidSwitch) && data.Length >= 4) return BitConverter.ToUInt32(data, 0).ToString();
        if (g == ActiveScheme && data.Length >= 16) { byte[] b = new byte[16]; Array.Copy(data, b, 16); return new Guid(b).ToString(); }
        return null;
    }

    public static void StartSettings(Action<string, string> handler)
    {
        Watch(ActiveScheme, "plan", handler);
        Watch(ConsoleDisplay, "display", handler);
        Watch(LidSwitch, "lid", handler);
    }

    // ---- shutdown / sign-out: WM_QUERYENDSESSION and WM_ENDSESSION reach top-level windows only, and Main never
    // pumps messages (so SystemEvents.SessionEnding would never fire), hence a hidden window on its own thread.
    // phase "query" (shutdown asked) and "end" (it is happening; the handler may block a few seconds to save). ----
    const int WM_QUERYENDSESSION = 0x11, WM_ENDSESSION = 0x16;
    static Action<string> onSession = delegate { };

    // The message → phase the engine runs: "query" | "end" | null (an ENDSESSION with wParam 0 = shutdown cancelled).
    public static string SessionPhase(int msg, long wParam)
    {
        if (msg == WM_QUERYENDSESSION) return "query";
        if (msg == WM_ENDSESSION && wParam != 0) return "end";
        return null;
    }

    class SessionWindow : NativeWindow
    {
        public SessionWindow() { CreateHandle(new CreateParams()); }   // hidden top-level
        protected override void WndProc(ref Message m)
        {
            string ph = SessionPhase(m.Msg, m.WParam.ToInt64());
            if (ph != null) { try { onSession(ph); } catch { } }
            base.WndProc(ref m);   // QUERYENDSESSION → TRUE: never blocks the shutdown
        }
    }

    public static void StartSession(Action<string> handler)
    {
        onSession = handler ?? delegate { };
        Thread t = new Thread(delegate()
        {
            try { SessionWindow w = new SessionWindow(); Application.Run(); GC.KeepAlive(w); } catch { }
        });
        t.IsBackground = true; t.Name = "session"; t.SetApartmentState(ApartmentState.STA);
        t.Start();
    }

    static void Watch(Guid g, string kind, Action<string, string> handler)
    {
        try
        {
            Guid want = g;
            DeviceNotifyCallbackRoutine cb = delegate(IntPtr ctx, uint type, IntPtr setting)
            {
                try
                {
                    if (type != PBT_POWERSETTINGCHANGE || setting == IntPtr.Zero) return 0;
                    byte[] gb = new byte[16]; Marshal.Copy(setting, gb, 0, 16);
                    if (new Guid(gb) != want) return 0;
                    int len = Marshal.ReadInt32(setting, 16);
                    if (len <= 0 || len > 64) return 0;
                    byte[] data = new byte[len]; Marshal.Copy(IntPtr.Add(setting, 20), data, 0, len);
                    string v = SettingValue(want, data);
                    if (v != null) handler(kind, v);
                }
                catch { }
                return 0;
            };
            DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS p = new DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS(); p.Callback = cb; p.Context = IntPtr.Zero;
            IntPtr mem = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS)));
            Marshal.StructureToPtr(p, mem, false);
            IntPtr h;
            if (PowerSettingRegisterNotification(ref g, DEVICE_NOTIFY_CALLBACK, mem, out h) == 0 && h != IntPtr.Zero)
            { settingRoots.Add(cb); settingHandles.Add(h); settingMem.Add(mem); }
            else Marshal.FreeHGlobal(mem);
        }
        catch { }
    }

    public static void Stop()
    {
        foreach (IntPtr h in settingHandles) { try { PowerSettingUnregisterNotification(h); } catch { } }
        foreach (IntPtr m in settingMem) { try { Marshal.FreeHGlobal(m); } catch { } }
        settingHandles.Clear(); settingMem.Clear(); settingRoots.Clear();
        try { if (handle != IntPtr.Zero) UnregisterSuspendResumeNotification(handle); } catch { }
        handle = IntPtr.Zero;
        try { if (paramsMem != IntPtr.Zero) Marshal.FreeHGlobal(paramsMem); } catch { }
        paramsMem = IntPtr.Zero;
    }

    class PowerWindow : NativeWindow
    {
        public PowerWindow() { CreateHandle(new CreateParams()); }   // hidden top-level (no WS_VISIBLE)
        protected override void WndProc(ref Message m)
        {
            if (m.Msg == WM_POWERBROADCAST) { try { onEvent(m.WParam.ToInt32()); } catch { } }
            base.WndProc(ref m);
        }
    }

    static void StartWindow()
    {
        fallbackThread = new Thread(delegate()
        {
            try { PowerWindow w = new PowerWindow(); Mode = "window"; Application.Run(); GC.KeepAlive(w); }
            catch { Mode = "off"; }
        });
        fallbackThread.IsBackground = true; fallbackThread.Name = "power"; fallbackThread.SetApartmentState(ApartmentState.STA);
        fallbackThread.Start();
    }
}
