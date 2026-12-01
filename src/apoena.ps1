#Requires -Version 5.1
# apoena.ps1 — Apoena entry point and main application loop.
# https://github.com/<YOUR_USER>/apoena
#
# This file is intentionally thin: it imports modules, bootstraps application
# state, runs the startup sequence, and orchestrates the main loop.
# All implementation details live in src/modules/*.psm1.

$scriptDir  = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$modulesDir = Join-Path $scriptDir 'modules'

Import-Module (Join-Path $modulesDir 'Win32.psm1')         -Force
Import-Module (Join-Path $modulesDir 'Config.psm1')        -Force
Import-Module (Join-Path $modulesDir 'ScheduleRules.psm1') -Force
Import-Module (Join-Path $modulesDir 'Persistence.psm1')   -Force
Import-Module (Join-Path $modulesDir 'Forms.psm1')         -Force
Import-Module (Join-Path $modulesDir 'Tray.psm1')          -Force

Import-Win32Types

# ---------------------------------------------------------------------------
# Single-instance guard
# ---------------------------------------------------------------------------
$createdNew   = $false
$global:mutex = New-Object System.Threading.Mutex($true, 'Global\ApoenaMutex', [ref]$createdNew)
if (-not $createdNew) {
    [System.Windows.Forms.MessageBox]::Show(
        'Apoena is already running in the system tray.',
        'Apoena',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
    [System.Environment]::Exit(0)
}

# ---------------------------------------------------------------------------
# Bootstrap
# ---------------------------------------------------------------------------
$config             = Get-ApoenaConfig -ScriptDir $scriptDir
$AppState           = New-AppState -Config $config -ScriptDir $scriptDir
$AppState.Mutex     = $global:mutex

$isSameDayRestart   = Initialize-LogFiles -AppState $AppState

# ---------------------------------------------------------------------------
# System tray
# ---------------------------------------------------------------------------
$trayIcon = New-TrayIcon -AppState $AppState

Write-SessionLog -AppState $AppState `
    -EventCategory 'System' -EventDetail 'Started' `
    -DurationSecs 0 -LogDurationSecs 0 `
    -Context (Get-ScheduleContext)

# ---------------------------------------------------------------------------
# Startup sequence
# ---------------------------------------------------------------------------
if ($isSameDayRestart) {
    $resumed = Show-ResumedSessionForm -AppState $AppState
    $AppState.CurrentKrId     = $resumed.KeyResultID
    $AppState.CurrentGlobalId = $resumed.GlobalID
    $AppState.LastPlannedTask = $resumed.Planned

    Write-SessionLog -AppState $AppState `
        -EventCategory 'System' -EventDetail 'Resumed' `
        -DurationSecs 0 -Notes $resumed.Context -LogDurationSecs $resumed.LogDuration `
        -Context (Get-ScheduleContext) -KeyResultId $resumed.KeyResultID -GlobalId $resumed.GlobalID

    $focusTimeStr = Get-FormattedDuration $AppState.FocusSessionSecs
    [System.Windows.Forms.MessageBox]::Show(
        "Your next focus session has started! It will last for $focusTimeStr.",
        'Focus Session Started',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
}
else {
    [System.Windows.Forms.MessageBox]::Show(
        "Welcome to Apoena! Have a great day at work.`n`nI'll monitor your routine and remind you to take breaks.",
        'Apoena Started',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null

    $todayKrs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
    if ($todayKrs.Count -eq 0) {
        Show-KeyResultsForm -AppState $AppState -IsStartup
        $todayKrs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
        if ($todayKrs.Count -eq 0) {
            Write-SessionLog -AppState $AppState `
                -EventCategory 'System' -EventDetail 'Exit' `
                -DurationSecs 0 -Notes 'Closed planning form on startup without key results' `
                -LogDurationSecs 0 -Context (Get-ScheduleContext)
            Remove-TrayIcon -TrayIcon $trayIcon
            [System.Environment]::Exit(0)
        }
    }

    $start = Show-StartSessionForm -AppState $AppState
    $AppState.CurrentKrId     = $start.KeyResultID
    $AppState.CurrentGlobalId = $start.GlobalID
    $AppState.LastPlannedTask = $start.Planned

    $focusTimeStr = Get-FormattedDuration $AppState.FocusSessionSecs
    [System.Windows.Forms.MessageBox]::Show(
        "Your first focus session has started! It will last for $focusTimeStr.",
        'Focus Session Started',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
}

# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------
$AppState.LastActiveTime = [datetime]::Now

while ($true) {
    [System.Windows.Forms.Application]::DoEvents()
    Update-TrayTooltip -TrayIcon $trayIcon -AppState $AppState

    # 1. Manual tray interruption (Pause / Log Break menu item)
    if ($AppState.ManualInterrupt) {
        $pauseStart       = [datetime]::Now
        $workedSecs       = ($pauseStart - $AppState.FocusSessionStart).TotalSeconds
        $blockElapsedSecs = [math]::Max(0, ($pauseStart - $AppState.LastBreak).TotalSeconds)
        $remMins          = [math]::Max(0, ($AppState.FocusSessionSecs - $blockElapsedSecs) / 60)

        Write-SessionLog -AppState $AppState `
            -EventCategory 'Focus Session' -EventDetail 'Partial (Manual Pause)' `
            -DurationSecs $workedSecs -Accomplished 'Interrupted' -Planned 'Manual Pause' `
            -LogDurationSecs 0 -Context (Get-ScheduleContext) `
            -KeyResultId $AppState.CurrentKrId -GlobalId $AppState.CurrentGlobalId

        Invoke-EnforcedBreak -DurationSecs $AppState.PauseMinSecs -Context 'Pause' -WaitForReturn

        $awaySecs = ([datetime]::Now - $pauseStart).TotalSeconds
        $rtn      = Show-ReturnForm -AppState $AppState -IdleMinutes ($awaySecs / 60) -IsQuickBreak $false -RemainingMinutes $remMins
        Write-SessionLog -AppState $AppState `
            -EventCategory 'Away' -EventDetail $rtn.Reason `
            -DurationSecs $awaySecs -LogDurationSecs $rtn.LogDuration `
            -Context (Get-ScheduleContext)
        Invoke-EndOfDay -Reason $rtn.Reason -TrayIcon $trayIcon

        $AppState.LastBreak         = if ($rtn.ContinueBlock) { [datetime]::Now.AddSeconds(-$blockElapsedSecs) } else { [datetime]::Now }
        $AppState.FocusSessionStart = [datetime]::Now
        $AppState.LastActiveTime    = [datetime]::Now
        $AppState.ManualInterrupt   = $false
    }

    # 2. Smart idle detection (tracks wall-clock LastActiveTime across sleep)
    $hwIdleSecs = Get-IdleSeconds
    $idleSecs   = Get-EffectiveIdleSeconds -HardwareIdleSeconds $hwIdleSecs -AppState $AppState
    if (Test-IdleThresholdReached -IdleSeconds $idleSecs -AppState $AppState) {
        $awayStart        = [datetime]::Now.AddSeconds(-$idleSecs)
        $workedSecs       = [math]::Max(0, ($awayStart - $AppState.FocusSessionStart).TotalSeconds)
        $blockElapsedSecs = [math]::Max(0, ($awayStart - $AppState.LastBreak).TotalSeconds)
        $remMins          = [math]::Max(0, ($AppState.FocusSessionSecs - $blockElapsedSecs) / 60)

        Write-SessionLog -AppState $AppState `
            -EventCategory 'Focus Session' -EventDetail 'Partial (Idle Detected)' `
            -DurationSecs $workedSecs -Accomplished 'Auto-detected idle' `
            -LogDurationSecs 0 -Context (Get-ScheduleContext) `
            -KeyResultId $AppState.CurrentKrId -GlobalId $AppState.CurrentGlobalId

        Show-IdleDetectedForm -AwayStart $awayStart

        $actualAwaySecs = ([datetime]::Now - $awayStart).TotalSeconds
        $rtn            = Show-ReturnForm -AppState $AppState -IdleMinutes ($actualAwaySecs / 60) -IsQuickBreak $false -RemainingMinutes $remMins
        Write-SessionLog -AppState $AppState `
            -EventCategory 'Away' -EventDetail $rtn.Reason `
            -DurationSecs $actualAwaySecs -LogDurationSecs $rtn.LogDuration `
            -Context (Get-ScheduleContext)
        Invoke-EndOfDay -Reason $rtn.Reason -TrayIcon $trayIcon

        $AppState.LastBreak         = if ($rtn.ContinueBlock) { [datetime]::Now.AddSeconds(-$blockElapsedSecs) } else { [datetime]::Now }
        $AppState.FocusSessionStart = [datetime]::Now
        $AppState.LastActiveTime    = [datetime]::Now
    }
    elseif ($hwIdleSecs -lt 5) {
        $AppState.LastActiveTime = [datetime]::Now.AddSeconds(-$hwIdleSecs)
    }

    # 3. Standard focus-session interval
    if (Test-FocusSessionDue -AppState $AppState) {
        $workedSecs = ([datetime]::Now - $AppState.FocusSessionStart).TotalSeconds
        $result     = Show-FocusSessionForm -AppState $AppState

        Write-SessionLog -AppState $AppState `
            -EventCategory 'Focus Session' -EventDetail 'Complete' `
            -DurationSecs $workedSecs -Accomplished $result.Accomplished -Planned $result.Planned `
            -LogDurationSecs $result.LogDuration -Context (Get-ScheduleContext) `
            -KeyResultId $result.KeyResultID -GlobalId $result.GlobalID `
            -IsDistraction $result.IsDistraction

        if ($result.MarkDone -and $result.GlobalID) {
            $map = Get-AllKeyResultsMap -AppState $AppState
            $kr  = $map[$result.GlobalID]
            if ($kr) {
                Add-KeyResult -AppState $AppState `
                    -Category $kr.Category -Description $kr.Description `
                    -GlobalId $result.GlobalID -Status 'Done' | Out-Null
            }
        }

        $AppState.CurrentKrId     = $result.NextKeyResultID
        $AppState.CurrentGlobalId = $result.NextGlobalID
        $AppState.LastPlannedTask = $result.Planned

        if ($result.Action -eq 'Pause') {
            $pauseStart = [datetime]::Now
            Invoke-EnforcedBreak -DurationSecs $AppState.PauseMinSecs -Context 'Pause' -WaitForReturn

            $awaySecs = ([datetime]::Now - $pauseStart).TotalSeconds
            $rtn      = Show-ReturnForm -AppState $AppState -IdleMinutes ($awaySecs / 60) -IsQuickBreak $false
            Write-SessionLog -AppState $AppState `
                -EventCategory 'Away' -EventDetail $rtn.Reason `
                -DurationSecs $awaySecs -LogDurationSecs $rtn.LogDuration `
                -Context (Get-ScheduleContext)
            Invoke-EndOfDay -Reason $rtn.Reason -TrayIcon $trayIcon
        }
        elseif ($result.Action -eq 'EyeRest') {
            [System.Windows.Forms.MessageBox]::Show(
                'Look 20 feet away! Click OK, then DO NOT touch the mouse or keyboard.',
                'Eye Rest',
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Warning
            ) | Out-Null
            Start-Sleep -Seconds 2

            $restCompleted = $false

            while (-not $restCompleted) {
                $interrupted = $false
                for ($i = 0; $i -lt $AppState.BreakDurationSecs; $i++) {
                    Start-Sleep -Seconds 1
                    [System.Windows.Forms.Application]::DoEvents()
                    if ((Get-IdleSeconds) -lt 1) {
                        $interrupted = $true
                        break
                    }
                }

                if ($interrupted) {
                    $retry = [System.Windows.Forms.MessageBox]::Show(
                        'You moved! Restart the 20-second break (Yes), or take a physical break instead (No)?',
                        'Warning',
                        [System.Windows.Forms.MessageBoxButtons]::YesNo,
                        [System.Windows.Forms.MessageBoxIcon]::Warning
                    )
                    if ($retry -eq [System.Windows.Forms.DialogResult]::No) {
                        $qbResult   = Show-QuickBreakForm -AppState $AppState
                        $breakStart = [datetime]::Now
                        Invoke-EnforcedBreak -DurationSecs $AppState.QuickBreakMinSecs -Context 'Break' -WaitForReturn
                        $awaySecs   = ([datetime]::Now - $breakStart).TotalSeconds
                        $rtn        = Show-ReturnForm -AppState $AppState -IdleMinutes ($awaySecs / 60) -IsQuickBreak $true -BreakType $qbResult.Type
                        Write-SessionLog -AppState $AppState `
                            -EventCategory 'Quick Break' -EventDetail $qbResult.Type `
                            -DurationSecs $awaySecs -LogDurationSecs ($rtn.LogDuration + $qbResult.LogDuration) `
                            -Notes $rtn.Notes -Context (Get-ScheduleContext)
                        $restCompleted = $true
                    }
                    else {
                        Start-Sleep -Seconds 2
                    }
                }
                else {
                    $endTime = [datetime]::Now.ToString('HH:mm:ss')
                    [System.Windows.Forms.MessageBox]::Show(
                        "Rest complete at $endTime! Click OK to resume.",
                        'Break Over',
                        [System.Windows.Forms.MessageBoxButtons]::OK,
                        [System.Windows.Forms.MessageBoxIcon]::Information
                    ) | Out-Null
                    Write-SessionLog -AppState $AppState `
                        -EventCategory 'Eye Rest' -EventDetail 'Complete' `
                        -DurationSecs $AppState.BreakDurationSecs -LogDurationSecs 0 `
                        -Context (Get-ScheduleContext)
                    $restCompleted = $true
                }
            }
        }
        else {
            # QuickBreak
            $qbResult   = Show-QuickBreakForm -AppState $AppState
            $breakStart = [datetime]::Now
            Invoke-EnforcedBreak -DurationSecs $AppState.QuickBreakMinSecs -Context 'Break' -WaitForReturn
            $awaySecs   = ([datetime]::Now - $breakStart).TotalSeconds
            $rtn        = Show-ReturnForm -AppState $AppState -IdleMinutes ($awaySecs / 60) -IsQuickBreak $true -BreakType $qbResult.Type
            Write-SessionLog -AppState $AppState `
                -EventCategory 'Quick Break' -EventDetail $qbResult.Type `
                -DurationSecs $awaySecs -LogDurationSecs ($rtn.LogDuration + $qbResult.LogDuration) `
                -Notes $rtn.Notes -Context (Get-ScheduleContext)
        }

        $AppState.LastBreak         = [datetime]::Now
        $AppState.FocusSessionStart = [datetime]::Now
        $AppState.LastActiveTime    = [datetime]::Now
    }

    Start-Sleep -Milliseconds 1000
}
