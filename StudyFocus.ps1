#requires -Version 7.0
param(
    [switch]$TriggerNow,
    [switch]$TestNow,
    [switch]$SelfTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:AppDir       = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:DataDir      = Join-Path $env:LOCALAPPDATA 'StudyFocus'
$script:LogsDir      = Join-Path $script:DataDir 'logs'
$script:ConfigPath   = Join-Path $script:DataDir 'config.json'
$script:ParkingPath  = Join-Path $script:DataDir 'parking-lot.jsonl'
$script:PromptsPath  = Join-Path $script:DataDir 'prompts.json'
$script:ErrorLogPath = Join-Path $script:DataDir 'startup-error.log'
$script:LauncherVbs  = Join-Path $script:AppDir '启动专注提醒.vbs'
$script:RunRegPath   = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$script:RunRegName   = 'StudyFocus'

function Write-ErrorLog {
    param([string]$Message)
    try {
        if (-not (Test-Path $script:DataDir)) {
            New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null
        }
        $ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
        Add-Content -Path $script:ErrorLogPath -Value "[$ts] $Message" -Encoding UTF8
    } catch {
        # Best effort only
    }
}

# Ensure STA apartment before loading WPF (including -SelfTest)
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = (Get-Process -Id $PID).Path
    $psi.UseShellExecute = $false
    $psi.ArgumentList.Add('-NoProfile')
    $psi.ArgumentList.Add('-STA')
    if (-not $SelfTest) {
        $psi.ArgumentList.Add('-WindowStyle')
        $psi.ArgumentList.Add('Hidden')
    }
    $psi.ArgumentList.Add('-File')
    $psi.ArgumentList.Add($MyInvocation.MyCommand.Path)
    if ($TriggerNow) { $psi.ArgumentList.Add('-TriggerNow') }
    if ($TestNow)    { $psi.ArgumentList.Add('-TestNow') }
    if ($SelfTest)   { $psi.ArgumentList.Add('-SelfTest') }

    $child = [System.Diagnostics.Process]::Start($psi)
    if ($SelfTest -and $null -ne $child) {
        $child.WaitForExit()
        exit $child.ExitCode
    }
    exit 0
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http

if (-not ('StudyFocusNative' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public sealed class ForegroundWindowInfo
{
    public string ProcessName { get; set; }
    public string Title { get; set; }
    public int Pid { get; set; }
}

public static class StudyFocusNative
{
    [StructLayout(LayoutKind.Sequential)]
    private struct LASTINPUTINFO
    {
        public uint cbSize;
        public uint dwTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    private struct MONITORINFO
    {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
    }

    private const uint MONITOR_DEFAULTTONEAREST = 2;
    private const int GWL_STYLE = -16;
    private const uint WS_CAPTION = 0x00C00000;
    private const uint WS_THICKFRAME = 0x00040000;
    private const int SW_RESTORE = 9;

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll")]
    private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint dwFlags);

    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    private static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO lpmi);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool DestroyIcon(IntPtr hIcon);

    public static uint ComputeElapsedTicks(uint nowTick, uint lastTick)
    {
        return unchecked(nowTick - lastTick);
    }

    public static uint GetIdleMilliseconds()
    {
        LASTINPUTINFO lii = new LASTINPUTINFO();
        lii.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
        if (!GetLastInputInfo(ref lii))
        {
            return 0;
        }
        uint nowTick = unchecked((uint)Environment.TickCount);
        return ComputeElapsedTicks(nowTick, lii.dwTime);
    }

    public static ForegroundWindowInfo GetForegroundInfo()
    {
        ForegroundWindowInfo info = new ForegroundWindowInfo
        {
            ProcessName = "",
            Title = "",
            Pid = 0
        };
        IntPtr hwnd = GetForegroundWindow();
        if (hwnd == IntPtr.Zero) return info;

        StringBuilder sbTitle = new StringBuilder(256);
        GetWindowText(hwnd, sbTitle, sbTitle.Capacity);
        info.Title = sbTitle.ToString();

        uint pid;
        GetWindowThreadProcessId(hwnd, out pid);
        info.Pid = (int)pid;
        if (pid != 0)
        {
            try
            {
                using (Process proc = Process.GetProcessById((int)pid))
                {
                    info.ProcessName = proc.ProcessName + ".exe";
                }
            }
            catch { }
        }
        return info;
    }

    public static bool IsStretchlyRunning()
    {
        Process[] procs = Process.GetProcessesByName("Stretchly");
        bool running = procs.Length > 0;
        foreach (Process p in procs) { p.Dispose(); }
        return running;
    }

    public static bool IsStretchlyBreakVisible()
    {
        HashSet<uint> pids = new HashSet<uint>();
        Process[] procs = Process.GetProcessesByName("Stretchly");
        foreach (Process p in procs)
        {
            pids.Add((uint)p.Id);
            p.Dispose();
        }
        if (pids.Count == 0) return false;

        bool found = false;
        EnumWindows((hwnd, lParam) =>
        {
            uint pid;
            GetWindowThreadProcessId(hwnd, out pid);
            if (!pids.Contains(pid)) return true;
            if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) return true;

            StringBuilder sbTitle = new StringBuilder(128);
            GetWindowText(hwnd, sbTitle, sbTitle.Capacity);
            string title = sbTitle.ToString();
            if (title.IndexOf("Preferences", StringComparison.OrdinalIgnoreCase) >= 0 ||
                title.IndexOf("偏好设置", StringComparison.OrdinalIgnoreCase) >= 0 ||
                title.IndexOf("About", StringComparison.OrdinalIgnoreCase) >= 0 ||
                title.IndexOf("关于", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return true;
            }

            RECT r;
            if (GetWindowRect(hwnd, out r))
            {
                int w = r.Right - r.Left;
                int h = r.Bottom - r.Top;
                if (w >= 260 && h >= 160)
                {
                    found = true;
                    return false;
                }
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static bool IsStretchlyForeground()
    {
        return IsStretchlyBreakVisible();
    }

    public static bool IsFullscreenForeground(int selfPid)
    {
        IntPtr hwnd = GetForegroundWindow();
        if (hwnd == IntPtr.Zero || !IsWindowVisible(hwnd)) return false;

        uint pid;
        GetWindowThreadProcessId(hwnd, out pid);
        if (pid == 0 || (int)pid == selfPid) return false;

        StringBuilder cls = new StringBuilder(128);
        GetClassName(hwnd, cls, cls.Capacity);
        string className = cls.ToString();
        if (className == "Progman" || className == "WorkerW" ||
            className == "Shell_TrayWnd" || className == "Shell_SecondaryTrayWnd")
        {
            return false;
        }

        // Ordinary maximized desktop windows keep both caption and thick resize frame; exclude them
        uint style = unchecked((uint)GetWindowLong(hwnd, GWL_STYLE));
        if ((style & WS_CAPTION) == WS_CAPTION && (style & WS_THICKFRAME) == WS_THICKFRAME)
        {
            return false;
        }

        RECT winRect;
        if (!GetWindowRect(hwnd, out winRect)) return false;

        IntPtr mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
        if (mon == IntPtr.Zero) return false;

        MONITORINFO mi = new MONITORINFO();
        mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
        if (!GetMonitorInfo(mon, ref mi)) return false;

        int tol = 2;
        bool coversMonitor =
            winRect.Left <= mi.rcMonitor.Left + tol &&
            winRect.Top <= mi.rcMonitor.Top + tol &&
            winRect.Right >= mi.rcMonitor.Right - tol &&
            winRect.Bottom >= mi.rcMonitor.Bottom - tol;

        return coversMonitor;
    }

    public static string BringStudyAppToFront(string[] processNames)
    {
        if (processNames == null || processNames.Length == 0) return "";
        foreach (string rawName in processNames)
        {
            if (string.IsNullOrWhiteSpace(rawName)) continue;
            string name = rawName.Trim();
            if (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
            {
                name = name.Substring(0, name.Length - 4);
            }
            if (name.Length == 0) continue;

            HashSet<uint> pids = new HashSet<uint>();
            Process[] procs = Process.GetProcessesByName(name);
            foreach (Process p in procs)
            {
                pids.Add((uint)p.Id);
                p.Dispose();
            }
            if (pids.Count == 0) continue;

            IntPtr targetHwnd = IntPtr.Zero;
            EnumWindows((hwnd, lParam) =>
            {
                uint pid;
                GetWindowThreadProcessId(hwnd, out pid);
                if (!pids.Contains(pid)) return true;
                if (!IsWindowVisible(hwnd)) return true;
                RECT r;
                if (IsIconic(hwnd) || (GetWindowRect(hwnd, out r) && (r.Right - r.Left) >= 200 && (r.Bottom - r.Top) >= 120))
                {
                    targetHwnd = hwnd;
                    return false;
                }
                return true;
            }, IntPtr.Zero);

            if (targetHwnd != IntPtr.Zero)
            {
                if (IsIconic(targetHwnd)) { ShowWindow(targetHwnd, SW_RESTORE); }
                BringWindowToTop(targetHwnd);
                SetForegroundWindow(targetHwnd);
                return name;
            }
        }
        return "";
    }
}
"@
}

#region Configuration & Storage

function Get-DefaultConfig {
    return [ordered]@{
        schemaVersion = 5
        goal          = ''
        resetCue      = '把手机扣下，关掉无关标签页，回到当前这一页/这一题，只完成下一个最小动作。'
        aiResetCue    = '把此刻想折腾的 AI 想法用一句话记到下方停机坪里，立刻切回 Anki 或课程材料，至少先推进 10 分钟正事。'
        recallPromptsEnabled = $true
        schedule      = [ordered]@{
            start = '08:00'
            end   = '23:00'
        }
        interval      = [ordered]@{
            mode         = 'variable'   # variable | fixed
            fixedMinutes = 10
            minMinutes   = 8
            maxMinutes   = 12
        }
        popup         = [ordered]@{
            mode           = 'corner'   # corner | center
            timeoutSeconds = 60
        }
        idleMinutes              = 5
        soundEnabled             = $true
        suppressDuringStretchly  = $true
        suppressDuringFullscreen = $true
        returnToStudyApp         = [ordered]@{
            enabled      = $true
            processNames = @('Anki', 'Obsidian', 'wps', 'Acrobat', 'Zettlr')
        }
        aiGuard                  = [ordered]@{
            enabled              = $true
            awApiUrl             = 'http://127.0.0.1:5600'
            lookbackMinutes        = 30
            warnThresholdMinutes   = 10
            fragmentationThreshold = 35
            urgeSurfingSeconds     = 8
            webAiChatAsStudy       = $true
            webAiChatKeywords    = @(
                'google ai studio', 'aistudio', 'chatgpt', 'deepseek', 'google gemini',
                'gemini', 'claude', 'doubao', '豆包', 'kimi', 'perplexity',
                'cerebras', 'sambanova', 'poe', 'qwen chat', '通义'
            )
            aiKeywords           = @(
                'antigravity', 'workbuddy', 'deepseek harness', 'windowsterminal', 'pwsh', 'cmd.exe',
                '豆包工作', 'linux.do', 'linux do', '知乎', 'cursor', 'opencode',
                'trae', 'zed', 'qoder', 'cline', 'qwen4', 'cherry', 'strata', 'π - session'
            )
            studyWhitelist       = @(
                'anki', '毕业设计', '控制基础', '概率论', '机械制造',
                '四六级', 'matlab', 'solidworks', '论文', '习题', '复习', '美学史'
            )
            lateNightGuard       = [ordered]@{
                enabled          = $true
                start            = '23:00'
                end              = '02:00'
                aiTriggerMinutes = 10
            }
        }
    }
}

function ConvertFrom-JsonSafe {
    param(
        [string]$Json,
        [switch]$NoEnumerate
    )
    if ($NoEnumerate) {
        return ($Json | ConvertFrom-Json -DateKind String -NoEnumerate)
    }
    return ($Json | ConvertFrom-Json -DateKind String)
}

function TryParse-IsoTimestamp {
    param(
        [string]$Text,
        [ref]$Result
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return [DateTimeOffset]::TryParse(
        $Text.Trim(),
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::RoundtripKind,
        $Result
    )
}

function Normalize-TimeHHMM {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $t = $Value.Trim()
    if ($t -match '^(\d{1,2}):(\d{2})$') {
        $h = [int]$Matches[1]
        $m = [int]$Matches[2]
        if ($h -ge 0 -and $h -le 23 -and $m -ge 0 -and $m -le 59) {
            return ('{0:D2}:{1:D2}' -f $h, $m)
        }
    }
    return $null
}

function Test-TimeHHMM {
    param([string]$Value)
    return ($null -ne (Normalize-TimeHHMM $Value))
}

function Test-HasProp {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $false }
    if ($Obj -is [System.Collections.IDictionary]) {
        return $Obj.Contains($Name)
    }
    return ($null -ne $Obj.PSObject.Properties[$Name])
}

function Get-Prop {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return ,$Obj[$Name] }
        return $Default
    }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -ne $prop) { return ,$prop.Value }
    return $Default
}

function ConvertTo-SafeBool {
    param($Value, [bool]$Default)
    if ($null -eq $Value) { return $Default }
    if ($Value -is [bool]) { return $Value }
    $s = ([string]$Value).Trim()
    if ($s.Equals('true', [System.StringComparison]::OrdinalIgnoreCase))  { return $true }
    if ($s.Equals('false', [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $Default
}

function ConvertTo-KeywordList {
    param($Value, [string[]]$Default)
    if ($null -eq $Value) { return ,$Default }
    $list = [System.Collections.Generic.List[string]]::new()
    if ($Value -is [string]) {
        foreach ($part in ($Value -split '[,，\r\n]+')) {
            $t = $part.Trim()
            if ($t.Length -gt 0 -and -not $list.Contains($t)) { $list.Add($t) }
        }
        return ,([string[]]$list.ToArray())
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        foreach ($item in $Value) {
            $t = ([string]$item).Trim()
            if ($t.Length -gt 0 -and -not $list.Contains($t)) { $list.Add($t) }
        }
        return ,([string[]]$list.ToArray())
    }
    return ,$Default
}

function Repair-Config {
    param($Raw)
    $cfg = Get-DefaultConfig
    if ($null -eq $Raw) { return $cfg }

    $rawGoal = Get-Prop $Raw 'goal'
    if ($null -ne $rawGoal) { $cfg.goal = [string]$rawGoal }

    $rawCue = Get-Prop $Raw 'resetCue'
    if ($null -ne $rawCue -and -not [string]::IsNullOrWhiteSpace([string]$rawCue)) {
        $cfg.resetCue = [string]$rawCue
    }

    $rawAiCue = Get-Prop $Raw 'aiResetCue'
    if ($null -ne $rawAiCue -and -not [string]::IsNullOrWhiteSpace([string]$rawAiCue)) {
        $cfg.aiResetCue = [string]$rawAiCue
    }

    $rawSched = Get-Prop $Raw 'schedule'
    if ($null -ne $rawSched) {
        $sStart = Normalize-TimeHHMM ([string](Get-Prop $rawSched 'start' ''))
        $sEnd   = Normalize-TimeHHMM ([string](Get-Prop $rawSched 'end' ''))
        if ($null -ne $sStart) { $cfg.schedule.start = $sStart }
        if ($null -ne $sEnd)   { $cfg.schedule.end   = $sEnd }
    }

    $rawInt = Get-Prop $Raw 'interval'
    if ($null -ne $rawInt) {
        $mode = [string](Get-Prop $rawInt 'mode' '')
        if ($mode -in @('variable', 'fixed')) { $cfg.interval.mode = $mode }

        $fixed = 10
        if ([int]::TryParse([string](Get-Prop $rawInt 'fixedMinutes' ''), [ref]$fixed)) {
            $cfg.interval.fixedMinutes = [Math]::Clamp($fixed, 1, 120)
        }
        $minM = 8
        if ([int]::TryParse([string](Get-Prop $rawInt 'minMinutes' ''), [ref]$minM)) {
            $cfg.interval.minMinutes = [Math]::Clamp($minM, 1, 120)
        }
        $maxM = 12
        if ([int]::TryParse([string](Get-Prop $rawInt 'maxMinutes' ''), [ref]$maxM)) {
            $cfg.interval.maxMinutes = [Math]::Clamp($maxM, 1, 120)
        }
        if ($cfg.interval.minMinutes -gt $cfg.interval.maxMinutes) {
            $tmp = $cfg.interval.minMinutes
            $cfg.interval.minMinutes = $cfg.interval.maxMinutes
            $cfg.interval.maxMinutes = $tmp
        }
    }

    $rawPopup = Get-Prop $Raw 'popup'
    if ($null -ne $rawPopup) {
        $pmode = [string](Get-Prop $rawPopup 'mode' '')
        if ($pmode -in @('corner', 'center')) { $cfg.popup.mode = $pmode }
        $tsec = 60
        if ([int]::TryParse([string](Get-Prop $rawPopup 'timeoutSeconds' ''), [ref]$tsec)) {
            $cfg.popup.timeoutSeconds = [Math]::Clamp($tsec, 0, 600)
        }
    }

    $idle = 5
    if ([int]::TryParse([string](Get-Prop $Raw 'idleMinutes' ''), [ref]$idle)) {
        $cfg.idleMinutes = [Math]::Clamp($idle, 0, 60)
    }

    $cfg.recallPromptsEnabled     = ConvertTo-SafeBool (Get-Prop $Raw 'recallPromptsEnabled') $cfg.recallPromptsEnabled
    $cfg.soundEnabled             = ConvertTo-SafeBool (Get-Prop $Raw 'soundEnabled') $cfg.soundEnabled
    $cfg.suppressDuringStretchly  = ConvertTo-SafeBool (Get-Prop $Raw 'suppressDuringStretchly') $cfg.suppressDuringStretchly
    $cfg.suppressDuringFullscreen = ConvertTo-SafeBool (Get-Prop $Raw 'suppressDuringFullscreen') $cfg.suppressDuringFullscreen

    $rawRet = Get-Prop $Raw 'returnToStudyApp'
    if ($null -ne $rawRet) {
        $cfg.returnToStudyApp.enabled = ConvertTo-SafeBool (Get-Prop $rawRet 'enabled') $cfg.returnToStudyApp.enabled
        if (Test-HasProp $rawRet 'processNames') {
            $cfg.returnToStudyApp.processNames = ConvertTo-KeywordList (Get-Prop $rawRet 'processNames') $cfg.returnToStudyApp.processNames
        }
    }

    $rawAi = Get-Prop $Raw 'aiGuard'
    if ($null -ne $rawAi) {
        $cfg.aiGuard.enabled = ConvertTo-SafeBool (Get-Prop $rawAi 'enabled') $cfg.aiGuard.enabled
        $awUrl = ([string](Get-Prop $rawAi 'awApiUrl' '')).Trim().TrimEnd('/')
        if ($awUrl -match '^https?://(127\.0\.0\.1|localhost)(:\d+)?$') {
            $cfg.aiGuard.awApiUrl = $awUrl
        }
        $lb = 30
        if ([int]::TryParse([string](Get-Prop $rawAi 'lookbackMinutes' ''), [ref]$lb)) {
            $cfg.aiGuard.lookbackMinutes = [Math]::Clamp($lb, 5, 180)
        }
        $wt = 15
        if ([int]::TryParse([string](Get-Prop $rawAi 'warnThresholdMinutes' ''), [ref]$wt)) {
            $cfg.aiGuard.warnThresholdMinutes = [Math]::Clamp($wt, 1, $cfg.aiGuard.lookbackMinutes)
        }
        $ft = 35
        if ([int]::TryParse([string](Get-Prop $rawAi 'fragmentationThreshold' ''), [ref]$ft)) {
            $cfg.aiGuard.fragmentationThreshold = [Math]::Clamp($ft, 5, 200)
        }
        $us = 8
        if ([int]::TryParse([string](Get-Prop $rawAi 'urgeSurfingSeconds' ''), [ref]$us)) {
            $cfg.aiGuard.urgeSurfingSeconds = [Math]::Clamp($us, 0, 15)
        }
        $cfg.aiGuard.webAiChatAsStudy = ConvertTo-SafeBool (Get-Prop $rawAi 'webAiChatAsStudy') $cfg.aiGuard.webAiChatAsStudy
        if (Test-HasProp $rawAi 'webAiChatKeywords') {
            $cfg.aiGuard.webAiChatKeywords = ConvertTo-KeywordList (Get-Prop $rawAi 'webAiChatKeywords') $cfg.aiGuard.webAiChatKeywords
        }
        if (Test-HasProp $rawAi 'aiKeywords') {
            $cfg.aiGuard.aiKeywords = ConvertTo-KeywordList (Get-Prop $rawAi 'aiKeywords') $cfg.aiGuard.aiKeywords
        }
        if (Test-HasProp $rawAi 'studyWhitelist') {
            $cfg.aiGuard.studyWhitelist = ConvertTo-KeywordList (Get-Prop $rawAi 'studyWhitelist') $cfg.aiGuard.studyWhitelist
        }

        $rawLn = Get-Prop $rawAi 'lateNightGuard'
        if ($null -ne $rawLn) {
            $cfg.aiGuard.lateNightGuard.enabled = ConvertTo-SafeBool (Get-Prop $rawLn 'enabled') $cfg.aiGuard.lateNightGuard.enabled
            $lnStart = Normalize-TimeHHMM ([string](Get-Prop $rawLn 'start' ''))
            $lnEnd   = Normalize-TimeHHMM ([string](Get-Prop $rawLn 'end' ''))
            if ($null -ne $lnStart) { $cfg.aiGuard.lateNightGuard.start = $lnStart }
            if ($null -ne $lnEnd)   { $cfg.aiGuard.lateNightGuard.end   = $lnEnd }
            $lnMin = 10
            if ([int]::TryParse([string](Get-Prop $rawLn 'aiTriggerMinutes' ''), [ref]$lnMin)) {
                $cfg.aiGuard.lateNightGuard.aiTriggerMinutes = [Math]::Clamp($lnMin, 1, 60)
            }
        }
        # Clamp effective thresholds after applying defaults so partial configs stay reachable
        $cfg.aiGuard.warnThresholdMinutes = [Math]::Clamp($cfg.aiGuard.warnThresholdMinutes, 1, $cfg.aiGuard.lookbackMinutes)
        $cfg.aiGuard.lateNightGuard.aiTriggerMinutes = [Math]::Clamp($cfg.aiGuard.lateNightGuard.aiTriggerMinutes, 1, $cfg.aiGuard.lookbackMinutes)
    }

    return $cfg
}

function Load-Config {
    param([string]$Path = $script:ConfigPath)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        $def = Get-DefaultConfig
        Save-Config -Config $def -Path $Path
        return $def
    }
    try {
        $raw = ConvertFrom-JsonSafe -Json (Get-Content -LiteralPath $Path -Raw -Encoding UTF8)
        $repaired = Repair-Config -Raw $raw
        # Upgrade schema < 5 smoothly on disk (preserves user keywords if already >= 3)
        $rawVer = 0
        [void][int]::TryParse([string](Get-Prop $raw 'schemaVersion' '0'), [ref]$rawVer)
        if ($rawVer -lt 3) {
            $def = Get-DefaultConfig
            $repaired.aiGuard.aiKeywords        = $def.aiGuard.aiKeywords
            $repaired.aiGuard.studyWhitelist    = $def.aiGuard.studyWhitelist
            $repaired.aiGuard.webAiChatKeywords = $def.aiGuard.webAiChatKeywords
            Save-Config -Config $repaired -Path $Path
        } elseif ($rawVer -lt 5) {
            Save-Config -Config $repaired -Path $Path
        }
        return $repaired
    } catch {
        Write-ErrorLog "Config load failed, falling back to defaults: $_"
        return (Get-DefaultConfig)
    }
}

function Save-Config {
    param(
        $Config,
        [string]$Path = $script:ConfigPath
    )
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $clean = Repair-Config -Raw $Config
    $json  = $clean | ConvertTo-Json -Depth 8
    $tmp   = "$Path.tmp.$PID"
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::Move($tmp, $Path, $true)
}

function Get-ExpectedStartupCommand {
    return "wscript.exe `"$($script:LauncherVbs)`""
}

function Get-StartupEnabled {
    try {
        if (-not (Test-Path -LiteralPath $script:LauncherVbs)) { return $false }
        $item = Get-ItemProperty -Path $script:RunRegPath -Name $script:RunRegName -ErrorAction SilentlyContinue
        $val = ([string](Get-Prop $item $script:RunRegName '')).Trim()
        return $val.Equals((Get-ExpectedStartupCommand), [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Set-StartupEnabled {
    param([bool]$Enabled)
    if ($Enabled) {
        if (-not (Test-Path $script:RunRegPath)) {
            New-Item -Path $script:RunRegPath -Force | Out-Null
        }
        Set-ItemProperty -Path $script:RunRegPath -Name $script:RunRegName -Value (Get-ExpectedStartupCommand) -Type String -ErrorAction Stop
    } else {
        if (Test-Path $script:RunRegPath) {
            $item = Get-ItemProperty -Path $script:RunRegPath -Name $script:RunRegName -ErrorAction SilentlyContinue
            if ($null -ne $item -and (Test-HasProp $item $script:RunRegName)) {
                Remove-ItemProperty -Path $script:RunRegPath -Name $script:RunRegName -ErrorAction Stop
            }
        }
    }
}

function Get-DailyLogPath {
    param([DateTime]$Date = (Get-Date), [string]$LogsDir = $script:LogsDir)
    if (-not (Test-Path $LogsDir)) {
        New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null
    }
    return (Join-Path $LogsDir ($Date.ToString('yyyy-MM-dd') + '.jsonl'))
}

function Write-ProbeLog {
    param(
        [string]$ProbeId,
        [string]$Outcome,
        [double]$IntervalMinutes,
        [string]$Mode,
        [string]$Goal,
        [int]$StreakAfter,
        [string]$CardStyle = 'normal',
        [string]$ForegroundApp = '',
        [double]$RecentAiMinutes = -1,
        [DateTimeOffset]$Timestamp = [DateTimeOffset]::Now,
        [string]$LogsDir = $script:LogsDir
    )
    $path = Get-DailyLogPath -Date $Timestamp.LocalDateTime -LogsDir $LogsDir
    $entry = [ordered]@{
        id              = $ProbeId
        ts              = $Timestamp.ToString('yyyy-MM-ddTHH:mm:ssK')
        outcome         = $Outcome
        cardStyle       = $CardStyle
        intervalMinutes = [Math]::Round($IntervalMinutes, 2)
        mode            = $Mode
        goal            = $Goal
        foregroundApp   = $ForegroundApp
        recentAiMinutes = if ($RecentAiMinutes -ge 0) { [Math]::Round($RecentAiMinutes, 1) } else { $null }
        streakAfter     = $StreakAfter
    }
    $line = ($entry | ConvertTo-Json -Compress) + [Environment]::NewLine
    [System.IO.File]::AppendAllText($path, $line, [System.Text.UTF8Encoding]::new($false))
}

function Read-DailyStats {
    param([DateTime]$Date = (Get-Date), [string]$LogsDir = $script:LogsDir)
    $path = Get-DailyLogPath -Date $Date -LogsDir $LogsDir
    $events = [System.Collections.Generic.List[object]]::new()

    $focused    = 0
    $drifted    = 0
    $aiDrift    = 0
    $snoozed    = 0
    $unanswered = 0
    $flowCount  = 0
    $curStreak          = 0
    $bestStreak         = 0
    $trailingSnoozes    = 0
    $hourly             = @{}

    if (Test-Path -LiteralPath $path) {
        foreach ($line in [System.IO.File]::ReadLines($path, [System.Text.Encoding]::UTF8)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $obj = ConvertFrom-JsonSafe -Json $line
                $tsStr = [string](Get-Prop $obj 'ts' '')
                $ts = [DateTimeOffset]::MinValue
                if (-not (TryParse-IsoTimestamp -Text $tsStr -Result ([ref]$ts))) { continue }
                $events.Add($obj)
                $hourKey = $ts.LocalDateTime.ToString('HH:00')

                switch ([string](Get-Prop $obj 'outcome' '')) {
                    'focused' {
                        $focused++
                        $curStreak++
                        $trailingSnoozes = 0
                        if ($curStreak -gt $bestStreak) { $bestStreak = $curStreak }
                        if (-not $hourly.ContainsKey($hourKey)) { $hourly[$hourKey] = @{ answered = 0; drifted = 0 } }
                        $hourly[$hourKey].answered++
                    }
                    'drifted' {
                        $drifted++
                        $curStreak = 0
                        $trailingSnoozes = 0
                        if (-not $hourly.ContainsKey($hourKey)) { $hourly[$hourKey] = @{ answered = 0; drifted = 0 } }
                        $hourly[$hourKey].answered++
                        $hourly[$hourKey].drifted++
                    }
                    'ai_rabbit_hole' {
                        $drifted++
                        $aiDrift++
                        $curStreak = 0
                        $trailingSnoozes = 0
                        if (-not $hourly.ContainsKey($hourKey)) { $hourly[$hourKey] = @{ answered = 0; drifted = 0 } }
                        $hourly[$hourKey].answered++
                        $hourly[$hourKey].drifted++
                    }
                    'snoozed' {
                        $snoozed++
                        $trailingSnoozes++
                    }
                    'unanswered' {
                        $unanswered++
                    }
                    'flow_started' {
                        $flowCount++
                        $trailingSnoozes = 0
                    }
                    'micro_start' {
                        $trailingSnoozes = 0
                    }
                    'late_night_stop' {
                        $trailingSnoozes = 0
                    }
                }
            } catch {
                # Skip malformed line
            }
        }
    }

    $answered = $focused + $drifted
    $rate = if ($answered -gt 0) { [int][Math]::Round(($focused * 100.0) / $answered) } else { $null }

    return [pscustomobject]@{
        DateString      = $Date.ToString('yyyy-MM-dd')
        Focused         = $focused
        Drifted         = $drifted
        AiDrift         = $aiDrift
        Answered        = $answered
        Snoozed         = $snoozed
        Unanswered      = $unanswered
        FlowCount       = $flowCount
        Streak          = $curStreak
        BestStreak      = $bestStreak
        TrailingSnoozes = $trailingSnoozes
        FocusRate       = $rate
        Hourly          = $hourly
        Events          = $events
    }
}

function Add-ParkingLotItem {
    param(
        [string]$Text,
        [string]$Source = 'popup',
        [string]$Path = $script:ParkingPath
    )
    $clean = ([string]$Text).Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return $null }
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $entry = [ordered]@{
        id     = [guid]::NewGuid().ToString('N').Substring(0, 12)
        ts     = ([DateTimeOffset]::Now).ToString('yyyy-MM-ddTHH:mm:ssK')
        text   = $clean
        status = 'open'
        source = $Source
    }
    $line = ($entry | ConvertTo-Json -Compress) + [Environment]::NewLine
    [System.IO.File]::AppendAllText($Path, $line, [System.Text.UTF8Encoding]::new($false))
    return $entry
}

function Read-ParkingLotItems {
    param(
        [switch]$OnlyOpen,
        [string]$Path = $script:ParkingPath
    )
    $items = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $Path)) { return $items.ToArray() }
    foreach ($line in [System.IO.File]::ReadLines($Path, [System.Text.Encoding]::UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $obj = ConvertFrom-JsonSafe -Json $line
            $st  = [string](Get-Prop $obj 'status' 'open')
            if ($OnlyOpen -and $st -ne 'open') { continue }
            $items.Add($obj)
        } catch { }
    }
    return $items.ToArray()
}

function Update-ParkingLotItemStatus {
    param(
        [string]$Id,
        [string]$NewStatus = 'done',
        [string]$Path = $script:ParkingPath
    )
    if ([string]::IsNullOrWhiteSpace($Id) -or -not (Test-Path -LiteralPath $Path)) { return $false }
    $updated = $false
    $outLines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in [System.IO.File]::ReadLines($Path, [System.Text.Encoding]::UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $obj = ConvertFrom-JsonSafe -Json $line
            if ([string](Get-Prop $obj 'id' '') -eq $Id) {
                $entry = [ordered]@{
                    id     = [string](Get-Prop $obj 'id' '')
                    ts     = [string](Get-Prop $obj 'ts' '')
                    text   = [string](Get-Prop $obj 'text' '')
                    status = $NewStatus
                    source = [string](Get-Prop $obj 'source' '')
                }
                $outLines.Add(($entry | ConvertTo-Json -Compress))
                $updated = $true
            } else {
                $outLines.Add($line)
            }
        } catch {
            $outLines.Add($line)
        }
    }
    if ($updated) {
        $tmp = "$Path.tmp.$PID"
        $body = ($outLines -join [Environment]::NewLine) + [Environment]::NewLine
        [System.IO.File]::WriteAllText($tmp, $body, [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::Move($tmp, $Path, $true)
    }
    return $updated
}

function Complete-ParkingLotItem {
    param(
        [string]$Id,
        [string]$Path = $script:ParkingPath
    )
    return (Update-ParkingLotItemStatus -Id $Id -NewStatus 'done' -Path $Path)
}

function Get-ParkingLotSummary {
    param([string]$Path = $script:ParkingPath)
    $all = @(Read-ParkingLotItems -Path $Path)
    $open = [System.Collections.Generic.List[object]]::new()
    $dropped = 0
    $done = 0
    foreach ($it in $all) {
        $st = [string](Get-Prop $it 'status' 'open')
        if ($st -eq 'open') { $open.Add($it) }
        elseif ($st -eq 'dropped') { $dropped++ }
        elseif ($st -eq 'done') { $done++ }
    }
    return [pscustomobject]@{
        OpenItems    = $open.ToArray()
        DroppedCount = $dropped
        DoneCount    = $done
    }
}

#endregion

#region ActivityWatch Client & AI Context Classification

$script:AwHttpClient     = $null
$script:AwWindowBucket   = $null
$script:AwAfkBucket      = $null
$script:AwBackoffUntil   = [DateTimeOffset]::MinValue

function Get-AwHttpClient {
    if ($null -eq $script:AwHttpClient) {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromMilliseconds(1200)
        $script:AwHttpClient = $client
    }
    return $script:AwHttpClient
}

function Test-EventCategory {
    param(
        [string]$App,
        [string]$Title,
        $Config
    )
    $appLow   = ([string]$App).ToLowerInvariant()
    $titleLow = ([string]$Title).ToLowerInvariant()

    if ($appLow -eq 'lockapp.exe' -or $titleLow -like '*锁屏界面*') {
        return 'lock'
    }

    $combined = "$appLow $titleLow"

    # 1. Study whitelist always takes priority so using AI for thesis/Anki is not flagged
    foreach ($kw in $Config.aiGuard.studyWhitelist) {
        $k = ([string]$kw).Trim().ToLowerInvariant()
        if ($k.Length -gt 0 -and $combined.Contains($k)) {
            return 'study'
        }
    }

    # 2. User-editable AI Vibe / CLI / Agent / distraction keywords (checked before web AI chat so e.g. "最新ChatGPT话题 - LINUX DO" is caught, while removing a keyword in Settings takes effect immediately)
    foreach ($kw in $Config.aiGuard.aiKeywords) {
        $k = ([string]$kw).Trim().ToLowerInvariant()
        if ($k.Length -gt 0 -and $combined.Contains($k)) {
            return 'ai'
        }
    }

    # 3. Browser web AI chats are classified as study
    $browsers = @('msedge.exe', 'chrome.exe', 'firefox.exe', 'brave.exe', 'tabbit browser.exe', 'vivaldi.exe', 'arc.exe')
    if ($Config.aiGuard.webAiChatAsStudy -and ($appLow -in $browsers)) {
        foreach ($kw in $Config.aiGuard.webAiChatKeywords) {
            $k = ([string]$kw).Trim().ToLowerInvariant()
            if ($k.Length -gt 0 -and $titleLow.Contains($k)) {
                return 'study'
            }
        }
    }

    return 'other'
}

function Aggregate-AwEvents {
    param(
        $Events,
        $Config
    )
    $aiSec      = 0.0
    $studySec   = 0.0
    $totalSec   = 0.0
    $topAiApp   = ''
    $aiByApp    = @{}
    $switches   = 0
    $prevApp    = ''
    $prevEndTs  = $null
    $eventCount = 0

    foreach ($ev in @($Events)) {
        if ($null -eq $ev) { continue }
        $dur = 0.0
        [void][double]::TryParse([string](Get-Prop $ev 'duration' '0'), [System.Globalization.CultureInfo]::InvariantCulture, [ref]$dur)
        if ($dur -le 0) { continue }
        $eventCount++

        $evStart = [DateTimeOffset]::MinValue
        $hasTs = TryParse-IsoTimestamp -Text ([string](Get-Prop $ev 'timestamp' '')) -Result ([ref]$evStart)
        if ($hasTs -and $null -ne $prevEndTs) {
            $gapSec = ($evStart - $prevEndTs).TotalSeconds
            # Excised AFK / lock / sleep gap (>30s) or non-monotonic ordering breaks switch continuity
            if ($gapSec -gt 30.0 -or $gapSec -lt -5.0) {
                $prevApp = ''
            }
        }

        $data  = Get-Prop $ev 'data'
        $app   = [string](Get-Prop $data 'app' '')
        $title = [string](Get-Prop $data 'title' '')
        $cat   = Test-EventCategory -App $app -Title $title -Config $Config

        if ($cat -eq 'lock') {
            $prevApp = ''
            if ($hasTs) { $prevEndTs = $evStart.AddSeconds($dur) }
            continue
        }

        $totalSec += $dur
        if ($cat -eq 'ai') {
            $aiSec += $dur
            if (-not $aiByApp.ContainsKey($app)) { $aiByApp[$app] = 0.0 }
            $aiByApp[$app] += $dur
        } elseif ($cat -eq 'study') {
            $studySec += $dur
        }

        # Ignore <2s Alt-Tab flickers before counting cross-app switches
        if ($dur -ge 2.0) {
            $normApp = $app.Trim().ToLowerInvariant()
            if ($normApp.Length -gt 0) {
                if ($prevApp.Length -gt 0 -and $normApp -ne $prevApp) {
                    $switches++
                }
                $prevApp = $normApp
            }
            if ($hasTs) { $prevEndTs = $evStart.AddSeconds($dur) }
        } elseif ($hasTs -and $null -ne $prevEndTs) {
            $candEnd = $evStart.AddSeconds($dur)
            if ($candEnd -gt $prevEndTs) { $prevEndTs = $candEnd }
        }
    }

    if ($aiByApp.Count -gt 0) {
        $best = $aiByApp.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1
        $topAiApp = [string]$best.Key
    }

    return [pscustomobject]@{
        Available    = $true
        HasCoverage  = ($eventCount -gt 0)
        AiMinutes    = [Math]::Round($aiSec / 60.0, 1)
        StudyMinutes = [Math]::Round($studySec / 60.0, 1)
        TotalMinutes = [Math]::Round($totalSec / 60.0, 1)
        TopAiApp     = $topAiApp
        SwitchCount  = $switches
    }
}

function Ensure-AwBuckets {
    param($Config)
    if (-not [string]::IsNullOrWhiteSpace($script:AwWindowBucket) -and -not [string]::IsNullOrWhiteSpace($script:AwAfkBucket)) {
        return $true
    }
    $now = [DateTimeOffset]::Now
    if ($now -lt $script:AwBackoffUntil) { return $false }

    try {
        $client = Get-AwHttpClient
        $url    = "$($Config.aiGuard.awApiUrl)/api/0/buckets/"
        $json   = $client.GetStringAsync($url).GetAwaiter().GetResult()
        $obj    = ConvertFrom-JsonSafe -Json $json
        $names  = @($obj.PSObject.Properties.Name)

        # Pair window and afk buckets strictly on the SAME host suffix
        $hostSuffix = $env:COMPUTERNAME
        $winSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $afkSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $winMap = @{}
        $afkMap = @{}
        foreach ($n in $names) {
            if ($n -like 'aw-watcher-window_*') {
                $h = $n.Substring('aw-watcher-window_'.Length)
                [void]$winSet.Add($h)
                $winMap[$h.ToLowerInvariant()] = $n
            } elseif ($n -like 'aw-watcher-afk_*') {
                $h = $n.Substring('aw-watcher-afk_'.Length)
                [void]$afkSet.Add($h)
                $afkMap[$h.ToLowerInvariant()] = $n
            }
        }

        $chosenHost = $null
        if ($winSet.Contains($hostSuffix) -and $afkSet.Contains($hostSuffix)) {
            $chosenHost = $hostSuffix.ToLowerInvariant()
        } else {
            foreach ($h in $winSet) {
                if ($afkSet.Contains($h)) {
                    $chosenHost = $h.ToLowerInvariant()
                    break
                }
            }
        }

        if ($null -ne $chosenHost) {
            $script:AwWindowBucket = [string]$winMap[$chosenHost]
            $script:AwAfkBucket    = [string]$afkMap[$chosenHost]
            return $true
        }
        $script:AwBackoffUntil = $now.AddMinutes(2)
        return $false
    } catch {
        $script:AwBackoffUntil = $now.AddMinutes(2)
        return $false
    }
}

function Parse-AwQueryEvents {
    param([string]$ResponseJson)
    if ([string]::IsNullOrWhiteSpace($ResponseJson)) { return @() }
    $parsed = ConvertFrom-JsonSafe -Json $ResponseJson -NoEnumerate
    if ($parsed -is [System.Array] -and $parsed.Count -gt 0) {
        $first = $parsed[0]
        if ($first -is [System.Array]) {
            return $first
        }
        return $parsed
    }
    return @()
}

function Query-AwWindowSummary {
    param(
        [DateTimeOffset]$StartDt,
        [DateTimeOffset]$EndDt,
        $Config
    )
    $fallback = [pscustomobject]@{
        Available    = $false
        HasCoverage  = $false
        AiMinutes    = 0.0
        StudyMinutes = 0.0
        TotalMinutes = 0.0
        TopAiApp     = ''
        SwitchCount  = 0
    }

    if (-not $Config.aiGuard.enabled) { return $fallback }
    $now = [DateTimeOffset]::Now
    if ($now -lt $script:AwBackoffUntil) { return $fallback }
    if (-not (Ensure-AwBuckets -Config $Config)) { return $fallback }

    try {
        $client = Get-AwHttpClient
        $url    = "$($Config.aiGuard.awApiUrl)/api/0/query/"
        $tp     = "$($StartDt.ToString('yyyy-MM-ddTHH:mm:ssK'))/$($EndDt.ToString('yyyy-MM-ddTHH:mm:ssK'))"
        $wb     = $script:AwWindowBucket
        $ab     = $script:AwAfkBucket

        $payloadObj = @{
            timeperiods = @($tp)
            query       = @(
                "events = flood(query_bucket(`"$wb`"));",
                "not_afk = flood(query_bucket(`"$ab`"));",
                "not_afk = filter_keyvals(not_afk, `"status`", [`"not-afk`"]);",
                "events = filter_period_intersect(events, not_afk);",
                "RETURN = events;"
            )
        }
        $body    = $payloadObj | ConvertTo-Json -Depth 4 -Compress
        $content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
        try {
            $resp = $client.PostAsync($url, $content).GetAwaiter().GetResult()
            if (-not $resp.IsSuccessStatusCode) {
                $script:AwWindowBucket = $null
                $script:AwAfkBucket    = $null
                $script:AwBackoffUntil = $now.AddMinutes(2)
                return $fallback
            }
            $respJson = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        } finally {
            $content.Dispose()
        }

        $events = @(Parse-AwQueryEvents -ResponseJson $respJson)
        return (Aggregate-AwEvents -Events $events -Config $Config)
    } catch {
        $script:AwWindowBucket = $null
        $script:AwAfkBucket    = $null
        $script:AwBackoffUntil = $now.AddMinutes(2)
        return $fallback
    }
}

function Get-ProbeContext {
    param(
        $Config,
        [string]$ForcedCardStyle = '',
        [DateTimeOffset]$Now = [DateTimeOffset]::Now
    )
    $fg = [StudyFocusNative]::GetForegroundInfo()
    $fgCat = Test-EventCategory -App $fg.ProcessName -Title $fg.Title -Config $Config

    $lookback = [int]$Config.aiGuard.lookbackMinutes
    $awRecent = Query-AwWindowSummary -StartDt $Now.AddMinutes(-$lookback) -EndDt $Now -Config $Config
    $hasAwCoverage = ($awRecent.Available -and $awRecent.HasCoverage)

    $inLateNight = Test-LateNightGuardWindow -Config $Config -Now $Now

    $cardStyle = 'normal'
    $snoozeEscalated = ($script:ConsecutiveSnoozes -ge 2)
    if (-not [string]::IsNullOrWhiteSpace($ForcedCardStyle)) {
        $cardStyle = $ForcedCardStyle
    } elseif ($inLateNight -and $fgCat -eq 'ai' -and (
        (-not $hasAwCoverage) -or ($awRecent.AiMinutes -ge $Config.aiGuard.lateNightGuard.aiTriggerMinutes)
    )) {
        $cardStyle = 'late_night_ai'
    } elseif ($snoozeEscalated) {
        $cardStyle = 'ai_warning'
    } elseif ($Config.aiGuard.enabled -and $fgCat -eq 'ai' -and (
        ($hasAwCoverage -and $awRecent.AiMinutes -ge $Config.aiGuard.warnThresholdMinutes) -or
        (-not $hasAwCoverage)
    )) {
        $cardStyle = 'ai_warning'
    }

    return [pscustomobject]@{
        CardStyle          = $cardStyle
        SnoozeEscalated    = $snoozeEscalated
        ConsecutiveSnoozes = $script:ConsecutiveSnoozes
        ForegroundApp      = $fg.ProcessName
        ForegroundTitle    = $fg.Title
        ForegroundCat      = $fgCat
        AwAvailable        = $hasAwCoverage
        RecentAiMinutes    = $awRecent.AiMinutes
        SwitchCount        = $awRecent.SwitchCount
        LookbackMinutes    = $lookback
        TopAiApp           = $awRecent.TopAiApp
        SnapshotGoal       = $Config.goal
        SnapshotMode       = $Config.interval.mode
        SnapshotInterval   = $script:CurrentIntervalMin
    }
}

#endregion

#region Scheduling & Suppression Helpers

function Test-WithinStudyHours {
    param(
        [string]$StartHHMM,
        [string]$EndHHMM,
        [DateTime]$Now = (Get-Date)
    )
    $startTs = [TimeSpan]::ParseExact($StartHHMM, 'hh\:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    $endTs   = [TimeSpan]::ParseExact($EndHHMM, 'hh\:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    $curTs   = $Now.TimeOfDay

    if ($startTs -eq $endTs) { return $true }
    if ($startTs -lt $endTs) {
        return ($curTs -ge $startTs -and $curTs -le $endTs)
    } else {
        # Overnight window e.g. 23:00 - 02:00
        return ($curTs -ge $startTs -or $curTs -le $endTs)
    }
}

function Get-NextIntervalMinutes {
    param($Config)
    if ($Config.interval.mode -eq 'fixed') {
        return [double]$Config.interval.fixedMinutes
    }
    $minSec = [int]($Config.interval.minMinutes * 60)
    $maxSec = [int]($Config.interval.maxMinutes * 60)
    if ($maxSec -le $minSec) { return [double]$Config.interval.minMinutes }
    $chosenSec = Get-Random -Minimum $minSec -Maximum ($maxSec + 1)
    return ($chosenSec / 60.0)
}

function Test-LateNightGuardWindow {
    param($Config, [DateTimeOffset]$Now = [DateTimeOffset]::Now)
    if (-not $Config.aiGuard.enabled -or -not $Config.aiGuard.lateNightGuard.enabled) { return $false }
    return (Test-WithinStudyHours -StartHHMM $Config.aiGuard.lateNightGuard.start -EndHHMM $Config.aiGuard.lateNightGuard.end -Now $Now.LocalDateTime)
}

function Read-StretchlyProfile {
    param([string]$ConfigPath = (Join-Path $env:APPDATA 'Stretchly\config.json'))
    $res = [pscustomobject]@{
        Installed    = $false
        Running      = [StudyFocusNative]::IsStretchlyRunning()
        MicroMin     = 0
        LongMin      = 0
        MicroDurSec  = 0
        LongDurMin   = 0
        IdleResetMin = 0
    }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $res }
    try {
        $raw = ConvertFrom-JsonSafe -Json (Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8)
        $mIntMs = [double](Get-Prop $raw 'microbreakInterval' 0)
        $mDurMs = [double](Get-Prop $raw 'microbreakDuration' 0)
        $bCount = [int](Get-Prop $raw 'breakInterval' 2)
        $bDurMs = [double](Get-Prop $raw 'breakDuration' 0)
        $idleMs = [double](Get-Prop $raw 'naturalBreaksInactivityResetTime' 0)

        $microMin = if ($mIntMs -gt 0) { [int][Math]::Round($mIntMs / 60000.0) } else { 0 }
        $longMin  = if ($microMin -gt 0) { $microMin * ($bCount + 1) } else { 0 }
        return [pscustomobject]@{
            Installed    = $true
            Running      = [StudyFocusNative]::IsStretchlyRunning()
            MicroMin     = $microMin
            LongMin      = $longMin
            MicroDurSec  = [int][Math]::Round($mDurMs / 1000.0)
            LongDurMin   = [int][Math]::Round($bDurMs / 60000.0)
            IdleResetMin = [int][Math]::Round($idleMs / 60000.0)
        }
    } catch {
        return $res
    }
}

$script:PromptDecks = @{}

function Get-NonRepeatingItem {
    param(
        [string]$DeckName,
        [string[]]$Pool
    )
    if ($null -eq $Pool -or $Pool.Count -eq 0) { return '' }
    if ($Pool.Count -eq 1) { return $Pool[0] }

    if (-not $script:PromptDecks.ContainsKey($DeckName)) {
        $script:PromptDecks[$DeckName] = @{
            Queue = [System.Collections.Generic.Queue[string]]::new()
            Last  = ''
            Sig   = ''
        }
    }
    $deck = $script:PromptDecks[$DeckName]
    $sig  = "$($Pool.Count)|$($Pool[0])|$($Pool[$Pool.Count - 1])"
    if ($deck.Sig -ne $sig -or $deck.Queue.Count -eq 0) {
        $shuffled = [System.Collections.Generic.List[string]]::new()
        foreach ($item in ($Pool | Get-Random -Count $Pool.Count)) {
            $shuffled.Add([string]$item)
        }
        # Avoid repeating the exact last shown prompt across reshuffle boundary
        if ($shuffled.Count -gt 1 -and $shuffled[0] -eq $deck.Last) {
            $tmp = $shuffled[0]
            $shuffled[0] = $shuffled[$shuffled.Count - 1]
            $shuffled[$shuffled.Count - 1] = $tmp
        }
        $deck.Queue = [System.Collections.Generic.Queue[string]]::new($shuffled)
        $deck.Sig   = $sig
    }
    $next = $deck.Queue.Dequeue()
    $deck.Last = $next
    return $next
}

function Load-CustomPrompts {
    param([string]$Path = $script:PromptsPath)
    $res = @{
        prompts          = @()
        recallPrompts    = @()
        aiWarningPrompts = @()
        snoozePrompts    = @()
        lateNightPrompts = @()
        subHints         = @()
    }
    if (-not (Test-Path -LiteralPath $Path)) { return $res }
    try {
        $raw = ConvertFrom-JsonSafe -Json (Get-Content -LiteralPath $Path -Raw -Encoding UTF8)
        foreach ($key in @($res.Keys)) {
            if (Test-HasProp $raw $key) {
                $res[$key] = ConvertTo-KeywordList (Get-Prop $raw $key) @()
            }
        }
    } catch {
        Write-ErrorLog "Custom prompts load failed ($Path): $_"
    }
    return $res
}

function Format-OpportunityCostHint {
    param([double]$Minutes)
    if ($Minutes -lt 5) { return '' }
    $ankiCards = [int][Math]::Max(5, [Math]::Round($Minutes * 2.0))
    $problems  = [int][Math]::Max(1, [Math]::Round($Minutes / 6.0))
    return "（≈ 可刷 $ankiCards 张 Anki 或 $problems 道题）"
}

function Get-SuppressionReason {
    param($Config, [DateTimeOffset]$Now = [DateTimeOffset]::Now)
    if ($script:IsIndefinitelyPaused) { return '手动暂停中' }
    if ($null -ne $script:PausedUntil -and $Now -lt $script:PausedUntil) {
        return ("暂停至 " + $script:PausedUntil.LocalDateTime.ToString('HH:mm'))
    }
    if ($null -ne $script:QuietUntil -and $Now -lt $script:QuietUntil) {
        return ("深度心流至 " + $script:QuietUntil.LocalDateTime.ToString('HH:mm'))
    }

    $inStudy = Test-WithinStudyHours -StartHHMM $Config.schedule.start -EndHHMM $Config.schedule.end -Now $Now.LocalDateTime
    if (-not $inStudy) {
        if (Test-LateNightGuardWindow -Config $Config -Now $Now) {
            $fg = [StudyFocusNative]::GetForegroundInfo()
            $fgCat = Test-EventCategory -App $fg.ProcessName -Title $fg.Title -Config $Config
            if ($fgCat -ne 'ai') {
                return '深夜守卫待命（未在 AI 窗口）'
            }
        } else {
            return ("非学习时段 (" + $Config.schedule.start + "-" + $Config.schedule.end + ")")
        }
    }

    if ($Config.idleMinutes -gt 0) {
        $idleMs = [StudyFocusNative]::GetIdleMilliseconds()
        if ($idleMs -ge ([uint64]$Config.idleMinutes * 60000)) {
            return '检测到离开电脑'
        }
    }
    if ($Config.suppressDuringStretchly -and [StudyFocusNative]::IsStretchlyBreakVisible()) {
        return '避让 Stretchly 休息中'
    }
    if ($Config.suppressDuringFullscreen -and [StudyFocusNative]::IsFullscreenForeground($PID)) {
        return '避让全屏应用中'
    }
    return $null
}

#endregion

#region SelfTest Mode

if ($SelfTest) {
    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("StudyFocus_SelfTest_" + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

        # 1. XAML parse + FindName validation
        $xamlMap = @{}
        foreach ($xamlName in @('StudyFocus.xaml', 'SettingsDialog.xaml', 'ReviewDialog.xaml')) {
            $xp = Join-Path $script:AppDir $xamlName
            $xml = [xml](Get-Content -LiteralPath $xp -Raw -Encoding UTF8)
            $reader = [System.Xml.XmlNodeReader]::new($xml)
            $xamlMap[$xamlName] = [System.Windows.Markup.XamlReader]::Load($reader)
            $reader.Close()
        }
        foreach ($n in @('CardRootBorder','TopAccentBar','DotAccent','TxtHeaderTitle','TxtMeta','TxtCountdown','BorderAwContext','TxtAwContext','BorderGoal','TxtGoal','PanelProbe','TxtPrompt','TxtSubHint','BtnFocused','BtnDrifted','BtnSnooze','BtnFlow','BtnMicroStart','BtnClose','PanelReset','TxtResetTitle','TxtResetCue','TxtParkIdea','BtnParkSave','TxtParkError','BtnBackToWork','BarProgress')) {
            if ($null -eq $xamlMap['StudyFocus.xaml'].FindName($n)) { throw "StudyFocus.xaml missing $n" }
        }
        foreach ($n in @('TxtGoal','TxtResetCue','ChkRecall','RadVariable','RadFixed','TxtMinMin','TxtMaxMin','TxtFixedMin','TxtStart','TxtEnd','TxtIdleMin','RadCorner','RadCenter','TxtTimeoutSec','ChkSound','ChkReturnStudy','TxtStudyApps','ChkStretchly','ChkFullscreen','ChkStartup','ChkAiGuard','TxtAwLookback','TxtAwWarn','TxtFragThreshold','TxtUrgeSec','ChkLateNight','TxtLateStart','TxtLateEnd','TxtLateMin','TxtWhitelist','TxtAiKeywords','BtnCancel','BtnSave')) {
            if ($null -eq $xamlMap['SettingsDialog.xaml'].FindName($n)) { throw "SettingsDialog.xaml missing $n" }
        }
        foreach ($n in @('TxtDateTitle','TxtNextProbe','BtnProbeNow','TxtAwSummary','TxtFocusRate','TxtFocusDetail','TxtAiDrift','TxtStreakLine','TxtOtherCount','TxtFlowCount','TxtQuickGoal','BtnUpdateGoal','TxtHourly','TxtParkHeader','BtnParkDrop','BtnParkDone','TxtReviewParkInput','BtnReviewParkAdd','LstParking','LstEvents','BtnOpenLogs','BtnCloseReview')) {
            if ($null -eq $xamlMap['ReviewDialog.xaml'].FindName($n)) { throw "ReviewDialog.xaml missing $n" }
        }

        # 2. Config repair + atomic save/load (including empty keyword list preservation & partial lookback clamp)
        $cfgPath = Join-Path $tempDir 'config.json'
        $badCfg = [pscustomobject]@{
            interval = [pscustomobject]@{ mode = 'invalid'; fixedMinutes = 999; minMinutes = 20; maxMinutes = 5 }
            schedule = [pscustomobject]@{ start = 'bad'; end = '22:30' }
            popup    = [pscustomobject]@{ mode = 'center'; timeoutSeconds = -10 }
            idleMinutes = 999
            soundEnabled = 'false'
            suppressDuringStretchly = 'notabool'
            aiGuard = [pscustomobject]@{
                enabled = 'true'
                awApiUrl = 'https://evil.example.com'
                lookbackMinutes = 5
                studyWhitelist = ''
            }
        }
        Save-Config -Config $badCfg -Path $cfgPath
        $loaded = Load-Config -Path $cfgPath
        if ($loaded.interval.mode -ne 'variable') { throw 'mode repair failed' }
        if ($loaded.interval.fixedMinutes -ne 120) { throw 'fixedMinutes clamp failed' }
        if ($loaded.interval.minMinutes -ne 5 -or $loaded.interval.maxMinutes -ne 20) { throw 'min/max swap failed' }
        if ($loaded.schedule.start -ne '08:00' -or $loaded.schedule.end -ne '22:30') { throw 'schedule repair failed' }
        if ($loaded.popup.timeoutSeconds -ne 0) { throw 'timeout clamp failed' }
        if ($loaded.idleMinutes -ne 60) { throw 'idle clamp failed' }
        if ($loaded.soundEnabled -ne $false) { throw 'string false bool parse failed' }
        if ($loaded.suppressDuringStretchly -ne $true) { throw 'invalid bool default fallback failed' }
        if ($loaded.aiGuard.awApiUrl -ne 'http://127.0.0.1:5600') { throw 'non-localhost awApiUrl should be rejected' }
        if ($loaded.aiGuard.warnThresholdMinutes -ne 5) { throw 'partial lookback warnThreshold clamp failed' }
        if ($loaded.aiGuard.lateNightGuard.aiTriggerMinutes -ne 5) { throw 'partial lookback lateNight clamp failed' }
        if (@($loaded.aiGuard.studyWhitelist).Count -ne 0) { throw 'empty studyWhitelist preservation failed' }

        # 3. AI Vibe vs Study whitelist & Web AI Chat & Hybrid Chat classification + AW event aggregation
        $defCfg = Get-DefaultConfig
        if ((Test-EventCategory 'Antigravity.exe' '机械工程控制基础Anki题干检查 - 机械电子工程毕业设计' $defCfg) -ne 'study') { throw 'whitelist priority failed' }
        if ((Test-EventCategory 'Antigravity.exe' '配置OpenCode本地模型 - Antigravity' $defCfg) -ne 'ai') { throw 'ai vibe detection failed' }
        if ((Test-EventCategory 'WindowsTerminal.exe' 'π - session' $defCfg) -ne 'ai') { throw 'terminal CLI detection failed' }
        if ((Test-EventCategory 'Doubao.exe' '豆包工作 - 自动整理' $defCfg) -ne 'ai') { throw 'doubao work detection failed' }
        if ((Test-EventCategory 'Doubao.exe' '美学史学科建立者问题 - 豆包' $defCfg) -ne 'study') { throw 'doubao study whitelist failed' }
        if ((Test-EventCategory 'ChatGPT.exe' 'ChatGPT' $defCfg) -ne 'other') { throw 'ChatGPT/Codex desktop chat should stay hybrid other' }
        if ((Test-EventCategory 'msedge.exe' 'Google AI Studio' $defCfg) -ne 'study') { throw 'web AI Studio should be study' }
        if ((Test-EventCategory 'msedge.exe' 'ChatGPT' $defCfg) -ne 'study') { throw 'web ChatGPT should be study' }
        if ((Test-EventCategory 'msedge.exe' 'DeepSeek' $defCfg) -ne 'study') { throw 'web DeepSeek should be study' }
        if ((Test-EventCategory 'msedge.exe' '最新ChatGPT话题 - LINUX DO - Microsoft Edge' $defCfg) -ne 'ai') { throw 'linux.do with ChatGPT in title must be ai' }
        if ((Test-EventCategory 'Anki.exe' '账户 1 - Anki' $defCfg) -ne 'study') { throw 'Anki detection failed' }
        if ((Test-EventCategory 'LockApp.exe' 'Windows 默认锁屏界面' $defCfg) -ne 'lock') { throw 'LockApp filter failed' }

        $mockEvents = @(
            [pscustomobject]@{ duration = 1200; data = [pscustomobject]@{ app = 'Antigravity.exe'; title = '配置OpenCode本地模型' } },
            [pscustomobject]@{ duration = 600;  data = [pscustomobject]@{ app = 'Antigravity.exe'; title = '机械电子工程毕业设计' } },
            [pscustomobject]@{ duration = 900;  data = [pscustomobject]@{ app = 'LockApp.exe';     title = 'Windows 默认锁屏界面' } },
            [pscustomobject]@{ duration = 300;  data = [pscustomobject]@{ app = 'msedge.exe';      title = 'Google AI Studio' } },
            [pscustomobject]@{ duration = 300;  data = [pscustomobject]@{ app = 'msedge.exe';      title = 'LINUX DO - 讨论' } }
        )
        $agg = Aggregate-AwEvents -Events $mockEvents -Config $defCfg
        if ($agg.AiMinutes -ne 25.0 -or $agg.StudyMinutes -ne 15.0 -or $agg.TotalMinutes -ne 40.0 -or $agg.TopAiApp -ne 'Antigravity.exe') {
            throw "AW aggregate mismatch: $($agg | ConvertTo-Json -Compress)"
        }

        # 3a. Nested AW JSON response parsing (-NoEnumerate regression check!)
        $nestedJson = '[[{"duration":600,"data":{"app":"Antigravity.exe","title":"配置模型"}},{"duration":300,"data":{"app":"WorkBuddy-app.exe","title":"WorkBuddy"}},{"duration":300,"data":{"app":"msedge.exe","title":"首页 - 知乎"}}]]'
        $parsedNested = @(Parse-AwQueryEvents -ResponseJson $nestedJson)
        if ($parsedNested.Count -ne 3) { throw "nested AW JSON unrolling regression: got $($parsedNested.Count)" }
        $nestedAgg = Aggregate-AwEvents -Events $parsedNested -Config $defCfg
        if ($nestedAgg.AiMinutes -ne 20.0) { throw "nested AW AiMinutes mismatch: got $($nestedAgg.AiMinutes)" }

        # 3b. Switch counting edge cases: A->B(1s)->A = 0, A->B(1s)->C = 1, A->Lock->B = 0, A->excised AFK gap(600s)->B = 0
        $swCase1 = @(
            [pscustomobject]@{ timestamp = '2026-12-10T10:00:00+08:00'; duration = 60; data = [pscustomobject]@{ app = 'Anki.exe'; title = 'Anki' } },
            [pscustomobject]@{ timestamp = '2026-12-10T10:01:00+08:00'; duration = 1;  data = [pscustomobject]@{ app = 'msedge.exe'; title = 'Edge' } },
            [pscustomobject]@{ timestamp = '2026-12-10T10:01:01+08:00'; duration = 60; data = [pscustomobject]@{ app = 'Anki.exe'; title = 'Anki' } }
        )
        if ((Aggregate-AwEvents -Events $swCase1 -Config $defCfg).SwitchCount -ne 0) { throw 'switch flicker A->B(1s)->A should be 0' }

        $swCase2 = @(
            [pscustomobject]@{ timestamp = '2026-12-10T10:00:00+08:00'; duration = 60; data = [pscustomobject]@{ app = 'Anki.exe'; title = 'Anki' } },
            [pscustomobject]@{ timestamp = '2026-12-10T10:01:00+08:00'; duration = 1;  data = [pscustomobject]@{ app = 'msedge.exe'; title = 'Edge' } },
            [pscustomobject]@{ timestamp = '2026-12-10T10:01:01+08:00'; duration = 60; data = [pscustomobject]@{ app = 'Antigravity.exe'; title = 'AG' } }
        )
        if ((Aggregate-AwEvents -Events $swCase2 -Config $defCfg).SwitchCount -ne 1) { throw 'switch flicker A->B(1s)->C should be 1' }

        $swCase3 = @(
            [pscustomobject]@{ timestamp = '2026-12-10T10:00:00+08:00'; duration = 60;  data = [pscustomobject]@{ app = 'Anki.exe'; title = 'Anki' } },
            [pscustomobject]@{ timestamp = '2026-12-10T10:01:00+08:00'; duration = 300; data = [pscustomobject]@{ app = 'LockApp.exe'; title = 'Windows 默认锁屏界面' } },
            [pscustomobject]@{ timestamp = '2026-12-10T10:06:00+08:00'; duration = 60;  data = [pscustomobject]@{ app = 'msedge.exe'; title = 'Edge' } }
        )
        if ((Aggregate-AwEvents -Events $swCase3 -Config $defCfg).SwitchCount -ne 0) { throw 'lock gap should break switch sequence' }

        $swCase4 = @(
            [pscustomobject]@{ timestamp = '2026-12-10T10:00:00+08:00'; duration = 60; data = [pscustomobject]@{ app = 'Anki.exe'; title = 'Anki' } },
            [pscustomobject]@{ timestamp = '2026-12-10T10:15:00+08:00'; duration = 60; data = [pscustomobject]@{ app = 'msedge.exe'; title = 'Edge' } }
        )
        if ((Aggregate-AwEvents -Events $swCase4 -Config $defCfg).SwitchCount -ne 0) { throw 'excised AFK gap (>30s) should break switch sequence' }

        # 3b2. Removing a keyword in user config must take effect (no hardcoded override) + ISO string preservation
        $customCfg = Get-DefaultConfig
        $customCfg.aiGuard.aiKeywords = @('antigravity')
        if ((Test-EventCategory 'msedge.exe' '首页 - 知乎' $customCfg) -eq 'ai') { throw 'removed keyword should not stay hardcoded' }
        if ((Test-EventCategory 'msedge.exe' 'Qwen Studio' $defCfg) -eq 'ai') { throw 'Qwen Studio in Edge should not match qwen4' }
        if ((Normalize-TimeHHMM '9:05') -ne '09:05') { throw 'single-digit hour normalization failed' }

        # 3c. Parking Lot add -> read -> complete by ID (including ISO-like text preservation!)
        $parkPath = Join-Path $tempDir 'parking-lot.jsonl'
        $pk1 = Add-ParkingLotItem -Text '2026-12-31T23:59:00+08:00' -Source 'popup' -Path $parkPath
        $pk2 = Add-ParkingLotItem -Text '看 linux.do 那个帖子' -Source 'review' -Path $parkPath
        $openInit = @(Read-ParkingLotItems -OnlyOpen -Path $parkPath)
        if ($openInit.Count -ne 2 -or $openInit[0].text -ne '2026-12-31T23:59:00+08:00') { throw 'parking lot ISO text preservation failed' }
        if (-not (Complete-ParkingLotItem -Id $pk1.id -Path $parkPath)) { throw 'parking lot complete failed' }
        $pk3 = Add-ParkingLotItem -Text '临时想换个桌面主题' -Source 'popup' -Path $parkPath
        if (-not (Update-ParkingLotItemStatus -Id $pk3.id -NewStatus 'dropped' -Path $parkPath)) { throw 'parking lot drop failed' }
        $pkSum = Get-ParkingLotSummary -Path $parkPath
        if (@($pkSum.OpenItems).Count -ne 1 -or $pkSum.OpenItems[0].id -ne $pk2.id -or $pkSum.DoneCount -ne 1 -or $pkSum.DroppedCount -ne 1) {
            throw 'parking lot summary mismatch after done/drop'
        }

        # 3c2. Shuffle-bag prompt picker never repeats within a cycle or across reshuffle boundary
        $samplePool = @('P1', 'P2', 'P3', 'P4')
        $seenCycle = [System.Collections.Generic.HashSet[string]]::new()
        $prevPicked = ''
        for ($k = 0; $k -lt 8; $k++) {
            $pick = Get-NonRepeatingItem -DeckName 'selftest_deck' -Pool $samplePool
            if ($pick -eq $prevPicked) { throw "shuffle-bag repeated consecutively: $pick" }
            if ($k -lt 4) { [void]$seenCycle.Add($pick) }
            $prevPicked = $pick
        }
        if ($seenCycle.Count -ne 4) { throw 'shuffle-bag did not cover full pool before reshuffling' }

        # 3c3. Custom prompts.json loader + opportunity cost formatter
        $cpPath = Join-Path $tempDir 'prompts.json'
        '{"prompts":["自定义考研提醒1","自定义考研提醒2"],"aiWarningPrompts":["别玩模型了快去刷题"]}' | Set-Content -LiteralPath $cpPath -Encoding UTF8
        $cp = Load-CustomPrompts -Path $cpPath
        if (@($cp.prompts).Count -ne 2 -or @($cp.aiWarningPrompts).Count -ne 1) { throw 'custom prompts.json load failed' }
        if ((Format-OpportunityCostHint 15) -notlike '*30 张 Anki*') { throw 'opportunity cost format failed' }

        # 3d. Stretchly profile parser (read-only)
        $stMockPath = Join-Path $tempDir 'stretchly-config.json'
        '{"microbreakInterval":1500000,"microbreakDuration":30000,"breakInterval":2,"breakDuration":300000,"naturalBreaksInactivityResetTime":300000}' | Set-Content -Path $stMockPath -Encoding UTF8
        $stProf = Read-StretchlyProfile -ConfigPath $stMockPath
        if (-not $stProf.Installed -or $stProf.MicroMin -ne 25 -or $stProf.LongMin -ne 75 -or $stProf.MicroDurSec -ne 30 -or $stProf.LongDurMin -ne 5) {
            throw "Stretchly profile parse failed: $($stProf | ConvertTo-Json -Compress)"
        }

        # 4. Study hours (normal + overnight)
        if (-not (Test-WithinStudyHours '08:00' '23:00' ([DateTime]'2026-12-10 10:00:00'))) { throw 'daytime check failed' }
        if (Test-WithinStudyHours '08:00' '23:00' ([DateTime]'2026-12-10 02:00:00')) { throw 'outside daytime check failed' }
        if (-not (Test-WithinStudyHours '23:00' '02:00' ([DateTime]'2026-12-10 00:30:00'))) { throw 'overnight check failed' }

        # 5. Tick wrap uint32 math
        $wrap = [StudyFocusNative]::ComputeElapsedTicks([uint32]100, [uint32]::MaxValue - 50)
        if ($wrap -ne 151) { throw "tick wrap math failed: got $wrap" }

        # 6. JSONL logging + analytics aggregation (including ai_rabbit_hole)
        $logsDir = Join-Path $tempDir 'logs'
        $baseTs = [DateTimeOffset]::Parse('2026-12-10T10:00:00+08:00')
        Write-ProbeLog -ProbeId 'p1' -Outcome 'focused'        -IntervalMinutes 10 -Mode 'variable' -Goal '概率论' -StreakAfter 1 -Timestamp $baseTs -LogsDir $logsDir
        Write-ProbeLog -ProbeId 'p2' -Outcome 'focused'        -IntervalMinutes 9  -Mode 'variable' -Goal '概率论' -StreakAfter 2 -Timestamp $baseTs.AddMinutes(10) -LogsDir $logsDir
        Write-ProbeLog -ProbeId 'p3' -Outcome 'ai_rabbit_hole' -IntervalMinutes 11 -Mode 'variable' -Goal '概率论' -StreakAfter 0 -CardStyle 'ai_warning' -ForegroundApp 'Antigravity.exe' -RecentAiMinutes 22 -Timestamp $baseTs.AddMinutes(21) -LogsDir $logsDir
        Write-ProbeLog -ProbeId 'p4' -Outcome 'unanswered'     -IntervalMinutes 10 -Mode 'variable' -Goal '概率论' -StreakAfter 0 -Timestamp $baseTs.AddMinutes(31) -LogsDir $logsDir
        Write-ProbeLog -ProbeId 'p5' -Outcome 'focused'        -IntervalMinutes 10 -Mode 'variable' -Goal '概率论' -StreakAfter 1 -Timestamp $baseTs.AddMinutes(41) -LogsDir $logsDir
        $stats = Read-DailyStats -Date $baseTs.LocalDateTime -LogsDir $logsDir
        if ($stats.Answered -ne 4 -or $stats.Focused -ne 3 -or $stats.Drifted -ne 1 -or $stats.AiDrift -ne 1 -or $stats.Unanswered -ne 1 -or $stats.FocusRate -ne 75 -or $stats.BestStreak -ne 2 -or $stats.Streak -ne 1) {
            throw "stats mismatch: $($stats | ConvertTo-Json -Compress)"
        }

        Write-Output 'SELFTEST_OK'
        exit 0
    } finally {
        if ($null -ne $script:AwHttpClient) { $script:AwHttpClient.Dispose() }
        if (Test-Path $tempDir) { Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

#endregion

#region Single Instance & IPC

$script:Mutex = $null
$script:HasMutex = $false
$script:EvtTriggerNow = $null
$script:EvtOpenReview = $null

try {
    $script:Mutex = [System.Threading.Mutex]::new($false, 'Local\StudyFocus_SingleInstance_Mutex')
    $script:EvtTriggerNow = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::AutoReset, 'Local\StudyFocus_TriggerNow_Event')
    $script:EvtOpenReview = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::AutoReset, 'Local\StudyFocus_OpenReview_Event')

    try {
        $script:HasMutex = $script:Mutex.WaitOne(0, $false)
    } catch [System.Threading.AbandonedMutexException] {
        $script:HasMutex = $true
    }

    if (-not $script:HasMutex) {
        if ($TriggerNow -or $TestNow) {
            [void]$script:EvtTriggerNow.Set()
        } else {
            [void]$script:EvtOpenReview.Set()
        }
        $script:EvtTriggerNow.Dispose()
        $script:EvtOpenReview.Dispose()
        $script:Mutex.Dispose()
        exit 0
    }
} catch {
    Write-ErrorLog "Single-instance initialization failed: $_"
    exit 1
}

#endregion

#region Runtime State & Prompts

$script:InitNow              = Get-Date
$script:Config               = Load-Config
$script:CurrentDateStr       = $script:InitNow.ToString('yyyy-MM-dd')
$script:TodayStats           = Read-DailyStats -Date $script:InitNow
$script:NextProbeAt          = [DateTimeOffset]::Now
$script:CurrentIntervalMin   = [double]$script:Config.interval.fixedMinutes
$script:PausedUntil          = $null
$script:QuietUntil           = $null
$script:IsIndefinitelyPaused = $false
$script:WasSuppressed        = $false
$script:StretchlyBreakActive = $false
$script:StretchlyBreakStart  = $null
$script:StretchlyProfile     = Read-StretchlyProfile
$script:LastTickAt           = [DateTimeOffset]::Now
$script:LastMonoTickMs       = [Environment]::TickCount64
$script:LastLateNightCheckAt = [DateTimeOffset]::MinValue
$script:ActiveProbeWindow    = $null
$script:ActiveProbeId        = $null
$script:ActiveProbeContext   = $null
$script:PopupShownAt         = $null
$script:PopupTimeoutSec      = 0
$script:PopupRemainingSec    = 0.0
$script:InResetCuePhase      = $false
$script:ResetCueUntil        = $null
$script:ResetRemainingSec    = 0.0
$script:ParkTypingPaused     = $false
$script:UrgeUnlockMonoMs     = 0L
$script:UrgeFocusedLabel     = ''
$script:UrgeSnoozeLabel      = ''
$script:ConsecutiveSnoozes     = [int]$script:TodayStats.TrailingSnoozes
$script:PendingMicroStartCheck = $false
$script:LastRecentAiMinutes    = 0.0
$script:LastTrayCheckMonoMs    = 0L
$script:LastTrayAwMonoMs       = 0L
$script:CurrentTrayColor       = ''
$script:ParkingListIds         = @()
$script:SettingsWindow         = $null
$script:ReviewWindow           = $null
$script:TrayIconNormal         = $null
$script:TrayIconFlow           = $null
$script:TrayIconWarn           = $null
$script:Tray                   = $null
$script:MiPauseToggle        = $null
$script:App                  = $null
$script:MainTimer            = $null
$script:IsShuttingDown       = $false
$script:ForceInitialProbe    = ($TestNow -or $TriggerNow)

$script:Prompts = @(
    # 元认知监控 & 惯性打断
    '过去这几分钟，你在推进眼前的学习目标吗？',
    '停一秒自查：现在做的事，是主动学习还是惯性分心？',
    '你的注意力还在书页、题目或笔记上，还是已经飘走了？',
    '如果现在有人拍下你的屏幕，它符合你此刻的学习计划吗？',
    '做个元认知检查：刚才是在深度思考，还是在切网页、刷手机？',
    '保持节奏：当前这一小块学习任务，离完成还差哪一步？',
    '问自己一句：接下来这 10 分钟，我只攻克哪一个具体小点？',
    '眼前的窗口，是在帮你涨分，还是在偷偷吃掉复习时间？',
    '检查一下手头状态：有没有因为遇到一道难题，就下意识逃去干别的？',
    '先别管全局进度，把眼前这一页或这一题啃完就是胜利。',
    '如果今天只剩最后 30 分钟学习，你会把时间花在现在这件事上吗？',
    '别让“顺手查一下”演变成半小时的漫游，立刻回到主线。',
    '刚才那 10 分钟，你的产出是什么？（看完一节 / 刷完 10 张卡 / 搞懂一道错题）',
    '难啃的地方往往最提分——别切窗口，试着再多盯它 3 分钟。',
    '此刻的大脑是在“输入消化”，还是在“刷信息求安慰”？',
    '进度条不会自己往前走：聚焦眼前唯一一件正在做的事。',
    # Focusmate / Caveday 风格：虚拟自习搭子 & 单任务仪式
    'Focusmate 自检：假设对面坐着同步自习的搭子，你怎么汇报刚过去 10 分钟的进展？',
    'Caveday 单任务仪式：现在立刻关掉 2 个与当前学习无关的标签页或后台窗。',
    '把手机翻面扣在伸手够不到的地方，专注打完下一局 10 分钟。',
    '行动先于动力：别等“有状态了”才开始，动笔写下第一行状态就会追上来。',
    # One Sec / Mindfulness 风格：体感微重置
    '体感校准：松开紧咬的牙关、沉下肩膀、深呼一口气，把视线拉回当前任务。',
    '此刻你的身体是紧绷焦虑，还是平稳投入？放慢呼吸 2 秒再继续。',
    '不需要完美开局：允许自己笨拙地推进眼前这一小页。',
    '少开一个窗口，就少一份注意力残留——现在只盯眼前这一个主窗口。'
)

$script:RecallPrompts = @(
    '3 秒主动回忆：刚才看/学的内容里，最核心的一句话或下一步动作是什么？',
    '费曼微检：如果现在要给同学用 1 句话讲清楚手头这个知识点，你怎么说？',
    '深度学习自查：刚才是在被动扫字，还是在主动回忆、推导或做题？',
    '闭眼 3 秒检索：不看屏幕或书本，刚学的那条公式/结论你能默出来吗？',
    '抓重点练习：如果这块内容考一道大题，最容易挖坑的地方在哪？',
    '错题雷达：刚才有没有一晃而过、其实“似懂非懂”的步骤？标记出来再走。',
    '建立连接：刚才学的新知识点，和之前哪一章的概念能串在一起？',
    '输出倒逼输入：试着用自己话总结刚才 10 分钟学到的 1 个关键区分点。',
    '检验真懂：把答案盖住，下一道同类型题你现在能独立写出第一步吗？',
    '区分“看懂了”和“会做了”：眼过千遍不如自己动笔推一遍。',
    '给知识打标签：刚看的内容属于“核心高频考点”，还是“顺带了解”？',
    '主动提问：关于手头这一小节，你现在能提出一个什么“为什么”？',
    '合上资料默想：这 10 分钟里，哪一个概念是明天最容易忘、值得立刻制卡的？',
    '反向检验：如果出题人想把刚学的定理改成易错干扰项，会改哪个前提条件？',
    '压缩提炼：能不能把刚才看的这一整页，压缩成 3 个关键词记住？',
    '考场迁移：遇到这道题的变式时，触发我想到这个方法的关键“题眼”是什么？'
)

$script:AiWarningPrompts = @(
    # 伪勤奋 & AI Vibe 折腾直击
    '你现在是在用 AI 推进核心学习目标，还是又在折腾模型、插件或小玩具？',
    '警惕“伪勤奋”：眼前这个 AI 折腾，是今天必须完成的任务，还是多巴胺上头？',
    '停一下：如果现在先切回 Anki 或课程材料，接下来的 10 分钟你能推进哪一步？',
    '折腾工具的感觉很爽，但它替代不了真正的复习和做题——现在要拉回来了吗？',
    'AI 新模型和脚本永远折腾不完，但每天精力最黄金的复习时间只有这几小时。',
    '诚实回答：如果现在把眼前这个终端/社区关掉，今天真的会有什么损失吗？',
    '“先调好工具再学习”是最精致的拖延借口——把想法停进停机坪，先学 10 分钟！',
    '你的大脑正在享受“发 Prompt → 立刻出结果”的抽卡快感，别被它劫持了节奏。',
    '刷帖子、调参数、配环境都不会帮你上岸；真正能涨分的是切回眼前的复习任务。',
    '这个折腾点子如果真的重要，记进「念头停机坪」放到学完之后再玩也不迟。',
    '问自己：我是在“使用工具学习”，还是在“伺候工具本身”？',
    '过去这十几分钟的 AI/社区停留，离你写下的学习目标更近了一毫米吗？',
    '越是复习遇到阻力，越容易手滑点开 AI 或知乎找轻松感——察觉到就立刻拉回。',
    '先别优化工作流了，用现有最朴素的方法把今天要背的卡/要做的题推进一格。',
    '每次“再改最后一行/再看最后一个帖子”，回头一看就是 40 分钟没了。',
    '把好奇心先寄存在停机坪里：现在的主线任务比这个技术玩具重要得多。',
    '多巴胺骗你觉得“我在学前沿技术”，但你心里清楚现在真正该干的是什么。',
    '给自己一个干脆的切换：点右侧停放念头，深呼吸，切回学习窗口只做第一步。',
    # Opal / One Sec / Beeminder 风格：摩擦拦截 & 未来自我问责
    'Opal 式停顿：先深呼吸一次再决定——继续留在这里，今晚复盘的自己会满意吗？',
    '抓住你了！此刻点开这个窗口，是在帮未来的自己，还是在躲开一道难啃的题？',
    '如果此刻你的进度条正在掉血（Habitica 模式），你愿意为这个窗口交出今天的专注分吗？',
    'Beeminder 偏航警报：你正从主线学习轨道偏出，现在拉回方向盘成本最低！',
    '别让“再试一个参数”偷走你一整段完整复习块——先存停机坪，学完再痛快玩。',
    '想象 1 小时后的自己回头看 ActivityWatch：希望看到的是复习时长，还是又一小时折腾？'
)

$script:SnoozePrompts = @(
    '你已经连续推迟了 {n} 次，是不是正在逃避眼前的学习任务？{pause}',
    '连续第 {n} 次推迟提醒了——“再过 5 分钟就开始”往往是最容易上瘾的拖延循环。{pause}',
    '已经连推 {n} 次了：承认此刻有点不想动没关系，但别靠无限推迟麻痹自己。{pause}',
    '第 {n} 次推迟警告：拖着不开始并不会让任务变简单，反而会持续消耗你的内疚感。{pause}',
    '你连续按了 {n} 次推迟——试着别等“准备好”，只花 2 分钟翻开第一页就行。{pause}',
    '已经推迟 {n} 轮了，如果心里挂着别的想法，不如直接扔进念头停机坪再开工。{pause}',
    '连推 {n} 次说明当前阻力偏高：把任务拆小到“只做 1 道题 / 5 张卡”再启动吧。{pause}',
    '连续推迟 {n} 次了：停下来诚实判断，现在是真有急事，还是在逃避开始？{pause}',
    '第 {n} 次按推迟键：每次推迟都在训练大脑“可以等会儿再学”，现在打断这个习惯吧。{pause}',
    '已经连推 {n} 次——不用一口气学 1 小时，只承诺接下来 5 分钟不做别的，能做到吗？{pause}'
)

$script:LateNightPrompts = @(
    '已经 {time} 了，别再折腾新模型或小脚本，把想法停放到停机坪，明早再弄。',
    '现在已经 {time}，熬夜调 AI 工具换来的兴奋感，明天一整天都要用记忆力和专注力还债。',
    '深夜 {time} 意志力最低，最容易“再试一次”就拖到凌晨一点——现在收手最赚。',
    '已经 {time} 了：今天学到的知识需要充足睡眠来巩固，别让深夜折腾毁掉明天的复习。',
    '{time} 深夜守卫提醒：这个点子记进停机坪绝对丢不了，明早头脑清醒时 5 分钟就能搞定。',
    '都 {time} 了，立刻停下当前这轮折腾，合上工具去洗漱睡觉，明早你会感谢现在的自己。',
    '现在 {time}：深夜写出来的东西往往越调越乱，把念头存档，给大脑按暂停键吧。',
    '已经 {time}，别跟睡意较劲了——把最后的想法留在停机坪，今晚到此为止。',
    '深夜 {time} 睡眠保护：睡眠期间海马体才会把今天背的内容转成长期记忆，快去睡吧。',
    '现在 {time} 了：把明天醒来想试的第一步写进停机坪，现在立刻关屏休息。'
)

$script:SubHints = @(
    '诚实记录比追求 100% 更有用，察觉走神本身就在训练专注力。',
    '不需要自责，只需在 1 秒内诚实判断并回到当下。',
    '固定休息交给 Stretchly，这里只帮你守住学习注意力。',
    '鼠标移到卡片上会自动暂停倒计时；正在深度阅读无需操作，它会自动温和收起。',
    '大脑容不得未完成的念头：突然冒出的 AI 想法先扔进「念头停机坪」，学完再玩。',
    '频繁切窗会留下“注意力残留”，单任务坚持 10 分钟效率远高于来回切换。',
    '启动最难的永远是前 2 分钟：只承诺做下一个最小动作，状态自然会跟上。',
    '觉得某章很枯燥想逃走时，先做 1 道小题或写 1 行摘要，把被动看书变为主动输出。',
    '把模糊的“今天要复习”改写成具体的下一步最小动作，双击托盘随时可更新。',
    '网页 AI Chat 答疑已自动归入学习，放心用于查漏补缺和概念追问。',
    '连续专注 3 次后会自动解锁「深度心流 20m」按钮，保护你的沉浸状态。',
    '真正的掌控感不是从不走神，而是每次走神都能在几分钟内温和拉回。',
    '卡壳超过 5 分钟可以先记下疑问继续往下推，别让一个死角把你逼去刷网页。',
    '右键托盘图标随时可以打开复盘，看看今天哪个时段最容易掉坑。',
    'Opal / One Sec 原则：在冲动和点击之间插进几秒停顿，就能挡掉大半惯性摸鱼。',
    'Focusmate 技巧：把当前这 10 分钟要完成的结果具体化，大脑才不会四处乱逛。',
    '想要自定义专属打气词或狠话，可在 %LOCALAPPDATA%\StudyFocus\prompts.json 里追加。',
    'Stretchly 休息结束回来是最佳重启点：趁刚放松完，直接切回主线学习。'
)

function Schedule-NextProbe {
    param(
        [double]$OverrideMinutes = -1,
        [DateTimeOffset]$From = [DateTimeOffset]::Now
    )
    if ($OverrideMinutes -gt 0) {
        $script:CurrentIntervalMin = $OverrideMinutes
    } else {
        $script:CurrentIntervalMin = Get-NextIntervalMinutes -Config $script:Config
    }
    $script:NextProbeAt = $From.AddMinutes($script:CurrentIntervalMin)
    Update-TrayTooltip
}

function Load-XamlWindow {
    param([string]$FileName)
    $path = Join-Path $script:AppDir $FileName
    $xml  = [xml](Get-Content -LiteralPath $path -Raw -Encoding UTF8)
    $reader = [System.Xml.XmlNodeReader]::new($xml)
    try {
        return [System.Windows.Markup.XamlReader]::Load($reader)
    } finally {
        $reader.Close()
    }
}

function Convert-Brush {
    param([string]$Hex)
    return ([System.Windows.Media.BrushConverter]::new().ConvertFromString($Hex))
}

function New-TrayIcon {
    param(
        [int]$FillR = 79,
        [int]$FillG = 70,
        [int]$FillB = 229
    )
    $bmp = [System.Drawing.Bitmap]::new(32, 32)
    $g   = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::Transparent)

        $bgBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(255, $FillR, $FillG, $FillB))
        $g.FillEllipse($bgBrush, 1, 1, 30, 30)
        $bgBrush.Dispose()

        $ringPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(255, 241, 245, 249), 2.5)
        $g.DrawEllipse($ringPen, 7, 7, 18, 18)
        $ringPen.Dispose()

        $dotBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::White)
        $g.FillEllipse($dotBrush, 13, 13, 6, 6)
        $dotBrush.Dispose()

        $hIcon = $bmp.GetHicon()
        try {
            $tmpIcon = [System.Drawing.Icon]::FromHandle($hIcon)
            try {
                return [System.Drawing.Icon]$tmpIcon.Clone()
            } finally {
                $tmpIcon.Dispose()
            }
        } finally {
            [void][StudyFocusNative]::DestroyIcon($hIcon)
        }
    } finally {
        $g.Dispose()
        $bmp.Dispose()
    }
}

