// tests/PowerDetailTests.cs
// C# tests for the per-battery readings (serial, current, temperature, status), the quick time-to-alarm estimate,
// and the power events (charger while paused, low / critical levels, power plan, display).
using System;
using System.Collections.Generic;
using System.IO;

class PlanHw : FakeHw
{
    public string Plan = "Balanced";
    public override string ReadPlanName() { return Plan; }
    public override StaticInfo ReadStatic(bool fullReport) { StaticInfo si = base.ReadStatic(fullReport); si.LowPct = 10; si.CriticalPct = 5; return si; }
}

static class PowerDetailTests
{
    static Action<bool, string> Ok;
    static Action<object, object, string> Eq;
    static Action<string> Section;

    public static void Run(Action<bool, string> ok, Action<object, object, string> eq, Action<string> section, string fixtures)
    {
        Ok = ok; Eq = eq; Section = section;
        string tmp = Path.Combine(Path.GetTempPath(), "laptap-bl-pd-" + Guid.NewGuid().ToString("N"));
        string oldBase = Engine.BaseDir;
        try
        {
            Engine.BaseDir = Path.Combine(tmp, "data"); Directory.CreateDirectory(Engine.BaseDir);
            Report.QaOutDir = Path.Combine(tmp, "desk"); Directory.CreateDirectory(Report.QaOutDir);
            Readings(fixtures);
            Eta();
            Events();
        }
        finally { Engine.BaseDir = oldBase; Report.QaOutDir = null; try { Directory.Delete(tmp, true); } catch { } }
    }

    static void Readings(string fx)
    {
        Section("battery readings");
        List<BatteryInfo> one = Battery.ParseReport(File.ReadAllText(Path.Combine(fx, "report-1battery.xml")));
        Eq("0001", one[0].Serial, "serial from the battery report, as Windows reports it");
        Eq(1000.0, Battery.CurrentMa(12000, 12000), "12 W at 12 V = 1000 mA");
        Eq(null, Battery.CurrentMa(12000, null), "no voltage → no current (n/a)");
        Eq(null, Battery.CurrentMa(null, 11800), "no rate → no current");
        Eq(32.0, Battery.TempC(3051), "3051 tenths of a kelvin = 32.0 °C");
        Eq(null, Battery.TempC(0), "0 = not reported");
        Eq(null, Battery.TempC(5000), "out of range = not reported");
        Eq("charging", Battery.Status("charging", true, 50), "charging");
        Eq("discharging", Battery.Status("discharging", false, 50), "discharging");
        Eq("full", Battery.Status("idle", true, 99), "idle on AC at 99% = full");
        Eq("idle", Battery.Status("idle", true, 80), "idle on AC at 80% = idle (charge limit)");
        Eq("idle", Battery.Status("idle", false, null), "unknown % = idle, never a guess");
        Eq(6, Battery.ParseDcIndex("Current DC Power Setting Index: 0x00000006"), "low level from powercfg");
        Eq(null, Battery.ParseDcIndex(""), "no output → null");
        Eq("0", PowerNotify.SettingValue(PowerNotify.ConsoleDisplay, new byte[] { 0, 0, 0, 0 }), "display off");
        Guid g = Guid.NewGuid();
        Eq(g.ToString(), PowerNotify.SettingValue(PowerNotify.ActiveScheme, g.ToByteArray()), "active plan GUID");

        StaticInfo si = new StaticInfo();
        BatteryInfo b = new BatteryInfo(); b.Id = "BAT0"; b.FullMwh = 40000; b.DesignMwh = 50000; b.Serial = "SN1"; si.Batteries.Add(b);
        Sample live = new Sample(); live.Ac = false;
        BatLive l = new BatLive(); l.Id = "BAT0"; l.Mwh = 20000; l.RateMw = 10000; l.Mv = 11000; l.State = "discharging"; live.Per.Add(l);
        Dictionary<string, object> x = (Dictionary<string, object>)Engine.BatteryList(si, null, live)[0];
        Eq("SN1", x["serial"], "batteries[].serial");
        Eq(50.0, x["pct"], "batteries[].pct from its own mWh / full");
        Eq(909.0, x["currentMa"], "batteries[].currentMa = rate ÷ voltage");
        Eq(null, x["tempC"], "no temperature reported → null (page shows n/a)");
        Eq("discharging", x["status"], "batteries[].status");
        string h = Engine.CsvHeaderFor(new List<string> { "BAT0" });
        Ok(h.Contains("b1_ma_calc") && h.Contains("b1_temp_c"), "CSV has per-battery current and temperature");
    }

