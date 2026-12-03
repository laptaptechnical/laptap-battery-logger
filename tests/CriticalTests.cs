// tests/CriticalTests.cs
// C# tests for logging until Windows' critical battery action: the alarm keeps the test running, 10 s readings and
// the Desktop report kept saved near the critical level, the final report on a suspend / shutdown at that level, a
// suspend above it still pausing, and recovery of a test the battery ended.
using System;
using System.Collections.Generic;
using System.IO;

class CritHw : FakeHw
{
    public int? Action = 2;
    public override StaticInfo ReadStatic(bool fullReport) { StaticInfo si = base.ReadStatic(fullReport); si.CriticalPct = 5; si.LowPct = 10; si.CriticalAction = Action; return si; }
}

static class CriticalTests
{
    static Action<bool, string> Ok;
    static Action<object, object, string> Eq;
    static Action<string> Section;

    public static void Run(Action<bool, string> ok, Action<object, object, string> eq, Action<string> section)
    {
        Ok = ok; Eq = eq; Section = section;
        string tmp = Path.Combine(Path.GetTempPath(), "laptap-bl-crit-" + Guid.NewGuid().ToString("N"));
        string oldBase = Engine.BaseDir;
        try
        {
            Engine.BaseDir = Path.Combine(tmp, "data"); Directory.CreateDirectory(Engine.BaseDir);
            Report.QaOutDir = Path.Combine(tmp, "desk"); Directory.CreateDirectory(Report.QaOutDir);
            Words();
            AlarmKeepsLogging();
            PreSave();
            Suspend();
            Shutdown();
            Recovery();
            LoggedOnce();
            Diagnostics();
        }
        finally { Engine.BaseDir = oldBase; Report.QaOutDir = null; try { Directory.Delete(tmp, true); } catch { } }
    }

    static Engine Running(CritHw hw, long[] poll)
    {
        Engine en = new Engine(); en.Hw = hw; en.QaNoWindow = true; en.LastPollMs = delegate { return poll[0]; };
        en.IndexHtml = "<template id=\"report\">{{reason}}</template>";
        en.Info = hw.ReadStatic(true);
        en.Tick(); hw.Ac = false;
        for (int i = 0; i < 6 && (en.S == null || en.S.Status != "running"); i++) { hw.T += 1000; poll[0] = hw.T; en.Tick(); }
        return en;
    }
    static void Step(CritHw hw, long[] poll, Engine en, int ms) { hw.T += ms; poll[0] = hw.T; en.Tick(); }
    static int Count(Engine en, string type) { int n = 0; foreach (EventRow r in en.S.Events) if (r.Type == type) n++; return n; }

    static void Words()
    {
        Section("critical level wording");
        Eq("Windows hibernates at 5%", Battery.CriticalLine(5, 2), "hibernate");
        Eq("Windows shuts down at 3%", Battery.CriticalLine(3, 3), "shut down");
        Eq("Windows does nothing at 5%", Battery.CriticalLine(5, 0), "do nothing");
        Eq("Windows acts at 5%", Battery.CriticalLine(5, null), "not read");
        Eq("Windows critical battery action (hibernate) at 5% after 1:00", Rules.EndReason("critical_action", 5, 3600, 2), "end text");
        Eq("Windows critical battery action (hibernate/shut down) at 5% after 1:00", Rules.EndReason("critical_action", 5, 3600, null), "action not read");
        Eq("Battery ran out at 4% after 1:00", Rules.EndReason("battery_ran_out", 4, 3600), "ran out");
        Eq("Windows shut down at 40% after 1:00", Rules.EndReason("session_end", 40, 3600), "shutdown above critical");
        Eq("query", PowerNotify.SessionPhase(0x11, 0), "WM_QUERYENDSESSION");
        Eq("end", PowerNotify.SessionPhase(0x16, 1), "WM_ENDSESSION, ending");
        Eq(null, PowerNotify.SessionPhase(0x16, 0), "WM_ENDSESSION, cancelled");
        Eq("0", PowerNotify.SettingValue(PowerNotify.LidSwitch, new byte[] { 0, 0, 0, 0 }), "lid closed");
    }