function Invoke-ReturnToStudyApp {
    if (-not $script:Config.returnToStudyApp.enabled) { return '' }
    $names = [string[]]@($script:Config.returnToStudyApp.processNames)
    if ($names.Count -eq 0) { return '' }
    try {
        return [StudyFocusNative]::BringStudyAppToFront($names)
    } catch {
        return ''
    }
}

function Update-TrayStateIcon {
    param([DateTimeOffset]$Now = [DateTimeOffset]::Now)
    if ($null -eq $script:Tray) { return }

    $targetColor = 'normal'
    $inFlow = ($script:TodayStats.Streak -ge 3) -or ($null -ne $script:QuietUntil -and $Now -lt $script:QuietUntil)

    if ($script:Config.aiGuard.enabled) {
        $fg = [StudyFocusNative]::GetForegroundInfo()
        $fgCat = Test-EventCategory -App $fg.ProcessName -Title $fg.Title -Config $script:Config
        $warnEarlyMin = [Math]::Max(3.0, [double]$script:Config.aiGuard.warnThresholdMinutes * 0.7)
        if ($fgCat -eq 'ai' -and $script:LastRecentAiMinutes -ge $warnEarlyMin) {
            $targetColor = 'warn'
        } elseif ($inFlow) {
            $targetColor = 'flow'
        }
    } elseif ($inFlow) {
        $targetColor = 'flow'
    }

    if ($targetColor -ne $script:CurrentTrayColor) {
        $script:CurrentTrayColor = $targetColor
        switch ($targetColor) {
            'flow' { if ($null -ne $script:TrayIconFlow)   { $script:Tray.Icon = $script:TrayIconFlow } }
            'warn' { if ($null -ne $script:TrayIconWarn)   { $script:Tray.Icon = $script:TrayIconWarn } }
            default { if ($null -ne $script:TrayIconNormal) { $script:Tray.Icon = $script:TrayIconNormal } }
        }
    }
}