    static Sample S(double e, long ms, double mwh, double? rate)
    {
        Sample s = new Sample(); s.ElapsedS = e; s.Ms = ms; s.Mwh = mwh; s.FullMwh = 50000; s.Pct = Math.Round(mwh / 500); s.RateMw = rate; return s;
    }

    static void Eta()
    {
        Section("time to alarm");
        long t0 = 1795654800000;
        // first reading only: Windows' rate seeds a first estimate (40 000 → alarm 7 500 at 13 W = 2:30)
        double?[] e = Rules.EtaSmart(new List<Sample> { S(0, t0, 40000, 13000) }, 15);
        Ok(e != null && e[1] == 0, "a first estimate from the first reading");
        Eq(9000.0, e[0], "first estimate from Windows' rate");
        // 60 s steps at 12 W measured (200 mWh/min): stable after 5 counted minutes
        List<Sample> l = new List<Sample>();
        for (int i = 0; i <= 2; i++) l.Add(S(i * 60, t0 + i * 60000L, 40000 - i * 200, 20000));
        e = Rules.EtaSmart(l, 15);
        Eq(0.0, e[1], "2 minutes in: still a first estimate");
        Eq(Rules.JsRound((39600 - 7500) / 12000.0 * 3600), e[0], "measured drain replaces Windows' rate after 90 s");
        for (int i = 3; i <= 6; i++) l.Add(S(i * 60, t0 + i * 60000L, 40000 - i * 200, 20000));
        Eq(1.0, Rules.EtaSmart(l, 15)[1], "stable after 5 counted minutes");
        // a charge pause (energy went up) and a sleep (wall time far past counted time) are skipped, not restarted
        l.Add(S(420, t0 + 420000L, 39000, 20000));                 // charged a little while paused
        l.Add(S(480, t0 + 480000L + 3600000L, 38800, 20000));      // slept an hour between these two
        l.Add(S(540, t0 + 540000L + 3600000L, 38600, 20000));
        e = Rules.EtaSmart(l, 15);
        Eq(1.0, e[1], "still stable after a pause and a sleep");
        Eq(Rules.JsRound((38600 - 7500) / 12000.0 * 3600), e[0], "the drain rate is unchanged by them");
        Eq(null, Rules.EtaSmart(new List<Sample>(), 15), "no readings → Measuring");
    }

    static void Events()
    {
        Section("power events");
        PlanHw hw = new PlanHw(); long[] poll = { hw.T };
        Engine en = new Engine(); en.Hw = hw; en.QaNoWindow = true; en.LastPollMs = delegate { return poll[0]; };
        en.IndexHtml = "<template id=\"report\">{{reason}}</template>";
        en.Info = hw.ReadStatic(true); en.Info.LowPct = 10; en.Info.CriticalPct = 5;
        en.Tick(); hw.Ac = false;
        for (int i = 0; i < 6 && (en.S == null || en.S.Status != "running"); i++) { hw.T += 1000; poll[0] = hw.T; en.Tick(); }
        Ok(en.S != null && en.S.Status == "running", "test running");
        Func<string, int> count = delegate(string type) { int n = 0; foreach (EventRow r in en.S.Events) if (r.Type == type) n++; return n; };

        en.OnPowerSetting("plan", "a"); en.OnPowerSetting("display", "1");
        Eq(0, count("plan") + count("display_on"), "the first notice is the current state, not a change");
        hw.Plan = "Power saver"; en.OnPowerSetting("plan", "b");
        Eq(1, count("plan"), "a plan change is logged");
        Ok(en.S.Events[en.S.Events.Count - 1].Note == "Power plan: Power saver", "with the plan's name");
        en.OnPowerSetting("display", "2"); en.OnPowerSetting("display", "0"); en.OnPowerSetting("display", "1");
        Eq(1, count("display_off"), "display off logged (dimmed is not)"); Eq(1, count("display_on"), "display on logged");

        hw.Pct = 10; hw.T += 1000; poll[0] = hw.T; en.Tick(); hw.T += 1000; poll[0] = hw.T; en.Tick();
        Eq(1, count("low_battery"), "low level logged once");
        hw.Pct = 5; hw.T += 1000; poll[0] = hw.T; en.Tick();
        Eq(1, count("critical_battery"), "critical level logged once");

        en.Command("pause", null);
        hw.Ac = true; hw.T += 1000; poll[0] = hw.T; en.Tick();
        Eq(1, count("ac_in"), "charger in during a manual pause is logged");
        hw.Ac = false; hw.T += 1000; poll[0] = hw.T; en.Tick();
        Eq(1, count("ac_out"), "charger out during a manual pause is logged");
        en.Command("stop", null);
    }
}
