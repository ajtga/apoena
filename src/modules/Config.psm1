#Requires -Version 5.1
# Config.psm1 — Configuration loading and application state factory.
# Responsibility: Read config.psd1 and produce the $AppState hashtable that
#                 serves as the single source of truth for runtime state.
# Dependencies  : None.

function Get-ApoenaConfig {
    <#
    .SYNOPSIS
        Loads config.psd1 from the script directory if it exists.
        Returns an empty hashtable when the file is absent (defaults apply).
    .PARAMETER ScriptDir
        The directory that contains apoena.ps1 (and optionally config.psd1).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptDir
    )

    $configPath = Join-Path $ScriptDir 'config.psd1'
    if (Test-Path $configPath) {
        return Import-PowerShellDataFile $configPath
    }
    return @{}
}

function New-AppState {
    <#
    .SYNOPSIS
        Creates the central application state hashtable from a loaded config.
        All runtime state lives here; $global: vars are avoided except where
        PowerShell 5.1 event-handler closures make them unavoidable.
    .PARAMETER Config
        The hashtable returned by Get-ApoenaConfig.
    .PARAMETER ScriptDir
        The directory that contains apoena.ps1 (used to derive file paths).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Config,

        [Parameter(Mandatory = $true)]
        [string]$ScriptDir
    )

    # Helper: resolve a config value or fall back to a default.
    # PS 5.1 has no null-coalescing operator, so explicit if/else is used.

    $focusSessionSecs        = if ($null -ne $Config.FocusSessionMinutes)        { [math]::Max(1, [int]($Config.FocusSessionMinutes        * 60)) } else { 1200 }
    $breakDurationSecs       = if ($null -ne $Config.BreakDurationSeconds)       { [math]::Max(1, [int]$Config.BreakDurationSeconds)              } else {   20 }
    $quickBreakMinSecs       = if ($null -ne $Config.QuickBreakMinMinutes)       { [math]::Max(0, [int]($Config.QuickBreakMinMinutes       * 60)) } else {  300 }
    $pauseMinSecs            = if ($null -ne $Config.PauseMinMinutes)            { [math]::Max(0, [int]($Config.PauseMinMinutes            * 60)) } else {  300 }
    $idleThresholdSecs       = if ($null -ne $Config.IdleThresholdMinutes)       { [math]::Max(1, [int]($Config.IdleThresholdMinutes       * 60)) } else {  900 }
    $idleResumeThresholdSecs = if ($null -ne $Config.IdleResumeThresholdMinutes) { [math]::Max(0, [int]($Config.IdleResumeThresholdMinutes * 60)) } else {  600 }

    $awayReasons = if ($Config.AwayReasons) {
        $Config.AwayReasons
    } else {
        @('Meeting', 'Lunch', 'Call', 'Offline Work', 'Coffee', 'Rest', 'Distraction', 'End of Day', 'Other')
    }

    $quickBreakReasons = if ($Config.QuickBreakReasons) {
        $Config.QuickBreakReasons
    } else {
        @('Pee', 'Poo', 'Water', 'Coffee', 'Snack', 'Stretch', 'Other')
    }

    $krCategories = if ($Config.KeyResultCategories) {
        $Config.KeyResultCategories
    } else {
        @('Project', 'Analysis', 'KPI', 'Dev', 'Board Request', 'Management Request', 'Coordination Request', 'Other')
    }

    return @{
        # --- File paths ---
        LogFile            = Join-Path $ScriptDir 'apoena-log.csv'
        KrsLogFile         = Join-Path $ScriptDir 'apoena-krs-log.csv'

        # --- Derived configuration values ---
        FocusSessionSecs   = $focusSessionSecs
        BreakDurationSecs  = $breakDurationSecs
        QuickBreakMinSecs  = $quickBreakMinSecs
        PauseMinSecs       = $pauseMinSecs
        IdleThresholdSecs       = $idleThresholdSecs
        IdleResumeThresholdSecs = $idleResumeThresholdSecs
        AwayReasons        = $awayReasons
        QuickBreakReasons  = $quickBreakReasons
        KRCategories       = $krCategories

        # --- Runtime counters (replace $global:sessionIndex, $global:daySequence, $global:lastLogDate) ---
        SessionIndex       = 0
        DaySequence        = 0
        LastLogDate        = [datetime]::Today

        # --- Active session state (replace $global:currentKrId, $global:currentGlobalId, $global:lastPlannedTask) ---
        CurrentKrId        = ''
        CurrentGlobalId    = ''
        LastPlannedTask    = ''

        # --- Loop & UI control (replaces $global:manualInterrupt) ---
        ManualInterrupt    = $false
        IsModalOpen        = $false
        HasLoggedStart     = $false

        # --- KR cache metadata ---
        KrsCacheStamp      = ''
        KrsCacheMap        = $null

        # --- Timing sentinels ---
        LastBreak          = [datetime]::Now
        FocusSessionStart  = [datetime]::Now
        LastActiveTime     = [datetime]::Now

        # --- Mutex reference (kept alive for the entire process lifetime) ---
        Mutex              = $null
    }
}

Export-ModuleMember -Function Get-ApoenaConfig, New-AppState