function Update-TrayTooltip {
    if ($null -eq $script:Tray) { return }
    $reason = Get-SuppressionReason -Config $script:Config
    $rateTxt = if ($null -ne $script:TodayStats.FocusRate) { "$($script:TodayStats.FocusRate)%" } else { '--' }
    $text = if ($null -ne $reason) {
        "StudyFocus | $reason"
    } else {
        "StudyFocus | 下次 $($script:NextProbeAt.LocalDateTime.ToString('HH:mm')) | 专注率 $rateTxt"
    }
    if ($text.Length -gt 63) { $text = $text.Substring(0, 63) }
    $script:Tray.Text = $text
}

#endregion

#region Probe Popup UI

function Save-UnsavedParkingDraft {
    if ($null -eq $script:ActiveProbeWindow -or -not $script:InResetCuePhase) { return }
    try {
        $tb = $script:ActiveProbeWindow.FindName('TxtParkIdea')
        if ($null -ne $tb -and -not [string]::IsNullOrWhiteSpace($tb.Text)) {
            $null = Add-ParkingLotItem -Text $tb.Text -Source 'autosave'
            $tb.Text = ''
        }
    } catch {
        Write-ErrorLog "Autosave parking draft failed: $_"
    }
}

function Close-ActiveProbe {
    param([switch]$PreserveDraft)
    if ($PreserveDraft) {
        Save-UnsavedParkingDraft
    }
    if ($null -ne $script:ActiveProbeWindow) {
        try {
            $script:ActiveProbeWindow.Close()
        } catch { }
        $script:ActiveProbeWindow = $null
    }
    $script:ActiveProbeId      = $null
    $script:ActiveProbeContext = $null
    $script:PopupShownAt       = $null
    $script:PopupRemainingSec  = 0.0
    $script:InResetCuePhase    = $false
    $script:ResetCueUntil      = $null
    $script:ResetRemainingSec  = 0.0
    $script:ParkTypingPaused   = $false
    $script:UrgeUnlockMonoMs   = 0L
}

