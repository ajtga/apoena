#Requires -Version 5.1
<#
.SYNOPSIS
    Headless smoke tests for Apoena core modules (Config, ScheduleRules, Persistence).
.DESCRIPTION
    Pure PowerShell 5.1 test script with zero external dependencies.
    Runs against an isolated temporary directory so real logs are never touched.
#>

$ErrorActionPreference = 'Stop'

$repoRoot   = Split-Path -Parent $PSScriptRoot
$modulesDir = Join-Path $repoRoot 'src\modules'

Import-Module (Join-Path $modulesDir 'Config.psm1')        -Force
Import-Module (Join-Path $modulesDir 'ScheduleRules.psm1') -Force
Import-Module (Join-Path $modulesDir 'Persistence.psm1')   -Force

$script:passed = 0
$script:failed = 0

function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message
    )
    if ($Condition) {
        $script:passed++
    }
    else {
        $script:failed++
        Write-Host "FAIL: $Message" -ForegroundColor Red
    }
}

function Assert-Equal {
    param(
        $Actual,
        $Expected,
        [string]$Message
    )
    if ($Actual -eq $Expected) {
        $script:passed++
    }
    else {
        $script:failed++
        Write-Host "FAIL: $Message (Expected: '$Expected', Actual: '$Actual')" -ForegroundColor Red
    }
}

$tempDir         = Join-Path ([System.IO.Path]::GetTempPath()) ("apoena-test-" + [guid]::NewGuid().ToString('N'))
$originalCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture

