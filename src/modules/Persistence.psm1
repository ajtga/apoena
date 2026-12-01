#Requires -Version 5.1
# Persistence.psm1 — All CSV file I/O: session log and Key Result (KR) persistence.
# Responsibility: Initialize log files, write session events, and perform full
#                 KR CRUD operations. Handles crash detection and same-day restart.
# Dependencies  : None (no WinForms, no Win32 — pure file and data logic).

# ---------------------------------------------------------------------------
# Private helpers (not exported)
# ---------------------------------------------------------------------------

function ConvertTo-CsvSafe {
    <#
    .SYNOPSIS
        Wraps a value in RFC 4180 double-quote escaping for CSV output.
        Internal double quotes are escaped by doubling them, and line breaks are
        normalized to single spaces so line-oriented readers stay aligned.
        This is the single owner of CSV-quoting logic — callers must not add
        manual quoting.
    #>
    param($Text)
    if ($null -eq $Text) { return '""' }
    $normalized = ($Text.ToString() -replace '\r?\n', ' ') -replace '"', '""'
    return "`"$normalized`""
}

# ---------------------------------------------------------------------------
# Public — File initialization
# ---------------------------------------------------------------------------

function Initialize-LogFiles {
    <#
    .SYNOPSIS
        Creates or migrates apoena-log.csv and apoena-krs-log.csv.
        Restores session counters from the last CSV row into $AppState.
        Writes a crash-recovery row if the previous session ended uncleanly.
    .PARAMETER AppState
        The application state hashtable. SessionIndex, DaySequence, and
        LastLogDate are updated as side effects when a prior session is found.
    .OUTPUTS
        [bool] $true when a same-day restart is detected; $false otherwise.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $logFile    = $AppState.LogFile
    $krsLogFile = $AppState.KrsLogFile

    # --- KRS log ---
    if (-not (Test-Path $krsLogFile)) {
        'Timestamp,Date,KeyResultID,Category,Description,Status,GlobalID' |
            Out-File $krsLogFile -Encoding UTF8
    }
    else {
        $firstLine = Get-Content $krsLogFile -TotalCount 1
        if ($firstLine -notmatch 'Status' -or $firstLine -notmatch 'GlobalID') {
            # Legacy file: add Status and GlobalID columns, assign global IDs by
            # unique Category|Description fingerprint to preserve identity across days.
            $content      = Get-Content $krsLogFile
            $content[0]   = 'Timestamp,Date,KeyResultID,Category,Description,Status,GlobalID'
            $uniqueKrs    = @{}
            $globalCounter = 1

            for ($i = 1; $i -lt $content.Count; $i++) {
                $line = $content[$i]
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                try {
                    $parsed  = $line | ConvertFrom-Csv -Header 'Timestamp','Date','KeyResultID','Category','Description','Status','GlobalID'
                    $descKey = "$($parsed.Category)|$($parsed.Description)"
                    if (-not $uniqueKrs.ContainsKey($descKey)) {
                        $uniqueKrs[$descKey] = $globalCounter
                        $globalCounter++
                    }
                    $gId        = $uniqueKrs[$descKey]
                    $status     = if ($parsed.Status) { $parsed.Status } else { 'Active' }
                    $safeCat    = ConvertTo-CsvSafe $parsed.Category
                    $safeDesc   = ConvertTo-CsvSafe $parsed.Description
                    $content[$i] = "$($parsed.Timestamp),$($parsed.Date),$($parsed.KeyResultID),$safeCat,$safeDesc,$status,$gId"
                }
                catch {
                    $content[$i] = $line + ',Active,1'
                }
            }
            $content | Set-Content $krsLogFile -Encoding UTF8
        }
    }

    # --- Session log ---
    $logHeader = 'Timestamp,TimezoneOffset,EventCategory,EventDetail,SessionIndex,DaySequence,DurationSeconds,Accomplished,Planned,Notes,LoggingDurationSecs,ScheduleContext,KeyResultID,IsDistraction,GlobalID'

    if (-not (Test-Path $logFile)) {
        $logHeader | Out-File $logFile -Encoding UTF8
        return $false
    }

    # Migrate older log files that are missing newer columns.
    $firstLine = Get-Content $logFile -TotalCount 1
    if ($firstLine -notmatch 'KeyResultID') {
        $content    = Get-Content $logFile
        $content[0] = $content[0] + ',KeyResultID,IsDistraction,GlobalID'
        $content | Set-Content $logFile -Encoding UTF8
        $firstLine  = $content[0]
    }
    elseif ($firstLine -notmatch 'IsDistraction') {
        $content    = Get-Content $logFile
        $content[0] = $content[0] + ',IsDistraction,GlobalID'
        $content | Set-Content $logFile -Encoding UTF8
        $firstLine  = $content[0]
    }
    elseif ($firstLine -notmatch 'GlobalID') {
        $content    = Get-Content $logFile
        $content[0] = $content[0] + ',GlobalID'
        $content | Set-Content $logFile -Encoding UTF8
    }

    # Read the last non-empty data row to restore counters and detect crashes.
    $lastLine = Get-Content $logFile |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Select-Object -Last 1

    if ([string]::IsNullOrWhiteSpace($lastLine) -or $lastLine -match '^Timestamp,') {
        return $false
    }

    $logColumns = @(
        'Timestamp','TimezoneOffset','EventCategory','EventDetail',
        'SessionIndex','DaySequence','DurationSeconds','Accomplished',
        'Planned','Notes','LoggingDurationSecs','ScheduleContext',
        'KeyResultID','IsDistraction','GlobalID'
    )
    $parsedLast       = $lastLine | ConvertFrom-Csv -Header $logColumns
    $lastTimestamp    = $parsedLast.Timestamp
    $isSameDayRestart = $false

    try {
        $lastDate = [datetime]::ParseExact($lastTimestamp, 'yyyy-MM-dd HH:mm:ss', $null).Date

        # Always restore the global session counter so it never resets mid-log.
        $AppState.SessionIndex = [int]$parsedLast.SessionIndex
        $AppState.DaySequence  = [int]$parsedLast.DaySequence

        if ($lastDate -eq [datetime]::Today) {
            $isSameDayRestart = $true
            # DaySequence already restored above.
        }
        else {
            # New day — day counter will be incremented on the first Write-SessionLog call.
            $AppState.LastLogDate = $lastDate
        }
    }
    catch {
        return $false
    }

    # Crash detection: if the previous session did not end with a clean System/Exit row
    # (or legacy Away/End of Day row), write a recovery entry attributed to the correct date.
    $lastEvent   = if ($parsedLast.EventCategory) { $parsedLast.EventCategory } else { '' }
    $lastDetail  = if ($parsedLast.EventDetail)   { $parsedLast.EventDetail }   else { '' }
    $isCleanExit = (($lastEvent -eq 'System' -and $lastDetail -match 'Exit') -or
                    ($lastEvent -eq 'Away'   -and $lastDetail -eq 'End of Day'))

    if (-not $isCleanExit) {
        try {
            $lastDate = [datetime]::ParseExact($lastTimestamp, 'yyyy-MM-dd HH:mm:ss', $null).Date
            if ($lastDate -eq [datetime]::Today) {
                # Crash detected today — log with the current timestamp.
                Write-SessionLog -AppState $AppState `
                    -EventCategory 'System' -EventDetail 'Unexpected Exit' `
                    -DurationSecs 0 -Notes 'Detected on startup' -LogDurationSecs 0 `
                    -Context 'Core Hours'
            }
            else {
                # Crash detected from a previous day — backdate to last log time + 1s.
                $lastDateTime   = [datetime]::ParseExact($lastTimestamp, 'yyyy-MM-dd HH:mm:ss', $null)
                $crashTimestamp = $lastDateTime.AddSeconds(1).ToString('yyyy-MM-dd HH:mm:ss')
                Write-SessionLog -AppState $AppState `
                    -EventCategory 'System' -EventDetail 'Unexpected Exit' `
                    -DurationSecs 0 -Notes 'Detected on startup' -LogDurationSecs 0 `
                    -Context 'Core Hours' -CustomTimestamp $crashTimestamp
            }
        }
        catch { }
    }

    return $isSameDayRestart
}

# ---------------------------------------------------------------------------
# Public — Session log
# ---------------------------------------------------------------------------

function Write-SessionLog {
    <#
    .SYNOPSIS
        Appends one row to apoena-log.csv.
        Handles day-rollover counter resets, InvariantCulture numeric formatting,
        and RFC 4180 quoting of all free-text fields.
    .PARAMETER AppState
        The application state hashtable. SessionIndex, DaySequence, and
        LastLogDate are updated as side effects.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState,

        [Parameter(Mandatory = $true)]
        [string]$EventCategory,

        [Parameter(Mandatory = $true)]
        [string]$EventDetail,

        [double]$DurationSecs    = 0,
        [string]$Accomplished    = '',
        [string]$Planned         = '',
        [string]$Notes           = '',
        [double]$LogDurationSecs = 0,
        [string]$Context         = '',
        [string]$KeyResultId     = '',
        [string]$GlobalId        = '',
        [bool]  $IsDistraction   = $false,
        [string]$CustomTimestamp = $null
    )

    # Reset day sequence at midnight.
    $logDate = if ($CustomTimestamp) {
        [datetime]::ParseExact($CustomTimestamp, 'yyyy-MM-dd HH:mm:ss', $null).Date
    } else {
        [datetime]::Today
    }

    if ($logDate -ne $AppState.LastLogDate) {
        $AppState.DaySequence = 0
        $AppState.LastLogDate = $logDate
    }

    $AppState.SessionIndex++
    $AppState.DaySequence++

    $stamp    = if ($CustomTimestamp) { $CustomTimestamp } else { [datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss') }
    $tzOffset = [datetime]::Now.ToString('zzz')

    $ic = [System.Globalization.CultureInfo]::InvariantCulture
    $duration = ([math]::Round($DurationSecs,    3)).ToString($ic)
    $logDur   = ([math]::Round($LogDurationSecs, 3)).ToString($ic)

    $fields = @(
        $stamp,
        $tzOffset,
        (ConvertTo-CsvSafe $EventCategory),
        (ConvertTo-CsvSafe $EventDetail),
        $AppState.SessionIndex.ToString($ic),
        $AppState.DaySequence.ToString($ic),
        $duration,
        (ConvertTo-CsvSafe $Accomplished),
        (ConvertTo-CsvSafe $Planned),
        (ConvertTo-CsvSafe $Notes),
        $logDur,
        (ConvertTo-CsvSafe $Context),
        (ConvertTo-CsvSafe $KeyResultId),
        (ConvertTo-CsvSafe $IsDistraction.ToString()),
        (ConvertTo-CsvSafe $GlobalId)
    )

    $row = $fields -join ','

    try {
        $row | Out-File $AppState.LogFile -Append -Encoding UTF8
        if ($EventCategory -eq 'System' -and ($EventDetail -eq 'Started' -or $EventDetail -eq 'Resumed')) {
            $AppState.HasLoggedStart = $true
        }
    }
    catch {
        Write-Warning "Apoena: Failed to write log - $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------------------
# Public — Key Result persistence
# ---------------------------------------------------------------------------

function Get-AllKeyResultsMap {
    <#
    .SYNOPSIS
        Reads apoena-krs-log.csv and returns a hashtable keyed by GlobalID.
        Each value is the *latest* row for that GlobalID (last-write-wins),
        giving the current status and description of every known Key Result.
    .PARAMETER AppState
        The application state hashtable (reads KrsLogFile path).
    .OUTPUTS
        Hashtable: @{ [int]GlobalID = @{ Timestamp; Date; KeyResultID; Category; Description; Status; GlobalID } }
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    if (-not (Test-Path $AppState.KrsLogFile)) { return @{} }

    $fileInfo   = Get-Item $AppState.KrsLogFile
    $cacheStamp = "$($fileInfo.LastWriteTimeUtc.Ticks):$($fileInfo.Length)"
    if ($AppState.KrsCacheStamp -eq $cacheStamp -and $null -ne $AppState.KrsCacheMap) {
        return $AppState.KrsCacheMap
    }

    $content = Get-Content $AppState.KrsLogFile | Select-Object -Skip 1
    $map     = @{}

    foreach ($line in $content) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $parsed = $line | ConvertFrom-Csv -Header 'Timestamp','Date','KeyResultID','Category','Description','Status','GlobalID'
            $status = if ($parsed.Status) { $parsed.Status } else { 'Active' }
            $gIdVal = $parsed.GlobalID
            if (-not [string]::IsNullOrWhiteSpace($gIdVal)) {
                $gId       = [int]$gIdVal
                $map[$gId] = @{
                    Timestamp   = $parsed.Timestamp
                    Date        = $parsed.Date
                    KeyResultID = $parsed.KeyResultID
                    Category    = $parsed.Category
                    Description = $parsed.Description
                    Status      = $status
                    GlobalID    = $gId
                }
            }
        }
        catch { }
    }

    $AppState.KrsCacheStamp = $cacheStamp
    $AppState.KrsCacheMap   = $map
    return $map
}

function Get-TodayKeyResults {
    <#
    .SYNOPSIS
        Returns an array of today's Key Results, optionally including completed ones.
        Uses the latest status from Get-AllKeyResultsMap, but only includes KRs
        that were explicitly activated for today (have a row with today's date).
    .PARAMETER AppState
        The application state hashtable (reads KrsLogFile path).
    .PARAMETER IncludeCompleted
        When $true, returns KRs with Status = "Done" as well as "Active".
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState,

        [bool]$IncludeCompleted = $false
    )

    if (-not (Test-Path $AppState.KrsLogFile)) { return @() }

    $todayStr = [datetime]::Today.ToString('yyyy-MM-dd')
    $map      = Get-AllKeyResultsMap -AppState $AppState

    # Collect every GlobalID that has at least one row dated today.
    $todayGlobalIds = @{}
    $content = Get-Content $AppState.KrsLogFile | Select-Object -Skip 1
    foreach ($line in $content) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $parsed = $line | ConvertFrom-Csv -Header 'Timestamp','Date','KeyResultID','Category','Description','Status','GlobalID'
            if ($parsed.Date -eq $todayStr -and $parsed.GlobalID) {
                $todayGlobalIds[[int]$parsed.GlobalID] = $parsed.KeyResultID
            }
        }
        catch { }
    }

    $krs = @()
    foreach ($gId in $todayGlobalIds.Keys) {
        $gIdInt = [int]$gId
        $latest = $map[$gIdInt]
        if ($latest -and ($latest.Status -eq 'Active' -or ($IncludeCompleted -and $latest.Status -eq 'Done'))) {
            $krs += [PSCustomObject]@{
                Timestamp   = $latest.Timestamp
                Date        = $latest.Date
                KeyResultID = $todayGlobalIds[$gIdInt]
                Category    = $latest.Category
                Description = $latest.Description
                Status      = $latest.Status
                GlobalID    = $gIdInt
            }
        }
    }

    # Use the comma operator to prevent PowerShell's pipeline from unwrapping a
    # single-element array to a scalar. Callers can safely use .Count on the result.
    return ,$krs
}

function Add-KeyResult {
    <#
    .SYNOPSIS
        Appends a new Key Result row to apoena-krs-log.csv.
        Handles GlobalID assignment and today's KR-N sequence numbering.
        When called with an existing GlobalID, reuses today's KR-N id if the
        KR was already activated today (idempotent within a day).
    .PARAMETER AppState
        The application state hashtable (reads/writes KrsLogFile).
    .PARAMETER Category
        The KR category string.
    .PARAMETER Description
        The KR description string.
    .PARAMETER GlobalId
        Optional. Provide the existing GlobalID to update an existing KR
        (e.g. when re-activating a previous day's KR or marking it Done).
    .PARAMETER Status
        "Active" (default), "Done", or "Inactive" (removed from today's list).
    .OUTPUTS
        [string] The KR-N identifier assigned to this entry.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState,

        [Parameter(Mandatory = $true)]
        [string]$Category,

        [Parameter(Mandatory = $true)]
        [string]$Description,

        $GlobalId  = $null,
        [string]$Status = 'Active'
    )

    $krsLogFile = $AppState.KrsLogFile
    $todayStr   = [datetime]::Today.ToString('yyyy-MM-dd')
    $map        = Get-AllKeyResultsMap -AppState $AppState

    # Determine GlobalID: use supplied value or auto-increment.
    $newGlobalId = $GlobalId
    if ($null -eq $newGlobalId) {
        $maxGlobalId = 0
        foreach ($gId in $map.Keys) {
            if ($gId -gt $maxGlobalId) { $maxGlobalId = $gId }
        }
        $newGlobalId = $maxGlobalId + 1
    }

    # Reuse today's KR-N id if this GlobalID already appears today.
    $existingTodayKrId = $null
    if ($null -ne $GlobalId -and (Test-Path $krsLogFile)) {
        $content = Get-Content $krsLogFile | Select-Object -Skip 1
        foreach ($line in $content) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $parsed = $line | ConvertFrom-Csv -Header 'Timestamp','Date','KeyResultID','Category','Description','Status','GlobalID'
                if ($parsed.Date -eq $todayStr -and $parsed.GlobalID -eq $GlobalId) {
                    $existingTodayKrId = $parsed.KeyResultID
                    break
                }
            }
            catch { }
        }
    }

    # When closing out a previous day's KR without activating it today,
    # preserve its original Date and KeyResultID so today's list stays clean.
    $dateStr = $todayStr
    $krId    = $existingTodayKrId
    if ($null -eq $krId) {
        if ($null -ne $GlobalId -and $Status -eq 'Done' -and $map.ContainsKey([int]$GlobalId)) {
            $orig    = $map[[int]$GlobalId]
            $krId    = $orig.KeyResultID
            $dateStr = $orig.Date
        }
        else {
            $maxTodayIndex = 0
            if (Test-Path $krsLogFile) {
                $content = Get-Content $krsLogFile | Select-Object -Skip 1
                foreach ($line in $content) {
                    if ([string]::IsNullOrWhiteSpace($line)) { continue }
                    try {
                        $parsed = $line | ConvertFrom-Csv -Header 'Timestamp','Date','KeyResultID','Category','Description','Status','GlobalID'
                        if ($parsed.Date -eq $todayStr -and $parsed.KeyResultID -match 'KR-(\d+)') {
                            $idx = [int]$Matches[1]
                            if ($idx -gt $maxTodayIndex) { $maxTodayIndex = $idx }
                        }
                    }
                    catch { }
                }
            }
            $krId = "KR-$($maxTodayIndex + 1)"
        }
    }

    $stamp    = [datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss')
    $safeCat  = ConvertTo-CsvSafe $Category
    $safeDesc = ConvertTo-CsvSafe $Description
    $safeStat = ConvertTo-CsvSafe $Status

    $row = "$stamp,$dateStr,$krId,$safeCat,$safeDesc,$safeStat,$newGlobalId"
    $row | Out-File $krsLogFile -Append -Encoding UTF8
    $AppState.KrsCacheStamp = ''
    $AppState.KrsCacheMap   = $null

    return $krId
}

Export-ModuleMember -Function Initialize-LogFiles, Write-SessionLog, Get-AllKeyResultsMap, Get-TodayKeyResults, Add-KeyResult