function Submit-PopupParkIdea {
    $win = $script:ActiveProbeWindow
    if ($null -eq $win) { return }
    $txtBox = $win.FindName('TxtParkIdea')
    $txtErr = $win.FindName('TxtParkError')
    $val    = $txtBox.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($val)) {
        Close-ActiveProbe
        return
    }
    try {
        $null = Add-ParkingLotItem -Text $val -Source 'popup'
    } catch {
        $txtErr.Text = "保存失败（草稿已保留）：$_"
        $txtErr.Visibility = 'Visible'
        return
    }
    # Clear draft & close once append succeeded; refresh Review independently so errors never cause duplicate saves
    $txtBox.Text = ''
    Close-ActiveProbe
    [void](Invoke-ReturnToStudyApp)
    try { Refresh-ReviewIfOpen } catch { Write-ErrorLog "Refresh-ReviewIfOpen failed after parking save: $_" }
}

function Complete-Probe {
    param(
        [string]$Outcome,
        [double]$NextOverrideMin = -1,
        [switch]$ShowResetCueFirst
    )
    if ($null -eq $script:ActiveProbeId) { return }

    $pidToLog = $script:ActiveProbeId
    $script:ActiveProbeId = $null
    $ctx      = $script:ActiveProbeContext
    $cStyle   = if ($null -ne $ctx) { $ctx.CardStyle } else { 'normal' }
    $fgApp    = if ($null -ne $ctx) { $ctx.ForegroundApp } else { '' }
    $recAi    = if ($null -ne $ctx -and $ctx.AwAvailable) { $ctx.RecentAiMinutes } else { -1 }
    $logGoal  = if ($null -ne $ctx) { $ctx.SnapshotGoal } else { $script:Config.goal }
    $logMode  = if ($null -ne $ctx) { $ctx.SnapshotMode } else { $script:Config.interval.mode }
    $logInt   = if ($null -ne $ctx) { $ctx.SnapshotInterval } else { $script:CurrentIntervalMin }

    $newStreak = $script:TodayStats.Streak
    if ($Outcome -eq 'focused') {
        $newStreak++
        $script:ConsecutiveSnoozes = 0
    } elseif ($Outcome -in @('drifted', 'ai_rabbit_hole')) {
        $newStreak = 0
        $script:ConsecutiveSnoozes = 0
    } elseif ($Outcome -in @('flow_started', 'late_night_stop', 'micro_start')) {
        $script:ConsecutiveSnoozes = 0
    } elseif ($Outcome -eq 'snoozed') {
        $script:ConsecutiveSnoozes++
    }

    try {
        Write-ProbeLog -ProbeId $pidToLog `
                       -Outcome $Outcome `
                       -IntervalMinutes $logInt `
                       -Mode $logMode `
                       -Goal $logGoal `
                       -StreakAfter $newStreak `
                       -CardStyle $cStyle `
                       -ForegroundApp $fgApp `
                       -RecentAiMinutes $recAi
        $script:TodayStats = Read-DailyStats
    } catch {
        Write-ErrorLog "Write-ProbeLog failed for $pidToLog ($Outcome): $_"
    }

    if ($ShowResetCueFirst -and $null -ne $script:ActiveProbeWindow) {
        $win = $script:ActiveProbeWindow
        $panelProbe    = $win.FindName('PanelProbe')
        $panelReset    = $win.FindName('PanelReset')
        $txtResetTitle = $win.FindName('TxtResetTitle')
        $txtCue        = $win.FindName('TxtResetCue')
        $txtCd         = $win.FindName('TxtCountdown')
        $bar           = $win.FindName('BarProgress')

        if ($Outcome -eq 'ai_rabbit_hole') {
            $txtResetTitle.Text = '很好，及时从 AI 折腾循环里抽身了'
            $txtCue.Text        = $script:Config.aiResetCue
        } else {
            $txtResetTitle.Text = '没关系，察觉走神就是拉回注意力的开始'
            $txtCue.Text        = $script:Config.resetCue
        }

        $panelProbe.Visibility = 'Collapsed'
        $panelReset.Visibility = 'Visible'
        $txtCd.Text = '12s 后收起'
        $bar.Background = Convert-Brush '#F97316'

        $script:InResetCuePhase   = $true
        $script:ParkTypingPaused  = $false
        $script:UrgeUnlockMonoMs  = 0L
        $script:PopupShownAt      = [DateTimeOffset]::Now
        $script:ResetRemainingSec = 12.0
        $script:ResetCueUntil     = [DateTimeOffset]::Now.AddSeconds(12)

        Position-ProbeWindow -Window $win
        Schedule-NextProbe -OverrideMinutes $NextOverrideMin
        try { Refresh-ReviewIfOpen } catch { Write-ErrorLog "Refresh-ReviewIfOpen failed: $_" }
        return
    }

    Close-ActiveProbe
    Schedule-NextProbe -OverrideMinutes $NextOverrideMin
    try { Refresh-ReviewIfOpen } catch { Write-ErrorLog "Refresh-ReviewIfOpen failed: $_" }
}

