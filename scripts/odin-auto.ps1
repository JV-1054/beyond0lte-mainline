# odin-auto.ps1 -- flash an AP archive with Odin3 v3.14.4 through its own controls.
#
# Odin exposes no CLI and no COM port, so this drives the real Win32 UI:
#   launch (with the CWD it needs) -> dismiss the startup disclaimer ->
#   click AP -> fill the file dialog -> clear any error popup ->
#   tick Auto Reboot / F. Reset Time -> press Start -> read the log to PASS/FAIL.
#
# Facts established against v3.14.4, each of which broke an earlier attempt:
#
#   * Odin reads Odin3.ini from the CURRENT WORKING DIRECTORY. Launched from
#     anywhere else it pops "Odin3.ini <> ..." and never builds its UI.
#   * Process.MainWindowHandle stays 0 forever. Windows must be found by
#     enumerating top-level HWNDs for the pid.
#   * A modal disclaimer ("Please be sure to delete your Google account...")
#     sits over the main window until its OK (id 2) is clicked.
#   * The AP/BL/CP/CSC edit boxes are ES_READONLY -- WM_SETTEXT is ignored.
#     The path only arrives through the AP button's file dialog: a top-level
#     "#32770" titled "Open", whose filename box is the visible Edit with
#     control id 1148, and whose Open button is id 1.
#   * A rejected archive raises a child "#32770" titled "Odin Downloader"
#     holding a Static with the reason and an OK (id 2). That text is the only
#     useful diagnostic, so it is read and printed rather than guessed at.
#   * Odin v3.14.4 rejects .tar.md5 even when the md5 is provably correct:
#     "md5 error! Binary is invalid". The identical bytes with the 32-byte
#     trailer removed load fine as a plain .tar, so the checksum parser is
#     broken, not the archive. Feed Odin .tar and verify the md5 yourself.
#   * GetWindowText returns "" for a control owned by another process, so
#     reading the dialog box back with it makes a working WM_SETTEXT look like
#     a failure. WM_GETTEXT is the only reliable read.
#
# Control ids: 1028 Start, 1029 Reset, 1030 Exit, 1036 AP btn, 1019 Auto Reboot,
#              1020 F. Reset Time, 1027 log (RichEdit20W), 1500 port label.
#
# Usage:
#   .\odin-auto.ps1 -ApFile <archive>            # load only, report, do not flash
#   .\odin-auto.ps1 -ApFile <archive> -Confirm   # load, then actually press Start
#
# Exit: 0 PASS, 1 FAIL, 2 setup/reject error, 3 timeout, 4 loaded but not flashed.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ApFile,
    [string]$OdinExe = 'C:\Users\Juniper\Downloads\Odin_v3.14.4\Odin3_v3.14.4\Odin3_v3.14.4.exe',
    [int]$LoadTimeoutSec  = 180,
    [int]$FlashTimeoutSec = 900,
    [switch]$Confirm,
    [switch]$KeepOpen,
    # Uncheck AutoReboot so the device stays in download mode after the write.
    # Needed whenever more than one partition has to be replaced: Odin reboots
    # on completion otherwise, and the phone comes back up with a mismatched
    # set of images (this is what made a good boot.img look like a failure).
    [switch]$NoAutoReboot
)

$ErrorActionPreference = 'Stop'
function Say([string]$m) { Write-Host ('  ' + $m) }