    static void AlarmKeepsLogging()
    {
        Section("alarm keeps logging");
        CritHw hw = new CritHw(); long[] poll = { hw.T };
        Engine en = Running(hw, poll);
        hw.Pct = 15; Step(hw, poll, en, 61000);
        Ok(en.S.Alarm, "alarm raised at 15%");
        Eq("running", en.S.Status, "the test keeps running at the alarm");
        EventRow a = null; foreach (EventRow r in en.S.Events) if (r.Type == "alarm") a = r;
        Eq("Low battery (alarm level 15%)", a != null ? a.Label : null, "alarm event wording");
        Eq(60, Rules.IntervalFor(30, 15, true), "60 s far above the levels");
        Eq(10, Rules.IntervalFor(18, 15, true), "10 s from 3% above the alarm");
        en.OnPowerSetting("lid", "1"); en.OnPowerSetting("lid", "0"); en.OnPowerSetting("lid", "1");
        Eq(1, Count(en, "lid_closed"), "lid closed logged (the first notice is the baseline)"); Eq(1, Count(en, "lid_opened"), "lid opened logged");
        en.Command("stop", null);
    }

    static void PreSave()
    {
        Section("report kept saved near critical");
        CritHw hw = new CritHw(); long[] poll = { hw.T };
        Engine en = Running(hw, poll);
        hw.Pct = 9; Step(hw, poll, en, 61000);
        Ok(!en.S.PreSaving && en.S.ReportPath == null, "9%: not yet (critical 5% + 3)");
        hw.Pct = 8; hw.Mwh = 3800; Step(hw, poll, en, 61000);
        Ok(en.S.PreSaving, "8%: pre-saving");
        Ok(en.S.ReportPath != null && File.Exists(en.S.ReportPath) && File.Exists(en.S.CsvPath), "report + CSV on the Desktop");
        string first = en.S.ReportPath;
        Ok(File.ReadAllText(first).Contains("Still logging"), "the saved report says it is still logging");
        Ok(File.ReadAllText(first).Contains("Windows hibernates at 5%"), "and what Windows does at the critical level");
        hw.Pct = 7; hw.Mwh = 3300; Step(hw, poll, en, 10000);
        Eq(first, en.S.ReportPath, "the next reading 10 s later overwrites the same file");
        Eq(1, Count(en, "presave"), "one presave event, not one per save");
        Eq("running", en.S.Status, "still running");
        en.Command("stop", null);
        Eq(first, en.S.ReportPath, "the final report replaces the pre-saved one");
        Ok(!File.ReadAllText(first).Contains("Still logging"), "final report no longer says still logging");
        Eq(1, Directory.GetFiles(Path.GetDirectoryName(first), "*.html").Length > 0 ? 1 : 0, "report on the Desktop");
    }

    static void Suspend()
    {
        Section("suspend at / above critical");
        CritHw hw = new CritHw(); long[] poll = { hw.T };
        Engine en = Running(hw, poll);
        hw.Pct = 40; Step(hw, poll, en, 61000);
        en.OnSuspend(hw.T);
        Ok(en.S.Asleep && en.S.Status == "paused", "a suspend above the critical level pauses (as before)");
        hw.T += 60000; en.OnResume(hw.T); Step(hw, poll, en, 6000);
        Eq("running", en.S.Status, "and resumes after the wake");

        hw.Pct = 5; hw.Mwh = 2300; Step(hw, poll, en, 61000);
        en.OnSuspend(hw.T);
        Eq("done", en.S.Status, "a suspend at the critical level ends the test");
        Eq("critical_action", en.S.EndKind, "as Windows' critical battery action");
        Ok(en.S.EndText.StartsWith("Windows critical battery action (hibernate) at 5% after "), "end text: " + en.S.EndText);
        Ok(en.S.ReportPath != null && File.Exists(en.S.ReportPath), "final report written before the suspend");
        Ok(File.ReadAllText(en.S.ReportPath).Contains("Windows critical battery action"), "the report says so");

        // one point above (rounding, a reading up to 10 s old) still counts
        CritHw hw2 = new CritHw(); long[] poll2 = { hw2.T };
        Engine e2 = Running(hw2, poll2);
        hw2.Pct = 6; Step(hw2, poll2, e2, 61000); e2.OnSuspend(hw2.T);
        Eq("critical_action", e2.S.EndKind, "6% with critical 5%: critical action");
    }

