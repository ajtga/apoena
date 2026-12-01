#Requires -Version 5.1
# ScheduleRules.psm1 — Time-based schedule context and session rule predicates.
# Responsibility: Determine the current work-schedule context, format durations,
#                 and evaluate whether a focus session or idle threshold is due.
# Dependencies  : None (pure functions; no WinForms, no file I/O).

function Get-ScheduleContext {
    <#
    .SYNOPSIS
        Returns the current work-schedule context label based on the time of day.
    .PARAMETER Now
        Reference timestamp (defaults to [datetime]::Now; injectable for backdating/tests).
    .OUTPUTS
        One of: "Core Hours", "Lunch Time", "Overtime", "Early Arrival", "Weekend"
    #>
    param(
        [datetime]$Now = [datetime]::Now
    )

    $day  = $Now.DayOfWeek
    $time = $Now.TimeOfDay

    if ($day -eq 'Saturday' -or $day -eq 'Sunday') { return 'Weekend' }

    $start      = [TimeSpan]::FromHours(8)
    $lunchStart = [TimeSpan]::FromHours(12)
    $lunchEnd   = [TimeSpan]::FromHours(13)
    $end        = if ($day -eq 'Friday') { [TimeSpan]::FromHours(17) } else { [TimeSpan]::FromHours(18) }

    if ($time -lt $start)                                  { return 'Early Arrival' }
    if ($time -ge $lunchStart -and $time -lt $lunchEnd)   { return 'Lunch Time'    }
    if ($time -ge $end)                                    { return 'Overtime'      }
    return 'Core Hours'
}

function Get-FormattedDuration {
    <#
    .SYNOPSIS
        Converts a duration in seconds to a human-readable string.
    .PARAMETER Seconds
        Duration in seconds (integer or decimal).
    .OUTPUTS
        A string such as "5 minutes" or "20 seconds".
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Seconds
    )

    if ($Seconds -ge 60) {
        $mins   = [math]::Round($Seconds / 60)
        $suffix = if ($mins -ne 1) { 's' } else { '' }
        return "$mins minute$suffix"
    }
    else {
        $secs   = [math]::Round($Seconds)
        $suffix = if ($secs -ne 1) { 's' } else { '' }
        return "$secs second$suffix"
    }
}

function Test-FocusSessionDue {
    <#
    .SYNOPSIS
        Returns $true when the elapsed time since the last break meets or exceeds
        the configured focus session duration.
    .PARAMETER AppState
        The application state hashtable (reads LastBreak, FocusSessionSecs).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $elapsed = ([datetime]::Now - $AppState.LastBreak).TotalSeconds
    return ($elapsed -ge $AppState.FocusSessionSecs)
}

function Get-EffectiveIdleSeconds {
    <#
    .SYNOPSIS
        Returns the effective idle duration in seconds by taking the greater of
        the hardware input idle time and the wall-clock elapsed time since
        LastActiveTime. Preserves away time across system sleep/hibernate.
    .PARAMETER HardwareIdleSeconds
        Current idle time in seconds from Get-IdleSeconds.
    .PARAMETER AppState
        The application state hashtable (reads LastActiveTime).
    .PARAMETER Now
        Reference timestamp (defaults to [datetime]::Now; injectable for tests).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [double]$HardwareIdleSeconds,

        [Parameter(Mandatory = $true)]
        [hashtable]$AppState,

        [datetime]$Now = [datetime]::Now
    )

    $wallIdleSeconds = [math]::Max(0.0, ($Now - $AppState.LastActiveTime).TotalSeconds)
    return [math]::Max($HardwareIdleSeconds, $wallIdleSeconds)
}

function Test-IdleThresholdReached {
    <#
    .SYNOPSIS
        Returns $true when the supplied idle duration meets or exceeds the
        configured idle threshold.
    .PARAMETER IdleSeconds
        Current idle time in seconds (from Get-IdleSeconds in Win32.psm1).
    .PARAMETER AppState
        The application state hashtable (reads IdleThresholdSecs).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [double]$IdleSeconds,

        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    return ($IdleSeconds -ge $AppState.IdleThresholdSecs)
}

function Test-ShouldContinueFocusBlock {
    <#
    .SYNOPSIS
        Determines the smart default for whether an interrupted focus block
        should resume its remaining time rather than reset to a full block.
    .PARAMETER AwaySeconds
        Duration of the away/idle period in seconds.
    .PARAMETER Reason
        Selected away reason string (e.g. "Offline Work", "Rest", "Lunch").
    .PARAMETER RemainingSeconds
        Seconds remaining in the focus block when the interruption began.
    .PARAMETER AppState
        The application state hashtable (reads IdleResumeThresholdSecs).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [double]$AwaySeconds,

        [string]$Reason = '',

        [Parameter(Mandatory = $true)]
        [double]$RemainingSeconds,

        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    if ($RemainingSeconds -lt 60) { return $false }

    $restReasons = @('Rest', 'Lunch', 'Coffee', 'End of Day')
    if ($restReasons -contains $Reason) { return $false }

    $workReasons = @('Offline Work', 'Meeting', 'Call')
    if ($workReasons -contains $Reason) { return $true }

    return ($AwaySeconds -le $AppState.IdleResumeThresholdSecs)
}

Export-ModuleMember -Function Get-ScheduleContext, Get-FormattedDuration, Test-FocusSessionDue, Get-EffectiveIdleSeconds, Test-IdleThresholdReached, Test-ShouldContinueFocusBlock
