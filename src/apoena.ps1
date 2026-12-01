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
$trayIcon             = New-TrayIcon -AppState $AppState
$AppState.IsModalOpen = $true

# ---------------------------------------------------------------------------
# Startup sequence
# ---------------------------------------------------------------------------
if ($isSameDayRestart) {
    Write-SessionLog -AppState $AppState `
        -EventCategory 'System' -EventDetail 'Started' `
        -DurationSecs 0 -LogDurationSecs 0 `
        -Context (Get-ScheduleContext)

    $allTodayKrs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
    if ($allTodayKrs.Count -eq 0) {
        Show-KeyResultsForm -AppState $AppState -IsStartup
    }

    $resumed = Show-ResumedSessionForm -AppState $AppState
    $AppState.CurrentKrId     = $resumed.KeyResultID
    $AppState.CurrentGlobalId = $resumed.GlobalID
    $AppState.LastPlannedTask = $resumed.Planned

    Write-SessionLog -AppState $AppState `
        -EventCategory 'System' -EventDetail 'Resumed' `
        -DurationSecs 0 -Planned $resumed.Planned -Notes $resumed.Context `
        -LogDurationSecs $resumed.LogDuration -Context (Get-ScheduleContext) `
        -KeyResultId $resumed.KeyResultID -GlobalId $resumed.GlobalID `
        -IsDistraction ([string]::IsNullOrWhiteSpace($resumed.KeyResultID))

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

    $activeTodayKrs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false
    if ($activeTodayKrs.Count -eq 0) {
        Show-KeyResultsForm -AppState $AppState -IsStartup
    }

    $start = Show-StartSessionForm -AppState $AppState
    $AppState.CurrentKrId     = $start.KeyResultID
    $AppState.CurrentGlobalId = $start.GlobalID
    $AppState.LastPlannedTask = $start.Planned

    Write-SessionLog -AppState $AppState `
        -EventCategory 'System' -EventDetail 'Started' `
        -DurationSecs 0 -Planned $start.Planned -LogDurationSecs 0 `
        -Context (Get-ScheduleContext) `
        -KeyResultId $start.KeyResultID -GlobalId $start.GlobalID `
        -IsDistraction ([string]::IsNullOrWhiteSpace($start.KeyResultID))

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
$loopStart                  = [datetime]::Now
$AppState.LastBreak         = $loopStart
$AppState.FocusSessionStart = $loopStart
$AppState.LastActiveTime    = $loopStart
$AppState.ManualInterrupt   = $false
$AppState.IsModalOpen       = $false

while ($true) {
    [System.Windows.Forms.Application]::DoEvents()
    Update-TrayTooltip -TrayIcon $trayIcon -AppState $AppState

    # 1. Manual tray interruption (Pause / Log Break menu item)
    if ($AppState.ManualInterrupt) {
        $AppState.ManualInterrupt = $false
        $AppState.IsModalOpen     = $true
        $pauseStart               = [datetime]::Now
        $workedSecs               = [math]::Max(0, ($pauseStart - $AppState.FocusSessionStart).TotalSeconds)
        $blockElapsedSecs         = [math]::Max(0, ($pauseStart - $AppState.LastBreak).TotalSeconds)
        $remMins                  = [math]::Max(0, ($AppState.FocusSessionSecs - $blockElapsedSecs) / 60)

        Write-SessionLog -AppState $AppState `
            -EventCategory 'Focus Session' -EventDetail 'Partial (Manual Pause)' `
            -DurationSecs $workedSecs -Accomplished 'Interrupted' -Planned 'Manual Pause' `
            -Notes $AppState.LastPlannedTask -LogDurationSecs 0 -Context (Get-ScheduleContext) `
            -KeyResultId $AppState.CurrentKrId -GlobalId $AppState.CurrentGlobalId `
            -IsDistraction ([string]::IsNullOrWhiteSpace($AppState.CurrentKrId))

        Invoke-EnforcedBreak -DurationSecs $AppState.PauseMinSecs -Context 'Pause' -WaitForReturn

        $awaySecs = ([datetime]::Now - $pauseStart).TotalSeconds
        $rtn      = Show-ReturnForm -AppState $AppState -IdleMinutes ($awaySecs / 60) -IsQuickBreak $false -RemainingMinutes $remMins
        Write-SessionLog -AppState $AppState `
            -EventCategory 'Away' -EventDetail $rtn.Reason `
            -DurationSecs $awaySecs -Notes $rtn.Notes -LogDurationSecs $rtn.LogDuration `
            -Context (Get-ScheduleContext)
        Invoke-EndOfDay -Reason $rtn.Reason -AppState $AppState -TrayIcon $trayIcon

        $now                        = [datetime]::Now
        $AppState.LastBreak         = if ($rtn.ContinueBlock) { $now.AddSeconds(-$blockElapsedSecs) } else { $now }
        $AppState.FocusSessionStart = $now
        $AppState.LastActiveTime    = $now
        $AppState.ManualInterrupt   = $false
        $AppState.IsModalOpen       = $false
    }

    # 2. Smart idle detection (tracks wall-clock LastActiveTime across sleep)
    $hwIdleSecs = Get-IdleSeconds
    $idleSecs   = Get-EffectiveIdleSeconds -HardwareIdleSeconds $hwIdleSecs -AppState $AppState
    if (Test-IdleThresholdReached -IdleSeconds $idleSecs -AppState $AppState) {
        $AppState.IsModalOpen = $true
        $awayStart            = [datetime]::Now.AddSeconds(-$idleSecs)
        $crossedDay           = ($awayStart.Date -lt [datetime]::Today)
        $workedSecs           = [math]::Max(0, ($awayStart - $AppState.FocusSessionStart).TotalSeconds)
        $blockElapsedSecs     = [math]::Max(0, ($awayStart - $AppState.LastBreak).TotalSeconds)
        $remMins              = if ($crossedDay) { 0 } else { [math]::Max(0, ($AppState.FocusSessionSecs - $blockElapsedSecs) / 60) }
        $partialCustomStamp   = if ($crossedDay) { $awayStart.ToString('yyyy-MM-dd HH:mm:ss') } else { $null }

        Write-SessionLog -AppState $AppState `
            -EventCategory 'Focus Session' -EventDetail 'Partial (Idle Detected)' `
            -DurationSecs $workedSecs -Accomplished 'Auto-detected idle' -Planned $AppState.LastPlannedTask `
            -LogDurationSecs 0 -Context (Get-ScheduleContext -Now $awayStart) `
            -KeyResultId $AppState.CurrentKrId -GlobalId $AppState.CurrentGlobalId `
            -IsDistraction ([string]::IsNullOrWhiteSpace($AppState.CurrentKrId)) `
            -CustomTimestamp $partialCustomStamp

        Show-IdleDetectedForm -AwayStart $awayStart

        $actualAwaySecs = ([datetime]::Now - $awayStart).TotalSeconds
        $rtn            = Show-ReturnForm -AppState $AppState -IdleMinutes ($actualAwaySecs / 60) -IsQuickBreak $false -RemainingMinutes $remMins
        Write-SessionLog -AppState $AppState `
            -EventCategory 'Away' -EventDetail $rtn.Reason `
            -DurationSecs $actualAwaySecs -Notes $rtn.Notes -LogDurationSecs $rtn.LogDuration `
            -Context (Get-ScheduleContext)
        Invoke-EndOfDay -Reason $rtn.Reason -AppState $AppState -TrayIcon $trayIcon

        if ($crossedDay) {
            $activeTodayKrs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false
            if ($activeTodayKrs.Count -eq 0) {
                Show-KeyResultsForm -AppState $AppState -IsStartup
            }
            $newDayStart              = Show-StartSessionForm -AppState $AppState
            $AppState.CurrentKrId     = $newDayStart.KeyResultID
            $AppState.CurrentGlobalId = $newDayStart.GlobalID
            $AppState.LastPlannedTask = $newDayStart.Planned
            $rtn.ContinueBlock        = $false
        }

        $now                        = [datetime]::Now
        $AppState.LastBreak         = if ($rtn.ContinueBlock) { $now.AddSeconds(-$blockElapsedSecs) } else { $now }
        $AppState.FocusSessionStart = $now
        $AppState.LastActiveTime    = $now
        $AppState.ManualInterrupt   = $false
        $AppState.IsModalOpen       = $false
    }
    elseif ($hwIdleSecs -lt 5) {
        $AppState.LastActiveTime = [datetime]::Now.AddSeconds(-$hwIdleSecs)
    }

    # 3. Standard focus-session interval
    if (Test-FocusSessionDue -AppState $AppState) {
        $AppState.IsModalOpen = $true
        $workedSecs           = [math]::Max(0, ([datetime]::Now - $AppState.FocusSessionStart).TotalSeconds)
        $result               = Show-FocusSessionForm -AppState $AppState

        if ($result.Action -eq 'IdleTimeout') {
            $AppState.IsModalOpen = $false
            continue
        }

        Write-SessionLog -AppState $AppState `
            -EventCategory 'Focus Session' -EventDetail 'Complete' `
            -DurationSecs $workedSecs -Accomplished $result.Accomplished -Planned $result.Planned `
            -LogDurationSecs $result.LogDuration -Context (Get-ScheduleContext) `
            -KeyResultId $result.KeyResultID -GlobalId $result.GlobalID `
            -IsDistraction $result.IsDistraction

        if ($result.MarkDone -and $result.GlobalID) {
            $map = Get-AllKeyResultsMap -AppState $AppState
            $kr  = $map[[int]$result.GlobalID]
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
                -DurationSecs $awaySecs -Notes $rtn.Notes -LogDurationSecs $rtn.LogDuration `
                -Context (Get-ScheduleContext)
            Invoke-EndOfDay -Reason $rtn.Reason -AppState $AppState -TrayIcon $trayIcon
        }
        elseif ($result.Action -eq 'EyeRest') {
            $restDurStr = Get-FormattedDuration $AppState.BreakDurationSecs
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
                        "You moved! Restart the $restDurStr break (Yes), or take a physical break instead (No)?",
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
                    [System.Media.SystemSounds]::Asterisk.Play()
                    $restDoneAt = [datetime]::Now
                    $endTime    = $restDoneAt.ToString('HH:mm:ss')
                    [System.Windows.Forms.MessageBox]::Show(
                        "Rest complete at $endTime! Click OK to resume.",
                        'Break Over',
                        [System.Windows.Forms.MessageBoxButtons]::OK,
                        [System.Windows.Forms.MessageBoxIcon]::Information
                    ) | Out-Null
                    Write-SessionLog -AppState $AppState `
                        -EventCategory 'Eye Rest' -EventDetail 'Complete' `
                        -DurationSecs $AppState.BreakDurationSecs -LogDurationSecs 0 `
                        -Context (Get-ScheduleContext -Now $restDoneAt)

                    $postRestAwaySecs = ([datetime]::Now - $restDoneAt).TotalSeconds
                    if ($postRestAwaySecs -ge $AppState.IdleThresholdSecs) {
                        $rtn = Show-ReturnForm -AppState $AppState -IdleMinutes ($postRestAwaySecs / 60) -IsQuickBreak $false -RemainingMinutes 0
                        Write-SessionLog -AppState $AppState `
                            -EventCategory 'Away' -EventDetail $rtn.Reason `
                            -DurationSecs $postRestAwaySecs -Notes $rtn.Notes -LogDurationSecs $rtn.LogDuration `
                            -Context (Get-ScheduleContext)
                        Invoke-EndOfDay -Reason $rtn.Reason -AppState $AppState -TrayIcon $trayIcon
                    }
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

        $now                        = [datetime]::Now
        $AppState.LastBreak         = $now
        $AppState.FocusSessionStart = $now
        $AppState.LastActiveTime    = $now
        $AppState.ManualInterrupt   = $false
        $AppState.IsModalOpen       = $false
    }

    Start-Sleep -Milliseconds 1000
}
