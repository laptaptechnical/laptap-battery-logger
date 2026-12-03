// src/Window.cs
// the exe's own window. WinForms + Microsoft's WebView2 control (the Evergreen runtime Windows already has; not
// Electron, not a bundled Chromium). Its own taskbar button with the Laptap icon, titled "Battery Logger", visible for as
// long as the app runs. Pattern from the owner's laptap-product-photos launcher (Host.cs).
// The SDK DLLs (Microsoft.Web.WebView2.*, WebView2Loader; Microsoft, BSD-style licence in vendor\webview2\LICENSE.txt)
// are embedded resources, extracted once to %LOCALAPPDATA%\LaptapBatteryLogger\webview2\<sdk>\, so the app stays ONE exe.
// No WebView2 runtime, a failed extraction or a failed start → the v15 Edge --app window (Program.OpenEdgeWindow).
// Only AppWindow mentions WebView2 types: WebHost.Install() hooks AssemblyResolve first, so nothing loads them earlier.
// C# 5 only.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Management;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

// ---------- pure rules (tested in WindowTests; no WebView2 types) ----------
public static class WindowRules
{
    // X / Alt+F4 asks; Windows shutting down, Task Manager or our own close never asks (and suspend never closes a
    // window at all: sleep / hibernate only pause the test, v16 §4).
    public static string Title() { return "Laptap Enterprises, Inc. - Battery Logger v" + AppVersion.Version; }   // the window + taskbar text (owner), never the page title
    public static bool AskOnClose(CloseReason r, bool allowClose) { return !allowClose && (r == CloseReason.UserClosing || r == CloseReason.None); }   // None = a plain WM_CLOSE (another tool)

    public static string QuitQuestion(bool testRunning)
    {
        return testRunning ? "A test is running. Quit and save the report so far?" : "Quit Battery Logger?";
    }

    // A leftover browser process of OURS: its command line names one of our profile folders (WebView2 user data, the
    // Edge fallback profile). Never anything else the person has open.
    public static bool IsOurLeftover(string commandLine, IList<string> folders)
    {
        if (string.IsNullOrEmpty(commandLine) || folders == null) return false;
        foreach (string f in folders)
            if (!string.IsNullOrEmpty(f) && commandLine.IndexOf(f.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase) >= 0) return true;
        return false;
    }

    public static string LoaderArch()
    {
        string a = (Environment.GetEnvironmentVariable("PROCESSOR_ARCHITECTURE") ?? "").ToUpperInvariant();
        string w = (Environment.GetEnvironmentVariable("PROCESSOR_ARCHITEW6432") ?? "").ToUpperInvariant();
        if (!Environment.Is64BitProcess) return "x86";
        return a == "ARM64" || w == "ARM64" ? "arm64" : "x64";
    }
}

// ---------- the embedded SDK: extract once, resolve from there ----------
public static class WebHost
{
    public const string SdkVersion = "1.0.4129.50";
    public static string Folder { get { return Path.Combine(Path.Combine(Engine.BaseDir, "webview2"), SdkVersion); } }
    public static string UserData { get { return Path.Combine(Engine.BaseDir, "wv2data"); } }
    static bool installed;

    public static void Install()
    {
        if (installed) return;
        installed = true;
        AppDomain.CurrentDomain.AssemblyResolve += delegate(object s, ResolveEventArgs e)
        {
            string name = new AssemblyName(e.Name).Name;
            if (name != "Microsoft.Web.WebView2.Core" && name != "Microsoft.Web.WebView2.WinForms") return null;
            string p = Path.Combine(Folder, name + ".dll");
            return File.Exists(p) ? Assembly.LoadFrom(p) : null;
        };
    }

