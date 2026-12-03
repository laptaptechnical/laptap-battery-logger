// src/Battery.cs
// Windows battery data without admin:
//  - static: powercfg /batteryreport /xml (design/full/cycles per battery), WMI unit + serial, brightness, plan, saver;
//  - live: GetSystemPowerStatus every second, WMI root\wmi:BatteryStatus for a full sample.
// Never root\wmi:BatteryStaticData (fails without admin) or Win32_Battery capacities (empty).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Management;
using System.Text.RegularExpressions;
using System.Xml;

public class BatteryInfo
{
    public string Id, Manufacturer, Chemistry, Serial;   // Serial: powercfg SerialNumber, exactly as Windows reports it
    public double? DesignMwh, FullMwh, Cycles;
    public bool Relative;
}

public class StaticInfo
{
    public string Manufacturer = "", Model = "", Serial = "", SerialSource = "BIOS";
    public List<BatteryInfo> Batteries = new List<BatteryInfo>();
    public bool ReportOk;
    public double? Brightness;
    public string PowerPlan = "n/a", Windows = "";
    public bool Saver;
    public int CriticalPct = 5;
    public int? LowPct;   // the plan's "low battery" level (powercfg BATLEVELLOW, DC); null = not read
    public int? CriticalAction;   // the plan's critical battery action on battery (BATACTIONCRIT, DC): 0 nothing, 1 sleep, 2 hibernate, 3 shut down

    public double? TotalFull()
    {
        double s = 0; if (Batteries.Count == 0) return null;
        foreach (BatteryInfo b in Batteries) { if (!b.FullMwh.HasValue || b.Relative) return null; s += b.FullMwh.Value; }
        return s;
    }
    public double? TotalDesign()
    {
        double s = 0; if (Batteries.Count == 0) return null;
        foreach (BatteryInfo b in Batteries) { if (!b.DesignMwh.HasValue || b.Relative) return null; s += b.DesignMwh.Value; }
        return s;
    }
}

// v16 §5: one battery's live reading, keyed by its WMI InstanceName.
public class BatLive
{
    public string Id, State = "idle";   // charging | discharging | idle
    public double? Mwh, RateMw, Mv, TempC;   // TempC: root\wmi BatteryTemperature when Windows has it, else null
}

public class Sample
{
    public long Ms;
    public long Rev;
    public double ElapsedS;
    public string Event = "reading";
    public double? Pct, Mwh, FullMwh, RateMw, Mv;
    public string RateSrc = "";
    public bool Ac, Charging, Saver;
    public double?[] B = new double?[0];
    public List<BatLive> Per = new List<BatLive>();   // v16: per battery, by InstanceName
    public string Note = "";
}

public static class Battery
{
    // ---------- static read ----------

    // Parses powercfg's battery report XML (namespace http://schemas.microsoft.com/battery/2012).
    public static List<BatteryInfo> ParseReport(string xml)
    {
        List<BatteryInfo> list = new List<BatteryInfo>();
        XmlDocument doc = new XmlDocument();
        doc.XmlResolver = null;
        doc.LoadXml(xml);
        XmlNamespaceManager ns = new XmlNamespaceManager(doc.NameTable);
        string uri = doc.DocumentElement != null ? doc.DocumentElement.NamespaceURI : "";
        ns.AddNamespace("b", uri);
        string pfx = uri.Length > 0 ? "b:" : "";
        XmlNodeList nodes = doc.SelectNodes("/" + pfx + "BatteryReport/" + pfx + "Batteries/" + pfx + "Battery", ns);
        foreach (XmlNode n in nodes)
        {
            BatteryInfo b = new BatteryInfo();
            b.Id = Text(n, pfx + "Id", ns);
            b.Manufacturer = Text(n, pfx + "Manufacturer", ns);
            b.Chemistry = Text(n, pfx + "Chemistry", ns);
            b.Serial = Text(n, pfx + "SerialNumber", ns);
            b.DesignMwh = NumOrNull(Text(n, pfx + "DesignCapacity", ns));
            b.FullMwh = NumOrNull(Text(n, pfx + "FullChargeCapacity", ns));
            double? cyc = NumOrNull(Text(n, pfx + "CycleCount", ns));
            b.Cycles = cyc.HasValue && cyc.Value > 0 ? cyc : null;     // 0 or missing = not reported
            b.Relative = Text(n, pfx + "RelativeCapacity", ns) == "1"
                || (b.DesignMwh.HasValue && b.DesignMwh.Value <= 100) || (b.FullMwh.HasValue && b.FullMwh.Value <= 100);
            if (b.DesignMwh.HasValue && b.DesignMwh.Value <= 0) b.DesignMwh = null;
            if (b.FullMwh.HasValue && b.FullMwh.Value <= 0) b.FullMwh = null;
            list.Add(b);
        }
        return list;
    }