function Position-ProbeWindow {
    param([System.Windows.Window]$Window)
    $Window.UpdateLayout()
    $wa = [System.Windows.SystemParameters]::WorkArea
    $w  = if ($Window.ActualWidth -gt 0)  { $Window.ActualWidth }  else { $Window.Width }
    $h  = if ($Window.ActualHeight -gt 0) { $Window.ActualHeight } else { 240 }

    if ($script:Config.popup.mode -eq 'center') {
        $Window.Left = [Math]::Max($wa.Left, $wa.Left + (($wa.Width - $w) / 2.0))
        $Window.Top  = [Math]::Max($wa.Top,  $wa.Top  + (($wa.Height - $h) / 2.0))
    } else {
        $Window.Left = [Math]::Max($wa.Left, $wa.Right - $w - 14)
        $Window.Top  = [Math]::Max($wa.Top,  $wa.Bottom - $h - 14)
    }
}

function Show-ProbePopup {
    param([string]$ForcedCardStyle = '')
    if ($null -ne $script:ActiveProbeWindow) { return }

    $ctx = Get-ProbeContext -Config $script:Config -ForcedCardStyle $ForcedCardStyle
    if ($ctx.AwAvailable) {
        $script:LastRecentAiMinutes = $ctx.RecentAiMinutes
    }

    if ($script:Config.soundEnabled) {
        try {
            if ($ctx.CardStyle -in @('ai_warning', 'late_night_ai')) {
                [System.Media.SystemSounds]::Exclamation.Play()
            } else {
                [System.Media.SystemSounds]::Asterisk.Play()
            }
        } catch { }
    }

    $win = Load-XamlWindow -FileName 'StudyFocus.xaml'
    $win.Opacity = 0
    $win.WindowStartupLocation = 'Manual'
    $win.ShowActivated = ($script:Config.popup.mode -eq 'center')

    $rootBorder   = $win.FindName('CardRootBorder')
    $topBar       = $win.FindName('TopAccentBar')
    $dotAccent    = $win.FindName('DotAccent')
    $txtHeader    = $win.FindName('TxtHeaderTitle')
    $txtMeta      = $win.FindName('TxtMeta')
    $txtCd        = $win.FindName('TxtCountdown')
    $borderAw     = $win.FindName('BorderAwContext')
    $txtAw        = $win.FindName('TxtAwContext')
    $borderGoal   = $win.FindName('BorderGoal')
    $txtGoal      = $win.FindName('TxtGoal')
    $txtPrompt    = $win.FindName('TxtPrompt')
    $txtSubHint   = $win.FindName('TxtSubHint')
    $btnFocused   = $win.FindName('BtnFocused')
    $btnDrifted   = $win.FindName('BtnDrifted')
    $btnSnooze    = $win.FindName('BtnSnooze')
    $btnFlow       = $win.FindName('BtnFlow')
    $btnMicroStart = $win.FindName('BtnMicroStart')
    $btnClose      = $win.FindName('BtnClose')
    $btnBackWork  = $win.FindName('BtnBackToWork')
    $txtParkIdea  = $win.FindName('TxtParkIdea')
    $btnParkSave  = $win.FindName('BtnParkSave')
    $bar          = $win.FindName('BarProgress')

    $txtMeta.Text = " · 今日专注 $($script:TodayStats.Focused)/$($script:TodayStats.Answered)"

    $customPrompts = Load-CustomPrompts
    $fgLabel = if (-not [string]::IsNullOrWhiteSpace($ctx.ForegroundApp)) { $ctx.ForegroundApp } else { '当前窗口' }
    if ($ctx.CardStyle -eq 'micro_start_followup') {
        $rootBorder.BorderBrush = Convert-Brush '#059669'
        $topBar.Background      = Convert-Brush '#10B981'
        $dotAccent.Fill         = Convert-Brush '#34D399'
        $bar.Background         = Convert-Brush '#10B981'
        $txtHeader.Text         = '🚀 2 分钟微启动回访'
        $txtHeader.Foreground   = Convert-Brush '#6EE7B7'

        $txtPrompt.Text  = '2 分钟起手完成！最难的启动阶段已经跨过去了，现在进入学习状态了吗？'
        $txtSubHint.Text = '只要进入状态，接下来顺着惯性就能轻松推进一整块复习。'
        $btnFocused.Content    = '✓ 进入状态了，继续学'
        $btnFocused.Background = Convert-Brush '#059669'
        $btnDrifted.Content    = '还没进入，再拉回一次'
        $btnSnooze.Content     = '再试 2 分钟微启动'
    } elseif ($ctx.CardStyle -eq 'late_night_ai') {
        $rootBorder.BorderBrush = Convert-Brush '#BE123C'
        $topBar.Background      = Convert-Brush '#F43F5E'
        $dotAccent.Fill         = Convert-Brush '#FB7185'
        $bar.Background         = Convert-Brush '#F43F5E'
        $txtHeader.Text         = '深夜防折腾 AI 守卫'
        $txtHeader.Foreground   = Convert-Brush '#FDA4AF'

        $borderAw.Background    = Convert-Brush '#2C1219'
        $borderAw.BorderBrush   = Convert-Brush '#BE123C'
        $txtAw.Foreground       = Convert-Brush '#FECDD3'
        $costTag = if ($ctx.AwAvailable) { Format-OpportunityCostHint $ctx.RecentAiMinutes } else { '' }
        $awPart = if ($ctx.AwAvailable) { "近 $($ctx.LookbackMinutes) 分钟已在 AI/工具停留 $($ctx.RecentAiMinutes) 分钟$costTag" } else { '检测到仍在 AI/折腾窗口' }
        $txtAw.Text = "当前：$fgLabel  ·  $awPart"
        $borderAw.Visibility    = 'Visible'

        $timeNowStr = (Get-Date).ToString('HH:mm')
        $lnPool = @($script:LateNightPrompts) + @($customPrompts.lateNightPrompts)
        $lnTpl = Get-NonRepeatingItem -DeckName 'late_night' -Pool $lnPool
        $txtPrompt.Text  = $lnTpl.Replace('{time}', $timeNowStr)
        $txtSubHint.Text = '深夜意志力最低，最容易一调就到凌晨 1 点；点右侧可先停放想法再去睡。'
        $btnFocused.Content = '好，准备收手休息'
        $btnFocused.Background = Convert-Brush '#E11D48'
        $btnDrifted.Content = '⚠ 掉进深夜坑，停放想法'
        $btnSnooze.Content  = '再弄 10 分钟（推迟）'
    } elseif ($ctx.CardStyle -eq 'ai_warning') {
        $rootBorder.BorderBrush = Convert-Brush '#B45309'
        $topBar.Background      = Convert-Brush '#F59E0B'
        $dotAccent.Fill         = Convert-Brush '#FBBF24'
        $bar.Background         = Convert-Brush '#F59E0B'
        $txtHeader.Foreground   = Convert-Brush '#FDE68A'

        $costTag = if ($ctx.AwAvailable) { Format-OpportunityCostHint $ctx.RecentAiMinutes } else { '' }
        $awPart = if ($ctx.AwAvailable) { "近 $($ctx.LookbackMinutes) 分钟 AI/分心 $($ctx.RecentAiMinutes) 分钟$costTag · 切窗 $($ctx.SwitchCount) 次" } else { '当前处于 AI/分心窗口' }
        $txtAw.Text = "ActivityWatch：$fgLabel  ·  $awPart"
        $borderAw.Visibility = 'Visible'

        if ($ctx.SnoozeEscalated) {
            $uSecCfg = [int]$script:Config.aiGuard.urgeSurfingSeconds
            $pausePhrase = if ($uSecCfg -gt 0) { "先停 $uSecCfg 秒想清楚。" } else { '诚实判断一下当下状态。' }
            $txtHeader.Text  = "连续推迟防逃避警示（已连推 $($ctx.ConsecutiveSnoozes) 次）"
            $snPool = @($script:SnoozePrompts) + @($customPrompts.snoozePrompts)
            $snTpl = Get-NonRepeatingItem -DeckName 'snooze' -Pool $snPool
            $txtPrompt.Text  = $snTpl.Replace('{n}', [string]$ctx.ConsecutiveSnoozes).Replace('{pause}', $pausePhrase)
            $txtSubHint.Text = '启动最难的是前 2 分钟：直接点下方「🚀 先只学 2 分钟」（无需等冷却）立刻切回学习。'
            $btnFocused.Content = '✓ 我真在学正事'
            $btnDrifted.Content = '⚠ 在逃避，拉回学习'
            $btnMicroStart.Visibility = 'Visible'
        } else {
            $txtHeader.Text  = 'AI Vibe / 分心防沉迷'
            $aiPool = @($script:AiWarningPrompts) + @($customPrompts.aiWarningPrompts)
            $txtPrompt.Text  = Get-NonRepeatingItem -DeckName 'ai_warning' -Pool $aiPool
            # Forest-style streak loss-aversion hint when user has an active streak >= 2
            if ($script:TodayStats.Streak -ge 2) {
                $txtSubHint.Text = "🛡 守住连胜：你今天已经攒下 $($script:TodayStats.Streak) 连专注，别让这波好节奏断在这个窗口上！"
            } else {
                $txtSubHint.Text = '网页 AI Chat 与白名单窗口会自动归类为学习；若此刻上头了，点右侧立刻停放念头切回学习。'
            }
            $btnFocused.Content = '✓ 正经用 AI 学正事'
            $btnDrifted.Content = '⚠ 掉进 AI 坑，切回学习'
        }
    } else {
        $pool = @($script:Prompts) + @($customPrompts.prompts)
        if ($script:Config.recallPromptsEnabled) {
            $pool += @($script:RecallPrompts) + @($customPrompts.recallPrompts)
        }
        $subPool = @($script:SubHints) + @($customPrompts.subHints)
        $txtPrompt.Text  = Get-NonRepeatingItem -DeckName 'normal' -Pool $pool
        $txtSubHint.Text = Get-NonRepeatingItem -DeckName 'subhint' -Pool $subPool

        $fragTh = [int]$script:Config.aiGuard.fragmentationThreshold
        if ($ctx.AwAvailable -and $ctx.SwitchCount -ge $fragTh) {
            $borderAw.Background  = Convert-Brush '#1E293B'
            $borderAw.BorderBrush = Convert-Brush '#0EA5E9'
            $txtAw.Foreground     = Convert-Brush '#BAE6FD'
            $txtAw.Text           = "注意力碎片化提示：近 $($ctx.LookbackMinutes) 分钟跨应用切窗 $($ctx.SwitchCount) 次（≥ $fragTh），试试单任务只留当前学习窗口 10 分钟。"
            $borderAw.Visibility  = 'Visible'
        } elseif ($ctx.AwAvailable -and $ctx.RecentAiMinutes -ge 5) {
            $borderAw.Background  = Convert-Brush '#1E293B'
            $borderAw.BorderBrush = Convert-Brush '#334155'
            $txtAw.Foreground     = Convert-Brush '#CBD5E1'
            $txtAw.Text           = "近 $($ctx.LookbackMinutes) 分钟 AI Vibe $($ctx.RecentAiMinutes) 分钟 · 切窗 $($ctx.SwitchCount) 次 · 当前：$fgLabel"
            $borderAw.Visibility  = 'Visible'
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($script:Config.goal)) {
        $txtGoal.Text = $script:Config.goal
        $borderGoal.Visibility = 'Visible'
    }

    if ($script:TodayStats.Streak -ge 3 -and $ctx.CardStyle -eq 'normal') {
        $btnFlow.Visibility = 'Visible'
    }

    # Urge Surfing Cooldown (monotonic TickCount64; ONLY for ai_warning & late_night_ai)
    $urgeSec = 0
    if ($ctx.CardStyle -in @('ai_warning', 'late_night_ai')) {
        $urgeSec = [int]$script:Config.aiGuard.urgeSurfingSeconds
    }
    $script:UrgeFocusedLabel = [string]$btnFocused.Content
    $script:UrgeSnoozeLabel  = [string]$btnSnooze.Content
    if ($urgeSec -gt 0) {
        $script:UrgeUnlockMonoMs = [Environment]::TickCount64 + ([int64]$urgeSec * 1000L)
        $btnFocused.IsEnabled = $false
        $btnSnooze.IsEnabled  = $false
        $btnFocused.Content   = "$($script:UrgeFocusedLabel) (${urgeSec}s)"
        $btnSnooze.Content    = "$($script:UrgeSnoozeLabel) (${urgeSec}s)"
    } else {
        $script:UrgeUnlockMonoMs = 0L
    }

    $cfgTimeout = [int]$script:Config.popup.timeoutSeconds
    if ($cfgTimeout -gt 0 -and $urgeSec -gt 0) {
        # Ensure at least 8 full seconds after buttons unlock
        $script:PopupTimeoutSec = [Math]::Max($cfgTimeout, $urgeSec + 8)
    } else {
        $script:PopupTimeoutSec = $cfgTimeout
    }
    if ($script:PopupTimeoutSec -gt 0) {
        $txtCd.Text = "$($script:PopupTimeoutSec)s"
        $bar.Width  = 395
    } else {
        $txtCd.Text = ''
        $bar.Width  = 395
    }

    $script:ActiveProbeWindow  = $win
    $script:ActiveProbeId      = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $script:ActiveProbeContext = $ctx
    $script:PopupShownAt       = [DateTimeOffset]::Now
    $script:PopupRemainingSec  = [double]$script:PopupTimeoutSec
    $script:InResetCuePhase    = $false
    $script:ResetCueUntil      = $null
    $script:ResetRemainingSec  = 0.0
    $script:ParkTypingPaused   = $false

    $btnFocused.Add_Click({
        if ($script:UrgeUnlockMonoMs -gt 0 -and [Environment]::TickCount64 -lt $script:UrgeUnlockMonoMs) { return }
        $c = $script:ActiveProbeContext
        $out = if ($null -ne $c -and $c.CardStyle -eq 'late_night_ai') { 'late_night_stop' } else { 'focused' }
        Complete-Probe -Outcome $out
    })

    $btnDrifted.Add_Click({
        $c = $script:ActiveProbeContext
        $isAiContext = ($null -ne $c -and ($c.ForegroundCat -eq 'ai' -or ($c.CardStyle -in @('ai_warning', 'late_night_ai') -and -not $c.SnoozeEscalated)))
        $out = if ($isAiContext) { 'ai_rabbit_hole' } else { 'drifted' }
        Complete-Probe -Outcome $out -ShowResetCueFirst
    })

    $btnSnooze.Add_Click({
        if ($script:UrgeUnlockMonoMs -gt 0 -and [Environment]::TickCount64 -lt $script:UrgeUnlockMonoMs) { return }
        $c = $script:ActiveProbeContext
        if ($null -ne $c -and $c.CardStyle -eq 'micro_start_followup') {
            $script:PendingMicroStartCheck = $true
            Complete-Probe -Outcome 'micro_start' -NextOverrideMin 2
            [void](Invoke-ReturnToStudyApp)
            return
        }
        $min = if ($null -ne $c -and $c.CardStyle -eq 'late_night_ai') { 10 } else { 5 }
        Complete-Probe -Outcome 'snoozed' -NextOverrideMin $min
    })

    $btnMicroStart.Add_Click({
        $script:PendingMicroStartCheck = $true
        Complete-Probe -Outcome 'micro_start' -NextOverrideMin 2
        [void](Invoke-ReturnToStudyApp)
    })

    $btnFlow.Add_Click({
        $script:QuietUntil = [DateTimeOffset]::Now.AddMinutes(20)
        Complete-Probe -Outcome 'flow_started' -NextOverrideMin 20
        Update-TrayStateIcon
        Update-TrayTooltip
    })

    $btnClose.Add_Click({
        if ($script:InResetCuePhase) {
            Close-ActiveProbe
        } else {
            Complete-Probe -Outcome 'unanswered'
        }
    })

    $btnBackWork.Add_Click({
        Close-ActiveProbe
        [void](Invoke-ReturnToStudyApp)
    })

    $btnParkSave.Add_Click({
        Submit-PopupParkIdea
    })

    $txtParkIdea.Add_GotKeyboardFocus({
        $script:ParkTypingPaused = $true
        $w = $script:ActiveProbeWindow
        if ($null -ne $w) {
            [void]$w.Activate()
            $w.FindName('TxtCountdown').Text = '输入中（不自动收起）'
        }
    })

    $txtParkIdea.Add_LostKeyboardFocus({
        param($s, $e)
        if ([string]::IsNullOrWhiteSpace($s.Text)) {
            $script:ParkTypingPaused = $false
        }
    })

    $txtParkIdea.Add_PreviewMouseDown({
        $script:ParkTypingPaused = $true
        $w = $script:ActiveProbeWindow
        if ($null -ne $w) { [void]$w.Activate() }
    })

    $txtParkIdea.Add_PreviewKeyDown({
        param($s, $e)
        # Strictly ignore IME composition Enter (Key.ImeProcessed) so Chinese pinyin candidates commit cleanly
        if ($e.Key -eq [System.Windows.Input.Key]::Return -and $e.ImeProcessedKey -eq [System.Windows.Input.Key]::None) {
            $e.Handled = $true
            Submit-PopupParkIdea
        }
    })

    $win.Add_Loaded({
        param($s, $e)
        Position-ProbeWindow -Window $s
        $anim = [System.Windows.Media.Animation.DoubleAnimation]::new(0.0, 1.0, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(180)))
        $s.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
    })

    $win.Add_Closed({
        param($s, $e)
        if ($script:ActiveProbeWindow -eq $s) {
            $pendingId = $script:ActiveProbeId
            $wasReset  = $script:InResetCuePhase
            $ctxSnap   = $script:ActiveProbeContext
            $script:ActiveProbeWindow  = $null
            $script:ActiveProbeId      = $null
            $script:ActiveProbeContext = $null
            $script:PopupShownAt       = $null
            $script:PopupRemainingSec  = 0.0
            $script:InResetCuePhase    = $false
            $script:ResetCueUntil      = $null
            $script:ResetRemainingSec  = 0.0
            $script:ParkTypingPaused   = $false
            $script:UrgeUnlockMonoMs   = 0L

            if ($null -ne $pendingId -and -not $wasReset -and -not $script:IsShuttingDown) {
                $cs = if ($null -ne $ctxSnap) { $ctxSnap.CardStyle } else { 'normal' }
                $fa = if ($null -ne $ctxSnap) { $ctxSnap.ForegroundApp } else { '' }
                $ra = if ($null -ne $ctxSnap -and $ctxSnap.AwAvailable) { $ctxSnap.RecentAiMinutes } else { -1 }
                $lg = if ($null -ne $ctxSnap) { $ctxSnap.SnapshotGoal } else { $script:Config.goal }
                $lm = if ($null -ne $ctxSnap) { $ctxSnap.SnapshotMode } else { $script:Config.interval.mode }
                $li = if ($null -ne $ctxSnap) { $ctxSnap.SnapshotInterval } else { $script:CurrentIntervalMin }
                try {
                    Write-ProbeLog -ProbeId $pendingId `
                                   -Outcome 'unanswered' `
                                   -IntervalMinutes $li `
                                   -Mode $lm `
                                   -Goal $lg `
                                   -StreakAfter $script:TodayStats.Streak `
                                   -CardStyle $cs `
                                   -ForegroundApp $fa `
                                   -RecentAiMinutes $ra
                    $script:TodayStats = Read-DailyStats
                } catch {
                    Write-ErrorLog "Write-ProbeLog failed on close for ${pendingId}: $_"
                }
                Schedule-NextProbe
                try { Refresh-ReviewIfOpen } catch { }
            }
        }
    })

    $win.Show()
}