Add-Type @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class OdinUI {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
    [DllImport("user32.dll", CharSet=CharSet.Unicode, EntryPoint="GetWindowTextW")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode, EntryPoint="GetClassNameW")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr d, int id);
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, string l);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, StringBuilder l);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);

    public static List<IntPtr> Tops(uint pid) {
        var o = new List<IntPtr>();
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint p; GetWindowThreadProcessId(h, out p);
            if (p == pid) o.Add(h);
            return true;
        }, IntPtr.Zero);
        return o;
    }
    public static string T(IntPtr h) { var s = new StringBuilder(8192); GetWindowText(h, s, 8192); return s.ToString(); }
    // GetWindowText cannot read an Edit's buffer across processes -- it returns
    // "" for any control owned by another process, which made a working
    // WM_SETTEXT look like a failure. WM_GETTEXT is the reliable path.
    public static string GetText(IntPtr h) { var s = new StringBuilder(8192); SendMessage(h, 0x000D, (IntPtr)8192, s); return s.ToString(); }
    public static string C(IntPtr h) { var s = new StringBuilder(256);  GetClassName(h, s, 256);  return s.ToString(); }
    // every descendant of a window, including hidden ones
    public static System.Collections.Generic.List<IntPtr> Kids(IntPtr root) {
        var list = new System.Collections.Generic.List<IntPtr>();
        EnumChildWindows(root, delegate(IntPtr h, IntPtr l) { list.Add(h); return true; }, IntPtr.Zero);
        return list;
    }
    // PostMessage, not SendMessage: clicking AP opens a modal file dialog, and
    // SendMessage would block this thread inside Odin's message loop until that
    // dialog closes -- which is exactly the thing we are waiting to automate.
    public static void Click(IntPtr h) { PostMessage(h, 0x00F5, IntPtr.Zero, IntPtr.Zero); }   // BM_CLICK
    public static void SetT(IntPtr h, string t) { SendMessage(h, 0x000C, IntPtr.Zero, t); }    // WM_SETTEXT
    public static void Check(IntPtr h) { SendMessage(h, 0x00F1, (IntPtr)1, IntPtr.Zero); }     // BM_SETCHECK
    public static void Uncheck(IntPtr h) { SendMessage(h, 0x00F1, (IntPtr)0, IntPtr.Zero); }   // BM_SETCHECK
    public static bool IsChecked(IntPtr h) { return SendMessage(h, 0x00F0, IntPtr.Zero, IntPtr.Zero) != IntPtr.Zero; }
    [DllImport("user32.dll")] public static extern IntPtr SetFocus(IntPtr h);
    public static void Focus(IntPtr h) { SetFocus(h); }

    // find a top-level window by exact title
    public static IntPtr TopByTitle(uint pid, string title) {
        foreach (var h in Tops(pid)) if (T(h) == title) return h;
        return IntPtr.Zero;
    }
    // find a descendant by class name (first match), optionally requiring visibility
    public static IntPtr FindByClass(IntPtr root, string cls, bool mustBeVisible) {
        IntPtr found = IntPtr.Zero;
        EnumChildWindows(root, delegate(IntPtr h, IntPtr l) {
            if (found != IntPtr.Zero) return true;
            if (C(h) == cls && (!mustBeVisible || IsWindowVisible(h))) found = h;
            return true;
        }, IntPtr.Zero);
        return found;
    }
    // collect every descendant Static's text (used to read popup messages)
    public static string PopupText(IntPtr root) {
        var sb = new StringBuilder();
        EnumChildWindows(root, delegate(IntPtr h, IntPtr l) {
            if (C(h) == "Static") { var t = T(h); if (t.Length > 0) sb.AppendLine(t); }
            return true;
        }, IntPtr.Zero);
        return sb.ToString();
    }
    public static string AllText(IntPtr root) {
        var sb = new StringBuilder();
        EnumChildWindows(root, delegate(IntPtr h, IntPtr l) {
            var t = T(h); if (t.Length > 0) sb.AppendLine(t);
            return true;
        }, IntPtr.Zero);
        return sb.ToString();
    }
}
'@

if (-not (Test-Path -LiteralPath $OdinExe)) { Say "Odin not found: $OdinExe"; exit 2 }
if (-not (Test-Path -LiteralPath $ApFile))  { Say "AP file not found: $ApFile"; exit 2 }
$odinDir = Split-Path -Parent $OdinExe
if (-not (Test-Path -LiteralPath (Join-Path $odinDir 'Odin3.ini'))) { Say 'Odin3.ini missing beside the exe.'; exit 2 }

$ap = Get-Item -LiteralPath $ApFile
Say ('AP file : ' + $ap.FullName)
Say ('          {0:N0} B' -f $ap.Length)

$dl = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
        Where-Object { $_.InstanceId -match 'VID_04E8&PID_685D' })
if ($dl.Count -eq 0) { Say 'No device in download mode (VID_04E8&PID_685D).'; exit 2 }
Say ('device  : ' + $dl[0].FriendlyName)