    static void Shutdown()
    {
        Section("shutdown / sign-out");
        CritHw hw = new CritHw(); long[] poll = { hw.T };
        Engine en = Running(hw, poll);
        hw.Pct = 40; Step(hw, poll, en, 61000);
        Dictionary<string, object> q = new Dictionary<string, object>(); q["phase"] = "query";
        en.Command("session-ending", q);
        Eq("running", en.S.Status, "a shutdown request alone (it may be cancelled) only saves");
        Dictionary<string, object> e = new Dictionary<string, object>(); e["phase"] = "end";
        en.Command("session-ending", e);
        Eq("session_end", en.S.EndKind, "shutdown above critical: Windows shut down");
        Ok(en.S.ReportPath != null && File.Exists(en.S.ReportPath), "final report saved");
        en.Command("session-ending", e);
        Eq("session_end", en.S.EndKind, "a second message changes nothing");

        CritHw hw2 = new CritHw(); hw2.Action = 3; long[] poll2 = { hw2.T };
        Engine e2 = Running(hw2, poll2);
        hw2.Pct = 5; Step(hw2, poll2, e2, 61000);
        e2.Command("session-ending", e);
        Eq("critical_action", e2.S.EndKind, "shutdown at critical: Windows' critical action");
        Ok(e2.S.EndText.StartsWith("Windows critical battery action (shut down) at 5%"), "end text: " + e2.S.EndText);
    }

    static void Recovery()
    {
        Section("recovery after the battery ran out");
        CritHw hw = new CritHw(); long[] poll = { hw.T };
        Engine en = Running(hw, poll);
        hw.Pct = 7; hw.Mwh = 3300; Step(hw, poll, en, 61000); Step(hw, poll, en, 10000);   // the low-level event takes the first reading
        string id = en.S.Id, pre = en.S.ReportPath;
        Ok(pre != null, "pre-saved before the power cut");
        // the power is cut: nothing more runs. A new start finds the saved data.
        hw.T += 3600000;
        Engine e2 = new Engine(); e2.Hw = hw; e2.QaNoWindow = true; e2.IndexHtml = en.IndexHtml;
        e2.Recover();
        Ok(e2.S != null && e2.S.Id == id, "the unfinished test is recovered");
        Eq("battery_ran_out", e2.S.EndKind, "last seen on battery within 3% of critical: ran out");
        Ok(e2.S.EndText.StartsWith("Battery ran out at 7% after "), "end text: " + e2.S.EndText);
        Eq(pre, e2.S.ReportPath, "the pre-saved report is finished in place");
        Ok(!File.ReadAllText(pre).Contains("Still logging"), "and no longer says still logging");
    }

    // The owner's double rows after "Start anyway": the exe logs each event once, with its own id, and the CSV and the
    // report hold the same events the log shows.
    static void LoggedOnce()
    {
        Section("each event logged once");
        CritHw hw = new CritHw(); hw.Pct = 76; hw.Ac = false; long[] poll = { hw.T };
        Engine en = new Engine(); en.Hw = hw; en.QaNoWindow = true; en.LastPollMs = delegate { return poll[0]; };
        en.IndexHtml = "<template id=\"report\">{{eventRowsHtml}}</template>";
        en.Info = hw.ReadStatic(true);
        en.Tick();
        Eq(true, en.Command("start-anyway", null)["ok"], "start anyway at 76%");
        Eq(false, en.Command("start-anyway", null)["ok"], "a second press is refused (a test is running)");
        Eq(1, Count(en, "unplugged"), "Unplugged once"); Eq(1, Count(en, "manual_start"), "Manual start once"); Eq(1, Count(en, "start"), "Test started once");
        Eq("unplugged,manual_start,start", string.Join(",", en.S.Events.ConvertAll(r => r.Type).ToArray()), "in the order they happened");

        // the rest of a test: charger, saver, pause / resume, sleep / wake, alarm, low / critical levels
        Step(hw, poll, en, 61000);
        hw.Ac = true; Step(hw, poll, en, 1000); hw.Ac = false; Step(hw, poll, en, 1000);
        hw.Saver = true; Step(hw, poll, en, 1000); hw.Saver = false; Step(hw, poll, en, 1000);
        en.Command("pause", null); Step(hw, poll, en, 1000); en.Command("resume", null); Step(hw, poll, en, 1000);
        en.OnSuspend(hw.T); en.OnSuspend(hw.T); hw.T += 60000; en.OnResume(hw.T); en.OnResume(hw.T); Step(hw, poll, en, 6000); Step(hw, poll, en, 1000);
        hw.Pct = 15; Step(hw, poll, en, 61000); hw.Pct = 10; Step(hw, poll, en, 10000); hw.Pct = 5; Step(hw, poll, en, 10000);
        en.Command("stop", null);
        foreach (string t in new string[] { "charger_in", "charger_out", "saver_on", "saver_off", "pause", "resume", "sleep", "wake", "alarm", "low_battery", "critical_battery", "stop" })
            Eq(1, Count(en, t), t + " once");

        HashSet<int> ids = new HashSet<int>(); bool inOrder = true; long lastMs = 0;
        for (int i = 0; i < en.S.Events.Count; i++)
        {
            EventRow r = en.S.Events[i];
            ids.Add(r.Seq);
            if (r.Seq != i + 1 || r.Ms < lastMs) inOrder = false;
            lastMs = r.Ms;
        }
        Eq(en.S.Events.Count, ids.Count, "every event has its own id");
        Ok(inOrder, "ids 1, 2, 3… in time order");
        Eq(en.S.Events.Count, en.S.EventSeq, "the session's last id = the event count");

        // the CSV has one row per event (event rows carry the event's name), the report one row per event (first 25)
        string csv = File.ReadAllText(Path.Combine(Path.Combine(en.SessionsDir, en.S.Id), "samples.csv"));
        int csvEvents = 0;
        foreach (string line in csv.Split('\n'))
        {
            List<string> c = Engine.ParseCsvLine(line.TrimEnd('\r'));
            if (c.Count > 2 && c[2] != "reading" && c[2] != "event" && c[2] != "gap" && c[2] != "") csvEvents++;
        }
        Eq(en.S.Events.Count, csvEvents, "CSV event rows = events");
        string rep = Report.Html(en);
        Eq(1, Occurrences(rep, "Manual start at 76% (below 96%)"), "report: Manual start once");
        Eq(1, Occurrences(rep, ">Test started<"), "report: Test started once");
        Eq(1, Occurrences(rep, ">Unplugged<"), "report: Unplugged once");

        // ids survive a restart of the logger (recovery reads session.json)
        Dictionary<string, object> d = Engine.EventDict(en.S.Events[1]);
        Eq(2, d["id"], "events[].id in /api/state");
    }

