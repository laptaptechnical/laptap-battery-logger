// tests/WindowTests.cs
// C# tests for the own window: when X / Alt+F4 asks, the quit question, which leftover processes are ours, the quit
// command and steps, the own window's lifetime rule, a quit mid-test saving "Stopped early", and sleep / hibernate never
// quitting (it pauses and resumes). No WebView2 is started here (WindowRules only).
using System;
using System.Collections.Generic;
using System.IO;
using System.Windows.Forms;

static class WindowTests
{
    static Action<bool, string> Ok;
    static Action<object, object, string> Eq;
    static Action<string> Section;

    public static void Run(Action<bool, string> ok, Action<object, object, string> eq, Action<string> section)
    {
        Ok = ok; Eq = eq; Section = section;
        string tmp = Path.Combine(Path.GetTempPath(), "laptap-bl-v161-" + Guid.NewGuid().ToString("N"));
        string oldBase = Engine.BaseDir;
        try
        {
            Engine.BaseDir = Path.Combine(tmp, "data"); Directory.CreateDirectory(Engine.BaseDir);
            Report.QaOutDir = Path.Combine(tmp, "desk"); Directory.CreateDirectory(Report.QaOutDir);
            Rules();
            Quit();
            SleepNeverQuits();
        }
        finally { Engine.BaseDir = oldBase; Report.QaOutDir = null; try { Directory.Delete(tmp, true); } catch { } }
    }

    static Engine NewEngine(FakeHw hw, long[] poll)
    {
        Engine en = new Engine(); en.Hw = hw; en.QaNoWindow = true;
        en.LastPollMs = delegate { return poll[0]; };
        en.IndexHtml = "<template id=\"report\">{{reason}}</template>";
        return en;
    }
    static void Step(Engine en, FakeHw hw, long[] poll, int ms) { hw.T += ms; poll[0] = hw.T; en.Tick(); }
    static void StartTest(Engine en, FakeHw hw, long[] poll)
    {
        en.Tick(); hw.Ac = false; Step(en, hw, poll, 1000);
        for (int i = 0; i < 4 && (en.S == null || en.S.Status != "running"); i++) Step(en, hw, poll, 1000);
    }

    static void Rules()
    {
        Section("own window: window rules");
        Ok(WindowRules.AskOnClose(CloseReason.UserClosing, false), "X / Alt+F4 asks");
        Ok(!WindowRules.AskOnClose(CloseReason.UserClosing, true), "our own close (Quit, Restart now) doesn't ask");
        Ok(WindowRules.AskOnClose(CloseReason.None, false), "a plain WM_CLOSE asks too");
        foreach (CloseReason r in new CloseReason[] { CloseReason.WindowsShutDown, CloseReason.TaskManagerClosing, CloseReason.ApplicationExitCall })
            Ok(!WindowRules.AskOnClose(r, false), r + " never asks");
        Eq("Quit Battery Logger?", WindowRules.QuitQuestion(false), "idle question");
        Eq("A test is running. Quit and save the report so far?", WindowRules.QuitQuestion(true), "mid-test question");
        List<string> ours = new List<string> { @"C:\Users\x\AppData\Local\LaptapBatteryLogger\wv2data", @"C:\Users\x\AppData\Local\LaptapBatteryLogger\edge" };
        Ok(WindowRules.IsOurLeftover("\"msedgewebview2.exe\" --type=renderer --user-data-dir=\"C:\\Users\\x\\AppData\\Local\\LaptapBatteryLogger\\wv2data\\EBWebView\"", ours), "our WebView2 child is ours");
        Ok(WindowRules.IsOurLeftover("msedge.exe --app=http://localhost:47600/ --user-data-dir=\"c:\\users\\x\\appdata\\local\\laptapbatterylogger\\edge\"", ours), "our Edge fallback profile is ours (any case)");
        Ok(!WindowRules.IsOurLeftover("msedge.exe --profile-directory=Default", ours), "the person's own Edge is never touched");
        Ok(!WindowRules.IsOurLeftover(null, ours), "no command line → not ours");
        string a = WindowRules.LoaderArch();
        Ok(a == "x64" || a == "x86" || a == "arm64", "loader arch " + a);
        Ok(Server.IsCommand("quit"), "POST /api/quit");
        Eq("Laptap Enterprises, Inc. - Battery Logger v" + AppVersion.Version, WindowRules.Title(), "window + taskbar title");
    }

    static void Quit()
    {
        Section("own window: quit");
        FakeHw hw = new FakeHw(); long[] poll = { hw.T };
        Engine en = NewEngine(hw, poll); en.Tick();
        en.WindowOwned = true;
        en.Command("heartbeat", null);
        hw.T += 10 * 60000;
        Ok(!en.ShouldExit(), "own window: no quiet exit (the window is the lifetime)");
        en.Command("quit", null);
        Ok(en.QuitRequested, "quit → Program runs the staged quit");
        Eq("Closing…", en.QuitStep, "idle quit step");
        Dictionary<string, object> app = en.AppDict();
        Eq("Closing…", ((Dictionary<string, object>)app["quitting"])["step"], "app.quitting.step for the page");
        Eq(true, app["ownWindow"], "app.ownWindow");
        Eq("windows", app["platform"], "app.platform");

        // mid-test quit: the partial report + CSV are saved as "Stopped early" and NOT opened
        FakeHw h2 = new FakeHw(); long[] p2 = { h2.T };
        Engine e2 = NewEngine(h2, p2); e2.QaNoWindow = false;
        int opened = 0; e2.OpenFile = delegate { opened++; };
        StartTest(e2, h2, p2);
        Step(e2, h2, p2, 60000);
        e2.Command("quit", null);
        Eq("Stopping the test…", e2.QuitStep, "mid-test first step");
        e2.SuppressReportOpen = true;
        e2.End("stop", true);
        Ok(e2.S.Status == "done" && e2.S.EndText == "Stopped early", "the test ends as Stopped early");
        Ok(e2.S.ReportPath != null && File.Exists(e2.S.ReportPath) && e2.S.CsvPath != null && File.Exists(e2.S.CsvPath), "report + CSV saved");
        Eq(0, opened, "the report isn't opened on quit");
    }

    static void SleepNeverQuits()
    {
        Section("own window: sleep / hibernate never quits");
        FakeHw hw = new FakeHw(); long[] poll = { hw.T };
        Engine en = NewEngine(hw, poll);
        en.WindowOwned = true;
        StartTest(en, hw, poll);
        Dictionary<string, object> b = new Dictionary<string, object>(); b["ms"] = hw.T;
        en.Command("suspend", b);
        Ok(en.S.Asleep && en.S.Status == "paused", "suspend pauses the test");
        Ok(!en.QuitRequested && en.QuitStep == null && !en.QuitAtMs.HasValue, "suspend never starts a quit");
        hw.T += 2 * 3600000L; poll[0] = hw.T;   // a two-hour hibernate
        Ok(!en.ShouldExit(), "no exit across the hibernate");
        Dictionary<string, object> r = new Dictionary<string, object>(); r["ms"] = hw.T;
        en.Command("resume-power", r);
        for (int i = 0; i < 7; i++) Step(en, hw, poll, 1000);
        Ok(!en.S.Asleep && en.S.Status == "running", "wake resumes logging");
        Ok(!en.QuitRequested, "still no quit");
        en.Command("stop", null);
    }
}
