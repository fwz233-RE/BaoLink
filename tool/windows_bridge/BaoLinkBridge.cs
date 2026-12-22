using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

namespace BaoWeChatBoundsSync
{
    internal static class Program
    {
        private const int TcpTargetPort = 19877;
        private const int DWMWA_CLOAKED = 14;
        private const int GWL_EXSTYLE = -20;
        private const int WS_EX_TRANSPARENT = 0x00000020;
        private const uint MONITORINFOF_PRIMARY = 1;
        private const string AutoStartRegPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
        private const string AutoStartValueName = "BaoLinkBridge";
        private const string BridgePrefsRegPath = @"Software\BaoLink\Bridge";
        private const string LocalGuardPrefName = "LocalWeChatGuardEnabled";
        private const string DriverPromptedPrefName = "DriverHintShown";

        internal static readonly string[] WeChatProcessNames = new[]
        {
            "Weixin",
            "WeChat",
            "WeChatAppEx",
            "WeChatBrowser",
            "WeChatPlayer",
        };

        [StructLayout(LayoutKind.Sequential)]
        private struct RECT
        {
            public int Left;
            public int Top;
            public int Right;
            public int Bottom;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct MONITORINFOEXW
        {
            public int cbSize;
            public RECT rcMonitor;
            public RECT rcWork;
            public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
            public string szDevice;
        }

        private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
        private delegate bool MonitorEnumProc(IntPtr hMonitor, IntPtr hdcMonitor, ref RECT lprcMonitor, IntPtr dwData);

        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        [DllImport("shcore.dll")]
        private static extern int SetProcessDpiAwareness(int value);

        [DllImport("user32.dll")]
        private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprcClip, MonitorEnumProc lpfnEnum, IntPtr dwData);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern bool GetMonitorInfoW(IntPtr hMonitor, ref MONITORINFOEXW lpmi);

        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("user32.dll")]
        private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

