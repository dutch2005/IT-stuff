<#
.SYNOPSIS
  Presses NumLock twice every N minutes to keep the session active
.DESCRIPTION
  Uses user32 SendInput to simulate a real NumLock key press, which doesn't require an active/focused window.
.PARAMETER Minutes
  Interval in minutes between jogs (default 10)
.PARAMETER BlinkMs
  Milliseconds between the two key taps (default 150)
#>

param(
    [int]$Minutes = 10,
    [int]$BlinkMs = 150
)

# Add P/Invoke for SendInput (no window/focus required)
Add-Type -Language CSharp -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class Keyboard {
    [StructLayout(LayoutKind.Sequential)]
    struct INPUT {
        public uint type;
        public InputUnion U;
    }

    [StructLayout(LayoutKind.Explicit)]
    struct InputUnion {
        [FieldOffset(0)] public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct KEYBDINPUT {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [DllImport("user32.dll", SetLastError=true)]
    static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    const uint INPUT_KEYBOARD = 1;
    const uint KEYEVENTF_KEYUP = 0x0002;

    public static void Tap(ushort vk) {
        INPUT[] inputs = new INPUT[2];

        inputs[0].type = INPUT_KEYBOARD;
        inputs[0].U.ki.wVk = vk;
        inputs[0].U.ki.wScan = 0;
        inputs[0].U.ki.dwFlags = 0;            // key down
        inputs[0].U.ki.time = 0;
        inputs[0].U.ki.dwExtraInfo = IntPtr.Zero;

        inputs[1].type = INPUT_KEYBOARD;
        inputs[1].U.ki.wVk = vk;
        inputs[1].U.ki.wScan = 0;
        inputs[1].U.ki.dwFlags = KEYEVENTF_KEYUP;  // key up
        inputs[1].U.ki.time = 0;
        inputs[1].U.ki.dwExtraInfo = IntPtr.Zero;

        uint sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(INPUT)));
        if (sent != inputs.Length)
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    }
}
"@

$vkNumLock = 0x90  # VK_NUMLOCK

Write-Host "NumLock jogger started. Interval: $Minutes minute(s). Press Ctrl+C to stop."
while ($true) {
    try {
        # Tap NumLock once (toggle), short pause, then tap again to restore original state
        [Keyboard]::Tap($vkNumLock)
        Start-Sleep -Milliseconds $BlinkMs
        [Keyboard]::Tap($vkNumLock)
    }
    catch {
        Write-Warning "SendInput failed: $($_.Exception.Message)"
    }

    Start-Sleep -Seconds ($Minutes * 60)
}

# powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Path\To\NumLockJoggler.ps1" -Minutes 10