    // Writes the DLLs that are missing or differ in size. False = can't (read-only profile, AV) → the Edge window.
    public static bool Extract()
    {
        try
        {
            Directory.CreateDirectory(Folder);
            Copy("wv2/Microsoft.Web.WebView2.Core.dll", "Microsoft.Web.WebView2.Core.dll");
            Copy("wv2/Microsoft.Web.WebView2.WinForms.dll", "Microsoft.Web.WebView2.WinForms.dll");
            Copy("wv2/" + WindowRules.LoaderArch() + "/WebView2Loader.dll", "WebView2Loader.dll");
            return true;
        }
        catch (Exception ex) { Program.LogErrorPublic("WebView2 DLLs not extracted", ex); return false; }
    }

    static void Copy(string res, string file)
    {
        string dest = Path.Combine(Folder, file);
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(res))
        {
            if (s == null) throw new FileNotFoundException("resource " + res);
            if (File.Exists(dest) && new FileInfo(dest).Length == s.Length) return;
            string tmp = dest + ".tmp";
            using (FileStream f = new FileStream(tmp, FileMode.Create, FileAccess.Write)) s.CopyTo(f);
            if (File.Exists(dest)) File.Delete(dest);
            File.Move(tmp, dest);
        }
    }

    // Program talks to the window only through these (no WebView2 types here, so nothing loads the SDK too early).
    public static Action BringUp = delegate { };
    public static Action CloseWindow = delegate { };
    public static Action<string> SessionEnding = delegate { };   // shutdown / sign-out: "query" | "end" (Program sets it)

    // Extracts the DLLs, then starts the window. False at once = use the Edge window (no runtime, no DLLs).
    public static bool TryStartWindow(string url, Func<bool> testRunning, Action requestQuit, Action ready, Action<Exception> failed)
    {
        Install();
        if (!Extract()) return false;
        try { return WindowLauncher.Launch(url, testRunning, requestQuit, ready, failed); }
        catch (Exception ex) { Program.LogErrorPublic("WebView2 window", ex); return false; }
    }

    // Kills any browser process still holding our profile folders (the WebView2 children, the Edge fallback profile).
    public static int KillLeftovers()
    {
        List<string> folders = new List<string> { UserData, Path.Combine(Engine.BaseDir, "edge") };
        int n = 0;
        try
        {
            using (ManagementObjectSearcher q = new ManagementObjectSearcher("SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name='msedgewebview2.exe' OR Name='msedge.exe'"))
            using (ManagementObjectCollection c = q.Get())
            {
                foreach (ManagementObject o in c)
                {
                    using (o)
                    {
                        string cl = o["CommandLine"] as string;
                        if (!WindowRules.IsOurLeftover(cl, folders)) continue;
                        try { using (Process p = Process.GetProcessById(Convert.ToInt32(o["ProcessId"]))) { p.Kill(); n++; } } catch { }
                    }
                }
            }
        }
        catch { }
        return n;
    }
}

// ---------- the window (runs on its own STA thread; the engine keeps the main thread) ----------
public class AppWindow : Form
{
    public static AppWindow Current;
    readonly string url;
    WebView2 wv;
    bool allowClose, asking, closedByApp;
    public Func<bool> TestRunning = delegate { return false; };
    public Action RequestQuit = delegate { };     // queues the "quit" command for the main thread
    public Action<Exception> Failed = delegate { };   // WebView2 couldn't start → the Edge window
    public Action Ready = delegate { };

    internal static bool StartWindow(string url, Func<bool> testRunning, Action requestQuit, Action ready, Action<Exception> failed)
    {
        string ver = null;
        try
        {
            CoreWebView2Environment.SetLoaderDllFolderPath(WebHost.Folder);
            ver = CoreWebView2Environment.GetAvailableBrowserVersionString();
        }
        catch (Exception ex) { Program.LogErrorPublic("WebView2 runtime check", ex); }
        if (string.IsNullOrEmpty(ver)) return false;
        Thread t = new Thread(delegate()
        {
            try
            {
                Application.EnableVisualStyles();
                AppWindow w = new AppWindow(url);
                w.TestRunning = testRunning; w.RequestQuit = requestQuit; w.Ready = ready; w.Failed = failed;
                Current = w;
                WebHost.BringUp = w.BringUp; WebHost.CloseWindow = w.CloseFromApp;
                Application.Run(w);
            }
            catch (Exception ex) { failed(ex); }
            finally { Current = null; WebHost.BringUp = delegate { }; WebHost.CloseWindow = delegate { }; }
        });
        t.SetApartmentState(ApartmentState.STA);
        t.IsBackground = true; t.Name = "window";
        t.Start();
        return true;
    }