try {
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    # -----------------------------------------------------------------------
    # 1. Config.psm1
    # -----------------------------------------------------------------------
    $missingConfig = Get-ApoenaConfig -ScriptDir $tempDir
    Assert-Equal $missingConfig.Count 0 'Get-ApoenaConfig returns empty hashtable when config.psd1 is absent'

    $defaultState = New-AppState -Config @{} -ScriptDir $tempDir
    Assert-Equal $defaultState.FocusSessionSecs  1200 'Default FocusSessionSecs is 1200'
    Assert-Equal $defaultState.BreakDurationSecs 20   'Default BreakDurationSecs is 20'
    Assert-Equal $defaultState.IdleThresholdSecs       900  'Default IdleThresholdSecs is 900'
    Assert-Equal $defaultState.IdleResumeThresholdSecs 600  'Default IdleResumeThresholdSecs is 600'
    Assert-True  ($defaultState.LastActiveTime -is [datetime]) 'Default LastActiveTime is a datetime'
    Assert-Equal $defaultState.LogFile    (Join-Path $tempDir 'apoena-log.csv')     'LogFile targets tempDir'
    Assert-Equal $defaultState.KrsLogFile (Join-Path $tempDir 'apoena-krs-log.csv') 'KrsLogFile targets tempDir'

    $overrideState = New-AppState -Config @{
        FocusSessionMinutes        = 0.5
        BreakDurationSeconds       = 10
        QuickBreakMinMinutes       = 0
        PauseMinMinutes            = 0
        IdleThresholdMinutes       = 5
        IdleResumeThresholdMinutes = 0
    } -ScriptDir $tempDir
    Assert-Equal $overrideState.FocusSessionSecs        30  'Override FocusSessionMinutes=0.5 -> 30s'
    Assert-Equal $overrideState.BreakDurationSecs       10  'Override BreakDurationSeconds=10 -> 10s'
    Assert-Equal $overrideState.QuickBreakMinSecs       0   'Override QuickBreakMinMinutes=0 -> 0s (not 300s fallback)'
    Assert-Equal $overrideState.PauseMinSecs            0   'Override PauseMinMinutes=0 -> 0s (not 300s fallback)'
    Assert-Equal $overrideState.IdleThresholdSecs       300 'Override IdleThresholdMinutes=5 -> 300s'
    Assert-Equal $overrideState.IdleResumeThresholdSecs 0   'Override IdleResumeThresholdMinutes=0 -> 0s'
    Assert-Equal $overrideState.IsModalOpen             $false 'Default IsModalOpen is false'
    Assert-Equal $overrideState.HasLoggedStart          $false 'Default HasLoggedStart is false'

    $exampleConfig = Import-PowerShellDataFile (Join-Path $repoRoot 'src\config.example.psd1')
    Assert-Equal $exampleConfig.QuickBreakMinMinutes 5 'config.example.psd1 documents QuickBreakMinMinutes'
    Assert-Equal $exampleConfig.PauseMinMinutes      5 'config.example.psd1 documents PauseMinMinutes'

    # -----------------------------------------------------------------------
    # 2. ScheduleRules.psm1
    # -----------------------------------------------------------------------
    $validContexts = @('Core Hours', 'Lunch Time', 'Overtime', 'Early Arrival', 'Weekend')
    $ctx = Get-ScheduleContext
    Assert-True ($validContexts -contains $ctx) "Get-ScheduleContext returns valid label ('$ctx')"
    Assert-Equal (Get-ScheduleContext -Now ([datetime]::new(2026, 12, 1, 7, 30, 0)))  'Early Arrival' 'Tue 07:30 is Early Arrival'
    Assert-Equal (Get-ScheduleContext -Now ([datetime]::new(2026, 12, 1, 10, 0, 0)))  'Core Hours'    'Tue 10:00 is Core Hours'
    Assert-Equal (Get-ScheduleContext -Now ([datetime]::new(2026, 12, 1, 12, 30, 0))) 'Lunch Time'    'Tue 12:30 is Lunch Time'
    Assert-Equal (Get-ScheduleContext -Now ([datetime]::new(2026, 12, 1, 18, 5, 0)))  'Overtime'      'Tue 18:05 is Overtime'
    Assert-Equal (Get-ScheduleContext -Now ([datetime]::new(2026, 12, 4, 17, 5, 0)))  'Overtime'      'Fri 17:05 is Overtime'
    Assert-Equal (Get-ScheduleContext -Now ([datetime]::new(2026, 12, 5, 11, 0, 0)))  'Weekend'       'Sat 11:00 is Weekend'

    Assert-Equal (Get-FormattedDuration 1)    '1 second'   'Get-FormattedDuration singular second'
    Assert-Equal (Get-FormattedDuration 20)   '20 seconds' 'Get-FormattedDuration plural seconds'
    Assert-Equal (Get-FormattedDuration 60)   '1 minute'   'Get-FormattedDuration singular minute'
    Assert-Equal (Get-FormattedDuration 1200) '20 minutes' 'Get-FormattedDuration plural minutes'

    $overrideState.LastBreak = [datetime]::Now
    Assert-Equal (Test-FocusSessionDue -AppState $overrideState) $false 'Test-FocusSessionDue false right after reset'
    $overrideState.LastBreak = [datetime]::Now.AddSeconds(-31)
    Assert-Equal (Test-FocusSessionDue -AppState $overrideState) $true  'Test-FocusSessionDue true after threshold'

    Assert-Equal (Test-IdleThresholdReached -IdleSeconds 299 -AppState $overrideState) $false 'Test-IdleThresholdReached false below threshold'
    Assert-Equal (Test-IdleThresholdReached -IdleSeconds 300 -AppState $overrideState) $true  'Test-IdleThresholdReached true at threshold'

    $fixedNow = [datetime]::new(2026, 11, 30, 13, 20, 0)
    $overrideState.LastActiveTime = $fixedNow.AddSeconds(-120)
    $effectiveAwake = Get-EffectiveIdleSeconds -HardwareIdleSeconds 120 -AppState $overrideState -Now $fixedNow
    Assert-Equal ([math]::Round($effectiveAwake)) 120 'Get-EffectiveIdleSeconds matches hardware idle when awake'
    Assert-Equal (Test-IdleThresholdReached -IdleSeconds $effectiveAwake -AppState $overrideState) $false 'Awake 120s idle stays below 300s threshold'

    # Simulate 80 minutes away where TickCount paused after 2 minutes due to sleep
    $overrideState.LastActiveTime = $fixedNow.AddMinutes(-80)
    $effectiveSlept = Get-EffectiveIdleSeconds -HardwareIdleSeconds 120 -AppState $overrideState -Now $fixedNow
    Assert-Equal ([math]::Round($effectiveSlept)) 4800 'Get-EffectiveIdleSeconds preserves wall-clock sleep time (80 min = 4800s)'
    Assert-Equal (Test-IdleThresholdReached -IdleSeconds $effectiveSlept -AppState $overrideState) $true 'Slept 80m idle exceeds 300s threshold'

    # Focus-block resume smart defaults
    Assert-Equal (Test-ShouldContinueFocusBlock -AwaySeconds 300  -Reason 'Other'        -RemainingSeconds 840 -AppState $defaultState) $true  'Short away defaults to continuing focus block'
    Assert-Equal (Test-ShouldContinueFocusBlock -AwaySeconds 1500 -Reason 'Other'        -RemainingSeconds 840 -AppState $defaultState) $false 'Long Other away defaults to resetting focus block'
    Assert-Equal (Test-ShouldContinueFocusBlock -AwaySeconds 1500 -Reason 'Offline Work' -RemainingSeconds 840 -AppState $defaultState) $true  'Offline Work defaults to continuing focus block'
    Assert-Equal (Test-ShouldContinueFocusBlock -AwaySeconds 300  -Reason 'Rest'         -RemainingSeconds 840 -AppState $defaultState) $false 'Rest defaults to resetting focus block'
    Assert-Equal (Test-ShouldContinueFocusBlock -AwaySeconds 300  -Reason 'Offline Work' -RemainingSeconds 30  -AppState $defaultState) $false 'Under 1 min remaining does not offer continue'

    # -----------------------------------------------------------------------
    # 3. Persistence.psm1 — Log initialization, RFC 4180 quoting & InvariantCulture
    # -----------------------------------------------------------------------
    $isSameDay = Initialize-LogFiles -AppState $defaultState
    Assert-Equal $isSameDay $false 'Fresh Initialize-LogFiles returns $false'
    Assert-True (Test-Path $defaultState.LogFile)    'Initialize-LogFiles creates apoena-log.csv'
    Assert-True (Test-Path $defaultState.KrsLogFile) 'Initialize-LogFiles creates apoena-krs-log.csv'

    [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::new('pt-BR')
    Write-SessionLog -AppState $defaultState `
        -EventCategory 'Focus Session' -EventDetail 'Complete' `
        -DurationSecs 6.123 `
        -Accomplished 'Fixed bug, refactored "parser", done' `
        -Planned 'Review PR #42, merge' `
        -Notes 'Quoted "note", with comma' `
        -LogDurationSecs 1.5 `
        -Context 'Core Hours' `
        -KeyResultId 'KR-1' `
        -GlobalId '1' `
        -IsDistraction $true
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $originalCulture

    $logLines = Get-Content $defaultState.LogFile
    Assert-Equal $logLines.Count 2 'Session log has header plus 1 data row'

    $headerCols = ($logLines[0] -split ',')
    Assert-Equal $headerCols.Count 15 'Session log header has 15 columns'

    $rowObj = ($logLines[1] | ConvertFrom-Csv -Header $headerCols)
    Assert-Equal $rowObj.PSObject.Properties.Name.Count 15 'Parsed session row has 15 columns'
    Assert-Equal $rowObj.DurationSeconds     '6.123' 'DurationSeconds uses InvariantCulture dot'
    Assert-Equal $rowObj.LoggingDurationSecs '1.5'   'LoggingDurationSecs uses InvariantCulture dot'
    Assert-Equal $rowObj.Accomplished        'Fixed bug, refactored "parser", done' 'Accomplished preserves commas and quotes'
    Assert-Equal $rowObj.Planned             'Review PR #42, merge'               'Planned preserves commas'
    Assert-Equal $rowObj.Notes               'Quoted "note", with comma'            'Notes preserves commas and quotes'
    Assert-Equal $rowObj.KeyResultID         'KR-1'  'KeyResultID recorded'
    Assert-Equal $rowObj.GlobalID            '1'     'GlobalID recorded'
    Assert-Equal $rowObj.IsDistraction       'True'  'IsDistraction recorded'

    # -----------------------------------------------------------------------
    # 4. Persistence.psm1 — Same-day restart detection
    # -----------------------------------------------------------------------
    Write-SessionLog -AppState $defaultState `
        -EventCategory 'System' -EventDetail 'Exit' `
        -DurationSecs 0 -Notes 'Clean exit' -LogDurationSecs 0 -Context 'Core Hours'

    $restartState = New-AppState -Config @{} -ScriptDir $tempDir
    $detectedSameDay = Initialize-LogFiles -AppState $restartState
    Assert-Equal $detectedSameDay           $true 'Initialize-LogFiles detects same-day restart'
    Assert-Equal $restartState.SessionIndex 2     'Same-day restart restores SessionIndex'
    Assert-Equal $restartState.DaySequence  2     'Same-day restart restores DaySequence'

    # -----------------------------------------------------------------------
    # 5. Persistence.psm1 — KR CRUD
    # -----------------------------------------------------------------------
    $kr1 = Add-KeyResult -AppState $defaultState -Category 'Dev' -Description 'Write smoke tests'
    $kr2 = Add-KeyResult -AppState $defaultState -Category 'KPI' -Description 'Update checklist'
    Assert-Equal $kr1 'KR-1' 'First KR assigned KR-1'
    Assert-Equal $kr2 'KR-2' 'Second KR assigned KR-2'

    $todayActive = Get-TodayKeyResults -AppState $defaultState
    Assert-Equal $todayActive.Count 2 'Get-TodayKeyResults returns 2 active KRs'

    $map = Get-AllKeyResultsMap -AppState $defaultState
    Assert-Equal $map.Count          2                  'Get-AllKeyResultsMap contains 2 entries'
    Assert-Equal $map[1].Description 'Write smoke tests' 'GlobalID 1 maps to first KR'

    $kr1Update = Add-KeyResult -AppState $defaultState -Category 'Dev' -Description 'Write smoke tests' -GlobalId 1 -Status 'Done'
    Assert-Equal $kr1Update 'KR-1' 'Updating KR status reuses today KR-1 ID'

    $activeAfterDone = Get-TodayKeyResults -AppState $defaultState
    $allToday        = Get-TodayKeyResults -AppState $defaultState -IncludeCompleted $true
    $mapAfterDone    = Get-AllKeyResultsMap -AppState $defaultState
    Assert-Equal $activeAfterDone.Count 1      'Active KRs excludes completed KR'
    Assert-Equal $allToday.Count        2      'IncludeCompleted returns both KRs'
    Assert-Equal $mapAfterDone[1].Status 'Done' 'Get-AllKeyResultsMap reflects Done status'

    $kr2Remove = Add-KeyResult -AppState $defaultState -Category 'KPI' -Description 'Update checklist' -GlobalId 2 -Status 'Inactive'
    Assert-Equal $kr2Remove 'KR-2' 'Deactivating KR reuses today KR-2 ID'
    $activeAfterRemove = Get-TodayKeyResults -AppState $defaultState
    $allAfterRemove    = Get-TodayKeyResults -AppState $defaultState -IncludeCompleted $true
    Assert-Equal $activeAfterRemove.Count 0 'Active KRs excludes Inactive KR'
    Assert-Equal $allAfterRemove.Count    1 'IncludeCompleted excludes Inactive KR (keeps only Done KR-1)'

    $kr2Reactivate = Add-KeyResult -AppState $defaultState -Category 'KPI' -Description 'Update checklist' -GlobalId 2 -Status 'Active'
    Assert-Equal $kr2Reactivate 'KR-2' 'Re-activating KR reuses today KR-2 ID'
    $activeAfterReactivate = Get-TodayKeyResults -AppState $defaultState
    Assert-Equal $activeAfterReactivate.Count 1 'Re-activated KR appears in active KRs again'

    # Closing a previous day's KR without activating it today preserves its original Date and avoids polluting today's list
    $yesterdayStr = [datetime]::Today.AddDays(-1).ToString('yyyy-MM-dd')
    "$yesterdayStr 09:00:00,$yesterdayStr,KR-7,`"Dev`",`"Yesterday task`",`"Active`",99" | Out-File $defaultState.KrsLogFile -Append -Encoding UTF8
    $closedPrevId = Add-KeyResult -AppState $defaultState -Category 'Dev' -Description 'Yesterday task' -GlobalId 99 -Status 'Done'
    Assert-Equal $closedPrevId 'KR-7' 'Closing prior-day KR preserves its original KeyResultID'
    $mapAfterPrevDone = Get-AllKeyResultsMap -AppState $defaultState
    Assert-Equal $mapAfterPrevDone[99].Status 'Done'        'Prior-day KR GlobalID 99 marked Done in map'
    Assert-Equal $mapAfterPrevDone[99].Date   $yesterdayStr 'Prior-day KR preserves yesterday Date'
    $todayAfterPrevDone = Get-TodayKeyResults -AppState $defaultState -IncludeCompleted $true
    Assert-Equal ($todayAfterPrevDone | Where-Object { $_.GlobalID -eq 99 }).Count 0 'Prior-day KR closed during planning does not pollute today list'

    # -----------------------------------------------------------------------
    # 6. Persistence.psm1 — Edge cases (commas in EventDetail, multiline notes, End of Day)
    # -----------------------------------------------------------------------
    $edgeDir = Join-Path $tempDir 'edge'
    New-Item -ItemType Directory -Path $edgeDir -Force | Out-Null
    $edgeState = New-AppState -Config @{} -ScriptDir $edgeDir

    # Header-only log file should return $false without crashing
    Assert-Equal (Initialize-LogFiles -AppState $edgeState) $false 'First Initialize-LogFiles returns false'
    Assert-Equal (Initialize-LogFiles -AppState $edgeState) $false 'Header-only log file returns false on re-init'

    Write-SessionLog -AppState $edgeState -EventCategory 'System' -EventDetail 'Started' -Planned "Line 1`r`nLine 2" -Context 'Core Hours'
    Assert-Equal $edgeState.HasLoggedStart $true 'HasLoggedStart set to true on System/Started'

    # EventDetail with comma + multiline Notes + Away/End of Day clean exit
    Write-SessionLog -AppState $edgeState -EventCategory 'Away' -EventDetail 'Doctor, Dentist' -Notes "First line`nSecond line" -Context 'Core Hours'
    $commaRestart = New-AppState -Config @{} -ScriptDir $edgeDir
    $isSameAfterComma = Initialize-LogFiles -AppState $commaRestart
    Assert-Equal $isSameAfterComma          $true 'Same-day detected when EventDetail contains comma'
    Assert-Equal $commaRestart.SessionIndex 3     'SessionIndex restored + Unexpected Exit appended cleanly when EventDetail had comma'

    # Away / End of Day treated as clean exit (no Unexpected Exit appended)
    Write-SessionLog -AppState $commaRestart -EventCategory 'Away' -EventDetail 'End of Day' -Notes 'Done for today' -Context 'Overtime'
    $eodRestart = New-AppState -Config @{} -ScriptDir $edgeDir
    Initialize-LogFiles -AppState $eodRestart | Out-Null
    Assert-Equal $eodRestart.SessionIndex 4 'Away/End of Day does not append Unexpected Exit'

    # -----------------------------------------------------------------------
    # 7. AST Syntax Check & Forms.psm1 KR Resolver ([Done] prefix & cross-midnight)
    # -----------------------------------------------------------------------
    $sourceFiles = @(
        (Join-Path $repoRoot 'src\apoena.ps1'),
        (Join-Path $modulesDir 'Win32.psm1'),
        (Join-Path $modulesDir 'Config.psm1'),
        (Join-Path $modulesDir 'ScheduleRules.psm1'),
        (Join-Path $modulesDir 'Persistence.psm1'),
        (Join-Path $modulesDir 'Forms.psm1'),
        (Join-Path $modulesDir 'Tray.psm1')
    )
    foreach ($file in $sourceFiles) {
        $tokens = $null
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors) | Out-Null
        Assert-Equal $errors.Count 0 "Zero PowerShell 5.1 parse errors in $(Split-Path -Leaf $file)"
    }

    Import-Module (Join-Path $modulesDir 'Win32.psm1') -Force
    Import-Module (Join-Path $modulesDir 'Forms.psm1') -Force
    Import-Module (Join-Path $modulesDir 'Tray.psm1')  -Force
    Import-Win32Types

    $formsMod = Get-Module Forms
    $resDone  = & $formsMod { param($s) Resolve-SelectedKr -SelectedText '[Done] [KR-1] Write smoke tests' -AppState $s } $defaultState
    Assert-Equal $resDone.KeyResultID 'KR-1' 'Resolve-SelectedKr extracts KR-1 even with [Done] prefix'
    Assert-Equal $resDone.GlobalID    1      'Resolve-SelectedKr resolves GlobalID 1 for [Done] [KR-1]'

    $resNone = & $formsMod { param($s) Resolve-SelectedKr -SelectedText '[None] Unplanned / Distraction' -AppState $s } $defaultState
    Assert-Equal $resNone.KeyResultID '' 'Resolve-SelectedKr returns empty ID for Unplanned'
    Assert-Equal $resNone.GlobalID    '' 'Resolve-SelectedKr returns empty GlobalID for Unplanned'

    # Cross-midnight fallback when active session KR belongs to yesterday
    $defaultState.CurrentKrId     = 'KR-7'
    $defaultState.CurrentGlobalId = 99
    $resMidnight = & $formsMod { param($s) Resolve-SelectedKr -SelectedText '[KR-7] Yesterday task' -AppState $s } $defaultState
    Assert-Equal $resMidnight.KeyResultID 'KR-7' 'Resolve-SelectedKr preserves cross-midnight KR-7'
    Assert-Equal $resMidnight.GlobalID    99     'Resolve-SelectedKr preserves cross-midnight GlobalID 99'
}
finally {
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $originalCulture
    if (Test-Path $tempDir) {
        Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "`nSmoke Tests Complete: $($script:passed) passed, $($script:failed) failed."
if ($script:failed -gt 0) {
    exit 1
}
exit 0
