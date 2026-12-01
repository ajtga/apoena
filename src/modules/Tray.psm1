#Requires -Version 5.1
# Tray.psm1 — System tray icon lifecycle and context menu.
# Responsibility: Create the NotifyIcon and ContextMenuStrip, keep the tooltip
#                 updated with the remaining focus-session time and current KR,
#                 and dispose them cleanly on exit.
# Dependencies  : Persistence.psm1 (Get-AllKeyResultsMap),
#                 ScheduleRules.psm1 (Get-FormattedDuration).

function New-TrayIcon {
    <#
    .SYNOPSIS
        Creates the system tray NotifyIcon and its right-click context menu.
        Returns the NotifyIcon object. The caller is responsible for keeping
        a reference so it is not garbage-collected.
    .PARAMETER AppState
        The application state hashtable. Menu-item click handlers write back
        to AppState (e.g. ManualInterrupt) or invoke Forms functions.
    .OUTPUTS
        [System.Windows.Forms.NotifyIcon]
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $components  = New-Object System.ComponentModel.Container
    $contextMenu = New-Object System.Windows.Forms.ContextMenuStrip($components)

    $itemKrs = $contextMenu.Items.Add('Manage Key Results...')
    $itemKrs.Add_Click({
        Show-KeyResultsForm -AppState $AppState
        $AppState.LastActiveTime = [datetime]::Now
    })

    $itemPause = $contextMenu.Items.Add('Pause / Log Break')
    $itemPause.Add_Click({ $AppState.ManualInterrupt = $true })

    $itemExit = $contextMenu.Items.Add('Exit')
    $itemExit.Add_Click({
        Write-SessionLog -AppState $AppState `
            -EventCategory 'System' -EventDetail 'Exit' `
            -DurationSecs 0 -Notes 'Manual tray exit' -LogDurationSecs 0 `
            -Context (Get-ScheduleContext)
        $trayIcon.Visible = $false
        $trayIcon.Dispose()
        [System.Environment]::Exit(0)
    })

    $trayIcon                  = New-Object System.Windows.Forms.NotifyIcon($components)
    $trayIcon.Icon             = [System.Drawing.SystemIcons]::Information
    $trayIcon.ContextMenuStrip = $contextMenu
    $trayIcon.Text             = 'Apoena'
    $trayIcon.Visible          = $true

    return $trayIcon
}

function Update-TrayTooltip {
    <#
    .SYNOPSIS
        Refreshes the tray icon tooltip with the remaining focus-session
        countdown and the current Key Result description.
        WinForms limits NotifyIcon.Text to 63 characters; text is truncated.
    .PARAMETER TrayIcon
        The NotifyIcon returned by New-TrayIcon.
    .PARAMETER AppState
        The application state hashtable (reads LastBreak, FocusSessionSecs,
        CurrentKrId, CurrentGlobalId).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Windows.Forms.NotifyIcon]$TrayIcon,

        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $elapsedSecs   = ([datetime]::Now - $AppState.LastBreak).TotalSeconds
    $remainingSecs = [math]::Max(0, $AppState.FocusSessionSecs - $elapsedSecs)
    $ts            = [TimeSpan]::FromSeconds($remainingSecs)
    $timeStr       = if ($ts.TotalHours -ge 1) { $ts.ToString('hh\:mm\:ss') } else { $ts.ToString('mm\:ss') }

    $krInfo = ''
    if ($AppState.CurrentKrId) {
        $map = Get-AllKeyResultsMap -AppState $AppState
        $kr  = $map[$AppState.CurrentGlobalId]
        if ($kr) { $krInfo = "`nFocus: [$($AppState.CurrentKrId)] $($kr.Description)" }
    }
    else {
        $krInfo = "`nFocus: Unplanned / Distraction"
    }

    $tooltipText = "Apoena - $timeStr remaining$krInfo"
    if ($tooltipText.Length -gt 63) {
        $tooltipText = $tooltipText.Substring(0, 60) + '...'
    }

    $TrayIcon.Text = $tooltipText
}

function Remove-TrayIcon {
    <#
    .SYNOPSIS
        Hides and disposes the tray icon and its associated context menu.
    .PARAMETER TrayIcon
        The NotifyIcon to dispose.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Windows.Forms.NotifyIcon]$TrayIcon
    )

    $TrayIcon.Visible = $false
    $TrayIcon.Dispose()
}

Export-ModuleMember -Function New-TrayIcon, Update-TrayTooltip, Remove-TrayIcon