    AppWindow(string url)
    {
        this.url = url;
        Text = WindowRules.Title();
        try { Icon = Icon.ExtractAssociatedIcon(Assembly.GetExecutingAssembly().Location); } catch { }
        BackColor = Color.White;
        StartPosition = FormStartPosition.CenterScreen;
        Size = new Size(1280, 800); MinimumSize = new Size(800, 560);
        WindowState = FormWindowState.Maximized;
        wv = new WebView2(); wv.Dock = DockStyle.Fill; wv.DefaultBackgroundColor = Color.White;
        Controls.Add(wv);
        Shown += delegate { Init(); };
        Resize += delegate { try { wv.Visible = WindowState != FormWindowState.Minimized; } catch { } };   // minimised = hidden page (v15.1 rules)
    }

    async void Init()
    {
        try
        {
            CoreWebView2EnvironmentOptions opt = new CoreWebView2EnvironmentOptions("--autoplay-policy=no-user-gesture-required");
            CoreWebView2Environment env = await CoreWebView2Environment.CreateAsync(null, WebHost.UserData, opt);
            await wv.EnsureCoreWebView2Async(env);
            CoreWebView2Settings s = wv.CoreWebView2.Settings;
            s.AreDevToolsEnabled = false; s.IsStatusBarEnabled = false; s.AreDefaultContextMenusEnabled = false;
            s.IsZoomControlEnabled = false; s.AreBrowserAcceleratorKeysEnabled = false;
            wv.CoreWebView2.NewWindowRequested += delegate(object o, CoreWebView2NewWindowRequestedEventArgs a)
            {
                a.Handled = true;   // links leave in the person's own browser, never a second app window
                try { if (a.Uri.StartsWith("http", StringComparison.OrdinalIgnoreCase)) Process.Start(new ProcessStartInfo(a.Uri) { UseShellExecute = true }); } catch { }
            };
            wv.CoreWebView2.WindowCloseRequested += delegate { allowClose = true; Close(); };   // the page's window.close() (Restart now)
            wv.CoreWebView2.ContainsFullScreenElementChanged += delegate { FullScreen(wv.CoreWebView2.ContainsFullScreenElement); };
            wv.CoreWebView2.ProcessFailed += delegate(object o, CoreWebView2ProcessFailedEventArgs a)
            {
                Program.LogErrorPublic("WebView2 process failed: " + a.ProcessFailedKind, null);
                try { wv.CoreWebView2.Reload(); } catch { }
            };
            wv.CoreWebView2.Navigate(url);
            Ready();
        }
        catch (Exception ex) { allowClose = true; closedByApp = true; Failed(ex); try { Close(); } catch { } }   // the Edge window takes over; the app stays
    }

    FormWindowState before = FormWindowState.Maximized; FormBorderStyle beforeBorder = FormBorderStyle.Sizable;
    void FullScreen(bool on)   // the video's own fullscreen button
    {
        if (on) { before = WindowState; beforeBorder = FormBorderStyle; FormBorderStyle = FormBorderStyle.None; WindowState = FormWindowState.Normal; WindowState = FormWindowState.Maximized; }
        else { FormBorderStyle = beforeBorder; WindowState = before; }
    }