Get-Process -Name 'Odin*' -ErrorAction SilentlyContinue | ForEach-Object {
    Say ('killing stale Odin pid=' + $_.Id); Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 500

Say 'launching Odin...'
$proc  = Start-Process -FilePath $OdinExe -WorkingDirectory $odinDir -PassThru
$pid32 = [uint32]$proc.Id
$main  = [IntPtr]::Zero
$deadline = (Get-Date).AddSeconds(90)
while ((Get-Date) -lt $deadline -and $main -eq [IntPtr]::Zero) {
    Start-Sleep -Milliseconds 400
    $proc.Refresh()
    if ($proc.HasExited) { Say 'Odin exited during startup.'; exit 2 }
    $main = [OdinUI]::TopByTitle($pid32, 'Odin3 v3.14')
}
if ($main -eq [IntPtr]::Zero) { Say 'Odin main window never appeared.'; exit 2 }
Say ('window  : hwnd={0}' -f $main)

# --- disclaimer -------------------------------------------------------------
$dis = [OdinUI]::TopByTitle($pid32, 'Odin3')
if ($dis -ne [IntPtr]::Zero -and [OdinUI]::IsWindowVisible($dis)) {
    Say 'dismissing startup disclaimer...'
    [OdinUI]::Click([OdinUI]::GetDlgItem($dis, 2))
    Start-Sleep -Milliseconds 900
}

# --- port -------------------------------------------------------------------
$port = [OdinUI]::T([OdinUI]::GetDlgItem($main, 1500))
Say ('port    : ' + $(if ($port) { $port } else { '<none>' }))
if ($port -notmatch 'COM\d+') { Say 'Odin has not bound a COM port to the handset.'; exit 2 }

# --- AP button -> file dialog ----------------------------------------------
Say 'clicking AP...'
[OdinUI]::Click([OdinUI]::GetDlgItem($main, 1036))

$open = [IntPtr]::Zero
$deadline = (Get-Date).AddSeconds(20)
while ((Get-Date) -lt $deadline -and $open -eq [IntPtr]::Zero) {
    Start-Sleep -Milliseconds 300
    $open = [OdinUI]::TopByTitle($pid32, 'Open')
}
if ($open -eq [IntPtr]::Zero) { Say 'AP file dialog never opened.'; exit 2 }

# The filename box is the visible Edit with id 1148, but the dialog window is
# created before its children are, so looking once right after the dialog
# appears intermittently finds nothing. Poll instead.
$nameBox = [IntPtr]::Zero
$deadline = (Get-Date).AddSeconds(15)
while ((Get-Date) -lt $deadline -and $nameBox -eq [IntPtr]::Zero) {
    foreach ($h in [OdinUI]::Kids($open)) {
        if ([OdinUI]::C($h) -eq 'Edit' -and [OdinUI]::GetDlgCtrlID($h) -eq 1148) { $nameBox = $h; break }
    }
    if ($nameBox -eq [IntPtr]::Zero) {
        # fall back: the only visible Edit in the dialog
        $cand = [OdinUI]::FindByClass($open, 'Edit', $true)
        if ($cand -ne [IntPtr]::Zero) { $nameBox = $cand }
    }
    if ($nameBox -eq [IntPtr]::Zero) { Start-Sleep -Milliseconds 250 }
}
if ($nameBox -eq [IntPtr]::Zero) { Say 'Could not find the filename box in the Open dialog.'; exit 2 }

# WM_SETTEXT is the whole job here. The box is a plain Edit inside a
# ComboBoxEx32 -> ComboBox chain, and setting it is enough for the dialog to
# use the path when Open is pressed.
#
# Read it back with WM_GETTEXT, never GetWindowText: GetWindowText returns ""
# for any control owned by another process, so verifying with it makes a
# successful set look like a failure and sends you chasing the wrong bug.
# The edit exists before it is ready to take text: a set that lands too
# early is silently dropped, and the dialog stays empty. Set it, read it
# back, and set it again while it refuses to stick.
$typed = ''
for ($attempt = 1; $attempt -le 10; $attempt++) {
    [OdinUI]::SetT($nameBox, $ap.FullName)
    Start-Sleep -Milliseconds 400
    $typed = [OdinUI]::GetText($nameBox)
    if ($typed -eq $ap.FullName) { break }
    # The ComboBoxEx rebuilds its edit when the text changes, so the
    # handle we set is not always the handle that holds the text.
    foreach ($h in [OdinUI]::Kids($open)) {
        if ([OdinUI]::C($h) -eq 'Edit' -and [OdinUI]::GetDlgCtrlID($h) -eq 1148) { $nameBox = $h; break }
    }
    Start-Sleep -Milliseconds 300
}
Say ('dialog  : "' + $typed + '"')
if ($typed -ne $ap.FullName) {
    Say 'Could not put the archive path into the Open dialog.'
    Say 'Leaving Odin open so the dialog can be inspected.'
    exit 2
}
[OdinUI]::Click([OdinUI]::GetDlgItem($open, 1))    # Open

# --- wait for load, catching any rejection ---------------------------------
Say 'loading archive...'
$verdict = $null
$deadline = (Get-Date).AddSeconds($LoadTimeoutSec)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500

    $pop = [OdinUI]::TopByTitle($pid32, 'Odin Downloader')
    if ($pop -ne [IntPtr]::Zero -and [OdinUI]::IsWindowVisible($pop)) {
        $msg = ([OdinUI]::PopupText($pop)).Trim()
        Say ('Odin rejected the archive: ' + $msg)
        [OdinUI]::Click([OdinUI]::GetDlgItem($pop, 2))
        Start-Sleep -Milliseconds 800
        $verdict = 'REJECTED'
        break
    }

    # loaded when Start becomes enabled
    $start = [OdinUI]::GetDlgItem($main, 1028)
    if ($start -ne [IntPtr]::Zero -and [OdinUI]::IsWindowEnabled($start)) { $verdict = 'LOADED'; break }
}
if ($verdict -ne 'LOADED') {
    if ($verdict -eq 'REJECTED') { exit 2 }
    Say 'Timed out waiting for Odin to finish loading the archive.'
    exit 3
}
Say 'archive : loaded'