#endregion

#region Settings & Review Dialogs

function Bring-WindowToFront {
    param([System.Windows.Window]$Window)
    if ($null -eq $Window) { return }
    if ($Window.WindowState -eq [System.Windows.WindowState]::Minimized) {
        $Window.WindowState = [System.Windows.WindowState]::Normal
    }
    $Window.Topmost = $true
    [void]$Window.Activate()
    $Window.Topmost = $false
    [void]$Window.Focus()
}

function Show-SettingsDialog {
    if ($null -ne $script:SettingsWindow) {
        Bring-WindowToFront -Window $script:SettingsWindow
        return
    }

    $win = Load-XamlWindow -FileName 'SettingsDialog.xaml'
    $script:SettingsWindow = $win

    $win.FindName('TxtGoal').Text               = $script:Config.goal
    $win.FindName('TxtResetCue').Text           = $script:Config.resetCue
    $win.FindName('ChkRecall').IsChecked        = [bool]$script:Config.recallPromptsEnabled
    $win.FindName('RadVariable').IsChecked      = ($script:Config.interval.mode -eq 'variable')
    $win.FindName('RadFixed').IsChecked         = ($script:Config.interval.mode -eq 'fixed')
    $win.FindName('TxtMinMin').Text             = [string]$script:Config.interval.minMinutes
    $win.FindName('TxtMaxMin').Text             = [string]$script:Config.interval.maxMinutes
    $win.FindName('TxtFixedMin').Text           = [string]$script:Config.interval.fixedMinutes
    $win.FindName('TxtStart').Text              = $script:Config.schedule.start
    $win.FindName('TxtEnd').Text                = $script:Config.schedule.end
    $win.FindName('TxtIdleMin').Text            = [string]$script:Config.idleMinutes
    $win.FindName('RadCorner').IsChecked        = ($script:Config.popup.mode -eq 'corner')
    $win.FindName('RadCenter').IsChecked        = ($script:Config.popup.mode -eq 'center')
    $win.FindName('TxtTimeoutSec').Text         = [string]$script:Config.popup.timeoutSeconds
    $win.FindName('ChkSound').IsChecked         = [bool]$script:Config.soundEnabled
    $win.FindName('ChkReturnStudy').IsChecked   = [bool]$script:Config.returnToStudyApp.enabled
    $win.FindName('TxtStudyApps').Text          = ($script:Config.returnToStudyApp.processNames -join ', ')
    $win.FindName('ChkStretchly').IsChecked     = [bool]$script:Config.suppressDuringStretchly
    $win.FindName('ChkFullscreen').IsChecked    = [bool]$script:Config.suppressDuringFullscreen
    $win.FindName('ChkStartup').IsChecked       = Get-StartupEnabled

    $win.FindName('ChkAiGuard').IsChecked       = [bool]$script:Config.aiGuard.enabled
    $win.FindName('TxtAwLookback').Text         = [string]$script:Config.aiGuard.lookbackMinutes
    $win.FindName('TxtAwWarn').Text             = [string]$script:Config.aiGuard.warnThresholdMinutes
    $win.FindName('TxtFragThreshold').Text      = [string]$script:Config.aiGuard.fragmentationThreshold
    $win.FindName('TxtUrgeSec').Text            = [string]$script:Config.aiGuard.urgeSurfingSeconds
    $win.FindName('ChkLateNight').IsChecked     = [bool]$script:Config.aiGuard.lateNightGuard.enabled
    $win.FindName('TxtLateStart').Text          = $script:Config.aiGuard.lateNightGuard.start
    $win.FindName('TxtLateEnd').Text            = $script:Config.aiGuard.lateNightGuard.end
    $win.FindName('TxtLateMin').Text            = [string]$script:Config.aiGuard.lateNightGuard.aiTriggerMinutes
    $win.FindName('TxtWhitelist').Text          = ($script:Config.aiGuard.studyWhitelist -join ', ')
    $win.FindName('TxtAiKeywords').Text         = ($script:Config.aiGuard.aiKeywords -join ', ')

    $win.FindName('BtnCancel').Add_Click({
        if ($null -ne $script:SettingsWindow) { $script:SettingsWindow.Close() }
    })

    $win.FindName('BtnSave').Add_Click({
        $sw = $script:SettingsWindow
        if ($null -eq $sw) { return }

        $sStart = Normalize-TimeHHMM $sw.FindName('TxtStart').Text
        $sEnd   = Normalize-TimeHHMM $sw.FindName('TxtEnd').Text
        $lStart = Normalize-TimeHHMM $sw.FindName('TxtLateStart').Text
        $lEnd   = Normalize-TimeHHMM $sw.FindName('TxtLateEnd').Text
        if ($null -eq $sStart -or $null -eq $sEnd -or $null -eq $lStart -or $null -eq $lEnd) {
            [System.Windows.MessageBox]::Show('时间格式无效，请填写如 08:00 或 23:00 的 24 小时制时间。', 'StudyFocus', 'OK', 'Warning') | Out-Null
            return
        }

        $newCfg = [ordered]@{
            schemaVersion        = 5
            goal                 = $sw.FindName('TxtGoal').Text.Trim()
            resetCue             = $sw.FindName('TxtResetCue').Text.Trim()
            aiResetCue           = $script:Config.aiResetCue
            recallPromptsEnabled = [bool]$sw.FindName('ChkRecall').IsChecked
            schedule      = [ordered]@{
                start = $sStart
                end   = $sEnd
            }
            interval      = [ordered]@{
                mode         = if ($sw.FindName('RadFixed').IsChecked) { 'fixed' } else { 'variable' }
                fixedMinutes = $sw.FindName('TxtFixedMin').Text.Trim()
                minMinutes   = $sw.FindName('TxtMinMin').Text.Trim()
                maxMinutes   = $sw.FindName('TxtMaxMin').Text.Trim()
            }
            popup         = [ordered]@{
                mode           = if ($sw.FindName('RadCenter').IsChecked) { 'center' } else { 'corner' }
                timeoutSeconds = $sw.FindName('TxtTimeoutSec').Text.Trim()
            }
            idleMinutes              = $sw.FindName('TxtIdleMin').Text.Trim()
            soundEnabled             = [bool]$sw.FindName('ChkSound').IsChecked
            returnToStudyApp         = [ordered]@{
                enabled      = [bool]$sw.FindName('ChkReturnStudy').IsChecked
                processNames = $sw.FindName('TxtStudyApps').Text.Trim()
            }
            suppressDuringStretchly  = [bool]$sw.FindName('ChkStretchly').IsChecked
            suppressDuringFullscreen = [bool]$sw.FindName('ChkFullscreen').IsChecked
            aiGuard                  = [ordered]@{
                enabled                = [bool]$sw.FindName('ChkAiGuard').IsChecked
                awApiUrl               = $script:Config.aiGuard.awApiUrl
                lookbackMinutes        = $sw.FindName('TxtAwLookback').Text.Trim()
                warnThresholdMinutes   = $sw.FindName('TxtAwWarn').Text.Trim()
                fragmentationThreshold = $sw.FindName('TxtFragThreshold').Text.Trim()
                urgeSurfingSeconds     = $sw.FindName('TxtUrgeSec').Text.Trim()
                webAiChatAsStudy       = $script:Config.aiGuard.webAiChatAsStudy
                webAiChatKeywords    = $script:Config.aiGuard.webAiChatKeywords
                studyWhitelist       = $sw.FindName('TxtWhitelist').Text.Trim()
                aiKeywords           = $sw.FindName('TxtAiKeywords').Text.Trim()
                lateNightGuard       = [ordered]@{
                    enabled          = [bool]$sw.FindName('ChkLateNight').IsChecked
                    start            = $lStart
                    end              = $lEnd
                    aiTriggerMinutes = $sw.FindName('TxtLateMin').Text.Trim()
                }
            }
        }

        try {
            Save-Config -Config $newCfg
            $script:Config = Load-Config
            $script:AwWindowBucket = $null
            $script:AwAfkBucket    = $null
            $script:AwBackoffUntil = [DateTimeOffset]::MinValue
            Schedule-NextProbe
            try { Refresh-ReviewIfOpen } catch { }
        } catch {
            [System.Windows.MessageBox]::Show("保存设置失败：$_", 'StudyFocus', 'OK', 'Error') | Out-Null
            return
        }

        try {
            Set-StartupEnabled -Enabled ([bool]$sw.FindName('ChkStartup').IsChecked)
        } catch {
            [System.Windows.MessageBox]::Show("配置已保存，但更新开机自启注册表失败：$_", 'StudyFocus', 'OK', 'Warning') | Out-Null
            return
        }
        $sw.Close()
    })

    $win.Add_Closed({ $script:SettingsWindow = $null })
    $win.Show()
    Bring-WindowToFront -Window $win
}

