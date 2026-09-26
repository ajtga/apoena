#Requires -Version 5.1
# Win32.psm1 — Native Windows API type definitions and thin wrappers.
# Responsibility: Load .NET assemblies, define the Win32 C# type via Add-Type,
#                 and expose simple PowerShell wrappers over raw P/Invoke calls.
# Dependencies  : None.

function Import-Win32Types {
    <#
    .SYNOPSIS
        Loads System.Windows.Forms, System.Drawing, and the inline Win32 C# type.
        Safe to call multiple times — guarded against re-registration.
    #>
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    if (-not ([System.Management.Automation.PSTypeName]'Win32').Type) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class Win32 {
    [DllImport("user32.dll")]
    public static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    public struct LASTINPUTINFO {
        public uint cbSize;
        public uint dwTime;
    }

    [DllImport("user32.dll")]
    public static extern bool LockWorkStation();

    [DllImport("user32.dll")]
    public static extern bool FlashWindowEx(ref FLASHWINFO pwfi);
    [StructLayout(LayoutKind.Sequential)]
    public struct FLASHWINFO {
        public uint  cbSize;
        public IntPtr hwnd;
        public uint  dwFlags;
        public uint  uCount;
        public uint  dwTimeout;
    }
    public const uint FLASHW_ALL   = 3;   // caption + taskbar button
    public const uint FLASHW_TIMER = 4;   // flash continuously for uCount times
}
"@
    }
}

function Get-IdleSeconds {
    <#
    .SYNOPSIS
        Returns the number of seconds since the last user input event (mouse/keyboard).
    #>
    $lii = New-Object Win32+LASTINPUTINFO
    $lii.cbSize = [System.Runtime.InteropServices.Marshal]::SizeOf($lii)
    if ([Win32]::GetLastInputInfo([ref]$lii)) {
        return ([Environment]::TickCount - $lii.dwTime) / 1000
    }
    return 0
}

function Invoke-LockWorkStation {
    <#
    .SYNOPSIS
        Locks the current Windows session.
    #>
    [Win32]::LockWorkStation() | Out-Null
}

function Invoke-FlashWindow {
    <#
    .SYNOPSIS
        Flashes the taskbar button and caption of the given form.
    .PARAMETER FormHandle
        The IntPtr window handle of the WinForms form to flash.
    .PARAMETER FlashCount
        Number of times to flash. Defaults to 5.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [IntPtr]$FormHandle,

        [int]$FlashCount = 5
    )

    $fwi = New-Object Win32+FLASHWINFO
    $fwi.cbSize    = [System.Runtime.InteropServices.Marshal]::SizeOf($fwi)
    $fwi.hwnd      = $FormHandle
    $fwi.dwFlags   = [Win32]::FLASHW_ALL -bor [Win32]::FLASHW_TIMER
    $fwi.uCount    = [uint32]$FlashCount
    $fwi.dwTimeout = 0
    [Win32]::FlashWindowEx([ref]$fwi) | Out-Null
}

Export-ModuleMember -Function Import-Win32Types, Get-IdleSeconds, Invoke-LockWorkStation, Invoke-FlashWindow
