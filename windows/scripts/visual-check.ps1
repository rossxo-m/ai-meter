param(
  [Parameter(Mandatory = $true)][string]$OutDir,
  [ValidateSet("compact", "standard", "expanded")][string[]]$Densities = @("compact", "standard", "expanded"),
  [string]$Exe = "$env:USERPROFILE\AIMeter\ai-meter.exe"
)
# Native screenshots of a running build that supports --panel-cached, on its unlocked desktop.
# Density is temporary, and opening the panel does not ask the app to refresh providers. Keep PNGs private.
$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$log = Join-Path $OutDir "visual-check.log"
$done = Join-Path $OutDir "done.txt"
$cancel = Join-Path $OutDir "cancel.txt"

function Log([string]$Message) {
  Add-Content -LiteralPath $log -Value $Message -Encoding UTF8
}

function Add-NativeCapture {
  Add-Type -AssemblyName System.Drawing
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class MeterWindows {
  public delegate bool EnumCallback(IntPtr h, IntPtr data);
  [DllImport("user32")] static extern bool EnumWindows(EnumCallback cb, IntPtr data);
  [DllImport("user32")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32")] static extern bool IsIconic(IntPtr h);
  [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32")] static extern bool GetWindowRect(IntPtr h, out Frame r);
  [DllImport("user32")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32")] static extern IntPtr WindowFromPoint(Point p);
  [DllImport("user32")] static extern IntPtr GetAncestor(IntPtr h, uint flags);
  [DllImport("user32")] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
  [DllImport("user32")] static extern bool CloseDesktop(IntPtr h);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern bool GetUserObjectInformationW(IntPtr h, int index, StringBuilder s, int size, out int length);
  [DllImport("user32")] public static extern uint GetDpiForWindow(IntPtr h);
  [DllImport("user32")] public static extern bool SetProcessDpiAwarenessContext(IntPtr context);
  [DllImport("dwmapi")] static extern int DwmGetWindowAttribute(IntPtr h, uint attribute, out int value, int size);
  [DllImport("dwmapi")] public static extern int DwmFlush();
  [StructLayout(LayoutKind.Sequential)] public struct Frame { public int Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential)] struct Point { public int X, Y; }

  public static bool HasInteractiveDesktop() {
    var desk = OpenInputDesktop(0, false, 1); // DESKTOP_READOBJECTS
    if (desk == IntPtr.Zero) return false;
    try {
      var name = new StringBuilder(64);
      int length;
      return GetUserObjectInformationW(desk, 2, name, name.Capacity * 2, out length) &&
        String.Equals(name.ToString(), "Default", StringComparison.OrdinalIgnoreCase);
    } finally { CloseDesktop(desk); }
  }

  public static IntPtr[] FindPanels(uint want) {
    var panels = new List<IntPtr>();
    EnumWindows((h, data) => {
      uint pid; GetWindowThreadProcessId(h, out pid);
      if (pid != want) return true;
      var title = new StringBuilder(64);
      GetWindowTextW(h, title, title.Capacity);
      if (title.ToString() == "AI Meter Panel") panels.Add(h);
      return true;
    }, IntPtr.Zero);
    return panels.ToArray();
  }

  public static string ClassName(IntPtr h) {
    var name = new StringBuilder(128);
    GetClassNameW(h, name, name.Capacity);
    return name.ToString();
  }

  public static bool IsShown(IntPtr h) {
    int cloaked;
    return IsWindowVisible(h) && !IsIconic(h) &&
      DwmGetWindowAttribute(h, 14, out cloaked, 4) == 0 && cloaked == 0;
  }

  public static bool IsFocused(IntPtr h) { return GetForegroundWindow() == h; }

  public static Frame Bounds(IntPtr h) {
    Frame rect;
    if (!GetWindowRect(h, out rect)) throw new InvalidOperationException("Cannot read panel bounds.");
    return rect;
  }

  public static bool OwnsInterior(IntPtr h, Frame rect) {
    // Ignore rounded corners; sample inside the visible frame to reject covered panels.
    for (int x = 1; x <= 3; x++) {
      for (int y = 1; y <= 3; y++) {
        var p = new Point { X = rect.Left + x * (rect.Right - rect.Left) / 4,
                            Y = rect.Top + y * (rect.Bottom - rect.Top) / 4 };
        if (GetAncestor(WindowFromPoint(p), 2) != h) return false; // GA_ROOT
      }
    }
    return true;
  }
}
"@
  [MeterWindows]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null # Per-monitor aware v2
}

function Send-PanelCommand([string[]]$Options) {
  if ($meter.HasExited) { throw "The running AI Meter process exited during capture." }
  $child = Start-Process -FilePath $Exe -ArgumentList (@("--panel-cached") + $Options) -PassThru
  try {
    if (-not $child.WaitForExit(5000)) {
      $child.Kill()
      throw "The panel control command timed out."
    }
    if ($child.ExitCode -ne 0) { throw "The panel control command exited with code $($child.ExitCode)." }
  } finally { $child.Dispose() }
}

function Wait-PanelClosed {
  $clock = [Diagnostics.Stopwatch]::StartNew()
  do {
    if (-not [MeterWindows]::IsShown($panel)) { return }
    Start-Sleep -Milliseconds 100
  } while ($clock.ElapsedMilliseconds -lt 4000)
  throw "The AI Meter panel did not close."
}

function Get-ReadyFrame([string]$Density) {
  if (-not [MeterWindows]::IsShown($panel) -or -not [MeterWindows]::IsFocused($panel)) { return }
  $r = [MeterWindows]::Bounds($panel)
  $screen = [Windows.Forms.Screen]::FromHandle($panel)
  $width = $r.Right - $r.Left
  $height = $r.Bottom - $r.Top
  $dpi = [MeterWindows]::GetDpiForWindow($panel)
  if ($dpi -eq 0 -or $width -le 0 -or $height -le 0) { return }
  $scale = $dpi / 96.0
  $ratio = @{ compact = 0.45; standard = 0.70; expanded = 0.95 }[$Density]
  $workWidth = [Math]::Round($screen.WorkingArea.Width / $scale)
  $maxWidth = [Math]::Min($workWidth - 16, [Math]::Max(360, [Math]::Floor($workWidth * $ratio))) * $scale
  if ($Density -eq "compact") {
    # Compact fits its content up to its density cap; the other densities fill their frame.
    if ($width -gt $maxWidth + 2 -or $width -lt [Math]::Min(360 * $scale, $maxWidth) - 2) { return }
  } elseif ([Math]::Abs($width - $maxWidth) -gt 2) { return }
  if (-not $screen.Bounds.Contains($r.Left, $r.Top) -or
      -not $screen.Bounds.Contains($r.Right - 1, $r.Bottom - 1) -or
      -not [MeterWindows]::OwnsInterior($panel, $r)) { return }
  return $r
}

function Wait-ReadyFrame([string]$Density) {
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $stable = 0
  $previous = ""
  do {
    if (Test-Path -LiteralPath $cancel) { throw "Visual check cancelled." }
    $frame = Get-ReadyFrame $Density
    if ($null -ne $frame) {
      $key = "$($frame.Left),$($frame.Top),$($frame.Right),$($frame.Bottom)"
      $stable = if ($key -eq $previous) { $stable + 1 } else { 1 }
      if ($stable -ge 4) { return $frame }
      $previous = $key
    } else {
      $stable = 0
    }
    Start-Sleep -Milliseconds 200
  } while ($clock.ElapsedMilliseconds -lt 10000)
  $shown = [MeterWindows]::IsShown($panel)
  $focused = [MeterWindows]::IsFocused($panel)
  $r = [MeterWindows]::Bounds($panel)
  Log "$Density did not settle: visible=$shown focused=$focused size=$($r.Right - $r.Left)x$($r.Bottom - $r.Top)"
}

function Save-Panel([string]$Density, $Frame) {
  $width = $Frame.Right - $Frame.Left
  $height = $Frame.Bottom - $Frame.Top
  $bitmap = New-Object System.Drawing.Bitmap $width, $height
  $graphics = [Drawing.Graphics]::FromImage($bitmap)
  try {
    if ([MeterWindows]::DwmFlush() -ne 0) { throw "The desktop compositor could not flush." }
    $graphics.CopyFromScreen($Frame.Left, $Frame.Top, 0, 0, (New-Object Drawing.Size $width, $height))
    $after = Get-ReadyFrame $Density
    if ($null -eq $after -or -not $Frame.Equals($after)) { throw "The panel moved or lost focus during capture." }
    $bitmap.Save((Join-Path $OutDir "$Density.png"), [Drawing.Imaging.ImageFormat]::Png)
    Log "$Density captured ${width}x$height (focused, unobscured at sampled points)"
  } finally {
    $graphics.Dispose()
    $bitmap.Dispose()
  }
}

$mutex = $null
$locked = $false
$changed = $false
$status = "failed"
try {
  Add-NativeCapture
  if (-not [MeterWindows]::HasInteractiveDesktop()) { throw "The task needs an unlocked Windows desktop." }
  $Exe = (Resolve-Path -LiteralPath $Exe).ProviderPath
  $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
  $name = [IO.Path]::GetFileNameWithoutExtension($Exe)
  $meters = @(Get-Process -Name $name -ErrorAction SilentlyContinue |
    Where-Object { $_.SessionId -eq $session -and $_.Path -eq $Exe })
  if ($meters.Count -ne 1) { throw "Expected one running process for the selected AI Meter executable in session $session." }
  $meter = $meters[0]
  $panels = @([MeterWindows]::FindPanels($meter.Id))
  if ($panels.Count -ne 1) { throw "Expected one named AI Meter Panel in that process. Update to a build with cached panel controls." }
  $panel = $panels[0]
  Log "Panel found in PID $($meter.Id), session $session, class $([MeterWindows]::ClassName($panel))."
  $mutex = New-Object Threading.Mutex $false, "Local\AIMeter.VisualCheck.$($meter.Id)"
  try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
  if (-not $locked) { throw "A visual check is already running for this process." }
  if ([MeterWindows]::IsShown($panel)) { throw "Close the existing AI Meter panel before the visual check." }
  foreach ($density in $Densities) {
    $frame = $null
    for ($try = 1; $try -le 2 -and $null -eq $frame; $try++) {
      if (Test-Path -LiteralPath $cancel) { throw "Visual check cancelled." }
      $changed = $true
      Send-PanelCommand @("--density", $density)
      $frame = Wait-ReadyFrame $density
      if ($null -eq $frame) {
        Send-PanelCommand @("--close-panel")
        Wait-PanelClosed
      }
    }
    if ($null -eq $frame) { throw "Could not open and focus the $density panel." }
    Save-Panel $density $frame
    Send-PanelCommand @("--close-panel")
    Wait-PanelClosed
    Log "$density closed"
  }
  $status = "ok"
} catch {
  Log $_.Exception.Message
} finally {
  if ($changed) {
    try {
      Send-PanelCommand @("--close-panel")
      Wait-PanelClosed
      Log "Panel closed and temporary density released."
    } catch {
      $status = "failed"
      Log "Restoration failed: $($_.Exception.Message)"
    }
  }
  if ($locked) { $mutex.ReleaseMutex() }
  if ($null -ne $mutex) { $mutex.Dispose() }
  $pending = "$done.tmp"
  Set-Content -LiteralPath $pending -Value $status -Encoding ASCII
  Move-Item -LiteralPath $pending -Destination $done -Force
}
if ($status -ne "ok") { exit 1 }