    static string Text(XmlNode n, string path, XmlNamespaceManager ns)
    {
        XmlNode c = n.SelectSingleNode(path, ns);
        return c == null ? "" : c.InnerText.Trim();
    }
    public static double? NumOrNull(string s)
    {
        double d;
        if (string.IsNullOrEmpty(s) || !double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out d)) return null;
        return d;
    }

    // Runs a console tool with no window and returns stdout ("" on failure or timeout).
    public static string RunHidden(string exe, string args, int timeoutMs)
    {
        try
        {
            ProcessStartInfo psi = new ProcessStartInfo(exe, args);
            psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.WindowStyle = ProcessWindowStyle.Hidden;
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            using (Process p = Process.Start(psi))
            {
                System.Threading.Tasks.Task<string> read = p.StandardOutput.ReadToEndAsync();
                p.StandardError.ReadToEndAsync();
                if (!p.WaitForExit(timeoutMs)) { try { p.Kill(); } catch { } return ""; }
                return read.Wait(2000) ? read.Result : "";
            }
        }
        catch { return ""; }
    }

    static string Powercfg() { return Path.Combine(Environment.SystemDirectory, "powercfg.exe"); }

    public static List<BatteryInfo> ReadReport(out bool ok)
    {
        ok = false;
        string f = Path.Combine(Path.GetTempPath(), "laptap-battery-" + Guid.NewGuid().ToString("N") + ".xml");
        try
        {
            RunHidden(Powercfg(), "/batteryreport /xml /output \"" + f + "\" /duration 1", 15000);
            if (!File.Exists(f)) return new List<BatteryInfo>();
            List<BatteryInfo> l = ParseReport(File.ReadAllText(f));
            ok = l.Count > 0;
            return l;
        }
        catch { return new List<BatteryInfo>(); }
        finally { try { if (File.Exists(f)) File.Delete(f); } catch { } }
    }

    static ManagementObjectCollection Query(string scope, string wql)
    {
        ManagementObjectSearcher s = new ManagementObjectSearcher(new ManagementScope(scope), new ObjectQuery(wql));
        return s.Get();
    }

    static string Str(object o) { return o == null ? "" : o.ToString().Trim(); }

    public static StaticInfo ReadStatic(bool fullReport)
    {
        StaticInfo si = new StaticInfo();
        try
        {
            using (ManagementObjectCollection c = Query(@"root\cimv2", "SELECT Manufacturer, Model FROM Win32_ComputerSystem"))
                foreach (ManagementObject o in c) using (o) { si.Manufacturer = Str(o["Manufacturer"]); si.Model = Str(o["Model"]); }
            if (si.Manufacturer.ToUpperInvariant().Contains("LENOVO"))
                using (ManagementObjectCollection c = Query(@"root\cimv2", "SELECT Version FROM Win32_ComputerSystemProduct"))
                    foreach (ManagementObject o in c) using (o) { string v = Str(o["Version"]); if (v.Length > 0 && !Rules.IsPlaceholderSerial(v)) si.Model = v; }
            using (ManagementObjectCollection c = Query(@"root\cimv2", "SELECT SerialNumber FROM Win32_BIOS"))
                foreach (ManagementObject o in c) using (o) si.Serial = Str(o["SerialNumber"]);
        }
        catch { }
        if (Rules.IsPlaceholderSerial(si.Serial)) { si.Serial = Environment.MachineName; si.SerialSource = "computer name"; }

        bool ok = false;
        List<BatteryInfo> report = fullReport ? ReadReport(out ok) : new List<BatteryInfo>();
        si.ReportOk = ok;
        // v16 §5 (I7): the WMI batteries are the list, joined by InstanceName; the powercfg rows fill design, maker,
        // chemistry and cycles by index only when the counts agree.
        List<KeyValuePair<string, double?>> full = new List<KeyValuePair<string, double?>>();
        Dictionary<string, double?> cycles = new Dictionary<string, double?>();
        try
        {
            using (ManagementObjectCollection c = Query(@"root\wmi", "SELECT InstanceName, FullChargedCapacity FROM BatteryFullChargedCapacity"))
                foreach (ManagementObject o in c) using (o) full.Add(new KeyValuePair<string, double?>(Str(o["InstanceName"]), NumOrNull(Str(o["FullChargedCapacity"]))));
        }
        catch { }
        try
        {
            using (ManagementObjectCollection c = Query(@"root\wmi", "SELECT InstanceName, CycleCount FROM BatteryCycleCount"))
                foreach (ManagementObject o in c) using (o) cycles[Str(o["InstanceName"])] = NumOrNull(Str(o["CycleCount"]));
        }
        catch { }
        si.Batteries = JoinStatic(full, cycles, report);
        si.Brightness = ReadBrightness();
        si.PowerPlan = ReadPlan();
        si.CriticalPct = ReadCriticalPct();
        si.LowPct = ParseDcIndex(RunHidden(Powercfg(), "/q SCHEME_CURRENT SUB_BATTERY BATLEVELLOW", 5000));
        si.CriticalAction = ParseDcIndex(RunHidden(Powercfg(), "/q SCHEME_CURRENT SUB_BATTERY BATACTIONCRIT", 5000));
        si.Windows = WindowsVersion();
        Native.SYSTEM_POWER_STATUS ps;
        if (Native.GetSystemPowerStatus(out ps)) si.Saver = (ps.SystemStatusFlag & 1) == 1;
        return si;
    }

    // v16 §5 (I7): pure join, tested with shuffled WMI order. full = WMI FullChargedCapacity rows (InstanceName, mWh) in
    // WMI order; cycles = BatteryCycleCount by InstanceName; report = powercfg rows. With no WMI rows, the powercfg rows as
    // they are (v15 behaviour). The WMI list is sorted by InstanceName, so "Battery 1" is stable whatever WMI returns.
    public static List<BatteryInfo> JoinStatic(List<KeyValuePair<string, double?>> full, Dictionary<string, double?> cycles, List<BatteryInfo> report)
    {
        if (full == null || full.Count == 0) return report ?? new List<BatteryInfo>();
        List<KeyValuePair<string, double?>> sorted = new List<KeyValuePair<string, double?>>(full);
        sorted.Sort(delegate(KeyValuePair<string, double?> a, KeyValuePair<string, double?> b) { return string.CompareOrdinal(a.Key, b.Key); });
        bool byIndex = report != null && report.Count == sorted.Count;
        List<BatteryInfo> l = new List<BatteryInfo>();
        for (int i = 0; i < sorted.Count; i++)
        {
            BatteryInfo b = new BatteryInfo();
            b.Id = sorted[i].Key;
            b.FullMwh = sorted[i].Value.HasValue && sorted[i].Value.Value > 0 ? sorted[i].Value : null;
            BatteryInfo r = byIndex ? report[i] : null;
            if (r != null)
            {
                b.Manufacturer = r.Manufacturer; b.Chemistry = r.Chemistry; b.Serial = r.Serial; b.DesignMwh = r.DesignMwh; b.Cycles = r.Cycles;
                if (!b.FullMwh.HasValue) b.FullMwh = r.FullMwh;
            }
            double? cy;
            if (cycles != null && cycles.TryGetValue(b.Id, out cy) && cy.HasValue && cy.Value > 0) b.Cycles = cy;
            b.Relative = (b.DesignMwh.HasValue && b.DesignMwh.Value <= 100) || (b.FullMwh.HasValue && b.FullMwh.Value <= 100) || (r != null && r.Relative);
            l.Add(b);
        }
        return l;
    }

    // v16 §5: one WMI BatteryStatus row → a battery's live reading.
    public static BatLive LiveRow(string id, double? rem, bool charging, bool discharging, double? chargeRate, double? dischargeRate, double? mv)
    {
        BatLive b = new BatLive();
        b.Id = id; b.Mwh = rem;
        b.State = discharging ? "discharging" : charging ? "charging" : "idle";
        double? r = discharging ? dischargeRate : charging ? chargeRate : null;
        b.RateMw = r.HasValue && r.Value > 0 && r.Value <= 300000 ? r : null;
        b.Mv = mv.HasValue && mv.Value > 0 ? mv : null;
        return b;
    }

    // Current from Windows' own rate and voltage: mW / mV = A. BatteryStatus has no current field, so it is always
    // calculated (the page and report say so). Null when either is missing.
    public static double? CurrentMa(double? rateMw, double? mv)
    {
        if (!rateMw.HasValue || !mv.HasValue || mv.Value <= 0) return null;
        return Math.Round(rateMw.Value / mv.Value * 1000);
    }

    // BatteryTemperature.Temperature is tenths of a kelvin. 0, missing or outside -20..90 °C = not reported.
    public static double? TempC(double? raw)
    {
        if (!raw.HasValue || raw.Value <= 0) return null;
        double c = Math.Round(raw.Value - 2731.5, MidpointRounding.AwayFromZero) / 10;   // tenths, so .x5 never wobbles
        return c >= -20 && c <= 90 ? c : (double?)null;
    }

    // charging | discharging | full | idle. "full" only on AC, not charging, and at 95%+ of its own full charge.
    public static string Status(string state, bool ac, double? pct)
    {
        if (state == "charging" || state == "discharging") return state;
        return ac && pct.HasValue && pct.Value >= 95 ? "full" : "idle";
    }

    // Most laptops don't publish BatteryTemperature: the first empty or failed read stops asking (no repeated WMI cost).
    static bool tempGone;
    static ManagementObjectSearcher tempSearcher;
    static Dictionary<string, double?> ReadTemps()
    {
        Dictionary<string, double?> d = new Dictionary<string, double?>();
        if (tempGone) return d;
        try
        {
            if (tempSearcher == null) tempSearcher = new ManagementObjectSearcher(new ManagementScope(@"root\wmi"), new ObjectQuery("SELECT InstanceName, Temperature FROM BatteryTemperature"));
            using (ManagementObjectCollection c = tempSearcher.Get())
                foreach (ManagementObject o in c) using (o) { double? t = TempC(NumOrNull(Str(o["Temperature"]))); if (t.HasValue) d[Str(o["InstanceName"])] = t; }
        }
        catch { }
        if (d.Count == 0) tempGone = true;
        return d;
    }

    // Re-read only full capacity (M7: the gauge may re-learn during a run).
    public static Dictionary<string, double?> ReadFullByInstance()
    {
        Dictionary<string, double?> d = new Dictionary<string, double?>();
        try
        {
            using (ManagementObjectCollection c = Query(@"root\wmi", "SELECT InstanceName, FullChargedCapacity FROM BatteryFullChargedCapacity"))
                foreach (ManagementObject o in c) using (o) d[Str(o["InstanceName"])] = NumOrNull(Str(o["FullChargedCapacity"]));
        }
        catch { }
        return d;
    }

    public static double? ReadBrightness()
    {
        try
        {
            using (ManagementObjectCollection c = Query(@"root\wmi", "SELECT CurrentBrightness FROM WmiMonitorBrightness"))
                foreach (ManagementObject o in c) using (o) return NumOrNull(Str(o["CurrentBrightness"]));
        }
        catch { }
        return null;
    }

    static readonly Regex PlanName = new Regex(@"\(([^)]*)\)\s*\*?\s*$");
    public static string ParsePlan(string s)
    {
        Match m = PlanName.Match((s ?? "").Trim());
        return m.Success ? m.Groups[1].Value.Trim() : "n/a";
    }
    static string ReadPlan() { return ParsePlan(RunHidden(Powercfg(), "/getactivescheme", 5000)); }

    static readonly Regex DcIndex = new Regex(@"DC Power Setting Index:\s*0x([0-9a-fA-F]+)");
    public static int ParseCritical(string s)
    {
        Match m = DcIndex.Match(s ?? "");
        if (!m.Success) return 5;
        int v = Convert.ToInt32(m.Groups[1].Value, 16);
        return v >= 0 && v <= 100 ? v : 5;
    }
    // "hibernates" / "sleeps" / "shuts down" / "does nothing"; null = not read (shown as "acts").
    public static string CriticalActionWord(int? a)
    {
        if (!a.HasValue) return null;
        switch (a.Value) { case 0: return "does nothing"; case 1: return "sleeps"; case 2: return "hibernates"; case 3: return "shuts down"; default: return null; }
    }
    // "Windows hibernates at 5%" (or "Windows acts at 5%" when the action was not read).
    public static string CriticalLine(int critPct, int? action)
    {
        return "Windows " + (CriticalActionWord(action) ?? "acts") + " at " + critPct + "%";
    }

    public static int? ParseDcIndex(string s)
    {
        Match m = DcIndex.Match(s ?? "");
        if (!m.Success) return null;
        int v = Convert.ToInt32(m.Groups[1].Value, 16);
        return v >= 0 && v <= 100 ? v : (int?)null;
    }
    public static string ReadPlanName() { return ReadPlan(); }   // run once per plan change, never polled
    static int ReadCriticalPct() { return ParseCritical(RunHidden(Powercfg(), "/q SCHEME_CURRENT SUB_BATTERY BATLEVELCRIT", 5000)); }

    public static string WindowsVersion()
    {
        try
        {
            using (Microsoft.Win32.RegistryKey k = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows NT\CurrentVersion"))
            {
                if (k != null)
                {
                    string build = Str(k.GetValue("CurrentBuildNumber"));
                    string disp = Str(k.GetValue("DisplayVersion"));
                    int b; int.TryParse(build, out b);
                    string name = b >= 22000 ? "Windows 11" : "Windows 10";
                    return name + (disp.Length > 0 ? " " + disp : "") + " (build " + build + ")";
                }
            }
        }
        catch { }
        return Environment.OSVersion.VersionString;
    }

    // ---------- live ----------

    public static bool PowerStatus(out bool ac, out double? pct, out bool saver, out bool present, out bool critical)
    {
        Native.SYSTEM_POWER_STATUS ps;
        ac = false; pct = null; saver = false; present = true; critical = false;
        if (!Native.GetSystemPowerStatus(out ps)) return false;
        ac = ps.ACLineStatus == 1;
        pct = ps.BatteryLifePercent == 255 ? (double?)null : ps.BatteryLifePercent;
        saver = (ps.SystemStatusFlag & 1) == 1;
        present = ps.BatteryFlag != 128;
        critical = ps.BatteryFlag != 255 && (ps.BatteryFlag & 4) != 0;
        return true;
    }

    static ManagementObjectSearcher statusSearcher;

    // One full sample: WMI BatteryStatus (all batteries) + the latest syscall values. Sanity bounds applied.
    public static Sample ReadLive(double? fullMwh)
    {
        Sample s = new Sample();
        s.Ms = Rules.NowMs();
        bool ac, saver, present, crit; double? pct;
        PowerStatus(out ac, out pct, out saver, out present, out crit);
        s.Ac = ac; s.Pct = pct; s.Saver = saver;
        List<double?> per = new List<double?>();
        double total = 0, rate = 0, mv = 0; bool anyMwh = false, anyRate = false, charging = false, discharging = false; int mvN = 0;
        try
        {
            if (statusSearcher == null)
                statusSearcher = new ManagementObjectSearcher(new ManagementScope(@"root\wmi"),
                    new ObjectQuery("SELECT InstanceName, RemainingCapacity, ChargeRate, DischargeRate, Voltage, PowerOnline, Charging, Discharging FROM BatteryStatus"));
            using (ManagementObjectCollection c = statusSearcher.Get())
            {
                foreach (ManagementObject o in c)
                {
                    using (o)
                    {
                        double? rem = NumOrNull(Str(o["RemainingCapacity"]));
                        per.Add(rem);
                        s.Per.Add(LiveRow(Str(o["InstanceName"]), rem, Str(o["Charging"]) == "True", Str(o["Discharging"]) == "True",
                            NumOrNull(Str(o["ChargeRate"])), NumOrNull(Str(o["DischargeRate"])), NumOrNull(Str(o["Voltage"]))));
                        if (rem.HasValue) { total += rem.Value; anyMwh = true; }
                        bool ch = Str(o["Charging"]) == "True", dis = Str(o["Discharging"]) == "True";
                        charging |= ch; discharging |= dis;
                        double? r = NumOrNull(Str(dis ? o["DischargeRate"] : (ch ? o["ChargeRate"] : null)));
                        if (r.HasValue && r.Value > 0) { rate += r.Value; anyRate = true; }
                        double? v = NumOrNull(Str(o["Voltage"]));
                        if (v.HasValue && v.Value > 0) { mv += v.Value; mvN++; }
                    }
                }
            }
        }
        catch { }
        s.B = per.ToArray();
        Dictionary<string, double?> temps = ReadTemps();
        foreach (BatLive b in s.Per) { double? t; if (temps.TryGetValue(b.Id, out t)) b.TempC = t; }
        s.Per.Sort(delegate(BatLive a, BatLive b) { return string.CompareOrdinal(a.Id, b.Id); });
        s.Charging = charging;
        double? m = anyMwh ? total : (double?)null, rt = anyRate ? rate : (double?)null, p = s.Pct;
        Rules.ValidSample(ref rt, ref m, ref p, fullMwh);
        s.Mwh = m; s.RateMw = rt; s.Pct = p; s.FullMwh = fullMwh;
        s.RateSrc = rt.HasValue ? "wmi" : "";
        s.Mv = mvN > 0 ? mv / mvN : (double?)null;
        return s;
    }
}