    // X / Alt+F4: the page shows the Laptap box; if the page can't (not loaded, hung), a native box asks instead.
    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        // Windows is shutting down or signing out: save the final report (the session window does the same; the
        // engine runs it once) and let the window go without the quit path, which would mark the test "Stopped early".
        if (e.CloseReason == CloseReason.WindowsShutDown && !allowClose)
        {
            closedByApp = true; allowClose = true;
            try { WebHost.SessionEnding("end"); } catch { }
            base.OnFormClosing(e);
            return;
        }
        if (!WindowRules.AskOnClose(e.CloseReason, allowClose)) { base.OnFormClosing(e); return; }
        e.Cancel = true;
        if (asking) return;
        asking = true;
        AskQuit();
    }

    async void AskQuit()
    {
        string r = null;
        try
        {
            if (wv.CoreWebView2 != null)
            {
                System.Threading.Tasks.Task<string> t = wv.CoreWebView2.ExecuteScriptAsync("window.laptapAskQuit ? window.laptapAskQuit() : 'no'");
                if (await System.Threading.Tasks.Task.WhenAny(t, System.Threading.Tasks.Task.Delay(2000)) == t) r = t.Result;
            }
        }
        catch { }
        if (r == "\"ok\"") { asking = false; return; }   // the page's box is up; its Quit button posts /api/quit
        bool quit = QuitBox.Ask(this, WindowRules.QuitQuestion(TestRunning()));
        asking = false;
        if (quit) RequestQuit();
    }

    public void BringUp()   // the alarm (v14) and a second launch
    {
        try { BeginInvoke((MethodInvoker)delegate { if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Maximized; Activate(); BringToFront(); }); } catch { }
    }

    public void CloseFromApp()
    {
        closedByApp = true;
        try { Invoke((MethodInvoker)delegate { allowClose = true; Close(); }); } catch { }
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        try { wv.Dispose(); } catch { }   // ends the WebView2 browser process for our profile
        if (!closedByApp) { try { RequestQuit(); } catch { } }   // the window went (shutdown, Task Manager, Restart now): the app goes too, never a hidden logger
        base.OnFormClosed(e);
        Application.ExitThread();
    }
}

// Compiled only after the DLLs are extracted (a separate, never-inlined method), so the SDK loads from %LOCALAPPDATA%.
static class WindowLauncher
{
    [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.NoInlining)]
    public static bool Launch(string url, Func<bool> testRunning, Action requestQuit, Action ready, Action<Exception> failed)
    {
        return AppWindow.StartWindow(url, testRunning, requestQuit, ready, failed);
    }
}

// The native fallback box, in Laptap colours: "Quit Battery Logger?" Quit / Cancel (Cancel = Enter, Esc, closing).
public static class QuitBox
{
    public static bool Ask(IWin32Window owner, string question)
    {
        using (Form f = new Form())
        {
            f.Text = "Battery Logger"; f.FormBorderStyle = FormBorderStyle.FixedDialog; f.MinimizeBox = false; f.MaximizeBox = false;
            f.StartPosition = FormStartPosition.CenterParent; f.ShowInTaskbar = false; f.BackColor = Color.White;
            f.ClientSize = new Size(420, 140); f.Font = new Font("Segoe UI", 10f);
            Panel bar = new Panel(); bar.BackColor = Color.FromArgb(5, 50, 153); bar.Dock = DockStyle.Top; bar.Height = 6;
            Label l = new Label(); l.Text = question; l.AutoSize = false; l.SetBounds(20, 24, 380, 50); l.Font = new Font("Segoe UI", 11f, FontStyle.Bold);
            Button quit = new Button(); quit.Text = "Quit"; quit.DialogResult = DialogResult.OK; quit.SetBounds(214, 88, 90, 32);
            quit.BackColor = Color.FromArgb(5, 50, 153); quit.ForeColor = Color.White; quit.FlatStyle = FlatStyle.Flat;
            Button cancel = new Button(); cancel.Text = "Cancel"; cancel.DialogResult = DialogResult.Cancel; cancel.SetBounds(312, 88, 90, 32);
            f.Controls.Add(bar); f.Controls.Add(l); f.Controls.Add(quit); f.Controls.Add(cancel);
            f.AcceptButton = cancel; f.CancelButton = cancel;
            return f.ShowDialog(owner) == DialogResult.OK;
        }
    }
}
