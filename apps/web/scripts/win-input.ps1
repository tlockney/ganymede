# Real OS input for the Windows keyboard-layout check (#1390): switches the
# input layout of a window and sends scan-code key strokes with SendInput.
# Only for .github/workflows/web-windows-keyboard-layouts.yml; see CONTRIBUTING.md.
#
#   win-input.ps1 -Action focus  -Title "<window title part>"
#   win-input.ps1 -Action layout -Title "<part>" -Klid 00000419
#   win-input.ps1 -Action keys   -Title "<part>" -Keys "lctrl+lalt+s"
#
# (The messages go to stderr with [Console]::Error, not Write-Error: with
# $ErrorActionPreference = 'Stop' that would throw before the exit code.)
# Exit codes: 0 done, 2 window not found, 3 could not get foreground focus,
# 4 layout did not switch.
param(
  [Parameter(Mandatory = $true)][ValidateSet('focus', 'layout', 'keys')][string]$Action,
  [Parameter(Mandatory = $true)][string]$Title,
  [string]$Klid,
  [string]$Keys,
  [int]$HoldMs = 80
)
$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class Win {
  [StructLayout(LayoutKind.Sequential)]
  struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Sequential)]
  struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
  // The union is as large as MOUSEINPUT, which makes INPUT 40 bytes on x64.
  [StructLayout(LayoutKind.Explicit)]
  struct InputUnion { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
  [StructLayout(LayoutKind.Sequential)]
  struct INPUT { public uint type; public InputUnion u; }

  delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc proc, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int max);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hWnd, StringBuilder text, int max);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] static extern bool AttachThreadInput(uint from, uint to, bool attach);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr LoadKeyboardLayout(string klid, uint flags);
  [DllImport("user32.dll")] static extern IntPtr GetKeyboardLayout(uint threadId);
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint n, INPUT[] inputs, int size);
  [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();

  const uint KEYEVENTF_EXTENDEDKEY = 0x1, KEYEVENTF_KEYUP = 0x2, KEYEVENTF_SCANCODE = 0x8;
  const uint WM_INPUTLANGCHANGEREQUEST = 0x0050;
  const int SW_RESTORE = 9;

  /// <summary>The visible Chrome top-level window whose title contains `part`.</summary>
  public static IntPtr FindChrome(string part) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      var cls = new StringBuilder(256); GetClassName(h, cls, 256);
      if (cls.ToString() != "Chrome_WidgetWin_1") return true;
      var t = new StringBuilder(1024); GetWindowText(h, t, 1024);
      if (t.ToString().IndexOf(part, StringComparison.Ordinal) >= 0) { found = h; return false; }
      return true;
    }, IntPtr.Zero);
    return found;
  }

  /// <summary>Brings `h` to the foreground. Windows only allows that to the
  /// foreground thread's input queue, so attach to it for the call.</summary>
  public static bool Focus(IntPtr h) {
    for (int i = 0; i < 5; i++) {
      ShowWindow(h, SW_RESTORE);
      uint pid;
      uint fgThread = GetWindowThreadProcessId(GetForegroundWindow(), out pid);
      uint me = GetCurrentThreadId();
      bool attached = fgThread != 0 && fgThread != me && AttachThreadInput(me, fgThread, true);
      SetForegroundWindow(h);
      if (attached) AttachThreadInput(me, fgThread, false);
      System.Threading.Thread.Sleep(200);
      if (GetForegroundWindow() == h) return true;
    }
    return false;
  }

  /// <summary>Language id (low word of the HKL) active on `h`'s UI thread.</summary>
  public static int LayoutOf(IntPtr h) {
    uint pid;
    uint thread = GetWindowThreadProcessId(h, out pid);
    return (int)((long)GetKeyboardLayout(thread) & 0xFFFF);
  }

  /// <summary>Loads layout `klid` and asks `h` to switch to it. ActivateKeyboardLayout
  /// would change only this process's thread, so the request is a message.</summary>
  public static void RequestLayout(IntPtr h, string klid) {
    IntPtr hkl = LoadKeyboardLayout(klid, 0);
    if (hkl == IntPtr.Zero) throw new Exception("LoadKeyboardLayout(" + klid + ") failed");
    PostMessage(h, WM_INPUTLANGCHANGEREQUEST, IntPtr.Zero, hkl);
  }

  /// <summary>One scan-code key event; `ext` sets the E0 prefix (right Alt, right Ctrl).</summary>
  public static void Key(ushort scan, bool ext, bool up) {
    uint flags = KEYEVENTF_SCANCODE | (ext ? KEYEVENTF_EXTENDEDKEY : 0) | (up ? KEYEVENTF_KEYUP : 0);
    var input = new INPUT { type = 1 };
    input.u.ki = new KEYBDINPUT { wVk = 0, wScan = scan, dwFlags = flags, time = 0, dwExtraInfo = IntPtr.Zero };
    uint sent = SendInput(1, new[] { input }, Marshal.SizeOf(typeof(INPUT)));
    if (sent != 1) throw new Exception("SendInput sent " + sent + " of 1, error " + Marshal.GetLastWin32Error());
  }
}
'@

# Set-1 scan codes. The right Alt (AltGr on many layouts) and right Ctrl are
# extended keys: scan code 0x38 / 0x1D with the E0 prefix.
$scan = @{
  'lctrl' = @(0x1D, $false); 'rctrl' = @(0x1D, $true)
  'lalt'  = @(0x38, $false); 'ralt'  = @(0x38, $true)
  'lshift' = @(0x2A, $false)
  's' = @(0x1F, $false); '0' = @(0x0B, $false)
}

$hwnd = [Win]::FindChrome($Title)
if ($hwnd -eq [IntPtr]::Zero) { [Console]::Error.WriteLine("No Chrome window with a title containing '$Title'"); exit 2 }

if (-not [Win]::Focus($hwnd)) { [Console]::Error.WriteLine('Could not bring Chrome to the foreground'); exit 3 }

switch ($Action) {
  'focus' { }
  'layout' {
    $want = [Convert]::ToInt32($Klid.Substring($Klid.Length - 4), 16)
    [Win]::RequestLayout($hwnd, $Klid)
    $deadline = (Get-Date).AddSeconds(5)
    while ([Win]::LayoutOf($hwnd) -ne $want -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
    $got = [Win]::LayoutOf($hwnd)
    if ($got -ne $want) { [Console]::Error.WriteLine(('Layout is 0x{0:X4}, wanted 0x{1:X4}' -f $got, $want)); exit 4 }
  }
  'keys' {
    $names = $Keys.ToLowerInvariant().Split('+')
    foreach ($n in $names) { if (-not $scan.ContainsKey($n)) { throw "Unknown key '$n'" } }
    # Focus was set above, in this call; the strokes go to whoever has it.
    foreach ($n in $names) { [Win]::Key([uint16]$scan[$n][0], [bool]$scan[$n][1], $false); Start-Sleep -Milliseconds 20 }
    Start-Sleep -Milliseconds $HoldMs
    [array]::Reverse($names)
    foreach ($n in $names) { [Win]::Key([uint16]$scan[$n][0], [bool]$scan[$n][1], $true); Start-Sleep -Milliseconds 20 }
  }
}