function Populate-ReviewWindow {
    param([System.Windows.Window]$Win)
    $script:TodayStats = Read-DailyStats
    $s = $script:TodayStats

    $Win.FindName('TxtDateTitle').Text = "今日专注复盘 ($($s.DateString))"
    $reason = Get-SuppressionReason -Config $script:Config
    $script:StretchlyProfile = Read-StretchlyProfile
    $stTag = if ($script:StretchlyProfile.Installed -and $script:StretchlyProfile.Running -and $script:Config.suppressDuringStretchly) {
        " · Stretchly 协同中 ($($script:StretchlyProfile.MicroMin)m小休/$($script:StretchlyProfile.LongMin)m大休)"
    } else { '' }
    $Win.FindName('TxtNextProbe').Text = if ($null -ne $reason) {
        "当前状态：$reason$stTag"
    } else {
        "下次抽查约在 $($script:NextProbeAt.LocalDateTime.ToString('HH:mm:ss'))（$($script:Config.interval.mode -eq 'variable' ? '微随机' : '固定')）$stTag"
    }

    # Live ActivityWatch today summary (DST-safe midnight offset)
    $now = [DateTimeOffset]::Now
    $midnightLocal = $now.LocalDateTime.Date
    $todayStart = [DateTimeOffset]::new($midnightLocal, [System.TimeZoneInfo]::Local.GetUtcOffset($midnightLocal))
    $awToday  = Query-AwWindowSummary -StartDt $todayStart -EndDt $now -Config $script:Config
    $awRecent = Query-AwWindowSummary -StartDt $now.AddMinutes(-$script:Config.aiGuard.lookbackMinutes) -EndDt $now -Config $script:Config

    if ($awToday.Available) {
        $aiPct = if ($awToday.TotalMinutes -gt 0) { [int][Math]::Round(($awToday.AiMinutes * 100.0) / $awToday.TotalMinutes) } else { 0 }
        $aiH   = [Math]::Round($awToday.AiMinutes / 60.0, 2)
        $stH   = [Math]::Round($awToday.StudyMinutes / 60.0, 2)
        $totH  = [Math]::Round($awToday.TotalMinutes / 60.0, 2)
        $fragTag = if ($awRecent.SwitchCount -ge $script:Config.aiGuard.fragmentationThreshold) { ' ⚠碎片化偏高' } else { '' }
        $Win.FindName('TxtAwSummary').Text = "AI Vibe ${aiH}h ($aiPct%) | 学习含网页AI ${stH}h | 总活跃 ${totH}h | 近$($script:Config.aiGuard.lookbackMinutes)分 AI $($awRecent.AiMinutes)m · 切窗 $($awRecent.SwitchCount) 次$fragTag"
    } else {
        $Win.FindName('TxtAwSummary').Text = '未连接到本机 ActivityWatch (127.0.0.1:5600)，当前仅按实时前台窗口识别。'
    }

    $Win.FindName('TxtFocusRate').Text   = if ($null -ne $s.FocusRate) { "$($s.FocusRate)%" } else { '--' }
    $Win.FindName('TxtFocusDetail').Text = "专注 $($s.Focused) / 已答 $($s.Answered)"
    $Win.FindName('TxtAiDrift').Text     = "$($s.AiDrift) / $($s.Drifted)"
    $Win.FindName('TxtStreakLine').Text  = "连专注 $($s.Streak) 次（最长 $($s.BestStreak)）"
    $Win.FindName('TxtOtherCount').Text  = "$($s.Unanswered) / $($s.Snoozed)"
    $Win.FindName('TxtFlowCount').Text   = "深度心流：$($s.FlowCount) 次"
    $tbGoal = $Win.FindName('TxtQuickGoal')
    if (-not $tbGoal.IsKeyboardFocusWithin) {
        $tbGoal.Text = $script:Config.goal
    }

    $hourlyText = '今天还没有已作答记录。'
    if ($s.Hourly.Count -gt 0) {
        $parts = foreach ($k in ($s.Hourly.Keys | Sort-Object)) {
            $b = $s.Hourly[$k]
            $hr = [int][Math]::Round((($b.answered - $b.drifted) * 100.0) / $b.answered)
            "$k 走神$($b.drifted)/已答$($b.answered) ($hr%)"
        }
        $hourlyText = $parts -join '   |   '
    }
    $Win.FindName('TxtHourly').Text = $hourlyText

    # Populate Thought Parking Lot (open items, newest first + dropped count)
    $lstPark = $Win.FindName('LstParking')
    $lstPark.Items.Clear()
    $parkSum   = Get-ParkingLotSummary
    $openParks = @($parkSum.OpenItems)
    $ids = [System.Collections.Generic.List[string]]::new()
    for ($i = $openParks.Count - 1; $i -ge 0; $i--) {
        $pk = $openParks[$i]
        $pdt = [DateTimeOffset]::MinValue
        $pt = if (TryParse-IsoTimestamp -Text ([string](Get-Prop $pk 'ts' '')) -Result ([ref]$pdt)) { $pdt.LocalDateTime.ToString('MM-dd HH:mm') } else { '--:--' }
        $tx = [string](Get-Prop $pk 'text' '')
        [void]$lstPark.Items.Add("[$pt]  $tx")
        $ids.Add([string](Get-Prop $pk 'id' ''))
    }
    $script:ParkingListIds = $ids.ToArray()
    $Win.FindName('TxtParkHeader').Text = "念头停机坪（待处理 $($openParks.Count) · 已冷静放弃 $($parkSum.DroppedCount) 条）"

    $lst = $Win.FindName('LstEvents')
    $lst.Items.Clear()
    $labelMap = @{
        'focused'         = '✓ 专注学习中'
        'drifted'         = '↺ 走神已拉回'
        'ai_rabbit_hole'  = '⚠ 掉进 AI 折腾坑已拉回'
        'snoozed'         = '⏱ 推迟稍后提醒'
        'micro_start'     = '🚀 开启 2 分钟微启动'
        'unanswered'      = '· 未作答自动收起'
        'flow_started'    = '🌊 开启 20m 心流'
        'late_night_stop' = '🌙 深夜收手休息'
    }
    for ($i = $s.Events.Count - 1; $i -ge 0; $i--) {
        $ev = $s.Events[$i]
        $edt = [DateTimeOffset]::MinValue
        $t = if (TryParse-IsoTimestamp -Text ([string](Get-Prop $ev 'ts' '')) -Result ([ref]$edt)) { $edt.LocalDateTime.ToString('HH:mm:ss') } else { '--:--:--' }
        $oc = [string](Get-Prop $ev 'outcome' '')
        $lb = if ($labelMap.ContainsKey($oc)) { $labelMap[$oc] } else { $oc }
        $fg = [string](Get-Prop $ev 'foregroundApp' '')
        $fgTxt = if (-not [string]::IsNullOrWhiteSpace($fg)) { " ($fg)" } else { '' }
        $goalVal = [string](Get-Prop $ev 'goal' '')
        $g  = if (-not [string]::IsNullOrWhiteSpace($goalVal)) { "  [$goalVal]" } else { '' }
        [void]$lst.Items.Add("$t   $lb$fgTxt$g")
    }
}

function Refresh-ReviewIfOpen {
    if ($null -ne $script:ReviewWindow) {
        Populate-ReviewWindow -Win $script:ReviewWindow
    }
}

function Show-ReviewDialog {
    param([switch]$FocusParkingInput)
    if ($null -ne $script:ReviewWindow) {
        Populate-ReviewWindow -Win $script:ReviewWindow
        Bring-WindowToFront -Window $script:ReviewWindow
        if ($FocusParkingInput) { [void]$script:ReviewWindow.FindName('TxtReviewParkInput').Focus() }
        return
    }

    $win = Load-XamlWindow -FileName 'ReviewDialog.xaml'
    Populate-ReviewWindow -Win $win

    $win.FindName('BtnProbeNow').Add_Click({
        Show-ProbePopup
    })

    $win.FindName('BtnUpdateGoal').Add_Click({
        $rw = $script:ReviewWindow
        if ($null -eq $rw) { return }
        $tb = $rw.FindName('TxtQuickGoal')
        $script:Config.goal = $tb.Text.Trim()
        Save-Config -Config $script:Config
        $tb.Text = $script:Config.goal
        Populate-ReviewWindow -Win $rw
    })

    $win.FindName('BtnReviewParkAdd').Add_Click({
        $rw = $script:ReviewWindow
        if ($null -eq $rw) { return }
        $tb = $rw.FindName('TxtReviewParkInput')
        $val = $tb.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($val)) { return }
        $null = Add-ParkingLotItem -Text $val -Source 'review'
        $tb.Text = ''
        Populate-ReviewWindow -Win $rw
    })

    $win.FindName('TxtReviewParkInput').Add_PreviewKeyDown({
        param($s, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Return -and $e.ImeProcessedKey -eq [System.Windows.Input.Key]::None) {
            $e.Handled = $true
            $rw = $script:ReviewWindow
            if ($null -eq $rw) { return }
            $val = $s.Text.Trim()
            if ([string]::IsNullOrWhiteSpace($val)) { return }
            $null = Add-ParkingLotItem -Text $val -Source 'review'
            $s.Text = ''
            Populate-ReviewWindow -Win $rw
        }
    })

    $win.FindName('BtnParkDrop').Add_Click({
        $rw = $script:ReviewWindow
        if ($null -eq $rw) { return }
        $idx = $rw.FindName('LstParking').SelectedIndex
        if ($idx -ge 0 -and $idx -lt $script:ParkingListIds.Count) {
            [void](Update-ParkingLotItemStatus -Id $script:ParkingListIds[$idx] -NewStatus 'dropped')
            Populate-ReviewWindow -Win $rw
        }
    })

    $win.FindName('BtnParkDone').Add_Click({
        $rw = $script:ReviewWindow
        if ($null -eq $rw) { return }
        $idx = $rw.FindName('LstParking').SelectedIndex
        if ($idx -ge 0 -and $idx -lt $script:ParkingListIds.Count) {
            [void](Complete-ParkingLotItem -Id $script:ParkingListIds[$idx])
            Populate-ReviewWindow -Win $rw
        }
    })

    $win.FindName('BtnOpenLogs').Add_Click({
        if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null }
        Start-Process explorer.exe -ArgumentList $script:DataDir
    })

    $win.FindName('BtnCloseReview').Add_Click({
        if ($null -ne $script:ReviewWindow) { $script:ReviewWindow.Close() }
    })
    $win.Add_Closed({ $script:ReviewWindow = $null })

    # Publish cached handle only after initialization succeeds
    $script:ReviewWindow = $win
    $win.Show()
    Bring-WindowToFront -Window $win
    if ($FocusParkingInput) { [void]$win.FindName('TxtReviewParkInput').Focus() }
}

