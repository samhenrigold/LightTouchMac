param(
    [string]$ScreenshotName = "screen.png",
    [int]$WaitSeconds = 5,
    [string]$AppArgs = ""
)
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$outDir = "$root\build\out"
$exe = "$outDir\LightTouchWin.exe"
$png = "$root\build\$ScreenshotName"
$log = "$root\build\run.log"
$done = "$root\build\run.done"

$runnerScript = "$root\build\session1_run.ps1"
$runnerCode = @"
`$ErrorActionPreference = 'Continue'
Remove-Item '$done' -ErrorAction SilentlyContinue
Remove-Item '$png' -ErrorAction SilentlyContinue
Remove-Item '$root\build\win_*.png' -ErrorAction SilentlyContinue
Get-Process LightTouchWin, LightTouchWindows, LightTouchDevice -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 400

`$argList = '$AppArgs'
if (`$argList -ne '') {
    `$proc = Start-Process -FilePath '$exe' -ArgumentList `$argList -WorkingDirectory '$outDir' -RedirectStandardOutput '$log' -RedirectStandardError '$root\build\run.err.log' -PassThru
} else {
    `$proc = Start-Process -FilePath '$exe' -WorkingDirectory '$outDir' -RedirectStandardOutput '$log' -RedirectStandardError '$root\build\run.err.log' -PassThru
}

Start-Sleep -Seconds $WaitSeconds

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class WinCap {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdcBlt, uint nFlags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }

    public static List<IntPtr> FindProcessWindows(int pid) {
        var list = new List<IntPtr>();
        EnumWindows((h, l) => {
            uint p;
            GetWindowThreadProcessId(h, out p);
            if ((int)p == pid && IsWindowVisible(h)) {
                RECT r;
                if (GetWindowRect(h, out r) && (r.Right - r.Left) > 100 && (r.Bottom - r.Top) > 100) {
                    list.Add(h);
                }
            }
            return true;
        }, IntPtr.Zero);
        return list;
    }
}
'@
[WinCap]::SetProcessDPIAware() | Out-Null

# Capture full desktop
`$bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
`$bmp = New-Object System.Drawing.Bitmap(`$bounds.Width, `$bounds.Height)
`$g = [System.Drawing.Graphics]::FromImage(`$bmp)
`$g.CopyFromScreen(`$bounds.Location, [System.Drawing.Point]::Empty, `$bounds.Size)
`$bmp.Save('$png', [System.Drawing.Imaging.ImageFormat]::Png)
`$g.Dispose()
`$bmp.Dispose()

# Capture each visible top-level LightTouchWindows HWND directly
`$wins = [WinCap]::FindProcessWindows(`$proc.Id)
`$idx = 0
`$winSummary = @()
foreach (`$h in `$wins) {
    `$r = New-Object WinCap+RECT
    [WinCap]::GetWindowRect(`$h, [ref]`$r) | Out-Null
    `$w = `$r.Right - `$r.Left
    `$ht = `$r.Bottom - `$r.Top
    `$sb = New-Object System.Text.StringBuilder 256
    [WinCap]::GetWindowText(`$h, `$sb, 256) | Out-Null
    `$wbmp = New-Object System.Drawing.Bitmap(`$w, `$ht)
    `$wg = [System.Drawing.Graphics]::FromImage(`$wbmp)
    `$hdc = `$wg.GetHdc()
    [WinCap]::PrintWindow(`$h, `$hdc, 2) | Out-Null
    `$wg.ReleaseHdc(`$hdc)
    `$wg.Dispose()
    `$wbmp.Save("$root\build\win_`$idx.png", [System.Drawing.Imaging.ImageFormat]::Png)
    `$wbmp.Dispose()
    `$winSummary += "win_`$idx=`$(`$sb.ToString())(`${w}x`${ht})"
    `$idx++
}

`$alive = -not `$proc.HasExited
`$code = if (`$alive) { 'running' } else { `$proc.ExitCode }
"ALIVE=`$alive PID=`$(`$proc.Id) EXIT=`$code SCREEN=`$(`$bounds.Width)x`$(`$bounds.Height) WINDOWS=`$(`$winSummary -join ' | ')" | Out-File -FilePath '$done' -Encoding utf8
"@

Set-Content -Path $runnerScript -Value $runnerCode -Encoding UTF8

Remove-Item $done -ErrorAction SilentlyContinue
Remove-Item $png -ErrorAction SilentlyContinue

Unregister-ScheduledTask -TaskName LightTouchWinDisplay -Confirm:$false -ErrorAction SilentlyContinue
$a = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$runnerScript`""
$s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$p = New-ScheduledTaskPrincipal -UserId "shg" -LogonType Interactive
Register-ScheduledTask -TaskName LightTouchWinDisplay -Action $a -Settings $s -Principal $p -Force | Out-Null
Start-ScheduledTask -TaskName LightTouchWinDisplay

$deadline = (Get-Date).AddSeconds($WaitSeconds + 15)
while ((Get-Date) -lt $deadline) {
    if (Test-Path $done) {
        Get-Content $done
        exit 0
    }
    Start-Sleep -Milliseconds 300
}
Write-Host "TIMEOUT waiting for Session 1 launch"
exit 1