# --- options ----------------------------------------------------------------
$autoReb = [OdinUI]::GetDlgItem($main, 1019)
$fReset  = [OdinUI]::GetDlgItem($main, 1020)
if ($autoReb -ne [IntPtr]::Zero) {
    if ($NoAutoReboot) { [OdinUI]::Uncheck($autoReb) } else { [OdinUI]::Check($autoReb) }
}
if ($fReset  -ne [IntPtr]::Zero) { [OdinUI]::Check($fReset) }
Say ('options : AutoReboot={0} FResetTime={1}' -f `
        $(if ($autoReb -ne [IntPtr]::Zero) { [OdinUI]::IsChecked($autoReb) } else { 'n/a' }), `
        $(if ($fReset  -ne [IntPtr]::Zero) { [OdinUI]::IsChecked($fReset)  } else { 'n/a' }))

if (-not $Confirm) {
    Say ''
    Say 'Archive loaded and options set. Not pressing Start (no -Confirm).'
    if (-not $KeepOpen) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
    exit 4
}

# --- flash ------------------------------------------------------------------
Say 'pressing Start...'
[OdinUI]::SetForegroundWindow($main) | Out-Null
[OdinUI]::Click([OdinUI]::GetDlgItem($main, 1028))

$log = [OdinUI]::GetDlgItem($main, 1027)
$deadline = (Get-Date).AddSeconds($FlashTimeoutSec)
$result = $null
$seen = ''
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 2
    # WM_GETTEXT, not GetWindowText: the latter returns "" for a control
    # owned by another process, so the log read back as empty and the
    # "All threads completed" line was never seen -- the flash had
    # actually succeeded, but the driver sat there until its timeout and
    # then reported TIMEOUT.
    $cur = [OdinUI]::GetText($log)
    if ($cur -ne $seen) {
        $seen = $cur
        foreach ($line in ($cur -split "`r?`n")) {
            $l = $line.Trim()
            if ($l -match 'PASS|FAIL|All threads completed|Removed|ERROR|SetupConnection|Complete\(Write\)|Get PIT|NAND Write') {
                Say ('log: ' + $l)
            }
        }
    }
    if ($cur -match 'All threads completed') {
        # Odin's summary line carries the real verdict:
        #   <OSM> All threads completed. (succeed 1 / failed 0)
        # Matching the word FAIL on the whole log instead is wrong twice
        # over: -match is case-insensitive in PowerShell, so "failed 0"
        # matched it and a successful flash was reported as FAIL.
        #
        # The summary line alone is not enough either. Odin prints it
        # after a phone that walked off the bus mid-transfer: the
        # connection thread finished, so it says "succeed 1 / failed 0",
        # and nothing was ever written. A real flash writes something,
        # and it says so:
        #   <ID:0/005> NAND Write Start!!
        # so that line is required for a PASS.
        if ($cur -match 'succeed\s+1\s*/\s*failed\s+0' -and
            $cur -match 'NAND Write Start') { $result = 'PASS' }
        else { $result = 'FAIL' }
        break
    }
}

Say ''
if ($result -eq 'PASS') {
    Say 'RESULT: PASS'
    if (-not $KeepOpen) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
    exit 0
} elseif ($result -eq 'FAIL') {
    Say 'RESULT: FAIL -- full Odin log:'
    Say $seen
    if (-not $KeepOpen) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
    exit 1
} else {
    Say 'RESULT: TIMEOUT -- Odin left open so the log can be read.'
    exit 3
}