#endregion

#region Tray & Main Loop

function Exit-StudyFocus {
    if ($script:IsShuttingDown) { return }
    $script:IsShuttingDown = $true

    try {
        if ($null -ne $script:MainTimer) { $script:MainTimer.Stop() }
        Close-ActiveProbe
        if ($null -ne $script:SettingsWindow) { try { $script:SettingsWindow.Close() } catch { } }
        if ($null -ne $script:ReviewWindow)   { try { $script:ReviewWindow.Close() }   catch { } }

        if ($null -ne $script:Tray) {
            $script:Tray.Visible = $false
            $script:Tray.Dispose()
            $script:Tray = $null
        }
        foreach ($icName in @('TrayIconNormal', 'TrayIconFlow', 'TrayIconWarn')) {
            $ic = Get-Variable -Scope Script -Name $icName -ValueOnly -ErrorAction SilentlyContinue
            if ($null -ne $ic) {
                $ic.Dispose()
                Set-Variable -Scope Script -Name $icName -Value $null
            }
        }
        if ($null -ne $script:AwHttpClient) {
            $script:AwHttpClient.Dispose()
            $script:AwHttpClient = $null
        }
        if ($null -ne $script:EvtTriggerNow) { $script:EvtTriggerNow.Dispose() }
        if ($null -ne $script:EvtOpenReview) { $script:EvtOpenReview.Dispose() }
        if ($null -ne $script:Mutex) {
            if ($script:HasMutex) {
                try { $script:Mutex.ReleaseMutex() } catch { }
                $script:HasMutex = $false
            }
            $script:Mutex.Dispose()
        }
    } finally {
        if ($null -ne $script:App) { $script:App.Shutdown() }
    }
}

try {
    $script:App = [System.Windows.Application]::new()
    $script:App.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
    $script:App.Add_DispatcherUnhandledException({
        param($s, $e)
        Write-ErrorLog "Unhandled WPF Dispatcher exception: $($e.Exception)"
        $e.Handled = $true
    })

    $script:TrayIconNormal = New-TrayIcon -FillR 79  -FillG 70  -FillB 229  # Indigo
    $script:TrayIconFlow   = New-TrayIcon -FillR 16  -FillG 185 -FillB 129  # Emerald (Flow/Streak)
    $script:TrayIconWarn   = New-TrayIcon -FillR 245 -FillG 158 -FillB 11   # Amber (AI Early Warning)
    $script:Tray           = [System.Windows.Forms.NotifyIcon]::new()
    $script:Tray.Icon      = $script:TrayIconNormal
    $script:CurrentTrayColor = 'normal'
    $script:Tray.Visible   = $true

    $menu         = [System.Windows.Forms.ContextMenuStrip]::new()
    $miReview     = $menu.Items.Add('今日专注复盘 / ActivityWatch 实况')
    $miQuickPark  = $menu.Items.Add('快速停放念头（念头停机坪）')
    $miProbeNow   = $menu.Items.Add('立即抽查一次')
    [void]$menu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new())
    $miFlow20     = $menu.Items.Add('开启深度心流（免打扰 20 分钟）')
    $miPause30    = $menu.Items.Add('暂停 30 分钟')
    $miPause60    = $menu.Items.Add('暂停 1 小时')
    $script:MiPauseToggle = $menu.Items.Add('手动暂停提醒')
    [void]$menu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new())
    $miSettings   = $menu.Items.Add('设置...')
    $miExit       = $menu.Items.Add('退出 StudyFocus')

    $script:Tray.ContextMenuStrip = $menu

    $miReview.Add_Click({ Show-ReviewDialog })
    $miQuickPark.Add_Click({ Show-ReviewDialog -FocusParkingInput })
    $miProbeNow.Add_Click({ Show-ProbePopup })

    $miFlow20.Add_Click({
        $script:IsIndefinitelyPaused = $false
        $script:PausedUntil = $null
        $script:QuietUntil = [DateTimeOffset]::Now.AddMinutes(20)
        $script:MiPauseToggle.Text = '手动暂停提醒'
        if ($null -ne $script:ActiveProbeWindow) {
            $script:ActiveProbeId = $null
            Close-ActiveProbe -PreserveDraft
        }
        Update-TrayTooltip
        Refresh-ReviewIfOpen
    })

    $miPause30.Add_Click({
        $script:IsIndefinitelyPaused = $false
        $script:QuietUntil = $null
        $script:PausedUntil = [DateTimeOffset]::Now.AddMinutes(30)
        $script:MiPauseToggle.Text = '恢复提醒'
        if ($null -ne $script:ActiveProbeWindow) {
            $script:ActiveProbeId = $null
            Close-ActiveProbe -PreserveDraft
        }
        Update-TrayTooltip
        Refresh-ReviewIfOpen
    })

    $miPause60.Add_Click({
        $script:IsIndefinitelyPaused = $false
        $script:QuietUntil = $null
        $script:PausedUntil = [DateTimeOffset]::Now.AddMinutes(60)
        $script:MiPauseToggle.Text = '恢复提醒'
        if ($null -ne $script:ActiveProbeWindow) {
            $script:ActiveProbeId = $null
            Close-ActiveProbe -PreserveDraft
        }
        Update-TrayTooltip
        Refresh-ReviewIfOpen
    })

    $script:MiPauseToggle.Add_Click({
        if ($script:IsIndefinitelyPaused -or ($null -ne $script:PausedUntil -and [DateTimeOffset]::Now -lt $script:PausedUntil)) {
            $script:IsIndefinitelyPaused = $false
            $script:PausedUntil = $null
            $script:MiPauseToggle.Text = '手动暂停提醒'
            Schedule-NextProbe
        } else {
            $script:IsIndefinitelyPaused = $true
            $script:PausedUntil = $null
            $script:MiPauseToggle.Text = '恢复提醒'
            if ($null -ne $script:ActiveProbeWindow) {
                $script:ActiveProbeId = $null
                Close-ActiveProbe -PreserveDraft
            }
            Update-TrayTooltip
        }
        Refresh-ReviewIfOpen
    })

    $miSettings.Add_Click({ Show-SettingsDialog })
    $miExit.Add_Click({ Exit-StudyFocus })

    $script:Tray.Add_DoubleClick({ Show-ReviewDialog })

    Schedule-NextProbe
    Update-TrayStateIcon
    Update-TrayTooltip
    if (-not $TestNow) {
        $intervalDesc = if ($script:Config.interval.mode -eq 'variable') {
            "微随机 $($script:Config.interval.minMinutes)-$($script:Config.interval.maxMinutes) 分钟"
        } else {
            "固定 $($script:Config.interval.fixedMinutes) 分钟"
        }
        $script:Tray.ShowBalloonTip(2500, 'StudyFocus 3.5 已启动（ActivityWatch 联动）', "节奏：$intervalDesc · 托盘变色预警、2 分钟微启动与一键拉回学习窗已就绪。", [System.Windows.Forms.ToolTipIcon]::Info)
    }

    # Main 1-second UI dispatcher timer
    $script:MainTimer = [System.Windows.Threading.DispatcherTimer]::new()
    $script:MainTimer.Interval = [TimeSpan]::FromSeconds(1)
    $script:MainTimer.Add_Tick({
        $now = [DateTimeOffset]::Now

        # 1. Handle IPC signals from secondary launch or -TestNow initial probe
        if ($script:ForceInitialProbe) {
            $script:ForceInitialProbe = $false
            Show-ProbePopup
            return
        }
        if ($script:EvtTriggerNow.WaitOne(0)) {
            Show-ProbePopup
        }
        if ($script:EvtOpenReview.WaitOne(0)) {
            Show-ReviewDialog
        }

        # 2. Midnight rollover
        $todayStr = $now.LocalDateTime.ToString('yyyy-MM-dd')
        if ($todayStr -ne $script:CurrentDateStr) {
            $script:CurrentDateStr = $todayStr
            $script:TodayStats = Read-DailyStats -Date $now.LocalDateTime
            Refresh-ReviewIfOpen
        }

        # 3. Sleep/hibernate or wall-clock jump detection (monotonic TickCount64 for elapsed step)
        $nowMonoMs = [Environment]::TickCount64
        $monoStepSec = [Math]::Max(0.0, ($nowMonoMs - $script:LastMonoTickMs) / 1000.0)
        $script:LastMonoTickMs = $nowMonoMs

        $wallGap = ($now - $script:LastTickAt).TotalSeconds
        $script:LastTickAt = $now
        if ($wallGap -lt -30) {
            # Wall clock rolled backward: pull NextProbeAt back cleanly to avoid 1h+ delay
            if ($null -eq $script:ActiveProbeWindow) {
                Schedule-NextProbe -From $now
            }
        } elseif ($wallGap -gt 120) {
            if ($null -eq $script:ActiveProbeWindow -and $now -ge $script:NextProbeAt) {
                Schedule-NextProbe -From $now
            }
        }

        # 3b. Stretchly break lifecycle sync (preserve pending deadline & autosave unsaved parking draft)
        if ($script:Config.suppressDuringStretchly) {
            $stVisible = [StudyFocusNative]::IsStretchlyBreakVisible()
            if ($stVisible -and -not $script:StretchlyBreakActive) {
                $script:StretchlyBreakActive = $true
                $script:StretchlyBreakStart  = $now
                if ($null -ne $script:ActiveProbeWindow) {
                    # Yield immediately to Stretchly without recording unanswered, preserving any typed draft
                    $script:ActiveProbeId = $null
                    Close-ActiveProbe -PreserveDraft
                }
                Update-TrayTooltip
                try { Refresh-ReviewIfOpen } catch { }
                return
            } elseif (-not $stVisible -and $script:StretchlyBreakActive) {
                $breakSec = if ($null -ne $script:StretchlyBreakStart) { ($now - $script:StretchlyBreakStart).TotalSeconds } else { 0 }
                $script:StretchlyBreakActive = $false
                $script:StretchlyBreakStart  = $null
                # Preserve pending deadline across breaks so long intervals aren't starved; only apply a short 2m grace if due/imminent
                if ($breakSec -ge 10) {
                    $script:WasSuppressed = $false
                    if ($script:NextProbeAt -lt $now.AddMinutes(2)) {
                        $script:NextProbeAt = $now.AddMinutes(2)
                    }
                }
                Update-TrayTooltip
                try { Refresh-ReviewIfOpen } catch { }
                return
            }
        }

        # 3c. Periodic zero-interrupt tray icon color update (every 15s foreground; AW refresh at most every 60s if in AI window)
        if (($nowMonoMs - $script:LastTrayCheckMonoMs) -ge 15000L) {
            $script:LastTrayCheckMonoMs = $nowMonoMs
            if ($script:Config.aiGuard.enabled -and ($nowMonoMs - $script:LastTrayAwMonoMs) -ge 60000L) {
                $fgCheck = [StudyFocusNative]::GetForegroundInfo()
                if ((Test-EventCategory -App $fgCheck.ProcessName -Title $fgCheck.Title -Config $script:Config) -eq 'ai') {
                    $script:LastTrayAwMonoMs = $nowMonoMs
                    $awTray = Query-AwWindowSummary -StartDt $now.AddMinutes(-$script:Config.aiGuard.lookbackMinutes) -EndDt $now -Config $script:Config
                    if ($awTray.Available -and $awTray.HasCoverage) {
                        $script:LastRecentAiMinutes = $awTray.AiMinutes
                    }
                }
            }
            Update-TrayStateIcon -Now $now
        }

        # 4. Handle active popup urge-surfing cooldown, hover-paused countdown, and reset cue timeout
        if ($null -ne $script:ActiveProbeWindow) {
            # Yield active probe if user switched to fullscreen while card was open
            if ($script:Config.suppressDuringFullscreen -and -not $script:InResetCuePhase -and [StudyFocusNative]::IsFullscreenForeground($PID)) {
                $script:ActiveProbeId = $null
                Close-ActiveProbe -PreserveDraft
                if ($script:NextProbeAt -lt $now.AddMinutes(2)) { $script:NextProbeAt = $now.AddMinutes(2) }
                Update-TrayTooltip
                return
            }

            $stepSec = [Math]::Clamp($monoStepSec, 0.0, 2.0)
            $isHover = [bool]$script:ActiveProbeWindow.IsMouseOver

            if ($script:InResetCuePhase) {
                $tbPark = $script:ActiveProbeWindow.FindName('TxtParkIdea')
                if ($script:ParkTypingPaused -or $tbPark.IsKeyboardFocusWithin -or -not [string]::IsNullOrWhiteSpace($tbPark.Text)) {
                    $script:ActiveProbeWindow.FindName('TxtCountdown').Text = '输入中（不自动收起）'
                    $script:ActiveProbeWindow.FindName('BarProgress').Width = 395
                    return
                }
                if ($isHover) {
                    $script:ActiveProbeWindow.FindName('TxtCountdown').Text = "悬停暂停 ($([int][Math]::Ceiling($script:ResetRemainingSec))s)"
                    return
                }
                $script:ResetRemainingSec = [Math]::Max(0.0, $script:ResetRemainingSec - $stepSec)
                if ($script:ResetRemainingSec -le 0) {
                    Close-ActiveProbe
                } else {
                    $script:ActiveProbeWindow.FindName('TxtCountdown').Text = "$([int][Math]::Ceiling($script:ResetRemainingSec))s 后收起"
                    $script:ActiveProbeWindow.FindName('BarProgress').Width = [Math]::Max(0, 395.0 * ($script:ResetRemainingSec / 12.0))
                }
            } else {
                # Urge Surfing button unlock countdown (monotonic TickCount64, always ticks even while hovering)
                if ($script:UrgeUnlockMonoMs -gt 0) {
                    $uRemMs = $script:UrgeUnlockMonoMs - $nowMonoMs
                    $bf = $script:ActiveProbeWindow.FindName('BtnFocused')
                    $bs = $script:ActiveProbeWindow.FindName('BtnSnooze')
                    if ($uRemMs -le 0) {
                        $script:UrgeUnlockMonoMs = 0L
                        $bf.IsEnabled = $true
                        $bs.IsEnabled = $true
                        $bf.Content   = $script:UrgeFocusedLabel
                        $bs.Content   = $script:UrgeSnoozeLabel
                    } else {
                        $uSec = [int][Math]::Ceiling($uRemMs / 1000.0)
                        $bf.Content = "$($script:UrgeFocusedLabel) (${uSec}s)"
                        $bs.Content = "$($script:UrgeSnoozeLabel) (${uSec}s)"
                    }
                }

                if ($script:PopupTimeoutSec -gt 0 -and $null -ne $script:PopupShownAt) {
                    if ($isHover) {
                        $script:ActiveProbeWindow.FindName('TxtCountdown').Text = "悬停暂停 ($([int][Math]::Ceiling($script:PopupRemainingSec))s)"
                        return
                    }
                    $script:PopupRemainingSec = [Math]::Max(0.0, $script:PopupRemainingSec - $stepSec)
                    if ($script:PopupRemainingSec -le 0) {
                        Complete-Probe -Outcome 'unanswered'
                    } else {
                        $script:ActiveProbeWindow.FindName('TxtCountdown').Text = "$([int][Math]::Ceiling($script:PopupRemainingSec))s"
                        $script:ActiveProbeWindow.FindName('BarProgress').Width = [Math]::Max(0, 395.0 * ($script:PopupRemainingSec / $script:PopupTimeoutSec))
                    }
                }
            }
            return
        }

        # 5. Clear expired timed pause / deep flow
        if ($null -ne $script:PausedUntil -and $now -ge $script:PausedUntil) {
            $script:PausedUntil = $null
            $script:MiPauseToggle.Text = '手动暂停提醒'
            Schedule-NextProbe -From $now
            Refresh-ReviewIfOpen
            return
        }
        if ($null -ne $script:QuietUntil -and $now -ge $script:QuietUntil) {
            $script:QuietUntil = $null
            Schedule-NextProbe -From $now
            Refresh-ReviewIfOpen
            return
        }

        # 6. Suppression check
        $reason = Get-SuppressionReason -Config $script:Config -Now $now
        if ($null -ne $reason) {
            $script:WasSuppressed = $true
            Update-TrayTooltip
            return
        }

        # 7. Exiting suppression cleanly: never dump overdue prompts back-to-back
        if ($script:WasSuppressed) {
            $script:WasSuppressed = $false
            if ($now -ge $script:NextProbeAt) {
                Schedule-NextProbe -From $now
                return
            }
            Update-TrayTooltip
        }

        # 8. Due check (also respects Micro-Start 2m follow-up & Late-Night Guard AI threshold)
        if ($now -ge $script:NextProbeAt) {
            if ($script:PendingMicroStartCheck) {
                $script:PendingMicroStartCheck = $false
                Show-ProbePopup -ForcedCardStyle 'micro_start_followup'
                return
            }
            $inStudy = Test-WithinStudyHours -StartHHMM $script:Config.schedule.start -EndHHMM $script:Config.schedule.end -Now $now.LocalDateTime
            if (-not $inStudy -and (Test-LateNightGuardWindow -Config $script:Config -Now $now)) {
                if (($now - $script:LastLateNightCheckAt).TotalSeconds -lt 60) { return }
                $script:LastLateNightCheckAt = $now
                $awRecent = Query-AwWindowSummary -StartDt $now.AddMinutes(-$script:Config.aiGuard.lookbackMinutes) -EndDt $now -Config $script:Config
                if ($awRecent.Available -and $awRecent.AiMinutes -lt $script:Config.aiGuard.lateNightGuard.aiTriggerMinutes) {
                    Schedule-NextProbe -OverrideMinutes 5 -From $now
                    return
                }
                Show-ProbePopup -ForcedCardStyle 'late_night_ai'
                return
            }
            Show-ProbePopup
        }
    })
    $script:MainTimer.Start()

    [void]$script:App.Run()
} catch {
    Write-ErrorLog "Fatal runtime error: $_`n$($_.ScriptStackTrace)"
    Exit-StudyFocus
    exit 1
}

#endregion