    // "Execute Laptap Diagnostics": POST /api/diagnostics starts the fixed command (the process start is mocked here).
    static void Diagnostics()
    {
        Section("Laptap Diagnostics button");
        Ok(Server.IsCommand("diagnostics"), "POST /api/diagnostics is a command (token checked like the others)");
        System.Diagnostics.ProcessStartInfo seen = null;
        Func<string, System.Diagnostics.ProcessStartInfo, bool> orig = Program.StartProcess;
        try
        {
            Program.StartProcess = delegate(string what, System.Diagnostics.ProcessStartInfo p) { seen = p; return true; };
            Eq(null, Program.StartDiagnostics(), "started");
            Ok(seen != null && seen.FileName.EndsWith("powershell.exe", StringComparison.OrdinalIgnoreCase), "Windows PowerShell: " + (seen != null ? seen.FileName : ""));
            Eq("-NoProfile -ExecutionPolicy Bypass -Command \"irm https://test.laptap.com.ph | iex\"", seen.Arguments, "the fixed command");
            Ok(seen.UseShellExecute && string.IsNullOrEmpty(seen.Verb), "its own visible window, not elevated (no runas)");
            Program.StartProcess = delegate(string what, System.Diagnostics.ProcessStartInfo p) { throw new System.ComponentModel.Win32Exception(2); };
            string err = Program.StartDiagnostics();
            Ok(err != null && err.StartsWith("Couldn't open Laptap Diagnostics: "), "a failed start says so: " + err);
        }
        finally { Program.StartProcess = orig; }

        CritHw hw = new CritHw(); long[] poll = { hw.T };
        Engine idle = new Engine(); idle.Hw = hw; idle.QaNoWindow = true; idle.Info = hw.ReadStatic(true);
        int runs = 0; idle.LaunchDiagnostics = delegate { runs++; return null; };
        Eq(true, idle.Command("diagnostics", null)["ok"], "works with no test");
        Engine en = Running(hw, poll);
        en.LaunchDiagnostics = delegate { runs++; return null; };
        Eq(true, en.Command("diagnostics", null)["ok"], "works during a test");
        Eq(2, runs, "started once per press");
        Eq(1, Count(en, "diagnostics"), "logged once");
        Eq("Laptap Diagnostics opened", en.S.Events[en.S.Events.Count - 1].Label, "event wording");
        Eq("running", en.S.Status, "the test keeps running");
        en.LaunchDiagnostics = delegate { return "Couldn't open Laptap Diagnostics: not found"; };
        Dictionary<string, object> r = en.Command("diagnostics", null);
        Ok(r["ok"].Equals(false) && (string)r["error"] == "Couldn't open Laptap Diagnostics: not found", "the error goes back to the page");
        Eq(1, Count(en, "diagnostics"), "a failed start isn't logged as opened");
        en.Command("stop", null);
    }

    static int Occurrences(string s, string w) { int n = 0, i = 0; while ((i = s.IndexOf(w, i, StringComparison.Ordinal)) >= 0) { n++; i += w.Length; } return n; }
}