        [DllImport("dwmapi.dll")]
        private static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out int pvAttribute, int cbAttribute);

        private sealed class MonitorBox
        {
            public bool Primary;
            public int Left;
            public int Top;
            public int Width;
            public int Height;
        }

        private sealed class WindowBox
        {
            public bool IsWeChat;
            public RECT Rect;
        }

        private static volatile bool _running = true;
        private static volatile int _connectedPeerCount = 0;
        private static readonly List<string> _cliPeers = new List<string>();

        private static bool IsLocalGuardEnabledPref()
        {
            try
            {
                using (var key = Registry.CurrentUser.OpenSubKey(BridgePrefsRegPath, false))
                {
                    if (key == null) return true;
                    object val = key.GetValue(LocalGuardPrefName);
                    if (val is int) return ((int)val) != 0;
                    return true;
                }
            }
            catch
            {
                return true;
            }
        }

        private static void SetLocalGuardEnabledPref(bool enable)
        {
            try
            {
                using (var key = Registry.CurrentUser.CreateSubKey(BridgePrefsRegPath))
                {
                    if (key != null)
                    {
                        key.SetValue(LocalGuardPrefName, enable ? 1 : 0, RegistryValueKind.DWord);
                    }
                }
            }
            catch
            {
            }
        }

        private static bool WasDriverHintShown()
        {
            try
            {
                using (var key = Registry.CurrentUser.OpenSubKey(BridgePrefsRegPath, false))
                {
                    if (key == null) return false;
                    object val = key.GetValue(DriverPromptedPrefName);
                    return val is int && ((int)val) != 0;
                }
            }
            catch
            {
                return false;
            }
        }

        private static void MarkDriverHintShown()
        {
            try
            {
                using (var key = Registry.CurrentUser.CreateSubKey(BridgePrefsRegPath))
                {
                    if (key != null)
                    {
                        key.SetValue(DriverPromptedPrefName, 1, RegistryValueKind.DWord);
                    }
                }
            }
            catch
            {
            }
        }

        private static bool IsAutoStartEnabled()
        {
            try
            {
                using (var key = Registry.CurrentUser.OpenSubKey(AutoStartRegPath, false))
                {
                    if (key == null) return false;
                    object val = key.GetValue(AutoStartValueName);
                    return val != null && !string.IsNullOrEmpty(val.ToString());
                }
            }
            catch
            {
                return false;
            }
        }

        private static bool SetAutoStartEnabled(bool enable)
        {
            try
            {
                using (var key = Registry.CurrentUser.CreateSubKey(AutoStartRegPath))
                {
                    if (key == null) return false;
                    if (enable)
                    {
                        string exe = Application.ExecutablePath;
                        key.SetValue(AutoStartValueName, "\"" + exe + "\"", RegistryValueKind.String);
                    }
                    else
                    {
                        key.DeleteValue(AutoStartValueName, false);
                    }
                    return true;
                }
            }
            catch
            {
                return false;
            }
        }

        private static Icon LoadTrayIcon()
        {
            try
            {
                Icon extracted = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
                if (extracted != null) return extracted;
            }
            catch
            {
            }
            return SystemIcons.Application;
        }

        [STAThread]
        private static int Main(string[] args)
        {
            try { SetProcessDpiAwareness(2); }
            catch { try { SetProcessDPIAware(); } catch { } }

            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i];
                if (a == "--once")
                {
                    var pids = CollectWeChatPids();
                    Console.WriteLine(BuildSnapshotJson(pids));
                    return 0;
                }
                if (a == "--self-test-mic")
                {
                    return BaoVirtualMicHost.RunSelfTest();
                }
                if (a == "--self-test-guard")
                {
                    return LocalWeChatInputGuard.RunSelfTest();
                }
                if (a == "--driver-status")
                {
                    bool ready = BaoDriverInstaller.IsDriverReady();
                    bool bundled = BaoDriverInstaller.HasOfflinePackage();
                    Console.WriteLine(
                        "{\"ready\":" + (ready ? "true" : "false") +
                        ",\"offlinePackage\":" + (bundled ? "true" : "false") +
                        ",\"is64BitOS\":" + (Environment.Is64BitOperatingSystem ? "true" : "false") + "}");
                    return ready ? 0 : 1;
                }
                if (a == "--install-driver")
                {
                    string msg;
                    bool ok = BaoDriverInstaller.Install(out msg);
                    Console.WriteLine(msg);
                    return ok ? 0 : 1;
                }
                if (a == "--install-driver-elevated")
                {
                    string resultFile = (i + 1 < args.Length) ? args[++i] : null;
                    string msg;
                    bool ok = BaoDriverInstaller.InstallElevated(out msg);
                    BaoDriverInstaller.WriteResultFile(resultFile, ok, msg);
                    return ok ? 0 : 1;
                }
                if (a == "--uninstall-driver")
                {
                    string msg;
                    bool ok = BaoDriverInstaller.Uninstall(out msg);
                    Console.WriteLine(msg);
                    return ok ? 0 : 1;
                }
                if (a == "--uninstall-driver-elevated")
                {
                    string resultFile = (i + 1 < args.Length) ? args[++i] : null;
                    string msg;
                    bool ok = BaoDriverInstaller.UninstallElevated(out msg);
                    BaoDriverInstaller.WriteResultFile(resultFile, ok, msg);
                    return ok ? 0 : 1;
                }
                if (a == "--enable-autostart")
                {
                    return SetAutoStartEnabled(true) ? 0 : 1;
                }
                if (a == "--disable-autostart")
                {
                    return SetAutoStartEnabled(false) ? 0 : 1;
                }
                if (a == "--peer" && i + 1 < args.Length)
                {
                    string candidate = args[++i].Trim();
                    IPAddress parsed;
                    if (IPAddress.TryParse(candidate, out parsed))
                    {
                        _cliPeers.Add(parsed.ToString());
                    }
                }
            }

            bool createdNew;
            using (var mutex = new Mutex(true, @"Local\BaoLinkWeChatBoundsSyncV1", out createdNew))
            {
                if (!createdNew)
                {
                    return 0;
                }

                BaoVirtualMicHost.Instance.Initialize();

                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);

                using (var localGuard = new LocalWeChatInputGuard())
                using (var trayIcon = LoadTrayIcon())
                using (var tray = new NotifyIcon())
                {
                    localGuard.Enabled = IsLocalGuardEnabledPref();
                    localGuard.Start();

                    tray.Icon = trayIcon;
                    tray.Text = "BaoLink 辅助桥（本机微信防误触与远程麦克风）";
                    tray.Visible = true;

                    var menu = new ContextMenuStrip();
                    var statusItem = new ToolStripMenuItem("状态: 待机 (低功耗休眠)") { Enabled = false };
                    var localGuardItem = new ToolStripMenuItem("本机微信防误触（断网/外网也生效）")
                    {
                        CheckOnClick = false,
                        Checked = localGuard.Enabled,
                    };
                    localGuardItem.Click += (s, e) =>
                    {
                        bool next = !localGuard.Enabled;
                        localGuard.Enabled = next;
                        SetLocalGuardEnabledPref(next);
                        localGuardItem.Checked = next;
                    };

                    var driverItem = new ToolStripMenuItem("虚拟麦克风驱动: 检测中…");
                    driverItem.Click += (s, e) =>
                    {
                        bool alreadyReady = BaoDriverInstaller.IsDriverReady();
                        if (alreadyReady)
                        {
                            var ans = MessageBox.Show(
                                "虚拟麦克风驱动（usbip-win2）已安装并就绪。\r\n\r\n" +
                                "是否要重新校验/修复安装驱动？（仅安装时弹一次管理员确认）",
                                "BaoLink 辅助桥",
                                MessageBoxButtons.YesNo,
                                MessageBoxIcon.Information);
                            if (ans != DialogResult.Yes) return;
                        }
                        else
                        {
                            var ans = MessageBox.Show(
                                "将使用内置的离线微软签名驱动（usbip-win2）安装虚拟 USB 麦克风控制器。\r\n\r\n" +
                                "仅本次安装需要管理员权限（UAC），装好后开关远程麦克风永久免弹框。\r\n是否立即安装？",
                                "BaoLink 辅助桥 - 安装虚拟麦克风驱动",
                                MessageBoxButtons.YesNo,
                                MessageBoxIcon.Question);
                            if (ans != DialogResult.Yes) return;
                        }

                        var installThread = new Thread(() =>
                        {
                            string msg;
                            bool ok = BaoDriverInstaller.Install(out msg);
                            if (ok)
                            {
                                BaoVirtualMicHost.Instance.Initialize();
                            }
                            MessageBox.Show(
                                msg,
                                ok ? "BaoLink 辅助桥 - 安装成功" : "BaoLink 辅助桥 - 安装未完成",
                                MessageBoxButtons.OK,
                                ok ? MessageBoxIcon.Information : MessageBoxIcon.Warning);
                        }) { IsBackground = true };
                        installThread.Start();
                    };

                    var uninstallDriverItem = new ToolStripMenuItem("卸载虚拟麦克风驱动");
                    uninstallDriverItem.Click += (s, e) =>
                    {
                        var ans = MessageBox.Show(
                            "确定要卸载 usbip-win2 虚拟麦克风驱动吗？\r\n卸载后远程麦克风将不可用（本机微信防误触不受影响）。",
                            "BaoLink 辅助桥",
                            MessageBoxButtons.YesNo,
                            MessageBoxIcon.Warning);
                        if (ans != DialogResult.Yes) return;

                        var uninstallThread = new Thread(() =>
                        {
                            BaoVirtualMicHost.Instance.Dispose();
                            string msg;
                            bool ok = BaoDriverInstaller.Uninstall(out msg);
                            MessageBox.Show(
                                msg,
                                ok ? "BaoLink 辅助桥 - 已卸载" : "BaoLink 辅助桥 - 卸载失败",
                                MessageBoxButtons.OK,
                                ok ? MessageBoxIcon.Information : MessageBoxIcon.Warning);
                        }) { IsBackground = true };
                        uninstallThread.Start();
                    };

                    var autoStartItem = new ToolStripMenuItem("开机自动启动")
                    {
                        CheckOnClick = false,
                        Checked = IsAutoStartEnabled(),
                    };
                    autoStartItem.Click += (s, e) =>
                    {
                        bool target = !IsAutoStartEnabled();
                        if (SetAutoStartEnabled(target))
                        {
                            autoStartItem.Checked = target;
                        }
                    };
                    var exitItem = new ToolStripMenuItem("退出 BaoLink 辅助桥");
                    exitItem.Click += (s, e) =>
                    {
                        _running = false;
                        localGuard.Dispose();
                        BaoVirtualMicHost.Instance.Dispose();
                        tray.Visible = false;
                        Application.Exit();
                    };

                    menu.Opening += (s, e) =>
                    {
                        int n = _connectedPeerCount;
                        bool mic = BaoVirtualMicHost.Instance.IsStreaming;
                        statusItem.Text = n > 0
                            ? (mic ? ("状态: 已连接 (" + n + " 台 · 麦克风直传中)") : ("状态: 已连接 (" + n + " 台设备)"))
                            : (localGuard.Enabled ? "状态: 待机 (低功耗 · 本机防误触守护中)" : "状态: 待机 (低功耗休眠)");

                        long blocked = localGuard.BlockedCount;
                        localGuardItem.Checked = localGuard.Enabled;
                        localGuardItem.Text = blocked > 0
                            ? ("本机微信防误触（已拦截 " + blocked + " 次）")
                            : "本机微信防误触（断网/外网也生效）";

                        bool drvReady = BaoDriverInstaller.IsDriverReady();
                        bool hasOffline = BaoDriverInstaller.HasOfflinePackage();
                        driverItem.Text = drvReady
                            ? "虚拟麦克风驱动: 已就绪 (usbip-win2)"
                            : (hasOffline ? "一键安装虚拟麦克风驱动（内置离线包）" : "安装虚拟麦克风驱动（缺少离线驱动包）");
                        driverItem.Enabled = drvReady || hasOffline;
                        uninstallDriverItem.Visible = drvReady;

                        autoStartItem.Checked = IsAutoStartEnabled();
                    };

                    menu.Items.Add(statusItem);
                    menu.Items.Add(new ToolStripSeparator());
                    menu.Items.Add(localGuardItem);
                    menu.Items.Add(driverItem);
                    menu.Items.Add(uninstallDriverItem);
                    menu.Items.Add(new ToolStripSeparator());
                    menu.Items.Add(autoStartItem);
                    menu.Items.Add(exitItem);
                    tray.ContextMenuStrip = menu;

                    if (!BaoDriverInstaller.IsDriverReady() && BaoDriverInstaller.HasOfflinePackage() && !WasDriverHintShown())
                    {
                        MarkDriverHintShown();
                        try
                        {
                            tray.ShowBalloonTip(
                                6000,
                                "BaoLink 辅助桥已启动",
                                "本机微信防误触已开启。如需局域网虚拟麦克风，请右键托盘图标一键离线安装驱动。",
                                ToolTipIcon.Info);
                        }
                        catch
                        {
                        }
                    }

                    var worker = new Thread(SyncLoop)
                    {
                        IsBackground = true,
                        Name = "BaoLinkBridgeWorker",
                    };
                    worker.Start();

                    Application.Run();
                    _running = false;
                    BaoVirtualMicHost.Instance.Dispose();
                }
            }
            return 0;
        }

        private sealed class PeerStream
        {
            public string Ip;
            public TcpClient Client;
            public NetworkStream Stream;
            public string LastJson;
            public long LastSendMs;
            public volatile bool Closed;
        }

        private static void ClosePeer(PeerStream ps)
        {
            if (ps == null) return;
            ps.Closed = true;
            BaoVirtualMicHost.Instance.StopStream(ps.Ip);
            try { if (ps.Stream != null) ps.Stream.Close(); } catch { }
            try { if (ps.Client != null) ps.Client.Close(); } catch { }
        }

        private static bool ReadExactBytes(Stream stream, byte[] buf, int count)
        {
            int off = 0;
            while (off < count)
            {
                int n = stream.Read(buf, off, count - off);
                if (n <= 0) return false;
                off += n;
            }
            return true;
        }

        private static void ReadPeerMicLoop(PeerStream ps)
        {
            byte[] hdr = new byte[9];
            byte[] payload = new byte[8192];
            int streamRate = 48000;
            int streamChannels = 1;
            try
            {
                while (_running && !ps.Closed)
                {
                    if (!ReadExactBytes(ps.Stream, hdr, 9))
                    {
                        break;
                    }
                    if (hdr[0] != 0x42 || hdr[1] != 0x4D || hdr[2] != 0x49 || hdr[3] != 0x43)
                    {
                        break;
                    }
                    byte cmd = hdr[4];
                    int len = BitConverter.ToInt32(hdr, 5);
                    if (len < 0 || len > 131072)
                    {
                        break;
                    }
                    if (len > 0)
                    {
                        if (payload.Length < len) payload = new byte[len];
                        if (!ReadExactBytes(ps.Stream, payload, len))
                        {
                            break;
                        }
                    }

                    if (cmd == 1 && len >= 6)
                    {
                        streamRate = BitConverter.ToInt32(payload, 0);
                        streamChannels = BitConverter.ToUInt16(payload, 4);
                        if (streamRate < 8000 || streamRate > 96000) streamRate = 48000;
                        if (streamChannels < 1 || streamChannels > 2) streamChannels = 1;
                        BaoVirtualMicHost.Instance.StartStream(ps.Ip, streamRate, streamChannels);
                    }
                    else if (cmd == 2 && len > 0)
                    {
                        BaoVirtualMicHost.Instance.FeedPcm(ps.Ip, payload, len, streamRate, streamChannels);
                    }
                    else if (cmd == 3)
                    {
                        BaoVirtualMicHost.Instance.StopStream(ps.Ip);
                    }
                }
            }
            catch
            {
            }
            finally
            {
                ps.Closed = true;
                BaoVirtualMicHost.Instance.StopStream(ps.Ip);
            }
        }

        private static void SyncLoop()
        {
            var peers = new Dictionary<string, PeerStream>();
            var lastAttemptMs = new Dictionary<string, long>();
            var failCounts = new Dictionary<string, int>();
            var configuredPeers = new HashSet<string>();
            HashSet<uint> wechatPids = new HashSet<uint>();
            HashSet<string> targetIps = new HashSet<string>();
            long lastPidRefreshMs = 0;
            long lastTargetRefreshMs = 0;

            try
            {
                while (_running)
                {
                    bool active = peers.Count > 0;
                    try
                    {
                        long nowMs = Environment.TickCount & 0x7FFFFFFFL;

                        // Clean up any disconnected peers first
                        if (peers.Count > 0)
                        {
                            var deadIps = new List<string>();
                            foreach (var kv in peers)
                            {
                                if (kv.Value.Closed) deadIps.Add(kv.Key);
                            }
                            foreach (string dead in deadIps)
                            {
                                ClosePeer(peers[dead]);
                                peers.Remove(dead);
                                // Reset backoff on recent disconnect so re-opening remote screen reconnects quickly
                                failCounts[dead] = 0;
                            }
                            active = peers.Count > 0;
                            _connectedPeerCount = peers.Count;
                        }

                        // Refresh candidate target IPs slowly when idle (8s) vs active (5s)
                        long targetRefreshInterval = active ? 5000 : 8000;
                        if (lastTargetRefreshMs == 0 || Math.Abs(nowMs - lastTargetRefreshMs) >= targetRefreshInterval)
                        {
                            RefreshTargetIps(targetIps, configuredPeers);
                            lastTargetRefreshMs = nowMs;
                        }

                        // Probe unconnected candidate IPs with adaptive backoff (zero tight-loop churn!)
                        foreach (string ip in targetIps)
                        {
                            if (!_running) break;
                            if (peers.ContainsKey(ip)) continue;

                            int fails;
                            failCounts.TryGetValue(ip, out fails);
                            bool isConfigured = configuredPeers.Contains(ip);
                            long retryMs;
                            if (isConfigured)
                            {
                                retryMs = fails <= 1 ? 2000 : (fails <= 4 ? 3500 : 5000);
                            }
                            else
                            {
                                retryMs = fails <= 1 ? 4000 : (fails <= 3 ? 8000 : 12000);
                            }

                            long prevAttempt;
                            if (lastAttemptMs.TryGetValue(ip, out prevAttempt) &&
                                Math.Abs(nowMs - prevAttempt) < retryMs)
                            {
                                continue;
                            }
                            lastAttemptMs[ip] = nowMs;

                            var client = new TcpClient();
                            try
                            {
                                var ar = client.BeginConnect(ip, TcpTargetPort, null, null);
                                if (!ar.AsyncWaitHandle.WaitOne(120))
                                {
                                    client.Close();
                                    failCounts[ip] = Math.Min(fails + 1, 10);
                                    continue;
                                }
                                client.EndConnect(ar);
                                client.NoDelay = true;
                                var ps = new PeerStream
                                {
                                    Ip = ip,
                                    Client = client,
                                    Stream = client.GetStream(),
                                    LastJson = null,
                                    LastSendMs = 0,
                                };
                                peers[ip] = ps;
                                failCounts[ip] = 0;
                                _connectedPeerCount = peers.Count;
                                active = true;

                                PeerStream captured = ps;
                                var reader = new Thread(() => ReadPeerMicLoop(captured))
                                {
                                    IsBackground = true,
                                    Name = "BaoMicTcpReader_" + ip,
                                };
                                reader.Start();
                            }
                            catch
                            {
                                try { client.Close(); } catch { }
                                failCounts[ip] = Math.Min(fails + 1, 10);
                                continue;
                            }
                        }

                        // ONLY enumerate WeChat PIDs and Win32 windows when at least one BaoLink peer is connected!
                        if (peers.Count > 0)
                        {
                            if (lastPidRefreshMs == 0 || Math.Abs(nowMs - lastPidRefreshMs) >= 2000)
                            {
                                wechatPids = CollectWeChatPids();
                                lastPidRefreshMs = nowMs;
                            }

                            string json = BuildSnapshotJson(wechatPids);
                            byte[] lineBytes = null;

                            var sendFailed = new List<string>();
                            foreach (var kv in peers)
                            {
                                PeerStream ps = kv.Value;
                                if (ps.Closed) continue;
                                if (ps.LastJson != json || Math.Abs(nowMs - ps.LastSendMs) >= 1500)
                                {
                                    if (lineBytes == null)
                                    {
                                        lineBytes = Encoding.UTF8.GetBytes(json + "\n");
                                    }
                                    try
                                    {
                                        ps.Stream.Write(lineBytes, 0, lineBytes.Length);
                                        ps.Stream.Flush();
                                        ps.LastJson = json;
                                        ps.LastSendMs = nowMs;
                                    }
                                    catch
                                    {
                                        sendFailed.Add(kv.Key);
                                    }
                                }
                            }
                            foreach (string bad in sendFailed)
                            {
                                ClosePeer(peers[bad]);
                                peers.Remove(bad);
                                failCounts[bad] = 0;
                            }
                            _connectedPeerCount = peers.Count;
                            active = peers.Count > 0;
                        }
                        else
                        {
                            lastPidRefreshMs = 0;
                        }
                    }
                    catch
                    {
                    }

                    // Sleep 1000 ms in low-power idle mode, 200 ms while streaming active remote screen
                    Thread.Sleep(active ? 200 : 1000);
                }
            }
            finally
            {
                foreach (var kv in peers)
                {
                    ClosePeer(kv.Value);
                }
                peers.Clear();
                _connectedPeerCount = 0;
            }
        }

        private static HashSet<uint> CollectWeChatPids()
        {
            var set = new HashSet<uint>();
            foreach (string name in WeChatProcessNames)
            {
                Process[] procs = null;
                try
                {
                    procs = Process.GetProcessesByName(name);
                    foreach (Process p in procs)
                    {
                        try { set.Add((uint)p.Id); }
                        catch { }
                        finally { p.Dispose(); }
                    }
                }
                catch
                {
                }
            }
            return set;
        }

        private static void LoadConfiguredPeers(HashSet<string> configured)
        {
            configured.Clear();
            foreach (string ip in _cliPeers)
            {
                configured.Add(ip);
            }
            try
            {
                string env = Environment.GetEnvironmentVariable("BAOLINK_BRIDGE_PEERS");
                if (!string.IsNullOrEmpty(env))
                {
                    foreach (string part in env.Split(new[] { ',', ';', ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries))
                    {
                        IPAddress parsed;
                        if (IPAddress.TryParse(part.Trim(), out parsed))
                        {
                            configured.Add(parsed.ToString());
                        }
                    }
                }
            }
            catch
            {
            }
            try
            {
                string cfgPath = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
                    "BaoLink",
                    "bridge_peers.txt");
                if (File.Exists(cfgPath))
                {
                    foreach (string rawLine in File.ReadAllLines(cfgPath))
                    {
                        string line = rawLine.Trim();
                        if (line.Length == 0 || line.StartsWith("#")) continue;
                        IPAddress parsed;
                        if (IPAddress.TryParse(line, out parsed))
                        {
                            configured.Add(parsed.ToString());
                        }
                    }
                }
            }
            catch
            {
            }
        }

        private static void RefreshTargetIps(HashSet<string> targets, HashSet<string> configured)
        {
            LoadConfiguredPeers(configured);
            targets.Clear();
            foreach (string ip in configured)
            {
                targets.Add(ip);
            }
            try
            {
                var props = IPGlobalProperties.GetIPGlobalProperties();
                foreach (var conn in props.GetActiveTcpConnections())
                {
                    if (conn.State != TcpState.Established) continue;
                    var localAddr = conn.LocalEndPoint.Address;
                    if (localAddr.AddressFamily == AddressFamily.InterNetwork)
                    {
                        byte[] lb = localAddr.GetAddressBytes();
                        // Skip virtual proxy TUN interfaces (e.g. 198.18.0.0/15)
                        if (lb[0] == 198 && (lb[1] == 18 || lb[1] == 19)) continue;
                    }
                    var addr = conn.RemoteEndPoint.Address;
                    if (addr.AddressFamily != AddressFamily.InterNetwork) continue;
                    if (IPAddress.IsLoopback(addr)) continue;
                    byte[] b = addr.GetAddressBytes();
                    bool isPrivateLan =
                        b[0] == 10 ||
                        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
                        (b[0] == 192 && b[1] == 168);
                    if (isPrivateLan)
                    {
                        targets.Add(addr.ToString());
                    }
                }
            }
            catch
            {
            }
        }

        private static bool IsCloaked(IntPtr hWnd)
        {
            int cloaked = 0;
            int hr = DwmGetWindowAttribute(hWnd, DWMWA_CLOAKED, out cloaked, sizeof(int));
            return hr == 0 && cloaked != 0;
        }

        private static string BuildSnapshotJson(HashSet<uint> wechatPids)
        {
            bool fgWeChat = false;
            if (wechatPids.Count > 0)
            {
                IntPtr fg = GetForegroundWindow();
                if (fg != IntPtr.Zero)
                {
                    uint fgPid;
                    GetWindowThreadProcessId(fg, out fgPid);
                    fgWeChat = wechatPids.Contains(fgPid);
                }
            }

            var monitors = new List<MonitorBox>();
            EnumDisplayMonitors(
                IntPtr.Zero,
                IntPtr.Zero,
                (IntPtr hMon, IntPtr hdc, ref RECT rc, IntPtr data) =>
                {
                    var mi = new MONITORINFOEXW();
                    mi.cbSize = Marshal.SizeOf(typeof(MONITORINFOEXW));
                    if (GetMonitorInfoW(hMon, ref mi))
                    {
                        int w = mi.rcMonitor.Right - mi.rcMonitor.Left;
                        int h = mi.rcMonitor.Bottom - mi.rcMonitor.Top;
                        if (w > 0 && h > 0)
                        {
                            monitors.Add(new MonitorBox
                            {
                                Primary = (mi.dwFlags & MONITORINFOF_PRIMARY) != 0,
                                Left = mi.rcMonitor.Left,
                                Top = mi.rcMonitor.Top,
                                Width = w,
                                Height = h,
                            });
                        }
                    }
                    return true;
                },
                IntPtr.Zero);

            if (monitors.Count == 0)
            {
                var bounds = Screen.PrimaryScreen.Bounds;
                monitors.Add(new MonitorBox
                {
                    Primary = true,
                    Left = bounds.Left,
                    Top = bounds.Top,
                    Width = Math.Max(1, bounds.Width),
                    Height = Math.Max(1, bounds.Height),
                });
            }

            var zWindows = new List<WindowBox>();
            bool anyVisibleWeChat = false;
            if (wechatPids.Count > 0)
            {
                EnumWindows((IntPtr hWnd, IntPtr lParam) =>
                {
                    if (!IsWindowVisible(hWnd) || IsIconic(hWnd)) return true;
                    int ex = GetWindowLong(hWnd, GWL_EXSTYLE);
                    if ((ex & WS_EX_TRANSPARENT) != 0) return true;
                    if (IsCloaked(hWnd)) return true;

                    RECT r;
                    if (!GetWindowRect(hWnd, out r)) return true;
                    if (r.Right - r.Left < 24 || r.Bottom - r.Top < 24) return true;

                    uint pid;
                    GetWindowThreadProcessId(hWnd, out pid);
                    bool isWx = wechatPids.Contains(pid);
                    if (isWx) anyVisibleWeChat = true;
                    zWindows.Add(new WindowBox { IsWeChat = isWx, Rect = r });
                    return true;
                }, IntPtr.Zero);
            }

            var sb = new StringBuilder(256);
            sb.Append("{\"v\":1,\"fg\":");
            sb.Append(fgWeChat ? "true" : "false");
            sb.Append(",\"mons\":[");

            for (int m = 0; m < monitors.Count; m++)
            {
                if (m > 0) sb.Append(',');
                var mon = monitors[m];
                sb.Append("{\"p\":");
                sb.Append(mon.Primary ? "true" : "false");
                sb.Append(",\"w\":");
                sb.Append(mon.Width.ToString(CultureInfo.InvariantCulture));
                sb.Append(",\"h\":");
                sb.Append(mon.Height.ToString(CultureInfo.InvariantCulture));
                sb.Append(",\"layers\":[");

                if (anyVisibleWeChat)
                {
                    int lastWxIdx = -1;
                    for (int i = 0; i < zWindows.Count; i++)
                    {
                        if (!zWindows[i].IsWeChat) continue;
                        if (Intersects(zWindows[i].Rect, mon))
                        {
                            lastWxIdx = i;
                        }
                    }

                    if (lastWxIdx >= 0)
                    {
                        bool firstLayer = true;
                        for (int i = 0; i <= lastWxIdx; i++)
                        {
                            var wb = zWindows[i];
                            if (!Intersects(wb.Rect, mon)) continue;
                            double nl = Clamp01((double)(wb.Rect.Left - mon.Left) / mon.Width);
                            double nt = Clamp01((double)(wb.Rect.Top - mon.Top) / mon.Height);
                            double nr = Clamp01((double)(wb.Rect.Right - mon.Left) / mon.Width);
                            double nb = Clamp01((double)(wb.Rect.Bottom - mon.Top) / mon.Height);
                            if (nr <= nl || nb <= nt) continue;
                            if (!firstLayer) sb.Append(',');
                            firstLayer = false;
                            sb.Append("{\"wx\":");
                            sb.Append(wb.IsWeChat ? "true" : "false");
                            sb.Append(",\"l\":");
                            sb.Append(nl.ToString("0.####", CultureInfo.InvariantCulture));
                            sb.Append(",\"t\":");
                            sb.Append(nt.ToString("0.####", CultureInfo.InvariantCulture));
                            sb.Append(",\"r\":");
                            sb.Append(nr.ToString("0.####", CultureInfo.InvariantCulture));
                            sb.Append(",\"b\":");
                            sb.Append(nb.ToString("0.####", CultureInfo.InvariantCulture));
                            sb.Append('}');
                        }
                    }
                }

                sb.Append("]}");
            }

            sb.Append("],\"mic\":{\"active\":");
            sb.Append(BaoVirtualMicHost.Instance.IsStreaming ? "true" : "false");
            sb.Append(",\"switched\":");
            sb.Append(BaoVirtualMicHost.Instance.IsDefaultSwitched ? "true" : "false");
            sb.Append("}}");
            return sb.ToString();
        }

        private static bool Intersects(RECT r, MonitorBox m)
        {
            int mr = m.Left + m.Width;
            int mb = m.Top + m.Height;
            return r.Right > m.Left && r.Left < mr && r.Bottom > m.Top && r.Top < mb;
        }

        private static double Clamp01(double v)
        {
            if (v < 0.0) return 0.0;
            if (v > 1.0) return 1.0;
            return v;
        }
    }

    // =========================================================================
    // BaoLink Virtual UAC 2.0 USB Microphone + Default Capture Switcher
    // =========================================================================

    internal static class BaoMicConstants
    {
        public const ushort VendorId = 0xFFFF;
        public const ushort ProductId = 0xCB53;
        public const string BusId = "2-1";
        public const string DeviceSerial = "BAOLINKMIC01";
        public const string ProductName = "BaoLink Microphone";
        public const string ManufacturerName = "BaoLink";
        public const int BaseListenPort = 3259;
        public const int RingSamples = 65536; // 48 kHz mono (~1.36 s)
    }

    internal static class BaoBin
    {
        public static ushort ReadU16BE(byte[] b, int o)
        {
            return (ushort)((b[o] << 8) | b[o + 1]);
        }

        public static uint ReadU32BE(byte[] b, int o)
        {
            return ((uint)b[o] << 24) | ((uint)b[o + 1] << 16) | ((uint)b[o + 2] << 8) | b[o + 3];
        }

        public static int ReadI32BE(byte[] b, int o)
        {
            return (int)ReadU32BE(b, o);
        }

        public static ushort ReadU16LE(byte[] b, int o)
        {
            return (ushort)(b[o] | (b[o + 1] << 8));
        }

        public static short ReadI16LE(byte[] b, int o)
        {
            return (short)(b[o] | (b[o + 1] << 8));
        }

        public static uint ReadU32LE(byte[] b, int o)
        {
            return (uint)(b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24));
        }

        public static int ReadI32LE(byte[] b, int o)
        {
            return (int)ReadU32LE(b, o);
        }

        public static void WriteU16BE(byte[] b, int o, ushort v)
        {
            b[o] = (byte)(v >> 8);
            b[o + 1] = (byte)(v & 0xFF);
        }

        public static void WriteU32BE(byte[] b, int o, uint v)
        {
            b[o] = (byte)(v >> 24);
            b[o + 1] = (byte)((v >> 16) & 0xFF);
            b[o + 2] = (byte)((v >> 8) & 0xFF);
            b[o + 3] = (byte)(v & 0xFF);
        }

        public static void WriteI32BE(byte[] b, int o, int v)
        {
            WriteU32BE(b, o, (uint)v);
        }

        public static void WriteU16LE(byte[] b, int o, ushort v)
        {
            b[o] = (byte)(v & 0xFF);
            b[o + 1] = (byte)(v >> 8);
        }

        public static void WriteI16LE(byte[] b, int o, short v)
        {
            WriteU16LE(b, o, (ushort)v);
        }

        public static void WriteU32LE(byte[] b, int o, uint v)
        {
            b[o] = (byte)(v & 0xFF);
            b[o + 1] = (byte)((v >> 8) & 0xFF);
            b[o + 2] = (byte)((v >> 16) & 0xFF);
            b[o + 3] = (byte)(v >> 24);
        }

        public static void WriteI32LE(byte[] b, int o, int v)
        {
            WriteU32LE(b, o, (uint)v);
        }

        public static void WriteAsciiZ(byte[] dst, int offset, int maxLen, string text)
        {
            for (int i = 0; i < maxLen; i++) dst[offset + i] = 0;
            if (string.IsNullOrEmpty(text)) return;
            byte[] raw = Encoding.ASCII.GetBytes(text);
            int copy = Math.Min(raw.Length, maxLen - 1);
            Buffer.BlockCopy(raw, 0, dst, offset, copy);
        }

        public static string ReadAsciiZ(byte[] src, int offset, int maxLen)
        {
            int len = 0;
            while (len < maxLen && src[offset + len] != 0) len++;
            return Encoding.ASCII.GetString(src, offset, len).Trim();
        }
    }

    internal static class BaoMicNative
    {
        public static Guid GUID_DEVINTERFACE_USBIP_VHCI = new Guid("B4030C06-DC5F-4FCC-87EB-E5515A0935C0");

        public const uint GENERIC_READ = 0x80000000;
        public const uint GENERIC_WRITE = 0x40000000;
        public const uint FILE_SHARE_READ = 0x00000001;
        public const uint FILE_SHARE_WRITE = 0x00000002;
        public const uint OPEN_EXISTING = 3;
        public const uint FILE_ATTRIBUTE_NORMAL = 0x00000080;

        public const uint IOCTL_PLUGOUT_HARDWARE = 0x0022E004;
        public const uint IOCTL_GET_IMPORTED_DEVICES = 0x0022E008;
        public const uint IOCTL_STOP_ATTACH_ATTEMPTS = 0x0022E014;
        public const uint IOCTL_PLUGIN_HARDWARE_ONCE = 0x0022E018;

        public const int CR_SUCCESS = 0;
        public const int CR_BUFFER_SMALL = 0x1A;
        public const uint CM_GET_DEVICE_INTERFACE_LIST_PRESENT = 0;

        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        public static extern int CM_Get_Device_Interface_List_SizeW(
            out uint pulLen, ref Guid InterfaceClassGuid, string pDeviceID, uint ulFlags);

        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        public static extern int CM_Get_Device_Interface_ListW(
            ref Guid InterfaceClassGuid, string pDeviceID, char[] Buffer, uint BufferLen, uint ulFlags);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern IntPtr CreateFileW(
            string lpFileName, uint dwDesiredAccess, uint dwShareMode,
            IntPtr lpSecurityAttributes, uint dwCreationDisposition,
            uint dwFlagsAndAttributes, IntPtr hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool DeviceIoControl(
            IntPtr hDevice, uint dwIoControlCode,
            byte[] lpInBuffer, int nInBufferSize,
            byte[] lpOutBuffer, int nOutBufferSize,
            out int lpBytesReturned, IntPtr lpOverlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr hObject);

        [DllImport("kernel32.dll")]
        public static extern ulong GetTickCount64();

        [DllImport("KernelBase.dll")]
        public static extern void QueryInterruptTime(out ulong lpInterruptTime);

        [DllImport("KernelBase.dll")]
        public static extern void QueryInterruptTimePrecise(out ulong lpInterruptTimePrecise);

        [DllImport("winmm.dll")]
        public static extern uint timeBeginPeriod(uint uPeriod);

        [DllImport("winmm.dll")]
        public static extern uint timeEndPeriod(uint uPeriod);

        [StructLayout(LayoutKind.Sequential)]
        public struct WAVEFORMATEX
        {
            public ushort wFormatTag;
            public ushort nChannels;
            public uint nSamplesPerSec;
            public uint nAvgBytesPerSec;
            public ushort nBlockAlign;
            public ushort wBitsPerSample;
            public ushort cbSize;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct WAVEHDR
        {
            public IntPtr lpData;
            public uint dwBufferLength;
            public uint dwBytesRecorded;
            public IntPtr dwUser;
            public uint dwFlags;
            public uint dwLoops;
            public IntPtr lpNext;
            public IntPtr reserved;
        }

        [DllImport("winmm.dll")]
        public static extern uint waveInOpen(out IntPtr phwi, uint uDeviceID, ref WAVEFORMATEX pwfx, IntPtr dwCallback, IntPtr dwInstance, uint fdwOpen);
        [DllImport("winmm.dll")]
        public static extern uint waveInPrepareHeader(IntPtr hwi, ref WAVEHDR pwh, uint cbwh);
        [DllImport("winmm.dll")]
        public static extern uint waveInUnprepareHeader(IntPtr hwi, ref WAVEHDR pwh, uint cbwh);
        [DllImport("winmm.dll")]
        public static extern uint waveInAddBuffer(IntPtr hwi, ref WAVEHDR pwh, uint cbwh);
        [DllImport("winmm.dll")]
        public static extern uint waveInStart(IntPtr hwi);
        [DllImport("winmm.dll")]
        public static extern uint waveInReset(IntPtr hwi);
        [DllImport("winmm.dll")]
        public static extern uint waveInClose(IntPtr hwi);

        [DllImport("ole32.dll")]
        public static extern int CoInitializeEx(IntPtr pvReserved, uint dwCoInit);
        [DllImport("ole32.dll")]
        public static extern int PropVariantClear(ref PROPVARIANT pvar);

        [StructLayout(LayoutKind.Sequential)]
        public struct PROPERTYKEY
        {
            public Guid fmtid;
            public uint pid;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct PROPVARIANT
        {
            public ushort vt;
            public ushort wReserved1;
            public ushort wReserved2;
            public ushort wReserved3;
            public IntPtr p;
            public int p2;
        }
    }

    // CoreAudio COM interfaces for querying & switching default microphone endpoint
    internal static class CoreAudioDefaultSwitcher
    {
        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
        private class MMDeviceEnumeratorComObject { }

        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMMDeviceEnumerator
        {
            [PreserveSig] int EnumAudioEndpoints(int dataFlow, uint dwStateMask, out IMMDeviceCollection ppDevices);
            [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppEndpoint);
            [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IMMDevice ppDevice);
            [PreserveSig] int RegisterEndpointNotificationCallback(IntPtr pClient);
            [PreserveSig] int UnregisterEndpointNotificationCallback(IntPtr pClient);
        }

        [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMMDeviceCollection
        {
            [PreserveSig] int GetCount(out uint pcDevices);
            [PreserveSig] int Item(uint nDevice, out IMMDevice ppDevice);
        }

        [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMMDevice
        {
            [PreserveSig] int Activate(ref Guid iid, uint dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
            [PreserveSig] int OpenPropertyStore(uint stgmAccess, out IPropertyStore ppProperties);
            [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
            [PreserveSig] int GetState(out uint pdwState);
        }

        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IPropertyStore
        {
            [PreserveSig] int GetCount(out uint cProps);
            [PreserveSig] int GetAt(uint iProp, out BaoMicNative.PROPERTYKEY pkey);
            [PreserveSig] int GetValue(ref BaoMicNative.PROPERTYKEY key, out BaoMicNative.PROPVARIANT pv);
            [PreserveSig] int SetValue(ref BaoMicNative.PROPERTYKEY key, ref BaoMicNative.PROPVARIANT propvar);
            [PreserveSig] int Commit();
        }

        [ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")]
        private class PolicyConfigClientComObject { }

        [ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IPolicyConfig
        {
            [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, out IntPtr ppFormat);
            [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int bDefault, out IntPtr ppFormat);
            [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName);
            [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, IntPtr pEndpointFormat, IntPtr mixFormat);
            [PreserveSig] int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int bDefault, out long pmftDefaultPeriod, out long pmftMinimumPeriod);
            [PreserveSig] int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, IntPtr pmftPeriod);
            [PreserveSig] int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, out IntPtr pMode);
            [PreserveSig] int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, IntPtr mode);
            [PreserveSig] int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int bFxStore, ref BaoMicNative.PROPERTYKEY key, out BaoMicNative.PROPVARIANT pv);
            [PreserveSig] int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int bFxStore, ref BaoMicNative.PROPERTYKEY key, ref BaoMicNative.PROPVARIANT pv);
            [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int role);
            [PreserveSig] int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int bVisible);
        }

        private const int eCapture = 1;
        private const uint DEVICE_STATE_ACTIVE = 0x00000001;

        private static BaoMicNative.PROPERTYKEY PKEY_Device_FriendlyName = new BaoMicNative.PROPERTYKEY
        {
            fmtid = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"),
            pid = 14,
        };

        private static string GetFriendlyName(IMMDevice dev)
        {
            if (dev == null) return "";
            IPropertyStore store;
            if (dev.OpenPropertyStore(0, out store) != 0 || store == null) return "";
            BaoMicNative.PROPVARIANT pv = new BaoMicNative.PROPVARIANT();
            try
            {
                BaoMicNative.PROPERTYKEY key = PKEY_Device_FriendlyName;
                if (store.GetValue(ref key, out pv) == 0 && pv.vt == 31 && pv.p != IntPtr.Zero)
                {
                    return Marshal.PtrToStringUni(pv.p) ?? "";
                }
            }
            finally
            {
                try { BaoMicNative.PropVariantClear(ref pv); } catch { }
            }
            return "";
        }

        public static string GetCurrentDefaultCaptureId(int role, out string friendlyName)
        {
            friendlyName = "";
            try
            {
                BaoMicNative.CoInitializeEx(IntPtr.Zero, 0);
                var enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
                IMMDevice dev;
                if (enumerator.GetDefaultAudioEndpoint(eCapture, role, out dev) == 0 && dev != null)
                {
                    string id;
                    if (dev.GetId(out id) == 0 && !string.IsNullOrEmpty(id))
                    {
                        friendlyName = GetFriendlyName(dev);
                        return id;
                    }
                }
            }
            catch { }
            return null;
        }

        public static string FindActiveCaptureIdByKeyword(string keyword, out string matchedName)
        {
            matchedName = "";
            try
            {
                BaoMicNative.CoInitializeEx(IntPtr.Zero, 0);
                var enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
                IMMDeviceCollection col;
                if (enumerator.EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE, out col) != 0 || col == null)
                    return null;
                uint count;
                if (col.GetCount(out count) != 0) return null;
                for (uint i = 0; i < count; i++)
                {
                    IMMDevice dev;
                    if (col.Item(i, out dev) != 0 || dev == null) continue;
                    string name = GetFriendlyName(dev);
                    if (!string.IsNullOrEmpty(name) &&
                        name.IndexOf(keyword, StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        string id;
                        if (dev.GetId(out id) == 0 && !string.IsNullOrEmpty(id))
                        {
                            matchedName = name;
                            return id;
                        }
                    }
                }
            }
            catch { }
            return null;
        }

        public static bool SetDefaultCaptureId(string endpointId)
        {
            if (string.IsNullOrEmpty(endpointId)) return false;
            try
            {
                BaoMicNative.CoInitializeEx(IntPtr.Zero, 0);
                var policy = (IPolicyConfig)(new PolicyConfigClientComObject());
                int hr0 = policy.SetDefaultEndpoint(endpointId, 0);
                int hr1 = policy.SetDefaultEndpoint(endpointId, 1);
                int hr2 = policy.SetDefaultEndpoint(endpointId, 2);
                return hr0 == 0 || hr1 == 0 || hr2 == 0;
            }
            catch
            {
                return false;
            }
        }

        public static bool SetDefaultCaptureIdForRole(string endpointId, int role)
        {
            if (string.IsNullOrEmpty(endpointId)) return false;
            try
            {
                BaoMicNative.CoInitializeEx(IntPtr.Zero, 0);
                var policy = (IPolicyConfig)(new PolicyConfigClientComObject());
                return policy.SetDefaultEndpoint(endpointId, role) == 0;
            }
            catch
            {
                return false;
            }
        }
    }

    internal sealed class BaoMicRingBuffer
    {
        private readonly short[] _ring = new short[BaoMicConstants.RingSamples];
        private readonly object _lock = new object();
        private long _writePos;
        private ulong _lastFeedTick;
        private volatile bool _feeding;
        private double _readPos;
        private bool _primed;
        private float _lastSample;
        private float _dcPrevIn;
        private float _dcPrevOut;

        public void Reset()
        {
            lock (_lock)
            {
                Array.Clear(_ring, 0, _ring.Length);
                _writePos = 0;
                _readPos = 0;
                _primed = false;
                _lastSample = 0f;
                _dcPrevIn = 0f;
                _dcPrevOut = 0f;
                _feeding = true;
                _lastFeedTick = BaoMicNative.GetTickCount64();
            }
        }

        public void Stop()
        {
            lock (_lock)
            {
                _feeding = false;
                _primed = false;
            }
        }

        public void WritePcm(byte[] raw, int byteCount, int sampleRate, int channels)
        {
            if (raw == null || byteCount < 2) return;
            int ch = channels >= 2 ? 2 : 1;
            int frames = byteCount / (2 * ch);
            if (frames <= 0) return;

            lock (_lock)
            {
                _feeding = true;
                _lastFeedTick = BaoMicNative.GetTickCount64();
                long wp = _writePos;
                int mask = BaoMicConstants.RingSamples - 1;

                if (sampleRate == 48000)
                {
                    for (int i = 0; i < frames; i++)
                    {
                        short s;
                        if (ch == 1)
                        {
                            s = BaoBin.ReadI16LE(raw, i * 2);
                        }
                        else
                        {
                            int l = BaoBin.ReadI16LE(raw, i * 4);
                            int r = BaoBin.ReadI16LE(raw, i * 4 + 2);
                            s = (short)((l + r) / 2);
                        }
                        _ring[(int)(wp & mask)] = s;
                        wp++;
                    }
                }
                else
                {
                    int outFrames = (int)Math.Max(1, Math.Round((double)frames * 48000.0 / sampleRate));
                    double step = (double)frames / outFrames;
                    for (int o = 0; o < outFrames; o++)
                    {
                        double srcPos = o * step;
                        int idx0 = (int)srcPos;
                        if (idx0 >= frames) idx0 = frames - 1;
                        int idx1 = idx0 + 1 < frames ? idx0 + 1 : idx0;
                        double frac = srcPos - idx0;
                        short s0 = ch == 1
                            ? BaoBin.ReadI16LE(raw, idx0 * 2)
                            : (short)((BaoBin.ReadI16LE(raw, idx0 * 4) + BaoBin.ReadI16LE(raw, idx0 * 4 + 2)) / 2);
                        short s1 = ch == 1
                            ? BaoBin.ReadI16LE(raw, idx1 * 2)
                            : (short)((BaoBin.ReadI16LE(raw, idx1 * 4) + BaoBin.ReadI16LE(raw, idx1 * 4 + 2)) / 2);
                        int interp = (int)Math.Round(s0 + (s1 - s0) * frac);
                        if (interp > 32767) interp = 32767;
                        else if (interp < -32768) interp = -32768;
                        _ring[(int)(wp & mask)] = (short)interp;
                        wp++;
                    }
                }
                _writePos = wp;
            }
        }

        public void ReadCaptureStereo16le(byte[] dst, int totalBytes, bool captureActive, float gain)
        {
            if (totalBytes <= 0) return;
            Array.Clear(dst, 0, totalBytes);
            if (!captureActive || gain <= 0.00001f)
            {
                lock (_lock)
                {
                    _primed = false;
                    _lastSample = 0f;
                }
                return;
            }

            int stereoFrames = totalBytes / 4;
            lock (_lock)
            {
                ulong nowTick = BaoMicNative.GetTickCount64();
                bool fresh = _feeding && _writePos > 0 &&
                    (nowTick >= _lastFeedTick ? (nowTick - _lastFeedTick) <= 550UL : true);
                if (!fresh)
                {
                    _primed = false;
                    FadeOutTail(dst, stereoFrames);
                    return;
                }

                if (!_primed)
                {
                    if (_writePos >= 1440)
                    {
                        _readPos = _writePos - 1440;
                        _primed = true;
                    }
                    else
                    {
                        FadeOutTail(dst, stereoFrames);
                        return;
                    }
                }

                double avail = _writePos - _readPos;
                if (avail < 2.0)
                {
                    _primed = false;
                    FadeOutTail(dst, stereoFrames);
                    return;
                }
                if (avail > 9600.0)
                {
                    _readPos = _writePos - 1680.0;
                    avail = 1680.0;
                }

                double rate = 1.0 + (avail - 1680.0) * 0.0000015;
                if (rate < 0.997) rate = 0.997;
                else if (rate > 1.003) rate = 1.003;

                int mask = BaoMicConstants.RingSamples - 1;
                float totalGain = 1.15f * gain;

                for (int i = 0; i < stereoFrames; i++)
                {
                    if (_readPos + 1.0 >= _writePos)
                    {
                        _primed = false;
                        break;
                    }
                    long idx0 = (long)_readPos;
                    double frac = _readPos - idx0;
                    short s0 = _ring[(int)(idx0 & mask)];
                    short s1 = _ring[(int)((idx0 + 1) & mask)];
                    float raw = (float)(s0 + (s1 - s0) * frac);

                    float hp = raw - _dcPrevIn + 0.9985f * _dcPrevOut;
                    _dcPrevIn = raw;
                    _dcPrevOut = hp;

                    float boosted = hp * totalGain;
                    float absVal = Math.Abs(boosted);
                    if (absVal > 24000f)
                    {
                        float comp = 24000f + 8500f * (float)Math.Tanh((absVal - 24000f) / 8500.0);
                        boosted = boosted >= 0f ? comp : -comp;
                    }
                    _lastSample = boosted;
                    int clamped = (int)Math.Round(boosted);
                    if (clamped > 32767) clamped = 32767;
                    else if (clamped < -32768) clamped = -32768;
                    short pcm = (short)clamped;

                    int off = i * 4;
                    BaoBin.WriteI16LE(dst, off, pcm);
                    BaoBin.WriteI16LE(dst, off + 2, pcm);
                    _readPos += rate;
                }
            }
        }

        private void FadeOutTail(byte[] dst, int stereoFrames)
        {
            if (Math.Abs(_lastSample) < 1f)
            {
                _lastSample = 0f;
                return;
            }
            int limit = Math.Min(stereoFrames, 32);
            for (int i = 0; i < limit; i++)
            {
                _lastSample *= 0.84f;
                int c = (int)Math.Round(_lastSample);
                if (c > 32767) c = 32767;
                else if (c < -32768) c = -32768;
                short pcm = (short)c;
                int off = i * 4;
                BaoBin.WriteI16LE(dst, off, pcm);
                BaoBin.WriteI16LE(dst, off + 2, pcm);
            }
            if (Math.Abs(_lastSample) < 2f) _lastSample = 0f;
        }
    }

    internal sealed class BaoUac2Device
    {
        public const byte DESC_DEVICE = 0x01;
        public const byte DESC_CONFIGURATION = 0x02;
        public const byte DESC_STRING = 0x03;
        public const byte DESC_INTERFACE = 0x04;
        public const byte DESC_ENDPOINT = 0x05;
        public const byte DESC_IAD = 0x0B;
        public const byte DESC_CS_INTERFACE = 0x24;
        public const byte DESC_CS_ENDPOINT = 0x25;

        public const byte REQ_GET_STATUS = 0x00;
        public const byte REQ_CLEAR_FEATURE = 0x01;
        public const byte REQ_SET_FEATURE = 0x03;
        public const byte REQ_SET_ADDRESS = 0x05;
        public const byte REQ_GET_DESCRIPTOR = 0x06;
        public const byte REQ_GET_CONFIGURATION = 0x08;
        public const byte REQ_SET_CONFIGURATION = 0x09;
        public const byte REQ_GET_INTERFACE = 0x0A;
        public const byte REQ_SET_INTERFACE = 0x0B;
        public const byte REQ_SYNCH_FRAME = 0x0C;

        private const byte IP_VERSION_02_00 = 0x20;
        private const byte CLOCK_SOURCE_ID = 9;
        private const byte REC_INPUT_TERMINAL_ID = 4;
        private const byte REC_FEATURE_UNIT_ID = 5;
        private const byte REC_OUTPUT_TERMINAL_ID = 6;

        private const byte AUDIO_CUR = 0x01;
        private const byte AUDIO_RANGE = 0x02;
        private const byte CS_SAM_FREQ_CONTROL = 0x01;
        private const byte CS_CLOCK_VALID_CONTROL = 0x02;
        private const byte FU_MUTE_CONTROL = 0x01;
        private const byte FU_VOLUME_CONTROL = 0x02;

        private const uint SAMPLE_RATE = 48000;
        public const int PACKET_BYTES = 48 * 2 * 2;
        public const int STALL = -32;

        private const short VOL_MIN = -18 * 256;
        private const short VOL_MAX = 18 * 256;
        private const short VOL_RES = 128;
        private const short VOL_SILENT = short.MinValue;

        private readonly byte[] _deviceDesc;
        private readonly byte[] _configDesc;
        private readonly Dictionary<byte, byte[]> _strings = new Dictionary<byte, byte[]>();
        private readonly object _stateLock = new object();
        private readonly BaoMicRingBuffer _ring;

        private byte _configuration;
        private byte _altInterface1;
        private bool _mute;
        private short _volume = 0; // 0 dB unity default

        public BaoUac2Device(BaoMicRingBuffer ring)
        {
            _ring = ring;
            _deviceDesc = BuildDeviceDescriptor();
            _configDesc = BuildConfigDescriptor();
            _strings[0] = new byte[] { 4, DESC_STRING, 0x09, 0x04 };
            _strings[1] = BuildStringDescriptor(BaoMicConstants.ManufacturerName);
            _strings[2] = BuildStringDescriptor(BaoMicConstants.ProductName);
            _strings[3] = BuildStringDescriptor(BaoMicConstants.DeviceSerial);
        }

        public bool CaptureActive
        {
            get { lock (_stateLock) return _configuration == 1 && _altInterface1 == 1; }
        }

        public float CurrentGain
        {
            get
            {
                lock (_stateLock)
                {
                    if (_mute || _volume == VOL_SILENT) return 0f;
                    if (_volume == 0) return 1f;
                    return (float)Math.Pow(10.0, (_volume / 256.0) / 20.0);
                }
            }
        }

        public void ResetSession()
        {
            lock (_stateLock)
            {
                _configuration = 0;
                _altInterface1 = 0;
            }
        }

        public int HandleControl(byte reqType, byte req, ushort value, ushort index, ushort length, byte[] outData, out byte[] replyData)
        {
            replyData = new byte[0];
            bool isStandard = (reqType & 0x60) == 0x00;
            if (isStandard)
            {
                switch (req)
                {
                    case REQ_GET_DESCRIPTOR:
                    {
                        byte descType = (byte)(value >> 8);
                        byte descIdx = (byte)(value & 0xFF);
                        byte[] raw = null;
                        if (descType == DESC_DEVICE && descIdx == 0) raw = _deviceDesc;
                        else if (descType == DESC_CONFIGURATION && descIdx == 0) raw = _configDesc;
                        else if (descType == DESC_STRING) _strings.TryGetValue(descIdx, out raw);
                        if (raw == null) return STALL;
                        replyData = Truncate(raw, length);
                        return 0;
                    }
                    case REQ_SET_ADDRESS:
                        return 0;
                    case REQ_SET_CONFIGURATION:
                    {
                        byte cfg = (byte)(value & 0xFF);
                        if (cfg > 1) return STALL;
                        lock (_stateLock)
                        {
                            _configuration = cfg;
                            _altInterface1 = 0;
                        }
                        return 0;
                    }
                    case REQ_GET_CONFIGURATION:
                    {
                        byte cfg;
                        lock (_stateLock) cfg = _configuration;
                        replyData = Truncate(new byte[] { cfg }, length);
                        return 0;
                    }
                    case REQ_SET_INTERFACE:
                    {
                        byte iface = (byte)(index & 0xFF);
                        byte alt = (byte)(value & 0xFF);
                        lock (_stateLock)
                        {
                            if (_configuration != 1 || iface > 1 || (iface == 0 && alt != 0) || (iface == 1 && alt > 1))
                                return STALL;
                            if (iface == 1) _altInterface1 = alt;
                        }
                        return 0;
                    }
                    case REQ_GET_INTERFACE:
                    {
                        byte iface = (byte)(index & 0xFF);
                        lock (_stateLock)
                        {
                            if (iface == 0) { replyData = Truncate(new byte[] { 0 }, length); return 0; }
                            if (iface == 1) { replyData = Truncate(new byte[] { _altInterface1 }, length); return 0; }
                        }
                        return STALL;
                    }
                    case REQ_GET_STATUS:
                    case REQ_SYNCH_FRAME:
                        replyData = Truncate(new byte[] { 0, 0 }, length);
                        return 0;
                    case REQ_CLEAR_FEATURE:
                    case REQ_SET_FEATURE:
                        return 0;
                    default:
                        return STALL;
                }
            }

            if ((reqType & 0x60) != 0x20) return STALL;
            int recipient = reqType & 0x1F;
            bool isGet = (reqType & 0x80) != 0;
            byte entityId = (byte)(index >> 8);
            byte ifaceNum = (byte)(index & 0xFF);
            byte control = (byte)(value >> 8);
            byte channel = (byte)(value & 0xFF);

            if (recipient != 0x01 || ifaceNum != 0 || channel != 0) return STALL;

            if (entityId == CLOCK_SOURCE_ID)
            {
                if (control == CS_SAM_FREQ_CONTROL && req == AUDIO_CUR && isGet)
                {
                    byte[] b = new byte[4];
                    BaoBin.WriteU32LE(b, 0, SAMPLE_RATE);
                    replyData = Truncate(b, length);
                    return 0;
                }
                if (control == CS_SAM_FREQ_CONTROL && req == AUDIO_RANGE && isGet)
                {
                    byte[] range = new byte[14];
                    BaoBin.WriteU16LE(range, 0, 1);
                    BaoBin.WriteU32LE(range, 2, SAMPLE_RATE);
                    BaoBin.WriteU32LE(range, 6, SAMPLE_RATE);
                    BaoBin.WriteU32LE(range, 10, 0);
                    replyData = Truncate(range, length);
                    return 0;
                }
                if (control == CS_SAM_FREQ_CONTROL && req == AUDIO_CUR && !isGet)
                {
                    if (outData != null && outData.Length >= 4 && BaoBin.ReadU32LE(outData, 0) == SAMPLE_RATE)
                        return 0;
                    return STALL;
                }
                if (control == CS_CLOCK_VALID_CONTROL && req == AUDIO_CUR && isGet)
                {
                    replyData = Truncate(new byte[] { 1 }, length);
                    return 0;
                }
                return STALL;
            }

            if (entityId == REC_FEATURE_UNIT_ID)
            {
                if (control == FU_MUTE_CONTROL && req == AUDIO_CUR && isGet)
                {
                    byte m;
                    lock (_stateLock) m = _mute ? (byte)1 : (byte)0;
                    replyData = Truncate(new byte[] { m }, length);
                    return 0;
                }
                if (control == FU_MUTE_CONTROL && req == AUDIO_CUR && !isGet)
                {
                    if (outData != null && outData.Length >= 1)
                    {
                        lock (_stateLock) _mute = outData[0] != 0;
                    }
                    return 0;
                }
                if (control == FU_VOLUME_CONTROL && req == AUDIO_CUR && isGet)
                {
                    short v;
                    lock (_stateLock) v = _volume;
                    byte[] b = new byte[2];
                    BaoBin.WriteI16LE(b, 0, v);
                    replyData = Truncate(b, length);
                    return 0;
                }
                if (control == FU_VOLUME_CONTROL && req == AUDIO_CUR && !isGet)
                {
                    if (outData != null && outData.Length >= 2)
                    {
                        short raw = BaoBin.ReadI16LE(outData, 0);
                        short clamped = raw == VOL_SILENT
                            ? VOL_SILENT
                            : (raw < VOL_MIN ? VOL_MIN : (raw > VOL_MAX ? VOL_MAX : raw));
                        lock (_stateLock) _volume = clamped;
                    }
                    return 0;
                }
                if (control == FU_VOLUME_CONTROL && req == AUDIO_RANGE && isGet)
                {
                    byte[] range = new byte[8];
                    BaoBin.WriteU16LE(range, 0, 1);
                    BaoBin.WriteI16LE(range, 2, VOL_MIN);
                    BaoBin.WriteI16LE(range, 4, VOL_MAX);
                    BaoBin.WriteI16LE(range, 6, VOL_RES);
                    replyData = Truncate(range, length);
                    return 0;
                }
            }
            return STALL;
        }

        public void ReadCaptureUrb(byte[] dst, int totalBytes)
        {
            _ring.ReadCaptureStereo16le(dst, totalBytes, CaptureActive, CurrentGain);
        }

        private static byte[] BuildDeviceDescriptor()
        {
            byte[] b = new byte[18];
            b[0] = 18;
            b[1] = DESC_DEVICE;
            BaoBin.WriteU16LE(b, 2, 0x0200);
            b[4] = 0xEF;
            b[5] = 0x02;
            b[6] = 0x01;
            b[7] = 64;
            BaoBin.WriteU16LE(b, 8, BaoMicConstants.VendorId);
            BaoBin.WriteU16LE(b, 10, BaoMicConstants.ProductId);
            BaoBin.WriteU16LE(b, 12, 0x0100);
            b[14] = 1;
            b[15] = 2;
            b[16] = 3;
            b[17] = 1;
            return b;
        }

        private static byte[] BuildConfigDescriptor()
        {
            var b = new List<byte>(140);
            b.AddRange(new byte[] { 9, DESC_CONFIGURATION, 0, 0, 2, 1, 0, 0x80, 50 });
            b.AddRange(new byte[] { 8, DESC_IAD, 0, 2, 0x01, 0x00, IP_VERSION_02_00, 0 });
            b.AddRange(new byte[] { 9, DESC_INTERFACE, 0, 0, 0, 0x01, 0x01, IP_VERSION_02_00, 0 });
            int acStart = b.Count;
            b.AddRange(new byte[] { 9, DESC_CS_INTERFACE, 0x01, 0x00, 0x02, 0x04, 0, 0, 0x00 });
            b.AddRange(new byte[] { 8, DESC_CS_INTERFACE, 0x0A, CLOCK_SOURCE_ID, 0x05, 0x05, 0, 0 });
            b.AddRange(new byte[] {
                17, DESC_CS_INTERFACE, 0x02, REC_INPUT_TERMINAL_ID,
                0x01, 0x02,
                0, CLOCK_SOURCE_ID, 2,
                0x03, 0x00, 0x00, 0x00,
                0, 0, 0, 0
            });
            b.AddRange(new byte[] {
                18, DESC_CS_INTERFACE, 0x06, REC_FEATURE_UNIT_ID, REC_INPUT_TERMINAL_ID,
                0x0F, 0x00, 0x00, 0x00,
                0, 0, 0, 0,
                0, 0, 0, 0,
                0
            });
            b.AddRange(new byte[] {
                12, DESC_CS_INTERFACE, 0x03, REC_OUTPUT_TERMINAL_ID,
                0x01, 0x01,
                0, REC_FEATURE_UNIT_ID, CLOCK_SOURCE_ID, 0, 0, 0
            });
            ushort acLen = (ushort)(b.Count - acStart);
            b[acStart + 6] = (byte)(acLen & 0xFF);
            b[acStart + 7] = (byte)(acLen >> 8);

            b.AddRange(new byte[] { 9, DESC_INTERFACE, 1, 0, 0, 0x01, 0x02, IP_VERSION_02_00, 0 });
            b.AddRange(new byte[] { 9, DESC_INTERFACE, 1, 1, 1, 0x01, 0x02, IP_VERSION_02_00, 0 });
            b.AddRange(new byte[] {
                16, DESC_CS_INTERFACE, 0x01, REC_OUTPUT_TERMINAL_ID, 0x00, 0x01,
                0x01, 0x00, 0x00, 0x00,
                2,
                0x03, 0x00, 0x00, 0x00,
                0
            });
            b.AddRange(new byte[] { 6, DESC_CS_INTERFACE, 0x02, 0x01, 2, 16 });
            b.AddRange(new byte[] {
                7, DESC_ENDPOINT, 0x81, 0x0D,
                (byte)(PACKET_BYTES & 0xFF), (byte)(PACKET_BYTES >> 8),
                1
            });
            b.AddRange(new byte[] { 8, DESC_CS_ENDPOINT, 0x01, 0x00, 0x00, 0x00, 0, 0 });

            byte[] arr = b.ToArray();
            BaoBin.WriteU16LE(arr, 2, (ushort)arr.Length);
            return arr;
        }

        private static byte[] BuildStringDescriptor(string text)
        {
            byte[] utf16 = Encoding.Unicode.GetBytes(text);
            int len = Math.Min(254, 2 + utf16.Length);
            byte[] b = new byte[len];
            b[0] = (byte)len;
            b[1] = DESC_STRING;
            Buffer.BlockCopy(utf16, 0, b, 2, len - 2);
            return b;
        }

        private static byte[] Truncate(byte[] src, ushort maxLen)
        {
            if (src.Length <= maxLen) return src;
            byte[] dst = new byte[maxLen];
            Buffer.BlockCopy(src, 0, dst, 0, maxLen);
            return dst;
        }
    }

    internal sealed class BaoUsbIpMicServer : IDisposable
    {
        private const ushort USBIP_VERSION = 0x0111;
        private const ushort OP_REQ_IMPORT = 0x8003;
        private const ushort OP_REP_IMPORT = 0x0003;
        private const ushort OP_REQ_DEVLIST = 0x8005;
        private const ushort OP_REP_DEVLIST = 0x0005;

        private const uint CMD_SUBMIT = 1;
        private const uint CMD_UNLINK = 2;
        private const uint RET_SUBMIT = 3;
        private const uint RET_UNLINK = 4;
        private const uint DIR_OUT = 0;
        private const uint DIR_IN = 1;
        private const uint SPEED_FULL = 2;
        private const uint NO_ISO_PACKETS = 0xFFFFFFFF;
        private const int STATUS_CONN_RESET = -104;
        private const int STATUS_PIPE = -32;
        private const ulong TICKS_PER_FRAME = 10000UL;

        private struct IsoPacketDesc
        {
            public uint Offset;
            public uint Length;
            public uint ActualLength;
            public int Status;
        }

        private sealed class PendingIsoJob
        {
            public uint Sequence;
            public uint TransferBufferLength;
            public uint StartFrame;
            public ulong EndFrame;
            public IsoPacketDesc[] Packets;
            public volatile bool Cancelled;
        }

        private readonly BaoUac2Device _device;
        private TcpListener _listener;
        private volatile bool _stopping;
        private readonly object _clientsLock = new object();
        private readonly List<TcpClient> _clients = new List<TcpClient>();
        private TcpClient _activeImportClient;

        public int Port { get; private set; }
        public BaoUac2Device Device { get { return _device; } }

        public BaoUsbIpMicServer(BaoUac2Device device)
        {
            _device = device;
        }

        public bool Start()
        {
            for (int p = BaoMicConstants.BaseListenPort; p <= BaoMicConstants.BaseListenPort + 16; p++)
            {
                try
                {
                    var listener = new TcpListener(IPAddress.Loopback, p);
                    listener.Start();
                    _listener = listener;
                    Port = p;
                    var acceptThread = new Thread(AcceptLoop) { IsBackground = true, Name = "BaoUsbIpAccept" };
                    acceptThread.Start();
                    return true;
                }
                catch (SocketException) { }
            }
            return false;
        }

        private void AcceptLoop()
        {
            while (!_stopping)
            {
                TcpClient client;
                try
                {
                    client = _listener.AcceptTcpClient();
                }
                catch
                {
                    if (_stopping) return;
                    continue;
                }
                client.NoDelay = true;
                lock (_clientsLock) _clients.Add(client);
                TcpClient captured = client;
                var t = new Thread(() => ServeConnection(captured)) { IsBackground = true, Name = "BaoUsbIpSession" };
                t.Start();
            }
        }

        private void ServeConnection(TcpClient client)
        {
            try
            {
                client.NoDelay = true;
                try { client.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true); }
                catch { }
                NetworkStream stream = client.GetStream();
                stream.ReadTimeout = 15000;
                stream.WriteTimeout = 15000;

                byte[] opHdr = new byte[8];
                if (!ReadExact(stream, opHdr, 8)) return;
                ushort ver = BaoBin.ReadU16BE(opHdr, 0);
                ushort code = BaoBin.ReadU16BE(opHdr, 2);
                if (ver != USBIP_VERSION) return;

                if (code == OP_REQ_DEVLIST)
                {
                    byte[] reply = BuildDevListReply();
                    stream.Write(reply, 0, reply.Length);
                    stream.Flush();
                    return;
                }

                if (code == OP_REQ_IMPORT)
                {
                    byte[] busRaw = new byte[32];
                    if (!ReadExact(stream, busRaw, 32)) return;
                    string busId = BaoBin.ReadAsciiZ(busRaw, 0, 32);
                    if (busId != BaoMicConstants.BusId)
                    {
                        byte[] err = new byte[8];
                        WriteOpHeader(err, OP_REP_IMPORT, 1);
                        stream.Write(err, 0, 8);
                        return;
                    }

                    lock (_clientsLock)
                    {
                        if (_activeImportClient != null)
                        {
                            byte[] busy = new byte[8];
                            WriteOpHeader(busy, OP_REP_IMPORT, 2);
                            stream.Write(busy, 0, 8);
                            stream.Flush();
                            return;
                        }
                        _activeImportClient = client;
                    }

                    try
                    {
                        _device.ResetSession();
                        byte[] okReply = new byte[8 + 312];
                        WriteOpHeader(okReply, OP_REP_IMPORT, 0);
                        WriteUsbDeviceRecord(okReply, 8);
                        stream.Write(okReply, 0, okReply.Length);
                        stream.Flush();

                        stream.ReadTimeout = Timeout.Infinite;
                        stream.WriteTimeout = Timeout.Infinite;
                        client.ReceiveTimeout = 0;
                        client.SendTimeout = 0;
                        HandleUrbs(stream);
                    }
                    finally
                    {
                        lock (_clientsLock)
                        {
                            if (_activeImportClient == client)
                                _activeImportClient = null;
                        }
                    }
                }
            }
            catch
            {
            }
            finally
            {
                lock (_clientsLock) _clients.Remove(client);
                try { client.Close(); } catch { }
            }
        }

        private void HandleUrbs(NetworkStream stream)
        {
            object writeLock = new object();
            object schedLock = new object();
            var pending = new Dictionary<uint, PendingIsoJob>();
            var isoQueue = new Queue<PendingIsoJob>();
            var isoSignal = new AutoResetEvent(false);
            ulong isoNextFrame = 0;
            bool sessionStopping = false;

            BaoMicNative.timeBeginPeriod(1);
            Thread isoWorker = new Thread(() =>
            {
                byte[] audioBuf = new byte[64 * 1024];
                byte[] frameBuf = new byte[48 + 64 * 1024 + 4096];
                try
                {
                    while (true)
                    {
                        PendingIsoJob job = null;
                        lock (schedLock)
                        {
                            if (isoQueue.Count > 0)
                                job = isoQueue.Dequeue();
                            else if (sessionStopping)
                                return;
                        }
                        if (job == null)
                        {
                            isoSignal.WaitOne(20);
                            continue;
                        }

                        if (!job.Cancelled && !WaitBusFrame(job.EndFrame, () => job.Cancelled || sessionStopping, isoSignal))
                        {
                            job.Cancelled = true;
                        }

                        int payloadLen = ComputeIsoPayloadLength(job.TransferBufferLength, job.Packets);
                        if (audioBuf.Length < payloadLen) audioBuf = new byte[payloadLen];
                        if (!job.Cancelled)
                        {
                            _device.ReadCaptureUrb(audioBuf, payloadLen);
                            int rem = payloadLen;
                            for (int i = 0; i < job.Packets.Length; i++)
                            {
                                int want = Math.Min((int)job.Packets[i].Length, rem);
                                job.Packets[i].ActualLength = (uint)want;
                                job.Packets[i].Status = 0;
                                rem -= want;
                            }
                        }

                        lock (writeLock)
                        {
                            bool claimed;
                            lock (schedLock)
                            {
                                claimed = pending.Remove(job.Sequence);
                                if (pending.Count == 0 && job.Cancelled)
                                    isoNextFrame = 0;
                            }
                            if (!claimed) continue;

                            int status = job.Cancelled ? STATUS_CONN_RESET : 0;
                            int actual = status == 0 ? payloadLen : 0;
                            uint errCount = status == 0 ? 0U : (uint)job.Packets.Length;
                            if (status != 0)
                            {
                                for (int i = 0; i < job.Packets.Length; i++)
                                {
                                    job.Packets[i].ActualLength = 0;
                                    job.Packets[i].Status = status;
                                }
                            }
                            int wireBytes = EncodeRetSubmit(
                                ref frameBuf, job.Sequence, status, (uint)actual,
                                job.StartFrame, (uint)job.Packets.Length, errCount,
                                audioBuf, actual, job.Packets);
                            try
                            {
                                stream.Write(frameBuf, 0, wireBytes);
                            }
                            catch { return; }
                        }
                    }
                }
                finally
                {
                    BaoMicNative.timeEndPeriod(1);
                }
            })
            {
                IsBackground = true,
                Priority = ThreadPriority.Highest,
                Name = "BaoUsbIpIsoIn"
            };
            isoWorker.Start();

            byte[] basicBuf = new byte[20];
            byte[] subBuf = new byte[28];
            byte[] unlinkBuf = new byte[28];
            byte[] syncReplyBuf = new byte[4096];

            try
            {
                while (!_stopping)
                {
                    if (!ReadExact(stream, basicBuf, 20)) break;
                    uint cmd = BaoBin.ReadU32BE(basicBuf, 0);
                    uint seq = BaoBin.ReadU32BE(basicBuf, 4);
                    uint dir = BaoBin.ReadU32BE(basicBuf, 12);
                    uint ep = BaoBin.ReadU32BE(basicBuf, 16);

                    if (cmd == CMD_SUBMIT)
                    {
                        if (!ReadExact(stream, subBuf, 28)) break;
                        uint transferLen = BaoBin.ReadU32BE(subBuf, 4);
                        uint startFrame = BaoBin.ReadU32BE(subBuf, 8);
                        uint numPkts = BaoBin.ReadU32BE(subBuf, 12);
                        if (transferLen > 16 * 1024 * 1024) break;

                        byte[] outData = new byte[0];
                        if (dir == DIR_OUT && transferLen > 0)
                        {
                            outData = new byte[transferLen];
                            if (!ReadExact(stream, outData, (int)transferLen)) break;
                        }

                        bool isIso = numPkts != NO_ISO_PACKETS && numPkts != 0;
                        IsoPacketDesc[] isoPkts = new IsoPacketDesc[0];
                        if (isIso)
                        {
                            if (numPkts > 4096) break;
                            byte[] pktRaw = new byte[numPkts * 16];
                            if (!ReadExact(stream, pktRaw, pktRaw.Length)) break;
                            isoPkts = new IsoPacketDesc[numPkts];
                            for (int i = 0; i < numPkts; i++)
                            {
                                int o = i * 16;
                                isoPkts[i].Offset = BaoBin.ReadU32BE(pktRaw, o);
                                isoPkts[i].Length = BaoBin.ReadU32BE(pktRaw, o + 4);
                                isoPkts[i].ActualLength = BaoBin.ReadU32BE(pktRaw, o + 8);
                                isoPkts[i].Status = BaoBin.ReadI32BE(pktRaw, o + 12);
                            }
                        }

                        if (ep == 0)
                        {
                            byte reqType = subBuf[20];
                            byte req = subBuf[21];
                            ushort wValue = BaoBin.ReadU16LE(subBuf, 22);
                            ushort wIndex = BaoBin.ReadU16LE(subBuf, 24);
                            ushort wLength = BaoBin.ReadU16LE(subBuf, 26);

                            byte[] inData;
                            int status = _device.HandleControl(reqType, req, wValue, wIndex, wLength, outData, out inData);
                            if (status == 0)
                            {
                                bool isHaltClear = reqType == 0x02 && req == BaoUac2Device.REQ_CLEAR_FEATURE && wValue == 0;
                                bool isCfgOrIface = (reqType == 0x01 && req == BaoUac2Device.REQ_SET_INTERFACE) ||
                                                    (reqType == 0x00 && req == BaoUac2Device.REQ_SET_CONFIGURATION);
                                if (isHaltClear || isCfgOrIface)
                                {
                                    lock (schedLock)
                                    {
                                        if (pending.Count == 0) isoNextFrame = 0;
                                    }
                                }
                            }

                            int actual;
                            byte[] payload;
                            int wirePayloadBytes;
                            if (status != 0)
                            {
                                actual = 0;
                                payload = new byte[0];
                                wirePayloadBytes = 0;
                            }
                            else if (dir == DIR_OUT)
                            {
                                actual = outData.Length;
                                payload = new byte[0];
                                wirePayloadBytes = 0;
                            }
                            else
                            {
                                actual = Math.Min(inData.Length, (int)transferLen);
                                payload = inData;
                                wirePayloadBytes = actual;
                            }

                            lock (writeLock)
                            {
                                int n = EncodeRetSubmit(
                                    ref syncReplyBuf, seq, status, (uint)actual,
                                    0, NO_ISO_PACKETS, 0, payload, wirePayloadBytes, new IsoPacketDesc[0]);
                                stream.Write(syncReplyBuf, 0, n);
                            }
                            continue;
                        }

                        if (ep == 1 && dir == DIR_IN && isIso)
                        {
                            ulong coarse;
                            ulong precise;
                            GetHostBusTicks(out coarse, out precise);
                            ulong curFrame = coarse / TICKS_PER_FRAME;
                            uint clampedPkts = Math.Min(numPkts, 255U);

                            lock (schedLock)
                            {
                                ulong sFrame = (isoNextFrame > curFrame) ? isoNextFrame : (curFrame + 1UL);
                                ulong eFrame = sFrame + clampedPkts;
                                isoNextFrame = eFrame;

                                var job = new PendingIsoJob
                                {
                                    Sequence = seq,
                                    TransferBufferLength = transferLen,
                                    StartFrame = (uint)sFrame,
                                    EndFrame = eFrame,
                                    Packets = isoPkts
                                };
                                PendingIsoJob prev;
                                if (pending.TryGetValue(seq, out prev))
                                    prev.Cancelled = true;
                                pending[seq] = job;
                                isoQueue.Enqueue(job);
                            }
                            isoSignal.Set();
                            continue;
                        }

                        for (int i = 0; i < isoPkts.Length; i++)
                        {
                            isoPkts[i].ActualLength = 0;
                            isoPkts[i].Status = STATUS_PIPE;
                        }
                        lock (writeLock)
                        {
                            int n = EncodeRetSubmit(
                                ref syncReplyBuf, seq, STATUS_PIPE, 0,
                                isIso ? startFrame : 0, isIso ? (uint)isoPkts.Length : NO_ISO_PACKETS,
                                (uint)isoPkts.Length, new byte[0], 0, isoPkts);
                            stream.Write(syncReplyBuf, 0, n);
                        }
                    }
                    else if (cmd == CMD_UNLINK)
                    {
                        if (!ReadExact(stream, unlinkBuf, 28)) break;
                        uint targetSeq = BaoBin.ReadU32BE(unlinkBuf, 0);
                        lock (writeLock)
                        {
                            bool found = false;
                            lock (schedLock)
                            {
                                PendingIsoJob job;
                                if (pending.TryGetValue(targetSeq, out job))
                                {
                                    pending.Remove(targetSeq);
                                    job.Cancelled = true;
                                    found = true;
                                    if (pending.Count == 0) isoNextFrame = 0;
                                }
                            }
                            if (found) isoSignal.Set();

                            byte[] ulReply = new byte[48];
                            BaoBin.WriteU32BE(ulReply, 0, RET_UNLINK);
                            BaoBin.WriteU32BE(ulReply, 4, seq);
                            BaoBin.WriteI32BE(ulReply, 20, found ? STATUS_CONN_RESET : 0);
                            stream.Write(ulReply, 0, 48);
                        }
                    }
                    else
                    {
                        break;
                    }
                }
            }
            finally
            {
                lock (schedLock)
                {
                    sessionStopping = true;
                    foreach (var kv in pending.Values) kv.Cancelled = true;
                }
                isoSignal.Set();
                try { isoWorker.Join(2000); } catch { }
                isoSignal.Dispose();
                _device.ResetSession();
            }
        }

        private static bool WaitBusFrame(ulong endFrame, Func<bool> isCancelled, AutoResetEvent wakeEvent)
        {
            ulong targetTicks = endFrame * TICKS_PER_FRAME;
            while (true)
            {
                if (isCancelled()) return false;
                ulong coarse;
                ulong precise;
                GetHostBusTicks(out coarse, out precise);
                if (coarse / TICKS_PER_FRAME >= endFrame) return true;

                if (precise + 25000UL < targetTicks)
                {
                    int sleepMs = (int)Math.Min(15UL, (targetTicks - precise) / 10000UL - 1UL);
                    if (sleepMs > 0) wakeEvent.WaitOne(sleepMs);
                }
                else
                {
                    Thread.Sleep(1);
                }
            }
        }

        private static void GetHostBusTicks(out ulong coarse, out ulong precise)
        {
            try
            {
                BaoMicNative.QueryInterruptTimePrecise(out precise);
                BaoMicNative.QueryInterruptTime(out coarse);
                if (coarse > precise) coarse = precise;
            }
            catch
            {
                ulong fallback = (ulong)(Stopwatch.GetTimestamp() * 10000000.0 / Stopwatch.Frequency);
                coarse = fallback;
                precise = fallback;
            }
        }

        private static int ComputeIsoPayloadLength(uint transferLen, IsoPacketDesc[] packets)
        {
            if (packets == null || packets.Length == 0) return (int)transferLen;
            long sum = 0;
            for (int i = 0; i < packets.Length; i++) sum += packets[i].Length;
            if (transferLen > 0 && sum > transferLen) sum = transferLen;
            return (int)Math.Min(sum, 16 * 1024 * 1024);
        }

        private static int EncodeRetSubmit(
            ref byte[] dst, uint seq, int status, uint actualLen,
            uint startFrame, uint numPkts, uint errCount,
            byte[] data, int dataBytes, IsoPacketDesc[] packets)
        {
            int copyBytes = (data != null && dataBytes > 0) ? Math.Min(dataBytes, data.Length) : 0;
            int isoCount = (numPkts != NO_ISO_PACKETS && packets != null) ? packets.Length : 0;
            int total = 48 + copyBytes + isoCount * 16;
            if (dst.Length < total) dst = new byte[total];
            Array.Clear(dst, 0, 48);
            BaoBin.WriteU32BE(dst, 0, RET_SUBMIT);
            BaoBin.WriteU32BE(dst, 4, seq);
            BaoBin.WriteI32BE(dst, 20, status);
            BaoBin.WriteU32BE(dst, 24, actualLen);
            BaoBin.WriteU32BE(dst, 28, startFrame);
            BaoBin.WriteU32BE(dst, 32, numPkts);
            BaoBin.WriteU32BE(dst, 36, errCount);
            if (copyBytes > 0)
                Buffer.BlockCopy(data, 0, dst, 48, copyBytes);
            int pOff = 48 + copyBytes;
            for (int i = 0; i < isoCount; i++)
            {
                BaoBin.WriteU32BE(dst, pOff, packets[i].Offset);
                BaoBin.WriteU32BE(dst, pOff + 4, packets[i].Length);
                BaoBin.WriteU32BE(dst, pOff + 8, packets[i].ActualLength);
                BaoBin.WriteI32BE(dst, pOff + 12, packets[i].Status);
                pOff += 16;
            }
            return total;
        }

        private static byte[] BuildDevListReply()
        {
            byte[] b = new byte[8 + 4 + 312 + 8];
            WriteOpHeader(b, OP_REP_DEVLIST, 0);
            BaoBin.WriteU32BE(b, 8, 1);
            WriteUsbDeviceRecord(b, 12);
            b[324] = 0x01; b[325] = 0x01; b[326] = 0x20; b[327] = 0x00;
            b[328] = 0x01; b[329] = 0x02; b[330] = 0x20; b[331] = 0x00;
            return b;
        }

        private static void WriteOpHeader(byte[] dst, ushort code, uint status)
        {
            BaoBin.WriteU16BE(dst, 0, USBIP_VERSION);
            BaoBin.WriteU16BE(dst, 2, code);
            BaoBin.WriteU32BE(dst, 4, status);
        }

        private static void WriteUsbDeviceRecord(byte[] dst, int off)
        {
            for (int i = 0; i < 312; i++) dst[off + i] = 0;
            BaoBin.WriteAsciiZ(dst, off, 256, "/sys/devices/platform/baolink-mic/" + BaoMicConstants.BusId);
            BaoBin.WriteAsciiZ(dst, off + 256, 32, BaoMicConstants.BusId);
            BaoBin.WriteU32BE(dst, off + 288, 2);
            BaoBin.WriteU32BE(dst, off + 292, 1);
            BaoBin.WriteU32BE(dst, off + 296, SPEED_FULL);
            BaoBin.WriteU16BE(dst, off + 300, BaoMicConstants.VendorId);
            BaoBin.WriteU16BE(dst, off + 302, BaoMicConstants.ProductId);
            BaoBin.WriteU16BE(dst, off + 304, 0x0100);
            dst[off + 306] = 0xEF;
            dst[off + 307] = 0x02;
            dst[off + 308] = 0x01;
            dst[off + 309] = 1;
            dst[off + 310] = 1;
            dst[off + 311] = 2;
        }

        private static bool ReadExact(Stream s, byte[] buf, int count)
        {
            int off = 0;
            while (off < count)
            {
                int n = s.Read(buf, off, count - off);
                if (n <= 0) return false;
                off += n;
            }
            return true;
        }

        public void Dispose()
        {
            _stopping = true;
            try { if (_listener != null) _listener.Stop(); } catch { }
            lock (_clientsLock)
            {
                foreach (var c in _clients)
                {
                    try { c.Close(); } catch { }
                }
                _clients.Clear();
            }
        }
    }

    internal static class BaoUsbIpVhciInterop
    {
        public static bool TryGetVhciDevicePath(out string devicePath)
        {
            devicePath = null;
            Guid guid = BaoMicNative.GUID_DEVINTERFACE_USBIP_VHCI;
            for (int attempt = 0; attempt < 3; attempt++)
            {
                uint cch;
                int cr = BaoMicNative.CM_Get_Device_Interface_List_SizeW(
                    out cch, ref guid, null, BaoMicNative.CM_GET_DEVICE_INTERFACE_LIST_PRESENT);
                if (cr != BaoMicNative.CR_SUCCESS || cch <= 1) return false;

                char[] buf = new char[cch];
                cr = BaoMicNative.CM_Get_Device_Interface_ListW(
                    ref guid, null, buf, cch, BaoMicNative.CM_GET_DEVICE_INTERFACE_LIST_PRESENT);
                if (cr == BaoMicNative.CR_BUFFER_SMALL) continue;
                if (cr != BaoMicNative.CR_SUCCESS) return false;

                int nul = Array.IndexOf(buf, '\0');
                string first = nul > 0 ? new string(buf, 0, nul) : new string(buf).TrimEnd('\0');
                if (!string.IsNullOrWhiteSpace(first))
                {
                    devicePath = first;
                    return true;
                }
                return false;
            }
            return false;
        }

        public static int AttachBaoMic(int tcpPort)
        {
            string path;
            if (!TryGetVhciDevicePath(out path)) return 0;

            IntPtr hDev = BaoMicNative.CreateFileW(
                path,
                BaoMicNative.GENERIC_READ | BaoMicNative.GENERIC_WRITE,
                BaoMicNative.FILE_SHARE_READ | BaoMicNative.FILE_SHARE_WRITE,
                IntPtr.Zero, BaoMicNative.OPEN_EXISTING, BaoMicNative.FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
            if (hDev == IntPtr.Zero || hDev == new IntPtr(-1)) return 0;

            try
            {
                StopAttachAttemptsHandle(hDev, tcpPort.ToString());
                foreach (int oldPort in FindBaoMicImportedPorts(hDev, tcpPort))
                {
                    DetachPortHandle(hDev, oldPort);
                }

                bool[] modes = new[] { false, true };
                for (int m = 0; m < modes.Length; m++)
                {
                    byte[] buf = BuildPluginHardwareBuffer("127.0.0.1", tcpPort.ToString(), BaoMicConstants.BusId, modes[m]);
                    int returned;
                    if (BaoMicNative.DeviceIoControl(
                            hDev, BaoMicNative.IOCTL_PLUGIN_HARDWARE_ONCE,
                            buf, buf.Length, buf, 8, out returned, IntPtr.Zero) && returned == 8)
                    {
                        int port = BaoBin.ReadI32LE(buf, 4);
                        if (port > 0) return port;
                    }
                }
                return 0;
            }
            finally
            {
                BaoMicNative.CloseHandle(hDev);
            }
        }

        public static void DetachBaoMic(int knownPort, int tcpPort)
        {
            string path;
            if (!TryGetVhciDevicePath(out path)) return;
            IntPtr hDev = BaoMicNative.CreateFileW(
                path,
                BaoMicNative.GENERIC_READ | BaoMicNative.GENERIC_WRITE,
                BaoMicNative.FILE_SHARE_READ | BaoMicNative.FILE_SHARE_WRITE,
                IntPtr.Zero, BaoMicNative.OPEN_EXISTING, BaoMicNative.FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
            if (hDev == IntPtr.Zero || hDev == new IntPtr(-1)) return;
            try
            {
                if (tcpPort > 0)
                    StopAttachAttemptsHandle(hDev, tcpPort.ToString());
                var ports = FindBaoMicImportedPorts(hDev, tcpPort);
                if (knownPort > 0 && !ports.Contains(knownPort)) ports.Add(knownPort);
                foreach (int p in ports)
                {
                    DetachPortHandle(hDev, p);
                }
            }
            finally
            {
                BaoMicNative.CloseHandle(hDev);
            }
        }

        private static void StopAttachAttemptsHandle(IntPtr hDev, string servicePort)
        {
            byte[] buf = new byte[1108];
            BaoBin.WriteU32LE(buf, 0, 1108U);
            BaoBin.WriteAsciiZ(buf, 12, 32, BaoMicConstants.BusId);
            BaoBin.WriteAsciiZ(buf, 44, 32, servicePort);
            BaoBin.WriteAsciiZ(buf, 76, 1025, "127.0.0.1");
            int returned;
            BaoMicNative.DeviceIoControl(
                hDev, BaoMicNative.IOCTL_STOP_ATTACH_ATTEMPTS,
                buf, 1108, buf, 1108, out returned, IntPtr.Zero);
        }

        private static bool DetachPortHandle(IntPtr hDev, int port)
        {
            byte[] req = new byte[8];
            BaoBin.WriteU32LE(req, 0, 8U);
            BaoBin.WriteI32LE(req, 4, port);
            int returned;
            return BaoMicNative.DeviceIoControl(
                hDev, BaoMicNative.IOCTL_PLUGOUT_HARDWARE,
                req, 8, null, 0, out returned, IntPtr.Zero);
        }

        private static List<int> FindBaoMicImportedPorts(IntPtr hDev, int tcpPort)
        {
            var result = new List<int>();
            string portStr = tcpPort > 0 ? tcpPort.ToString() : "";
            const int itemSize = 1132;
            const int sizeofSingleStruct = 4 + itemSize;
            for (int count = 8; count <= 128; count *= 2)
            {
                byte[] buf = new byte[4 + count * itemSize];
                BaoBin.WriteU32LE(buf, 0, (uint)sizeofSingleStruct);
                int returned;
                if (BaoMicNative.DeviceIoControl(
                        hDev, BaoMicNative.IOCTL_GET_IMPORTED_DEVICES,
                        buf, 4, buf, buf.Length, out returned, IntPtr.Zero))
                {
                    if (returned >= 4 && ((returned - 4) % itemSize) == 0)
                    {
                        int n = (returned - 4) / itemSize;
                        for (int i = 0; i < n; i++)
                        {
                            int baseOff = 4 + i * itemSize;
                            int port = BaoBin.ReadI32LE(buf, baseOff);
                            if (port <= 0) continue;

                            ushort vid = BaoBin.ReadU16LE(buf, baseOff + 1108);
                            ushort pid = BaoBin.ReadU16LE(buf, baseOff + 1110);
                            bool matchVidPid = vid == BaoMicConstants.VendorId && pid == BaoMicConstants.ProductId;

                            string busId = BaoBin.ReadAsciiZ(buf, baseOff + 8, 32);
                            string svc = BaoBin.ReadAsciiZ(buf, baseOff + 40, 32);
                            string host = BaoBin.ReadAsciiZ(buf, baseOff + 72, 64);
                            bool matchLoc = busId == BaoMicConstants.BusId &&
                                            host == "127.0.0.1" &&
                                            (string.IsNullOrEmpty(portStr) || svc == portStr);

                            if (matchVidPid || matchLoc)
                            {
                                result.Add(port);
                            }
                        }
                    }
                    break;
                }
                if (Marshal.GetLastWin32Error() != 122)
                    break;
            }
            return result;
        }

        private static byte[] BuildPluginHardwareBuffer(string host, string servicePort, string busId, bool lowLatency)
        {
            byte[] buf = new byte[1124];
            BaoBin.WriteU32LE(buf, 0, 1124U);
            BaoBin.WriteAsciiZ(buf, 12, 32, busId);
            BaoBin.WriteAsciiZ(buf, 44, 32, servicePort);
            BaoBin.WriteAsciiZ(buf, 76, 1025, host);
            BaoBin.WriteAsciiZ(buf, 1104, 16, BaoMicConstants.DeviceSerial);
            buf[1120] = lowLatency ? (byte)1 : (byte)0;
            return buf;
        }
    }

    internal sealed class BaoVirtualMicHost : IDisposable
    {
        public static readonly BaoVirtualMicHost Instance = new BaoVirtualMicHost();

        private readonly object _gate = new object();
        private readonly BaoMicRingBuffer _ring = new BaoMicRingBuffer();
        private BaoUac2Device _uac;
        private BaoUsbIpMicServer _server;
        private bool _initialized;
        private int _attachedPort;
        private string _activeOwner;
        private int _sessionGen;

        private string _savedDefaultRole0;
        private string _savedDefaultRole1;
        private string _savedDefaultRole2;
        private volatile bool _defaultSwitched;

        public bool IsStreaming
        {
            get { lock (_gate) return _activeOwner != null; }
        }

        public bool IsDefaultSwitched
        {
            get { return _defaultSwitched; }
        }

        public void Initialize()
        {
            lock (_gate)
            {
                if (_initialized) return;
                _initialized = true;
                // Clean up any stale BaoLink Microphone port left over from an abrupt exit
                BaoUsbIpVhciInterop.DetachBaoMic(0, 0);
                _uac = new BaoUac2Device(_ring);
                _server = new BaoUsbIpMicServer(_uac);
                _server.Start();
            }
        }

        public void StartStream(string owner, int sampleRate, int channels)
        {
            Initialize();
            int gen;
            int serverPort;
            lock (_gate)
            {
                _activeOwner = owner;
                _sessionGen++;
                gen = _sessionGen;
                _defaultSwitched = false;
                _ring.Reset();
                serverPort = _server != null ? _server.Port : 0;

                if (_attachedPort <= 0 && serverPort > 0)
                {
                    SavePreviousDefaultCaptureEndpointsLocked();
                    _attachedPort = BaoUsbIpVhciInterop.AttachBaoMic(serverPort);
                }
            }

            if (serverPort > 0)
            {
                var swThread = new Thread(() => WaitAndActivateDefaultCapture(gen))
                {
                    IsBackground = true,
                    Name = "BaoMicDefaultSwitch"
                };
                swThread.Start();
            }
        }

        public void FeedPcm(string owner, byte[] raw, int byteCount, int sampleRate, int channels)
        {
            if (!_initialized) Initialize();
            lock (_gate)
            {
                if (_activeOwner == null)
                {
                    // Implicit start if packets arrive before START
                    StartStream(owner, sampleRate, channels);
                }
                else if (_activeOwner != owner)
                {
                    return;
                }
            }
            _ring.WritePcm(raw, byteCount, sampleRate, channels);
        }

        public void StopStream(string owner)
        {
            lock (_gate)
            {
                if (_activeOwner == null) return;
                if (owner != null && _activeOwner != owner) return;
                _activeOwner = null;
                _sessionGen++;
                _defaultSwitched = false;
                _ring.Stop();

                RestorePreviousDefaultCaptureEndpointsLocked();

                if (_attachedPort > 0 || (_server != null && _server.Port > 0))
                {
                    BaoUsbIpVhciInterop.DetachBaoMic(_attachedPort, _server != null ? _server.Port : 0);
                    _attachedPort = 0;
                }
            }
        }

        private void SavePreviousDefaultCaptureEndpointsLocked()
        {
            string n0, n1, n2;
            string id0 = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(0, out n0);
            string id1 = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(1, out n1);
            string id2 = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(2, out n2);

            if (!string.IsNullOrEmpty(id0) && n0.IndexOf("BaoLink", StringComparison.OrdinalIgnoreCase) < 0)
                _savedDefaultRole0 = id0;
            if (!string.IsNullOrEmpty(id1) && n1.IndexOf("BaoLink", StringComparison.OrdinalIgnoreCase) < 0)
                _savedDefaultRole1 = id1;
            if (!string.IsNullOrEmpty(id2) && n2.IndexOf("BaoLink", StringComparison.OrdinalIgnoreCase) < 0)
                _savedDefaultRole2 = id2;
        }

        private void RestorePreviousDefaultCaptureEndpointsLocked()
        {
            if (!string.IsNullOrEmpty(_savedDefaultRole0))
                CoreAudioDefaultSwitcher.SetDefaultCaptureIdForRole(_savedDefaultRole0, 0);
            if (!string.IsNullOrEmpty(_savedDefaultRole1))
                CoreAudioDefaultSwitcher.SetDefaultCaptureIdForRole(_savedDefaultRole1, 1);
            if (!string.IsNullOrEmpty(_savedDefaultRole2))
                CoreAudioDefaultSwitcher.SetDefaultCaptureIdForRole(_savedDefaultRole2, 2);
        }

        private void WaitAndActivateDefaultCapture(int expectedGen)
        {
            bool switchedOnce = false;
            while (true)
            {
                lock (_gate)
                {
                    if (_sessionGen != expectedGen || _activeOwner == null) return;
                }
                string matchedName;
                string baoId = CoreAudioDefaultSwitcher.FindActiveCaptureIdByKeyword("BaoLink Microphone", out matchedName);
                if (!string.IsNullOrEmpty(baoId))
                {
                    string n0, n1, n2;
                    string c0 = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(0, out n0);
                    string c1 = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(1, out n1);
                    string c2 = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(2, out n2);

                    bool allOnBao =
                        string.Equals(c0, baoId, StringComparison.OrdinalIgnoreCase) &&
                        string.Equals(c1, baoId, StringComparison.OrdinalIgnoreCase) &&
                        string.Equals(c2, baoId, StringComparison.OrdinalIgnoreCase);

                    if (!allOnBao)
                    {
                        CoreAudioDefaultSwitcher.SetDefaultCaptureId(baoId);
                        c0 = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(0, out n0);
                        c1 = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(1, out n1);
                        c2 = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(2, out n2);
                        allOnBao =
                            string.Equals(c0, baoId, StringComparison.OrdinalIgnoreCase) &&
                            string.Equals(c1, baoId, StringComparison.OrdinalIgnoreCase) &&
                            string.Equals(c2, baoId, StringComparison.OrdinalIgnoreCase);
                    }

                    _defaultSwitched = allOnBao;
                    if (allOnBao) switchedOnce = true;
                }
                else
                {
                    _defaultSwitched = false;
                }
                Thread.Sleep(switchedOnce ? 500 : 100);
            }
        }

        public void Dispose()
        {
            StopStream(null);
            lock (_gate)
            {
                if (_server != null)
                {
                    _server.Dispose();
                    _server = null;
                }
                BaoUsbIpVhciInterop.DetachBaoMic(0, 0);
            }
        }

        public static int RunSelfTest()
        {
            string beforeName;
            string beforeId = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(0, out beforeName);
            Console.WriteLine("Before default mic: " + beforeName + " (" + beforeId + ")");

            Instance.Initialize();
            Instance.StartStream("selftest", 48000, 1);

            string activeName = "";
            string activeId = null;
            for (int i = 0; i < 45; i++)
            {
                activeId = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(0, out activeName);
                if (!string.IsNullOrEmpty(activeName) &&
                    activeName.IndexOf("BaoLink Microphone", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    break;
                }
                Thread.Sleep(80);
            }
            Console.WriteLine("Active default mic during stream: " + activeName + " (" + activeId + ")");

            // Feed continuous 440 Hz sine wave on a producer thread while recording 500 ms from WAVE_MAPPER
            bool keepFeeding = true;
            var feeder = new Thread(() =>
            {
                byte[] chunk = new byte[960 * 2]; // 20 ms @ 48 kHz mono
                double phase = 0.0;
                double step = 2.0 * Math.PI * 440.0 / 48000.0;
                while (keepFeeding)
                {
                    for (int i = 0; i < 960; i++)
                    {
                        short s = (short)(Math.Sin(phase) * 12000.0);
                        phase += step;
                        BaoBin.WriteI16LE(chunk, i * 2, s);
                    }
                    Instance.FeedPcm("selftest", chunk, chunk.Length, 48000, 1);
                    Thread.Sleep(18);
                }
            }) { IsBackground = true };
            feeder.Start();
            Thread.Sleep(160); // prime ring buffer

            // Record 500 ms from Windows default microphone (WAVE_MAPPER = 0xFFFFFFFF)
            var wfx = new BaoMicNative.WAVEFORMATEX
            {
                wFormatTag = 1,
                nChannels = 1,
                nSamplesPerSec = 48000,
                nAvgBytesPerSec = 96000,
                nBlockAlign = 2,
                wBitsPerSample = 16,
                cbSize = 0,
            };
            IntPtr hwi;
            uint rc = BaoMicNative.waveInOpen(out hwi, 0xFFFFFFFFU, ref wfx, IntPtr.Zero, IntPtr.Zero, 0);
            double rms = 0.0;
            int maxAbs = 0;
            uint recordedBytes = 0;
            if (rc == 0 && hwi != IntPtr.Zero)
            {
                int bufLen = 48000; // 0.5s = 24000 samples * 2 bytes
                IntPtr pBuf = Marshal.AllocHGlobal(bufLen);
                try
                {
                    var hdr = new BaoMicNative.WAVEHDR
                    {
                        lpData = pBuf,
                        dwBufferLength = (uint)bufLen,
                    };
                    uint cbHdr = (uint)Marshal.SizeOf(typeof(BaoMicNative.WAVEHDR));
                    BaoMicNative.waveInPrepareHeader(hwi, ref hdr, cbHdr);
                    BaoMicNative.waveInAddBuffer(hwi, ref hdr, cbHdr);
                    BaoMicNative.waveInStart(hwi);
                    Thread.Sleep(620);
                    BaoMicNative.waveInReset(hwi);
                    recordedBytes = hdr.dwBytesRecorded;
                    byte[] captured = new byte[recordedBytes];
                    if (recordedBytes > 0)
                        Marshal.Copy(pBuf, captured, 0, (int)recordedBytes);
                    BaoMicNative.waveInUnprepareHeader(hwi, ref hdr, cbHdr);

                    int samples = (int)recordedBytes / 2;
                    double sumSq = 0;
                    for (int i = 2000; i < samples; i++) // skip initial 40ms spinup
                    {
                        short s = BaoBin.ReadI16LE(captured, i * 2);
                        int a = Math.Abs((int)s);
                        if (a > maxAbs) maxAbs = a;
                        sumSq += (double)s * s;
                    }
                    if (samples > 2000)
                        rms = Math.Sqrt(sumSq / (samples - 2000));
                }
                finally
                {
                    BaoMicNative.waveInClose(hwi);
                    Marshal.FreeHGlobal(pBuf);
                }
            }
            Console.WriteLine(string.Format(CultureInfo.InvariantCulture,
                "WAVE_MAPPER capture: openRc={0} bytes={1} rms={2:F1} maxAbs={3}",
                rc, recordedBytes, rms, maxAbs));

            keepFeeding = false;
            feeder.Join(500);
            Instance.Dispose();
            Thread.Sleep(250);

            string afterName;
            string afterId = CoreAudioDefaultSwitcher.GetCurrentDefaultCaptureId(0, out afterName);
            Console.WriteLine("Restored default mic after stop: " + afterName + " (" + afterId + ")");

            return (rms > 3000.0 && activeName.IndexOf("BaoLink Microphone", StringComparison.OrdinalIgnoreCase) >= 0) ? 0 : 1;
        }
    }

    // =========================================================================
    // Local Windows WeChat Anti-Misclick Guard (Zero-Network Low-Level Hooks)
    // Intercepts ONLY synthetic/injected mouse clicks/wheel over exposed WeChat
    // windows and synthetic keyboard input while WeChat is foreground. Real
    // physical mouse & keyboard events bypass immediately with zero latency.
    // =========================================================================

    internal sealed class LocalWeChatInputGuard : IDisposable
    {
        private const int WH_KEYBOARD_LL = 13;
        private const int WH_MOUSE_LL = 14;
        // Official BaoCode (`bao_screen`) tags every SendInput event with 0x42414F31 ("BAO1").
        // Filtering strictly by this tag ensures other remote desktop apps (e.g. UU Remote /
        // GameViewer, ToDesk, RDP) and IMEs are NEVER blocked on WeChat.
        private const ulong BaoInjectExtraInfo = 0x42414F31UL;
        private const uint LLMHF_INJECTED = 0x00000001;
        private const uint LLMHF_LOWER_IL_INJECTED = 0x00000002;
        private const uint LLKHF_LOWER_IL_INJECTED = 0x00000002;
        private const uint LLKHF_INJECTED = 0x00000010;
        private const uint LLKHF_ALTDOWN = 0x00000020;

        private const int WM_KEYDOWN = 0x0100;
        private const int WM_KEYUP = 0x0101;
        private const int WM_SYSKEYDOWN = 0x0104;
        private const int WM_SYSKEYUP = 0x0105;

        private const int WM_LBUTTONDOWN = 0x0201;
        private const int WM_LBUTTONUP = 0x0202;
        private const int WM_RBUTTONDOWN = 0x0204;
        private const int WM_RBUTTONUP = 0x0205;
        private const int WM_MBUTTONDOWN = 0x0207;
        private const int WM_MBUTTONUP = 0x0208;
        private const int WM_MOUSEWHEEL = 0x020A;
        private const int WM_XBUTTONDOWN = 0x020B;
        private const int WM_XBUTTONUP = 0x020C;
        private const int WM_MOUSEHWHEEL = 0x020E;

        private const uint VK_TAB = 0x09;
        private const uint VK_LWIN = 0x5B;
        private const uint VK_RWIN = 0x5C;
        private const uint GA_ROOT = 2;
        private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
        private const uint EVENT_SYSTEM_FOREGROUND = 0x0003;
        private const uint WINEVENT_OUTOFCONTEXT = 0x0000;

        [StructLayout(LayoutKind.Sequential)]
        private struct POINT
        {
            public int x;
            public int y;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MSLLHOOKSTRUCT
        {
            public POINT pt;
            public uint mouseData;
            public uint flags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct KBDLLHOOKSTRUCT
        {
            public uint vkCode;
            public uint scanCode;
            public uint flags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct INPUT
        {
            public uint type;
            public InputUnion U;
        }

        [StructLayout(LayoutKind.Explicit)]
        private struct InputUnion
        {
            [FieldOffset(0)] public MOUSEINPUT mi;
            [FieldOffset(0)] public KEYBDINPUT ki;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MOUSEINPUT
        {
            public int dx;
            public int dy;
            public uint mouseData;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct KEYBDINPUT
        {
            public ushort wVk;
            public ushort wScan;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        private delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);
        private delegate void WinEventDelegate(
            IntPtr hWinEventHook, uint eventType, IntPtr hwnd,
            int idObject, int idChild, uint dwEventThread, uint dwmsEventTime);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr SetWindowsHookExW(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool UnhookWindowsHookEx(IntPtr hhk);

        [DllImport("user32.dll")]
        private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr GetModuleHandleW(string lpModuleName);

        [DllImport("user32.dll")]
        private static extern IntPtr WindowFromPoint(POINT pt);

        [DllImport("user32.dll")]
        private static extern IntPtr GetAncestor(IntPtr hwnd, uint gaFlags);

        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool QueryFullProcessImageNameW(IntPtr hProcess, uint dwFlags, StringBuilder lpExeName, ref uint lpdwSize);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        [DllImport("user32.dll")]
        private static extern IntPtr SetWinEventHook(
            uint eventMin, uint eventMax, IntPtr hmodWinEventProc,
            WinEventDelegate lpfnWinEventProc, uint idProcess, uint idThread, uint dwFlags);

        [DllImport("user32.dll")]
        private static extern bool UnhookWinEvent(IntPtr hWinEventHook);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

        [DllImport("user32.dll")]
        private static extern bool SetCursorPos(int x, int y);

        [DllImport("user32.dll")]
        private static extern bool GetCursorPos(out POINT lpPoint);

        private struct PidCacheEntry
        {
            public bool IsProtected;
            public long ExpiresTick;
        }

        private readonly HookProc _mouseProc;
        private readonly HookProc _kbProc;
        private readonly WinEventDelegate _winEventProc;
        private readonly Dictionary<uint, PidCacheEntry> _pidCache = new Dictionary<uint, PidCacheEntry>();
        private readonly HashSet<int> _swallowedMouseButtons = new HashSet<int>();
        private readonly HashSet<uint> _swallowedVks = new HashSet<uint>();
        private readonly HashSet<uint> _seenWeChatPids = new HashSet<uint>();

        private IntPtr _mouseHook = IntPtr.Zero;
        private IntPtr _kbHook = IntPtr.Zero;
        private IntPtr _fgEventHook = IntPtr.Zero;
        private uint _extraProtectedPid;
        private volatile bool _enabled = true;
        private long _blockedCount;
        private bool _disposed;

        public bool Enabled
        {
            get { return _enabled; }
            set { _enabled = value; }
        }

        public long BlockedCount
        {
            get { return Interlocked.Read(ref _blockedCount); }
        }

        public LocalWeChatInputGuard(uint extraProtectedPid = 0)
        {
            _extraProtectedPid = extraProtectedPid;
            _mouseProc = MouseHookCallback;
            _kbProc = KeyboardHookCallback;
            _winEventProc = OnForegroundChanged;
        }

        public void Start()
        {
            if (_disposed) return;
            InstallLowLevelHooks();
            if (_fgEventHook == IntPtr.Zero)
            {
                _fgEventHook = SetWinEventHook(
                    EVENT_SYSTEM_FOREGROUND,
                    EVENT_SYSTEM_FOREGROUND,
                    IntPtr.Zero,
                    _winEventProc,
                    0,
                    0,
                    WINEVENT_OUTOFCONTEXT);
            }
        }

        private void InstallLowLevelHooks()
        {
            IntPtr hMod = GetModuleHandleW(null);
            if (_mouseHook != IntPtr.Zero)
            {
                UnhookWindowsHookEx(_mouseHook);
                _mouseHook = IntPtr.Zero;
            }
            if (_kbHook != IntPtr.Zero)
            {
                UnhookWindowsHookEx(_kbHook);
                _kbHook = IntPtr.Zero;
            }
            _mouseHook = SetWindowsHookExW(WH_MOUSE_LL, _mouseProc, hMod, 0);
            _kbHook = SetWindowsHookExW(WH_KEYBOARD_LL, _kbProc, hMod, 0);
        }

        private void OnForegroundChanged(
            IntPtr hWinEventHook, uint eventType, IntPtr hwnd,
            int idObject, int idChild, uint dwEventThread, uint dwmsEventTime)
        {
            if (!_enabled || _disposed || hwnd == IntPtr.Zero) return;
            uint pid;
            GetWindowThreadProcessId(hwnd, out pid);
            if (pid == 0) return;
            if (IsProtectedPidFast(pid) && !_seenWeChatPids.Contains(pid))
            {
                if (_seenWeChatPids.Count > 64) _seenWeChatPids.Clear();
                _seenWeChatPids.Add(pid);
                // Re-register hooks once per new WeChat PID so our hooks remain ahead in LIFO order.
                InstallLowLevelHooks();
            }
        }

        private static bool IsBaoCodeInjected(IntPtr dwExtraInfo, uint flags, uint injectedMask)
        {
            if ((flags & injectedMask) == 0) return false;
            ulong extra = unchecked((ulong)dwExtraInfo.ToInt64()) & 0xFFFFFFFFUL;
            return extra == BaoInjectExtraInfo;
        }

        private unsafe IntPtr MouseHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0 && _enabled && lParam != IntPtr.Zero)
            {
                MSLLHOOKSTRUCT* info = (MSLLHOOKSTRUCT*)lParam;
                if (IsBaoCodeInjected(info->dwExtraInfo, info->flags, LLMHF_INJECTED | LLMHF_LOWER_IL_INJECTED))
                {
                    int msg = wParam.ToInt32();
                    int btnKey = 0;
                    bool isDown = false;
                    bool isUp = false;
                    bool isWheel = false;

                    switch (msg)
                    {
                        case WM_LBUTTONDOWN: btnKey = 1; isDown = true; break;
                        case WM_LBUTTONUP: btnKey = 1; isUp = true; break;
                        case WM_RBUTTONDOWN: btnKey = 2; isDown = true; break;
                        case WM_RBUTTONUP: btnKey = 2; isUp = true; break;
                        case WM_MBUTTONDOWN: btnKey = 3; isDown = true; break;
                        case WM_MBUTTONUP: btnKey = 3; isUp = true; break;
                        case WM_XBUTTONDOWN:
                            btnKey = 4 + (int)((info->mouseData >> 16) & 0xFFFF);
                            isDown = true;
                            break;
                        case WM_XBUTTONUP:
                            btnKey = 4 + (int)((info->mouseData >> 16) & 0xFFFF);
                            isUp = true;
                            break;
                        case WM_MOUSEWHEEL:
                        case WM_MOUSEHWHEEL:
                            isWheel = true;
                            break;
                    }

                    if (isUp)
                    {
                        if (_swallowedMouseButtons.Remove(btnKey))
                        {
                            return (IntPtr)1;
                        }
                    }
                    else if (isDown)
                    {
                        if (IsPointOverProtectedWindow(info->pt))
                        {
                            _swallowedMouseButtons.Add(btnKey);
                            Interlocked.Increment(ref _blockedCount);
                            return (IntPtr)1;
                        }
                    }
                    else if (isWheel)
                    {
                        if (IsPointOverProtectedWindow(info->pt))
                        {
                            Interlocked.Increment(ref _blockedCount);
                            return (IntPtr)1;
                        }
                    }
                }
            }
            return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
        }

        private unsafe IntPtr KeyboardHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0 && _enabled && lParam != IntPtr.Zero)
            {
                KBDLLHOOKSTRUCT* info = (KBDLLHOOKSTRUCT*)lParam;
                if (IsBaoCodeInjected(info->dwExtraInfo, info->flags, LLKHF_INJECTED | LLKHF_LOWER_IL_INJECTED))
                {
                    int msg = wParam.ToInt32();
                    uint vk = info->vkCode;
                    bool isUp = msg == WM_KEYUP || msg == WM_SYSKEYUP;
                    bool isDown = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;

                    if (isUp)
                    {
                        if (_swallowedVks.Remove(vk))
                        {
                            return (IntPtr)1;
                        }
                    }
                    else if (isDown)
                    {
                        bool allowEscape =
                            vk == VK_LWIN ||
                            vk == VK_RWIN ||
                            (vk == VK_TAB && (info->flags & LLKHF_ALTDOWN) != 0);
                        if (!allowEscape && IsForegroundProtected())
                        {
                            _swallowedVks.Add(vk);
                            Interlocked.Increment(ref _blockedCount);
                            return (IntPtr)1;
                        }
                    }
                }
            }
            return CallNextHookEx(_kbHook, nCode, wParam, lParam);
        }

        private bool IsPointOverProtectedWindow(POINT pt)
        {
            IntPtr h = WindowFromPoint(pt);
            if (h == IntPtr.Zero) return false;
            IntPtr root = GetAncestor(h, GA_ROOT);
            if (root == IntPtr.Zero) root = h;
            uint pid;
            GetWindowThreadProcessId(root, out pid);
            return pid != 0 && IsProtectedPidFast(pid);
        }

        private bool IsForegroundProtected()
        {
            IntPtr fg = GetForegroundWindow();
            if (fg == IntPtr.Zero) return false;
            uint pid;
            GetWindowThreadProcessId(fg, out pid);
            return pid != 0 && IsProtectedPidFast(pid);
        }

        private bool IsProtectedPidFast(uint pid)
        {
            if (_extraProtectedPid != 0 && pid == _extraProtectedPid) return true;

            long now = Environment.TickCount & 0x7FFFFFFFL;
            PidCacheEntry cached;
            if (_pidCache.TryGetValue(pid, out cached) && now <= cached.ExpiresTick && cached.ExpiresTick - now <= 10000)
            {
                return cached.IsProtected;
            }

            bool isWx = QueryIsWeChatPid(pid);
            if (_pidCache.Count >= 256) _pidCache.Clear();
            _pidCache[pid] = new PidCacheEntry
            {
                IsProtected = isWx,
                ExpiresTick = now + 4000,
            };
            return isWx;
        }

        private static bool QueryIsWeChatPid(uint pid)
        {
            IntPtr hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (hProc == IntPtr.Zero) return false;
            try
            {
                var sb = new StringBuilder(512);
                uint size = (uint)sb.Capacity;
                if (!QueryFullProcessImageNameW(hProc, 0, sb, ref size) || size == 0)
                {
                    return false;
                }
                string name = Path.GetFileNameWithoutExtension(sb.ToString());
                if (string.IsNullOrEmpty(name)) return false;
                for (int i = 0; i < Program.WeChatProcessNames.Length; i++)
                {
                    if (string.Equals(name, Program.WeChatProcessNames[i], StringComparison.OrdinalIgnoreCase))
                    {
                        return true;
                    }
                }
                return false;
            }
            catch
            {
                return false;
            }
            finally
            {
                CloseHandle(hProc);
            }
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            if (_fgEventHook != IntPtr.Zero)
            {
                UnhookWinEvent(_fgEventHook);
                _fgEventHook = IntPtr.Zero;
            }
            if (_mouseHook != IntPtr.Zero)
            {
                UnhookWindowsHookEx(_mouseHook);
                _mouseHook = IntPtr.Zero;
            }
            if (_kbHook != IntPtr.Zero)
            {
                UnhookWindowsHookEx(_kbHook);
                _kbHook = IntPtr.Zero;
            }
        }

        private static void InjectClickAt(int x, int y, ulong extraInfo)
        {
            SetCursorPos(x, y);
            Thread.Sleep(25);
            var inputs = new INPUT[2];
            inputs[0].type = 0; // INPUT_MOUSE
            inputs[0].U.mi.dwFlags = 0x0002; // MOUSEEVENTF_LEFTDOWN
            inputs[0].U.mi.dwExtraInfo = new IntPtr(unchecked((long)extraInfo));
            inputs[1].type = 0;
            inputs[1].U.mi.dwFlags = 0x0004; // MOUSEEVENTF_LEFTUP
            inputs[1].U.mi.dwExtraInfo = new IntPtr(unchecked((long)extraInfo));
            SendInput(2, inputs, Marshal.SizeOf(typeof(INPUT)));
        }

        private static void InjectKeyA(ulong extraInfo)
        {
            var inputs = new INPUT[2];
            inputs[0].type = 1; // INPUT_KEYBOARD
            inputs[0].U.ki.wVk = 0x41; // 'A'
            inputs[0].U.ki.dwExtraInfo = new IntPtr(unchecked((long)extraInfo));
            inputs[1].type = 1;
            inputs[1].U.ki.wVk = 0x41;
            inputs[1].U.ki.dwFlags = 0x0002; // KEYEVENTF_KEYUP
            inputs[1].U.ki.dwExtraInfo = new IntPtr(unchecked((long)extraInfo));
            SendInput(2, inputs, Marshal.SizeOf(typeof(INPUT)));
        }

        public static int RunSelfTest()
        {
            Application.EnableVisualStyles();
            POINT origCursor;
            bool hadOrigCursor = GetCursorPos(out origCursor);

            int mouseDownHits = 0;
            int keyDownHits = 0;
            long blockedWhenOn = 0;
            int hitsBaoGuarded = 0;
            int keyHitsBaoGuarded = 0;
            int hitsOtherRemote = 0;
            int keyHitsOtherRemote = 0;
            int hitsBaoUnguarded = 0;
            int keyHitsBaoUnguarded = 0;

            uint myPid = (uint)Process.GetCurrentProcess().Id;
            using (var guard = new LocalWeChatInputGuard(extraProtectedPid: myPid))
            using (var form = new Form())
            {
                form.Text = "BaoLinkGuardSelfTest";
                form.StartPosition = FormStartPosition.Manual;
                form.Location = new Point(40, 40);
                form.Size = new Size(220, 140);
                form.TopMost = true;
                form.KeyPreview = true;
                form.MouseDown += (s, e) => mouseDownHits++;
                form.KeyDown += (s, e) => keyDownHits++;

                guard.Enabled = true;
                guard.Start();

                var timer = new System.Windows.Forms.Timer { Interval = 120 };
                int step = 0;
                timer.Tick += (s, e) =>
                {
                    step++;
                    Point center = form.PointToScreen(new Point(form.ClientSize.Width / 2, form.ClientSize.Height / 2));
                    if (step == 1)
                    {
                        form.Activate();
                    }
                    else if (step == 2)
                    {
                        // Phase 1: Guard ON + BaoCode tag ("BAO1") -> MUST be blocked
                        InjectClickAt(center.X, center.Y, BaoInjectExtraInfo);
                        InjectKeyA(BaoInjectExtraInfo);
                    }
                    else if (step == 3)
                    {
                        hitsBaoGuarded = mouseDownHits;
                        keyHitsBaoGuarded = keyDownHits;
                        blockedWhenOn = guard.BlockedCount;
                        // Phase 2: Guard ON + non-BaoCode tag (e.g. UU Remote / GameViewer) -> MUST pass through!
                        InjectClickAt(center.X, center.Y, 0);
                        InjectKeyA(0);
                    }
                    else if (step == 4)
                    {
                        hitsOtherRemote = mouseDownHits - hitsBaoGuarded;
                        keyHitsOtherRemote = keyDownHits - keyHitsBaoGuarded;
                        // Phase 3: Guard OFF + BaoCode tag -> MUST pass through
                        guard.Enabled = false;
                        InjectClickAt(center.X, center.Y, BaoInjectExtraInfo);
                        InjectKeyA(BaoInjectExtraInfo);
                    }
                    else if (step == 5)
                    {
                        hitsBaoUnguarded = mouseDownHits - hitsBaoGuarded - hitsOtherRemote;
                        keyHitsBaoUnguarded = keyDownHits - keyHitsBaoGuarded - keyHitsOtherRemote;
                        timer.Stop();
                        form.Close();
                    }
                };
                form.Shown += (s, e) => timer.Start();
                Application.Run(form);
            }

            if (hadOrigCursor)
            {
                SetCursorPos(origCursor.x, origCursor.y);
            }

            Console.WriteLine(
                "LocalWeChatInputGuard self-test: " +
                "blockedWhenOn=" + blockedWhenOn +
                " hitsBaoGuarded=" + hitsBaoGuarded +
                " keyHitsBaoGuarded=" + keyHitsBaoGuarded +
                " hitsOtherRemote=" + hitsOtherRemote +
                " keyHitsOtherRemote=" + keyHitsOtherRemote +
                " hitsBaoUnguarded=" + hitsBaoUnguarded +
                " keyHitsBaoUnguarded=" + keyHitsBaoUnguarded);

            bool ok = blockedWhenOn >= 2 &&
                hitsBaoGuarded == 0 &&
                keyHitsBaoGuarded == 0 &&
                hitsOtherRemote >= 1 &&
                keyHitsOtherRemote >= 1 &&
                hitsBaoUnguarded >= 1 &&
                keyHitsBaoUnguarded >= 1;
            Console.WriteLine(ok ? "SELF_TEST_GUARD_OK" : "SELF_TEST_GUARD_FAILED");
            return ok ? 0 : 1;
        }
    }

    // =========================================================================
    // Offline WHQL-Signed usbip-win2 Driver Installer (Embedded ZIP Resource)
    // =========================================================================

    internal static class BaoDriverInstaller
    {
        private const string EmbeddedResourceName = "BaoLinkBridge.usbip2_x64.zip";
        private const string TargetHardwareId = @"ROOT\USBIP_WIN2\UDE";

        private const uint DICD_GENERATE_ID = 0x00000001;
        private const uint SPDRP_HARDWAREID = 0x00000001;
        private const uint DIF_REMOVE = 0x00000005;
        private const uint DIF_REGISTERDEVICE = 0x00000019;
        private const uint DIGCF_PRESENT = 0x00000002;
        private const uint DIGCF_ALLCLASSES = 0x00000004;
        private const uint INSTALLFLAG_FORCE = 0x00000001;

        [StructLayout(LayoutKind.Sequential)]
        private struct SP_DEVINFO_DATA
        {
            public uint cbSize;
            public Guid ClassGuid;
            public uint DevInst;
            public IntPtr Reserved;
        }

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool SetupDiGetINFClassW(
            string infName, out Guid classGuid, StringBuilder className, uint classNameSize, IntPtr requiredSize);

        [DllImport("setupapi.dll", SetLastError = true)]
        private static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid classGuid, IntPtr hwndParent);

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool SetupDiCreateDeviceInfoW(
            IntPtr deviceInfoSet, string deviceName, ref Guid classGuid, string deviceDescription,
            IntPtr hwndParent, uint creationFlags, ref SP_DEVINFO_DATA deviceInfoData);

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool SetupDiSetDeviceRegistryPropertyW(
            IntPtr deviceInfoSet, ref SP_DEVINFO_DATA deviceInfoData, uint property,
            byte[] propertyBuffer, uint propertyBufferSize);

        [DllImport("setupapi.dll", SetLastError = true)]
        private static extern bool SetupDiCallClassInstaller(
            uint installFunction, IntPtr deviceInfoSet, ref SP_DEVINFO_DATA deviceInfoData);

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr SetupDiGetClassDevsW(
            IntPtr classGuid, string enumerator, IntPtr hwndParent, uint flags);

        [DllImport("setupapi.dll", SetLastError = true)]
        private static extern bool SetupDiEnumDeviceInfo(
            IntPtr deviceInfoSet, uint memberIndex, ref SP_DEVINFO_DATA deviceInfoData);

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool SetupDiGetDeviceRegistryPropertyW(
            IntPtr deviceInfoSet, ref SP_DEVINFO_DATA deviceInfoData, uint property,
            out uint propertyRegDataType, byte[] propertyBuffer, uint propertyBufferSize, out uint requiredSize);

        [DllImport("setupapi.dll", SetLastError = true)]
        private static extern bool SetupDiDestroyDeviceInfoList(IntPtr deviceInfoSet);

        [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool UpdateDriverForPlugAndPlayDevicesW(
            IntPtr hwndParent, string hardwareId, string fullInfPath, uint installFlags, out bool rebootRequired);

        public static bool IsDriverReady()
        {
            string path;
            return BaoUsbIpVhciInterop.TryGetVhciDevicePath(out path);
        }

        public static bool HasOfflinePackage()
        {
            try
            {
                using (Stream s = OpenOfflineZipStream())
                {
                    return s != null;
                }
            }
            catch
            {
                return false;
            }
        }

        private static Stream OpenOfflineZipStream()
        {
            Stream res = Assembly.GetExecutingAssembly().GetManifestResourceStream(EmbeddedResourceName);
            if (res != null) return res;

            string baseDir = AppDomain.CurrentDomain.BaseDirectory;
            string[] candidates = new[]
            {
                Path.Combine(baseDir, "drivers", "usbip2_x64.zip"),
                Path.Combine(baseDir, "usbip2_x64.zip"),
            };
            foreach (string path in candidates)
            {
                if (File.Exists(path))
                {
                    return File.OpenRead(path);
                }
            }
            return null;
        }

        public static bool IsAdministrator()
        {
            try
            {
                using (var identity = WindowsIdentity.GetCurrent())
                {
                    var principal = new WindowsPrincipal(identity);
                    return principal.IsInRole(WindowsBuiltInRole.Administrator);
                }
            }
            catch
            {
                return false;
            }
        }

        public static void WriteResultFile(string path, bool ok, string message)
        {
            if (string.IsNullOrEmpty(path)) return;
            try
            {
                File.WriteAllText(path, (ok ? "OK\n" : "ERR\n") + (message ?? ""), Encoding.UTF8);
            }
            catch
            {
            }
        }

        public static bool Install(out string message)
        {
            if (IsAdministrator())
            {
                return InstallElevated(out message);
            }
            return RunElevatedSelf("--install-driver-elevated", out message);
        }

        public static bool Uninstall(out string message)
        {
            if (IsAdministrator())
            {
                return UninstallElevated(out message);
            }
            return RunElevatedSelf("--uninstall-driver-elevated", out message);
        }

        private static bool RunElevatedSelf(string flag, out string message)
        {
            string resultFile = Path.Combine(Path.GetTempPath(), "baolink_drv_" + Guid.NewGuid().ToString("N") + ".txt");
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = Application.ExecutablePath,
                    Arguments = flag + " \"" + resultFile + "\"",
                    UseShellExecute = true,
                    Verb = "runas",
                };
                using (var proc = Process.Start(psi))
                {
                    if (proc == null)
                    {
                        message = "无法启动管理员安装进程。";
                        return false;
                    }
                    proc.WaitForExit();
                    bool ok = proc.ExitCode == 0;
                    if (File.Exists(resultFile))
                    {
                        string content = File.ReadAllText(resultFile, Encoding.UTF8).Trim();
                        int nl = content.IndexOf('\n');
                        message = nl >= 0 ? content.Substring(nl + 1).Trim() : content;
                    }
                    else
                    {
                        message = ok ? "操作已完成。" : ("操作失败，退出码: " + proc.ExitCode);
                    }
                    return ok;
                }
            }
            catch (System.ComponentModel.Win32Exception ex)
            {
                message = ex.NativeErrorCode == 1223
                    ? "已取消管理员授权，未安装驱动。"
                    : ("请求管理员权限失败: " + ex.Message);
                return false;
            }
            catch (Exception ex)
            {
                message = "启动安装失败: " + ex.Message;
                return false;
            }
            finally
            {
                try { if (File.Exists(resultFile)) File.Delete(resultFile); } catch { }
            }
        }

        public static bool InstallElevated(out string message)
        {
            if (!Environment.Is64BitOperatingSystem)
            {
                message = "当前内置离线驱动仅支持 64 位 Windows (x64)。";
                return false;
            }

            string tempDir = Path.Combine(Path.GetTempPath(), "BaoLinkUsbIpDriver_" + Guid.NewGuid().ToString("N"));
            try
            {
                Directory.CreateDirectory(tempDir);
                using (Stream zipStream = OpenOfflineZipStream())
                {
                    if (zipStream == null)
                    {
                        message = "未找到内置离线驱动包（usbip2_x64.zip）。";
                        return false;
                    }
                    using (var archive = new ZipArchive(zipStream, ZipArchiveMode.Read))
                    {
                        foreach (var entry in archive.Entries)
                        {
                            if (string.IsNullOrEmpty(entry.Name)) continue;
                            string dest = Path.Combine(tempDir, entry.Name);
                            using (Stream inStream = entry.Open())
                            using (FileStream outStream = File.Create(dest))
                            {
                                inStream.CopyTo(outStream);
                            }
                        }
                    }
                }

                string filterInf = Path.Combine(tempDir, "usbip2_filter.inf");
                string udeInf = Path.Combine(tempDir, "usbip2_ude.inf");
                if (!File.Exists(udeInf) || !File.Exists(filterInf))
                {
                    message = "离线驱动包不完整（缺少 usbip2_ude.inf 或 usbip2_filter.inf）。";
                    return false;
                }

                string pnpOut;
                RunPnpUtil("/add-driver \"" + filterInf + "\" /install", out pnpOut);
                int udeStageExit = RunPnpUtil("/add-driver \"" + udeInf + "\"", out pnpOut);
                if (udeStageExit != 0 && udeStageExit != 259 && udeStageExit != 3010)
                {
                    message = "导入微软签名驱动失败（pnputil 退出码 " + udeStageExit + "）：\r\n" + pnpOut;
                    return false;
                }

                bool rebootRequired = false;
                if (IsDriverReady())
                {
                    UpdateDriverForPlugAndPlayDevicesW(IntPtr.Zero, TargetHardwareId, udeInf, INSTALLFLAG_FORCE, out rebootRequired);
                    message = rebootRequired
                        ? "虚拟麦克风驱动（usbip-win2）已更新就绪，建议稍后重启生效。"
                        : "虚拟麦克风驱动（usbip-win2）已安装并就绪，现在即可在局域网直控里开启麦克风。";
                    return true;
                }

                Guid classGuid;
                var className = new StringBuilder(64);
                if (!SetupDiGetINFClassW(udeInf, out classGuid, className, (uint)className.Capacity, IntPtr.Zero))
                {
                    message = "读取 usbip2_ude.inf 设备类失败 (Win32=" + Marshal.GetLastWin32Error() + ")。";
                    return false;
                }

                IntPtr devInfoSet = SetupDiCreateDeviceInfoList(ref classGuid, IntPtr.Zero);
                if (devInfoSet == IntPtr.Zero || devInfoSet == new IntPtr(-1))
                {
                    message = "创建设备信息集失败 (Win32=" + Marshal.GetLastWin32Error() + ")。";
                    return false;
                }

                try
                {
                    var devInfoData = new SP_DEVINFO_DATA();
                    devInfoData.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));
                    if (!SetupDiCreateDeviceInfoW(
                        devInfoSet, className.ToString(), ref classGuid,
                        "USBip 3.X Emulated Host Controller", IntPtr.Zero, DICD_GENERATE_ID, ref devInfoData))
                    {
                        message = "创建虚拟 USB 控制器节点失败 (Win32=" + Marshal.GetLastWin32Error() + ")。";
                        return false;
                    }

                    byte[] hwidBytes = Encoding.Unicode.GetBytes(TargetHardwareId + "\0\0");
                    if (!SetupDiSetDeviceRegistryPropertyW(
                        devInfoSet, ref devInfoData, SPDRP_HARDWAREID, hwidBytes, (uint)hwidBytes.Length))
                    {
                        message = "写入虚拟 USB 硬件 ID 失败 (Win32=" + Marshal.GetLastWin32Error() + ")。";
                        return false;
                    }

                    if (!SetupDiCallClassInstaller(DIF_REGISTERDEVICE, devInfoSet, ref devInfoData))
                    {
                        message = "注册虚拟 USB 控制器设备失败 (Win32=" + Marshal.GetLastWin32Error() + ")。";
                        return false;
                    }

                    if (!UpdateDriverForPlugAndPlayDevicesW(IntPtr.Zero, TargetHardwareId, udeInf, INSTALLFLAG_FORCE, out rebootRequired))
                    {
                        int err = Marshal.GetLastWin32Error();
                        SetupDiCallClassInstaller(DIF_REMOVE, devInfoSet, ref devInfoData);
                        message = "绑定 usbip2_ude 驱动失败 (Win32=" + err + ")。";
                        return false;
                    }
                }
                finally
                {
                    SetupDiDestroyDeviceInfoList(devInfoSet);
                }

                for (int i = 0; i < 30; i++)
                {
                    if (IsDriverReady()) break;
                    Thread.Sleep(100);
                }

                if (IsDriverReady())
                {
                    message = rebootRequired
                        ? "虚拟麦克风驱动（usbip-win2）离线安装成功（系统提示可稍后重启）。"
                        : "虚拟麦克风驱动（usbip-win2）离线安装成功！现在即可在局域网直控里一键开启麦克风。";
                    return true;
                }

                message = "驱动文件已导入，但虚拟 USB 控制器尚未就绪，请重启电脑后再试。";
                return false;
            }
            catch (Exception ex)
            {
                message = "离线安装驱动异常: " + ex.Message;
                return false;
            }
            finally
            {
                try { if (Directory.Exists(tempDir)) Directory.Delete(tempDir, true); } catch { }
            }
        }

        public static bool UninstallElevated(out string message)
        {
            try
            {
                BaoUsbIpVhciInterop.DetachBaoMic(0, 0);

                int removedNodes = 0;
                IntPtr devInfoSet = SetupDiGetClassDevsW(IntPtr.Zero, "ROOT", IntPtr.Zero, DIGCF_ALLCLASSES | DIGCF_PRESENT);
                if (devInfoSet != IntPtr.Zero && devInfoSet != new IntPtr(-1))
                {
                    try
                    {
                        var data = new SP_DEVINFO_DATA();
                        data.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));
                        byte[] buf = new byte[1024];
                        for (uint idx = 0; SetupDiEnumDeviceInfo(devInfoSet, idx, ref data); idx++)
                        {
                            uint regType;
                            uint reqSize;
                            if (!SetupDiGetDeviceRegistryPropertyW(
                                devInfoSet, ref data, SPDRP_HARDWAREID, out regType, buf, (uint)buf.Length, out reqSize))
                            {
                                continue;
                            }
                            string hwids = Encoding.Unicode.GetString(buf, 0, (int)Math.Min((uint)buf.Length, reqSize));
                            if (hwids.IndexOf(TargetHardwareId, StringComparison.OrdinalIgnoreCase) >= 0)
                            {
                                if (SetupDiCallClassInstaller(DIF_REMOVE, devInfoSet, ref data))
                                {
                                    removedNodes++;
                                }
                            }
                        }
                    }
                    finally
                    {
                        SetupDiDestroyDeviceInfoList(devInfoSet);
                    }
                }

                string enumOut;
                RunPnpUtil("/enum-drivers", out enumOut);
                var oemNames = ExtractMatchingOemInfs(enumOut);
                foreach (string oem in oemNames)
                {
                    string delOut;
                    RunPnpUtil("/delete-driver " + oem + " /uninstall /force", out delOut);
                }

                message = "已卸载虚拟麦克风驱动（移除设备节点 " + removedNodes + " 个，清理驱动包 " + oemNames.Count + " 个）。";
                return true;
            }
            catch (Exception ex)
            {
                message = "卸载驱动异常: " + ex.Message;
                return false;
            }
        }

        private static List<string> ExtractMatchingOemInfs(string pnpOutput)
        {
            var result = new List<string>();
            if (string.IsNullOrEmpty(pnpOutput)) return result;
            string currentOem = null;
            foreach (string rawLine in pnpOutput.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                string line = rawLine.Trim();
                int colon = line.IndexOf(':');
                if (colon <= 0) continue;
                string val = line.Substring(colon + 1).Trim();
                if (val.StartsWith("oem", StringComparison.OrdinalIgnoreCase) &&
                    val.EndsWith(".inf", StringComparison.OrdinalIgnoreCase))
                {
                    currentOem = val;
                }
                else if (currentOem != null &&
                    (val.Equals("usbip2_ude.inf", StringComparison.OrdinalIgnoreCase) ||
                     val.Equals("usbip2_filter.inf", StringComparison.OrdinalIgnoreCase)))
                {
                    if (!result.Contains(currentOem)) result.Add(currentOem);
                }
            }
            return result;
        }

        private static int RunPnpUtil(string args, out string output)
        {
            output = "";
            string pnp = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "pnputil.exe");
            var psi = new ProcessStartInfo
            {
                FileName = File.Exists(pnp) ? pnp : "pnputil.exe",
                Arguments = args,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
            };
            using (var proc = Process.Start(psi))
            {
                if (proc == null) return -1;
                string stdout = proc.StandardOutput.ReadToEnd();
                string stderr = proc.StandardError.ReadToEnd();
                proc.WaitForExit(30000);
                output = (stdout + "\r\n" + stderr).Trim();
                return proc.ExitCode;
            }
        }
    }
}
