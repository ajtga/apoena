#Requires -Version 5.1
# Forms.psm1 — All WinForms dialogs and break enforcement.
# Responsibility: Present every user-facing dialog and return plain hashtable
#                 results to the caller. No CSV writes occur here; callers
#                 consume the returned data and call Write-SessionLog themselves.
# Dependencies  : Win32.psm1 (types must be loaded before this module is used),
#                 Persistence.psm1 (Get-TodayKeyResults, Get-AllKeyResultsMap, Add-KeyResult),
#                 ScheduleRules.psm1 (Get-FormattedDuration, Test-ShouldContinueFocusBlock).
#
# NOTE — $global: usage:
#   $global:isValidSubmit   — used inside Form.Add_FormClosing handlers.
#   $global:sessionUnlocked — used inside Register-ObjectEvent Action blocks.
#   $global:sessionLocked   — used inside Register-ObjectEvent Action blocks.
#   PowerShell 5.1 does not reliably capture external hashtable references
#   inside these event-handler scriptblocks, so these $global: variables
#   are intentionally kept.

function Resolve-SelectedKr {
    <#
    .SYNOPSIS
        Extracts the daily KeyResultID (KR-N) and GlobalID from a ComboBox item.
        Safely ignores status prefixes such as "[Done] " and falls back to the
        active session's GlobalID if a session crossed midnight.
    #>
    param(
        [string]$SelectedText,

        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    if ([string]::IsNullOrWhiteSpace($SelectedText) -or $SelectedText -eq '[None] Unplanned / Distraction') {
        return @{ KeyResultID = ''; GlobalID = '' }
    }

    if ($SelectedText -match '\[(KR-\d+)\]') {
        $krId     = $Matches[1]
        $todayKrs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
        $matched  = $todayKrs | Where-Object { $_.KeyResultID -eq $krId } | Select-Object -First 1
        if ($matched) {
            return @{ KeyResultID = $krId; GlobalID = $matched.GlobalID }
        }
        if ($krId -eq $AppState.CurrentKrId -and $AppState.CurrentGlobalId) {
            return @{ KeyResultID = $krId; GlobalID = $AppState.CurrentGlobalId }
        }
        return @{ KeyResultID = $krId; GlobalID = '' }
    }

    return @{ KeyResultID = ''; GlobalID = '' }
}

function New-PresenceEnforcementTimer {
    <#
    .SYNOPSIS
        Creates and starts a WinForms Timer that pulls a dialog back to the
        foreground (beep + taskbar flash) if the user works in another window.
        Stays silent whenever any Apoena dialog (including child modals) is active.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Windows.Forms.Form]$Form,

        [int]$IntervalMs = 2000
    )

    $timer          = New-Object System.Windows.Forms.Timer
    $timer.Interval = $IntervalMs
    $timer.Tag      = $Form
    $timer.Add_Tick({
        param($evtSender, $e)
        $targetForm = $evtSender.Tag
        if ($null -eq $targetForm -or $targetForm.IsDisposed -or $targetForm.ContainsFocus) { return }
        if ($null -ne [System.Windows.Forms.Form]::ActiveForm) { return }
        if ((Get-IdleSeconds) -lt 2.5) {
            $screen               = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
            $targetForm.Location  = New-Object System.Drawing.Point(
                ($screen.Left + [int](($screen.Width  - $targetForm.Width)  / 2)),
                ($screen.Top  + [int](($screen.Height - $targetForm.Height) / 2))
            )
            $targetForm.WindowState = [System.Windows.Forms.FormWindowState]::Minimized
            $targetForm.WindowState = [System.Windows.Forms.FormWindowState]::Normal
            $targetForm.TopMost     = $true
            $targetForm.Activate()
            [System.Media.SystemSounds]::Beep.Play()
            Invoke-FlashWindow -FormHandle $targetForm.Handle -FlashCount 5
        }
    })
    $timer.Start()
    return $timer
}

# ---------------------------------------------------------------------------
# Break enforcement (internal helper, also exported for main loop use)
# ---------------------------------------------------------------------------

function Invoke-EnforcedBreak {
    <#
    .SYNOPSIS
        Locks the workstation and enforces a minimum break duration.
        If the user unlocks before time is up, a warning dialog re-locks them.
    .PARAMETER DurationSecs
        Minimum break length in seconds.
    .PARAMETER Context
        "Pause" or "Break" — controls the dialog wording.
    .PARAMETER WaitForReturn
        When set, continues waiting after DurationSecs elapses until the user
        actually unlocks the workstation (SessionUnlock).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [int]$DurationSecs,

        [Parameter(Mandatory = $true)]
        [string]$Context,

        [switch]$WaitForReturn
    )

    $global:sessionLocked         = $false
    $global:sessionActuallyLocked = $false
    $global:sessionUnlocked       = $false

    $handler = Register-ObjectEvent -InputObject ([Microsoft.Win32.SystemEvents]) `
        -EventName 'SessionSwitch' -Action {
            if ($Event.SourceEventArgs.Reason -eq 'SessionLock') {
                $global:sessionLocked         = $true
                $global:sessionActuallyLocked = $true
            }
            elseif ($Event.SourceEventArgs.Reason -eq 'SessionUnlock') {
                $global:sessionLocked   = $false
                $global:sessionUnlocked = $true
            }
        }

    try {
        $lockAttemptStart     = [datetime]::Now
        $lockInitiated        = Invoke-LockWorkStation
        $global:sessionLocked = [bool]$lockInitiated

        if ($DurationSecs -le 0 -and (-not $WaitForReturn -or -not $lockInitiated)) { return }

        $breakStart = [datetime]::Now

        while ($true) {
            [System.Windows.Forms.Application]::DoEvents()

            # LockWorkStation executes asynchronously; if SessionLock never arrived within
            # 5 seconds (e.g. over RDP or policy restriction), clear sessionLocked so
            # -WaitForReturn will not hang indefinitely once DurationSecs elapses.
            if ($global:sessionLocked -and -not $global:sessionActuallyLocked -and
                (([datetime]::Now - $lockAttemptStart).TotalSeconds -ge 5)) {
                $global:sessionLocked = $false
            }

            $elapsed = ([datetime]::Now - $breakStart).TotalSeconds
            if ($elapsed -ge $DurationSecs) {
                if (-not $WaitForReturn -or -not $global:sessionLocked) { break }
            }
            elseif ($global:sessionUnlocked) {
                $global:sessionUnlocked = $false
                $remaining = [math]::Max(1, [math]::Round($DurationSecs - $elapsed))

                $form = New-Object System.Windows.Forms.Form
                $form.Size            = New-Object System.Drawing.Size(350, 180)
                $form.StartPosition   = 'CenterScreen'
                $form.TopMost         = $true
                $form.FormBorderStyle = 'FixedDialog'
                $form.MaximizeBox     = $false
                $form.MinimizeBox     = $false
                $form.ControlBox      = $false
                $form.Text            = if ($Context -eq 'Pause') { 'Minimum Pause Enforced' } else { 'Break Not Over' }

                $lbl          = New-Object System.Windows.Forms.Label
                $lbl.Location = New-Object System.Drawing.Point(20, 20)
                $lbl.Size     = New-Object System.Drawing.Size(300, 70)
                $form.Controls.Add($lbl)

                $btn          = New-Object System.Windows.Forms.Button
                $btn.Text     = 'Lock Now'
                $btn.Location = New-Object System.Drawing.Point(120, 100)
                $btn.Add_Click({ $form.Close() })
                $form.Controls.Add($btn)

                $form.Show()

                $alertStart = [datetime]::Now
                while ($form.Visible) {
                    [System.Windows.Forms.Application]::DoEvents()
                    $nowElapsed     = ([datetime]::Now - $breakStart).TotalSeconds
                    if ($nowElapsed -ge $DurationSecs) { $form.Close(); break }
                    $remNow         = [math]::Max(1, [math]::Ceiling($DurationSecs - $nowElapsed))
                    $alertElapsed   = ([datetime]::Now - $alertStart).TotalSeconds
                    $alertRemaining = 5 - $alertElapsed
                    if ($alertRemaining -le 0) { $form.Close(); break }

                    $lbl.Text = if ($Context -eq 'Pause') {
                        "The minimum pause duration has not elapsed yet. $remNow seconds remaining.`n`nLocking again in $([math]::Ceiling($alertRemaining))s..."
                    } else {
                        "Your break is not over yet. $remNow seconds remaining.`n`nLocking again in $([math]::Ceiling($alertRemaining))s..."
                    }
                    Start-Sleep -Milliseconds 100
                }

                $form.Dispose()

                if ((([datetime]::Now - $breakStart).TotalSeconds -lt $DurationSecs) -and -not $global:sessionLocked) {
                    $global:sessionActuallyLocked = $false
                    $lockAttemptStart             = [datetime]::Now
                    $global:sessionLocked         = [bool](Invoke-LockWorkStation)
                }
            }

            Start-Sleep -Milliseconds 500
        }
    }
    finally {
        Unregister-Event -SourceIdentifier $handler.Name -ErrorAction SilentlyContinue
        Remove-Job -Id $handler.Id -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------------------
# Key Result planning form
# ---------------------------------------------------------------------------

function Show-KeyResultsForm {
    <#
    .SYNOPSIS
        Shows the Daily Key Results Planning dialog.
        Allows adding, removing, and re-activating Key Results.
        When -IsStartup is set, blocks closing until at least one KR exists.
    .PARAMETER AppState
        Application state (reads KRCategories; delegates to Persistence functions).
    .PARAMETER IsStartup
        When set, enforces at least one KR before closing (startup flow).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState,

        [switch]$IsStartup
    )

    $form                 = New-Object System.Windows.Forms.Form
    $form.Text            = 'Daily Key Results Planning'
    $form.Size            = New-Object System.Drawing.Size(420, 380)
    $form.StartPosition   = 'CenterScreen'
    $form.TopMost         = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox     = $false
    $form.MinimizeBox     = $false

    $lblList          = New-Object System.Windows.Forms.Label
    $lblList.Text     = "Today's Active Key Results:"
    $lblList.Location = New-Object System.Drawing.Point(10, 10)
    $lblList.AutoSize = $true
    $form.Controls.Add($lblList)

    $lstKrs          = New-Object System.Windows.Forms.ListBox
    $lstKrs.Location = New-Object System.Drawing.Point(10, 30)
    $lstKrs.Size     = New-Object System.Drawing.Size(300, 100)

    $btnRemove          = New-Object System.Windows.Forms.Button
    $btnRemove.Text     = 'Remove'
    $btnRemove.Location = New-Object System.Drawing.Point(320, 30)
    $btnRemove.Size     = New-Object System.Drawing.Size(75, 24)
    $btnRemove.Enabled  = $false
    $form.Controls.Add($btnRemove)

    $btnToggleDone          = New-Object System.Windows.Forms.Button
    $btnToggleDone.Text     = 'Mark Done'
    $btnToggleDone.Location = New-Object System.Drawing.Point(320, 60)
    $btnToggleDone.Size     = New-Object System.Drawing.Size(75, 24)
    $btnToggleDone.Enabled  = $false
    $form.Controls.Add($btnToggleDone)

    $updateListButtons = {
        $hasSel                = ($lstKrs.SelectedIndex -ge 0)
        $btnRemove.Enabled     = $hasSel
        $btnToggleDone.Enabled = $hasSel
        if ($hasSel -and $lstKrs.SelectedItem.ToString().StartsWith('[Done] ')) {
            $btnToggleDone.Text = 'Reopen'
        }
        else {
            $btnToggleDone.Text = 'Mark Done'
        }
    }

    $loadKrs = {
        $lstKrs.Items.Clear()
        $krs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
        foreach ($kr in $krs) {
            $statusPrefix = if ($kr.Status -eq 'Done') { '[Done] ' } else { '' }
            $lstKrs.Items.Add("$statusPrefix[$($kr.KeyResultID)] ($($kr.Category)) $($kr.Description)") | Out-Null
        }
        & $updateListButtons
    }
    & $loadKrs
    $lstKrs.Add_SelectedIndexChanged({ & $updateListButtons })
    $form.Controls.Add($lstKrs)

    $lblCat             = New-Object System.Windows.Forms.Label
    $lblCat.Text        = 'Category:'
    $lblCat.Location    = New-Object System.Drawing.Point(10, 140)
    $lblCat.AutoSize    = $true
    $form.Controls.Add($lblCat)

    $cmbCat                 = New-Object System.Windows.Forms.ComboBox
    $cmbCat.Items.AddRange($AppState.KRCategories)
    if ($cmbCat.Items.Count -gt 0) { $cmbCat.SelectedIndex = 0 }
    $cmbCat.Location        = New-Object System.Drawing.Point(10, 160)
    $cmbCat.Size            = New-Object System.Drawing.Size(120, 20)
    $cmbCat.DropDownStyle   = 'DropDownList'
    $form.Controls.Add($cmbCat)

    $lblDesc          = New-Object System.Windows.Forms.Label
    $lblDesc.Text     = 'Description:'
    $lblDesc.Location = New-Object System.Drawing.Point(140, 140)
    $lblDesc.AutoSize = $true
    $form.Controls.Add($lblDesc)

    $txtDesc          = New-Object System.Windows.Forms.TextBox
    $txtDesc.Location = New-Object System.Drawing.Point(140, 160)
    $txtDesc.Size     = New-Object System.Drawing.Size(170, 20)
    $form.Controls.Add($txtDesc)

    $lblPrev          = New-Object System.Windows.Forms.Label
    $lblPrev.Text     = 'Activate Unfinished Key Result:'
    $lblPrev.Location = New-Object System.Drawing.Point(10, 195)
    $lblPrev.AutoSize = $true
    $form.Controls.Add($lblPrev)

    $cmbPrev               = New-Object System.Windows.Forms.ComboBox
    $cmbPrev.Location      = New-Object System.Drawing.Point(10, 215)
    $cmbPrev.Size          = New-Object System.Drawing.Size(220, 20)
    $cmbPrev.DropDownStyle = 'DropDownList'
    $form.Controls.Add($cmbPrev)

    $btnActivate          = New-Object System.Windows.Forms.Button
    $btnActivate.Text     = 'Activate'
    $btnActivate.Location = New-Object System.Drawing.Point(238, 213)
    $btnActivate.Size     = New-Object System.Drawing.Size(72, 24)
    $form.Controls.Add($btnActivate)

    $btnPrevDone          = New-Object System.Windows.Forms.Button
    $btnPrevDone.Text     = 'Mark Done'
    $btnPrevDone.Location = New-Object System.Drawing.Point(316, 213)
    $btnPrevDone.Size     = New-Object System.Drawing.Size(79, 24)
    $form.Controls.Add($btnPrevDone)

    $loadPrevKrs = {
        $cmbPrev.Items.Clear()
        $map      = Get-AllKeyResultsMap -AppState $AppState
        $todayIds = @{}
        $todayKrs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
        foreach ($kr in $todayKrs) { $todayIds[$kr.GlobalID] = $true }

        $unfinished = $map.Values | Where-Object { ($_.Status -eq 'Active' -or $_.Status -eq 'Inactive') -and -not $todayIds[$_.GlobalID] }
        foreach ($kr in $unfinished) {
            $cmbPrev.Items.Add("[Global ID: $($kr.GlobalID)] ($($kr.Category)) $($kr.Description)") | Out-Null
        }
        if ($cmbPrev.Items.Count -gt 0) {
            $cmbPrev.SelectedIndex = 0
            $btnActivate.Enabled   = $true
            $btnPrevDone.Enabled   = $true
        }
        else {
            $btnActivate.Enabled = $false
            $btnPrevDone.Enabled = $false
        }
    }
    & $loadPrevKrs

    $btnAdd          = New-Object System.Windows.Forms.Button
    $btnAdd.Text     = 'Add'
    $btnAdd.Location = New-Object System.Drawing.Point(320, 158)
    $btnAdd.Size     = New-Object System.Drawing.Size(70, 24)
    $btnAdd.Add_Click({
        if ([string]::IsNullOrWhiteSpace($txtDesc.Text)) {
            [System.Windows.Forms.MessageBox]::Show('Please enter a description.', 'Required',
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            return
        }
        $cat = if ($cmbCat.SelectedItem) { $cmbCat.SelectedItem.ToString() } else { 'Other' }
        Add-KeyResult -AppState $AppState -Category $cat -Description $txtDesc.Text | Out-Null
        & $loadKrs
        & $loadPrevKrs
        $txtDesc.Text = ''
    })
    $form.Controls.Add($btnAdd)

    $btnActivate.Add_Click({
        if ($cmbPrev.SelectedItem) {
            if ($cmbPrev.SelectedItem.ToString() -match '\[Global ID: (\d+)\]') {
                $gId = [int]$Matches[1]
                $map = Get-AllKeyResultsMap -AppState $AppState
                $kr  = $map[$gId]
                Add-KeyResult -AppState $AppState -Category $kr.Category -Description $kr.Description -GlobalId $gId -Status 'Active' | Out-Null
                & $loadKrs
                & $loadPrevKrs
            }
        }
    })

    $btnPrevDone.Add_Click({
        if ($cmbPrev.SelectedItem -and $cmbPrev.SelectedItem.ToString() -match '\[Global ID: (\d+)\]') {
            $gId = [int]$Matches[1]
            $map = Get-AllKeyResultsMap -AppState $AppState
            $kr  = $map[$gId]
            if ($kr) {
                Add-KeyResult -AppState $AppState -Category $kr.Category -Description $kr.Description -GlobalId $gId -Status 'Done' | Out-Null
                & $loadKrs
                & $loadPrevKrs
            }
        }
    })

    $btnRemove.Add_Click({
        if ($lstKrs.SelectedItem -and $lstKrs.SelectedItem.ToString() -match '\[(KR-\d+)\]') {
            $selectedKrId = $Matches[1]
            $todayKrs     = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
            $kr           = $todayKrs | Where-Object { $_.KeyResultID -eq $selectedKrId } | Select-Object -First 1
            if ($kr) {
                Add-KeyResult -AppState $AppState -Category $kr.Category -Description $kr.Description -GlobalId $kr.GlobalID -Status 'Inactive' | Out-Null
                if ($AppState.CurrentGlobalId -eq $kr.GlobalID) {
                    $AppState.CurrentKrId     = ''
                    $AppState.CurrentGlobalId = ''
                }
                & $loadKrs
                & $loadPrevKrs
            }
        }
    })

    $btnToggleDone.Add_Click({
        if ($lstKrs.SelectedItem -and $lstKrs.SelectedItem.ToString() -match '\[(KR-\d+)\]') {
            $selectedKrId = $Matches[1]
            $todayKrs     = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
            $kr           = $todayKrs | Where-Object { $_.KeyResultID -eq $selectedKrId } | Select-Object -First 1
            if ($kr) {
                $nextStatus = if ($kr.Status -eq 'Done') { 'Active' } else { 'Done' }
                Add-KeyResult -AppState $AppState -Category $kr.Category -Description $kr.Description -GlobalId $kr.GlobalID -Status $nextStatus | Out-Null
                & $loadKrs
                & $loadPrevKrs
            }
        }
    })

    $btnClose          = New-Object System.Windows.Forms.Button
    $btnClose.Text     = if ($IsStartup) { 'Close / Start Day' } else { 'Close' }
    $btnClose.Location = New-Object System.Drawing.Point(150, 290)
    $btnClose.Size     = New-Object System.Drawing.Size(120, 30)
    $btnClose.Add_Click({
        $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $form.Close()
    })
    $form.Controls.Add($btnClose)
    $form.AcceptButton = $btnClose

    $form.Add_FormClosing({
        param($evtSender, $e)
        if ($IsStartup -and $e.CloseReason -ne [System.Windows.Forms.CloseReason]::WindowsShutDown) {
            $todayKrs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false
            if ($todayKrs.Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show(
                    $form,
                    'You must define at least one Key Result to start your day. Use the system tray icon to exit Apoena.',
                    'Key Result Required',
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                ) | Out-Null
                $e.Cancel = $true
            }
        }
    })

    $form.ShowDialog() | Out-Null
    $form.Dispose()
}

# ---------------------------------------------------------------------------
# Quick-add KR form (inline during focus session)
# ---------------------------------------------------------------------------

function Show-QuickAddKRForm {
    <#
    .SYNOPSIS
        Compact dialog for adding a single Key Result on-the-fly.
    .PARAMETER AppState
        Application state (reads KRCategories).
    .OUTPUTS
        [string] The new KR-N identifier, or $null if cancelled.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $form                 = New-Object System.Windows.Forms.Form
    $form.Text            = 'Add Key Result'
    $form.Size            = New-Object System.Drawing.Size(350, 150)
    $form.StartPosition   = 'CenterScreen'
    $form.TopMost         = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox     = $false
    $form.MinimizeBox     = $false

    $lblCat             = New-Object System.Windows.Forms.Label
    $lblCat.Text        = 'Category:'
    $lblCat.Location    = New-Object System.Drawing.Point(10, 10)
    $lblCat.AutoSize    = $true
    $form.Controls.Add($lblCat)

    $cmbCat                 = New-Object System.Windows.Forms.ComboBox
    $cmbCat.Items.AddRange($AppState.KRCategories)
    if ($cmbCat.Items.Count -gt 0) { $cmbCat.SelectedIndex = 0 }
    $cmbCat.Location        = New-Object System.Drawing.Point(10, 30)
    $cmbCat.Size            = New-Object System.Drawing.Size(120, 20)
    $cmbCat.DropDownStyle   = 'DropDownList'
    $form.Controls.Add($cmbCat)

    $lblDesc          = New-Object System.Windows.Forms.Label
    $lblDesc.Text     = 'Description:'
    $lblDesc.Location = New-Object System.Drawing.Point(140, 10)
    $lblDesc.AutoSize = $true
    $form.Controls.Add($lblDesc)

    $txtDesc          = New-Object System.Windows.Forms.TextBox
    $txtDesc.Location = New-Object System.Drawing.Point(140, 30)
    $txtDesc.Size     = New-Object System.Drawing.Size(180, 20)
    $form.Controls.Add($txtDesc)

    $btnAdd          = New-Object System.Windows.Forms.Button
    $btnAdd.Text     = 'Add Key Result'
    $btnAdd.Location = New-Object System.Drawing.Point(120, 70)
    $btnAdd.Size     = New-Object System.Drawing.Size(100, 30)
    $btnAdd.Add_Click({
        if ([string]::IsNullOrWhiteSpace($txtDesc.Text)) {
            [System.Windows.Forms.MessageBox]::Show('Please enter a description.', 'Required',
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            return
        }
        $cat         = if ($cmbCat.SelectedItem) { $cmbCat.SelectedItem.ToString() } else { 'Other' }
        $this.Parent.Tag          = Add-KeyResult -AppState $AppState -Category $cat -Description $txtDesc.Text
        $this.Parent.DialogResult = [System.Windows.Forms.DialogResult]::OK
    })
    $form.Controls.Add($btnAdd)
    $form.AcceptButton = $btnAdd

    $form.ShowDialog() | Out-Null
    $newKrId = $form.Tag
    $form.Dispose()
    return $newKrId
}

# ---------------------------------------------------------------------------
# First-run session start form
# ---------------------------------------------------------------------------

function Show-StartSessionForm {
    <#
    .SYNOPSIS
        Shown on the very first launch of the day: the user picks their opening
        Key Result and plans their first focus task.
    .PARAMETER AppState
        Application state (used for KR lookups).
    .OUTPUTS
        @{ KeyResultID; GlobalID; Planned }
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $form                 = New-Object System.Windows.Forms.Form
    $form.Text            = 'Start Your First Focus Session'
    $form.Size            = New-Object System.Drawing.Size(390, 240)
    $form.StartPosition   = 'CenterScreen'
    $form.TopMost         = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox     = $false
    $form.MinimizeBox     = $false
    $form.ControlBox      = $false

    $lbl          = New-Object System.Windows.Forms.Label
    $lbl.Text     = 'Select your starting Key Result and task:'
    $lbl.Location = New-Object System.Drawing.Point(10, 10)
    $lbl.Size     = New-Object System.Drawing.Size(350, 35)
    $form.Controls.Add($lbl)

    $lblKr          = New-Object System.Windows.Forms.Label
    $lblKr.Text     = 'Key Result:'
    $lblKr.Location = New-Object System.Drawing.Point(10, 60)
    $lblKr.Size     = New-Object System.Drawing.Size(80, 20)
    $form.Controls.Add($lblKr)

    $cmbKr               = New-Object System.Windows.Forms.ComboBox
    $cmbKr.Location      = New-Object System.Drawing.Point(100, 58)
    $cmbKr.Size          = New-Object System.Drawing.Size(225, 20)
    $cmbKr.DropDownStyle = 'DropDownList'

    $loadStartKrs = {
        $cmbKr.Items.Clear()
        $krs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false
        foreach ($kr in $krs) {
            $cmbKr.Items.Add("[$($kr.KeyResultID)] $($kr.Description)") | Out-Null
        }
        $cmbKr.Items.Add('[None] Unplanned / Distraction') | Out-Null
        $cmbKr.SelectedIndex = 0
    }
    & $loadStartKrs
    $form.Controls.Add($cmbKr)

    $btnAddKr          = New-Object System.Windows.Forms.Button
    $btnAddKr.Text     = '+'
    $btnAddKr.Location = New-Object System.Drawing.Point(332, 57)
    $btnAddKr.Size     = New-Object System.Drawing.Size(28, 22)
    $btnAddKr.Add_Click({
        $newId = Show-QuickAddKRForm -AppState $AppState
        if ($newId) {
            & $loadStartKrs
            $escaped = [regex]::Escape($newId)
            for ($i = 0; $i -lt $cmbKr.Items.Count; $i++) {
                if ($cmbKr.Items[$i] -match "\[$escaped\]") {
                    $cmbKr.SelectedIndex = $i
                    break
                }
            }
        }
    })
    $form.Controls.Add($btnAddKr)

    $lblPlan          = New-Object System.Windows.Forms.Label
    $lblPlan.Text     = 'Plan:'
    $lblPlan.Location = New-Object System.Drawing.Point(10, 95)
    $lblPlan.Size     = New-Object System.Drawing.Size(80, 20)
    $form.Controls.Add($lblPlan)

    $txtPlan          = New-Object System.Windows.Forms.TextBox
    $txtPlan.Location = New-Object System.Drawing.Point(100, 93)
    $txtPlan.Size     = New-Object System.Drawing.Size(260, 20)
    $form.Controls.Add($txtPlan)

    $btn               = New-Object System.Windows.Forms.Button
    $btn.Text          = 'Start Focus'
    $btn.Location      = New-Object System.Drawing.Point(135, 140)
    $btn.Size          = New-Object System.Drawing.Size(100, 30)
    $form.Controls.Add($btn)
    $form.AcceptButton = $btn

    $validate = { $btn.Enabled = (-not [string]::IsNullOrWhiteSpace($txtPlan.Text)) }
    $txtPlan.Add_TextChanged({ & $validate })
    & $validate

    $txtPlan.Add_KeyDown({
        if ($_.KeyCode -eq 'Enter') {
            $_.SuppressKeyPress = $true
            if ($btn.Enabled) { $btn.PerformClick() }
        }
    })

    $global:isValidSubmit = $false
    $form.Add_FormClosing({
        if ($global:isValidSubmit -ne $true -and $_.CloseReason -ne [System.Windows.Forms.CloseReason]::WindowsShutDown) {
            $_.Cancel = $true
        }
    })
    $btn.Add_Click({
        $global:isValidSubmit = $true
        $form.DialogResult    = [System.Windows.Forms.DialogResult]::OK
    })

    $form.ShowDialog() | Out-Null

    $selText = if ($cmbKr.SelectedItem) { $cmbKr.SelectedItem.ToString() } else { '' }
    $resolved = Resolve-SelectedKr -SelectedText $selText -AppState $AppState
    $planned  = $txtPlan.Text
    $form.Dispose()

    return @{ KeyResultID = $resolved.KeyResultID; GlobalID = $resolved.GlobalID; Planned = $planned }
}

# ---------------------------------------------------------------------------
# Same-day restart / resume form
# ---------------------------------------------------------------------------

function Show-ResumedSessionForm {
    <#
    .SYNOPSIS
        Shown when Apoena restarts on the same day.
        Asks what happened since it closed and plans the next focus session.
    .PARAMETER AppState
        Application state (used for KR lookups).
    .OUTPUTS
        @{ Context; LogDuration; KeyResultID; GlobalID; Planned }
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $formStart            = [datetime]::Now
    $form                 = New-Object System.Windows.Forms.Form
    $form.Text            = 'Welcome Back'
    $form.Size            = New-Object System.Drawing.Size(380, 320)
    $form.StartPosition   = 'CenterScreen'
    $form.TopMost         = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox     = $false
    $form.MinimizeBox     = $false
    $form.ControlBox      = $false

    $lbl          = New-Object System.Windows.Forms.Label
    $lbl.Text     = 'Apoena was already running today. What happened since it closed?'
    $lbl.Location = New-Object System.Drawing.Point(10, 10)
    $lbl.Size     = New-Object System.Drawing.Size(340, 35)
    $form.Controls.Add($lbl)

    $txtContext          = New-Object System.Windows.Forms.TextBox
    $txtContext.Location = New-Object System.Drawing.Point(10, 45)
    $txtContext.Size     = New-Object System.Drawing.Size(340, 20)
    $form.Controls.Add($txtContext)

    $lblSep           = New-Object System.Windows.Forms.Label
    $lblSep.Text      = '--- Plan Next Focus Session ---'
    $lblSep.Location  = New-Object System.Drawing.Point(10, 75)
    $lblSep.Size      = New-Object System.Drawing.Size(340, 20)
    $lblSep.ForeColor = [System.Drawing.Color]::Gray
    $lblSep.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $form.Controls.Add($lblSep)

    $lblKr          = New-Object System.Windows.Forms.Label
    $lblKr.Text     = 'Key Result to focus on:'
    $lblKr.Location = New-Object System.Drawing.Point(10, 105)
    $lblKr.Size     = New-Object System.Drawing.Size(340, 15)
    $form.Controls.Add($lblKr)

    $cmbKr               = New-Object System.Windows.Forms.ComboBox
    $cmbKr.Location      = New-Object System.Drawing.Point(10, 125)
    $cmbKr.Size          = New-Object System.Drawing.Size(304, 20)
    $cmbKr.DropDownStyle = 'DropDownList'

    $loadResumeKrs = {
        $cmbKr.Items.Clear()
        $krs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false
        foreach ($kr in $krs) {
            $cmbKr.Items.Add("[$($kr.KeyResultID)] $($kr.Description)") | Out-Null
        }
        $cmbKr.Items.Add('[None] Unplanned / Distraction') | Out-Null
        $cmbKr.SelectedIndex = 0
    }
    & $loadResumeKrs
    $form.Controls.Add($cmbKr)

    $btnAddKr          = New-Object System.Windows.Forms.Button
    $btnAddKr.Text     = '+'
    $btnAddKr.Location = New-Object System.Drawing.Point(320, 124)
    $btnAddKr.Size     = New-Object System.Drawing.Size(30, 22)
    $btnAddKr.Add_Click({
        $newId = Show-QuickAddKRForm -AppState $AppState
        if ($newId) {
            & $loadResumeKrs
            $escaped = [regex]::Escape($newId)
            for ($i = 0; $i -lt $cmbKr.Items.Count; $i++) {
                if ($cmbKr.Items[$i] -match "\[$escaped\]") {
                    $cmbKr.SelectedIndex = $i
                    break
                }
            }
        }
    })
    $form.Controls.Add($btnAddKr)

    $lblPlan          = New-Object System.Windows.Forms.Label
    $lblPlan.Text     = 'What do you plan to do?'
    $lblPlan.Location = New-Object System.Drawing.Point(10, 160)
    $lblPlan.Size     = New-Object System.Drawing.Size(340, 15)
    $form.Controls.Add($lblPlan)

    $txtPlan          = New-Object System.Windows.Forms.TextBox
    $txtPlan.Location = New-Object System.Drawing.Point(10, 180)
    $txtPlan.Size     = New-Object System.Drawing.Size(340, 20)
    $form.Controls.Add($txtPlan)

    $btn               = New-Object System.Windows.Forms.Button
    $btn.Text          = 'Resume'
    $btn.Location      = New-Object System.Drawing.Point(130, 225)
    $btn.Size          = New-Object System.Drawing.Size(100, 30)
    $form.Controls.Add($btn)
    $form.AcceptButton = $btn

    $validate = {
        $btn.Enabled = (-not [string]::IsNullOrWhiteSpace($txtContext.Text) -and
                        -not [string]::IsNullOrWhiteSpace($txtPlan.Text))
    }
    $txtContext.Add_TextChanged({ & $validate })
    $txtPlan.Add_TextChanged({ & $validate })
    & $validate

    $txtContext.Add_KeyDown({
        if ($_.KeyCode -eq 'Enter') {
            $_.SuppressKeyPress = $true
            $form.SelectNextControl($txtContext, $true, $true, $true, $true) | Out-Null
        }
    })
    $txtPlan.Add_KeyDown({
        if ($_.KeyCode -eq 'Enter') {
            $_.SuppressKeyPress = $true
            if ($btn.Enabled) { $btn.PerformClick() }
        }
    })

    $global:isValidSubmit = $false
    $form.Add_FormClosing({
        if ($global:isValidSubmit -ne $true -and $_.CloseReason -ne [System.Windows.Forms.CloseReason]::WindowsShutDown) {
            $_.Cancel = $true
        }
    })
    $btn.Add_Click({
        $global:isValidSubmit = $true
        $form.DialogResult    = [System.Windows.Forms.DialogResult]::OK
    })

    $form.ShowDialog() | Out-Null
    $logDur = ([datetime]::Now - $formStart).TotalSeconds

    $selText  = if ($cmbKr.SelectedItem) { $cmbKr.SelectedItem.ToString() } else { '' }
    $resolved = Resolve-SelectedKr -SelectedText $selText -AppState $AppState
    $ctxText  = $txtContext.Text
    $planText = $txtPlan.Text
    $form.Dispose()

    return @{
        Context     = $ctxText
        LogDuration = $logDur
        KeyResultID = $resolved.KeyResultID
        GlobalID    = $resolved.GlobalID
        Planned     = $planText
    }
}

# ---------------------------------------------------------------------------
# Focus session end-of-interval form
# ---------------------------------------------------------------------------

function Show-FocusSessionForm {
    <#
    .SYNOPSIS
        Shown when a focus session timer elapses. Collects what was accomplished,
        plans the next task, and lets the user choose a break type.
        Automatically cancels with Action = 'IdleTimeout' if the user walked away
        and crosses IdleThresholdSecs before interacting with the dialog.
    .PARAMETER AppState
        Application state (reads CurrentKrId, CurrentGlobalId, LastPlannedTask, KRCategories).
    .OUTPUTS
        @{ Action; Accomplished; Planned; LogDuration; KeyResultID; GlobalID;
           IsDistraction; MarkDone; NextKeyResultID; NextGlobalID }
        Action is one of: 'EyeRest', 'QuickBreak', 'Pause', 'IdleTimeout'
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $formStart            = [datetime]::Now
    $form                 = New-Object System.Windows.Forms.Form
    $focusTimeStr         = Get-FormattedDuration $AppState.FocusSessionSecs
    $form.Text            = "Focus Session Complete! ($focusTimeStr)"
    $form.Size            = New-Object System.Drawing.Size(430, 425)
    $form.StartPosition   = 'CenterScreen'
    $form.TopMost         = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox     = $false
    $form.MinimizeBox     = $false
    $form.ControlBox      = $false

    # 1. Which Key Result did you focus on?
    $lblKr          = New-Object System.Windows.Forms.Label
    $lblKr.Text     = 'Which Key Result did you focus on?'
    $lblKr.Location = New-Object System.Drawing.Point(10, 10)
    $lblKr.AutoSize = $true
    $form.Controls.Add($lblKr)

    $cmbKr               = New-Object System.Windows.Forms.ComboBox
    $cmbKr.Location      = New-Object System.Drawing.Point(10, 30)
    $cmbKr.Size          = New-Object System.Drawing.Size(350, 20)
    $cmbKr.DropDownStyle = 'DropDownList'

    $loadCmbKrs = {
        $cmbKr.Items.Clear()
        $krs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false

        # Ensure the KR from the just-finished session is always in the list
        # (even if marked Done mid-session or started before midnight).
        if ($AppState.CurrentKrId) {
            $exists = $false
            foreach ($kr in $krs) {
                if ($kr.KeyResultID -eq $AppState.CurrentKrId) { $exists = $true; break }
            }
            if (-not $exists) {
                $matchedToday = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true |
                    Where-Object { $_.KeyResultID -eq $AppState.CurrentKrId } |
                    Select-Object -First 1
                if ($matchedToday) {
                    $krs += $matchedToday
                }
                elseif ($AppState.CurrentGlobalId) {
                    $map = Get-AllKeyResultsMap -AppState $AppState
                    $krFromMap = $map[[int]$AppState.CurrentGlobalId]
                    if ($krFromMap) {
                        $krs += [PSCustomObject]@{
                            KeyResultID = $AppState.CurrentKrId
                            Category    = $krFromMap.Category
                            Description = $krFromMap.Description
                            Status      = $krFromMap.Status
                            GlobalID    = [int]$AppState.CurrentGlobalId
                        }
                    }
                }
            }
        }

        foreach ($kr in $krs) {
            $statusPrefix = if ($kr.Status -eq 'Done') { '[Done] ' } else { '' }
            $cmbKr.Items.Add("$statusPrefix[$($kr.KeyResultID)] $($kr.Description)") | Out-Null
        }

        if ($AppState.CurrentKrId) {
            $escaped = [regex]::Escape($AppState.CurrentKrId)
            for ($i = 0; $i -lt $cmbKr.Items.Count; $i++) {
                if ($cmbKr.Items[$i] -match "\[$escaped\]") {
                    $cmbKr.SelectedIndex = $i
                    break
                }
            }
        }
        if ($cmbKr.SelectedIndex -lt 0 -and $cmbKr.Items.Count -gt 0) {
            $cmbKr.SelectedIndex = 0
        }
    }
    & $loadCmbKrs
    $form.Controls.Add($cmbKr)

    $btnAddKr          = New-Object System.Windows.Forms.Button
    $btnAddKr.Text     = '+'
    $btnAddKr.Location = New-Object System.Drawing.Point(370, 29)
    $btnAddKr.Size     = New-Object System.Drawing.Size(30, 22)
    $btnAddKr.Add_Click({
        if ($presenceTimer) { $presenceTimer.Stop() }
        try {
            $newId = Show-QuickAddKRForm -AppState $AppState
        }
        finally {
            if ($presenceTimer) { $presenceTimer.Start() }
        }
        if ($newId) {
            & $loadCmbKrs
            $escaped = [regex]::Escape($newId)
            for ($i = 0; $i -lt $cmbKr.Items.Count; $i++) {
                if ($cmbKr.Items[$i] -match "\[$escaped\]") {
                    $cmbKr.SelectedIndex = $i
                    break
                }
            }
        }
    })
    $form.Controls.Add($btnAddKr)

    # 2. Unplanned and Mark Done checkboxes
    $chkUnplanned          = New-Object System.Windows.Forms.CheckBox
    $chkUnplanned.Text     = 'Unplanned / Distracted'
    $chkUnplanned.Location = New-Object System.Drawing.Point(10, 55)
    $chkUnplanned.Size     = New-Object System.Drawing.Size(180, 20)
    $form.Controls.Add($chkUnplanned)

    $chkMarkDone          = New-Object System.Windows.Forms.CheckBox
    $chkMarkDone.Text     = 'Mark Key Result as completed'
    $chkMarkDone.Location = New-Object System.Drawing.Point(200, 55)
    $chkMarkDone.Size     = New-Object System.Drawing.Size(220, 20)
    $chkMarkDone.Enabled  = $false
    $form.Controls.Add($chkMarkDone)

    # 2b. Planned task reminder from the session that just finished
    $lblPrevPlan          = New-Object System.Windows.Forms.Label
    $lblPrevPlan.Text     = 'Planned for this session:'
    $lblPrevPlan.Location = New-Object System.Drawing.Point(10, 82)
    $lblPrevPlan.AutoSize = $true
    $form.Controls.Add($lblPrevPlan)

    $txtPrevPlan          = New-Object System.Windows.Forms.TextBox
    $txtPrevPlan.Text     = if (-not [string]::IsNullOrWhiteSpace($AppState.LastPlannedTask)) { $AppState.LastPlannedTask } else { '(Unplanned)' }
    $txtPrevPlan.Location = New-Object System.Drawing.Point(10, 100)
    $txtPrevPlan.Size     = New-Object System.Drawing.Size(390, 20)
    $txtPrevPlan.ReadOnly = $true
    $txtPrevPlan.TabStop  = $false
    $txtPrevPlan.Font     = New-Object System.Drawing.Font($form.Font, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($txtPrevPlan)

    # 3. What did you accomplish?
    $lblAcc          = New-Object System.Windows.Forms.Label
    $lblAcc.Text     = 'What did you accomplish?'
    $lblAcc.Location = New-Object System.Drawing.Point(10, 128)
    $lblAcc.AutoSize = $true
    $form.Controls.Add($lblAcc)

    $txtAcc          = New-Object System.Windows.Forms.TextBox
    $txtAcc.Location = New-Object System.Drawing.Point(10, 148)
    $txtAcc.Size     = New-Object System.Drawing.Size(390, 20)
    $form.Controls.Add($txtAcc)

    # 4. Plan: next Key Result
    $lblNextKr          = New-Object System.Windows.Forms.Label
    $lblNextKr.Text     = 'Plan to focus on next Key Result:'
    $lblNextKr.Location = New-Object System.Drawing.Point(10, 178)
    $lblNextKr.AutoSize = $true
    $form.Controls.Add($lblNextKr)

    $cmbNextKr               = New-Object System.Windows.Forms.ComboBox
    $cmbNextKr.Location      = New-Object System.Drawing.Point(10, 198)
    $cmbNextKr.Size          = New-Object System.Drawing.Size(390, 20)
    $cmbNextKr.DropDownStyle = 'DropDownList'

    $loadNextCmbKrs = {
        $cmbNextKr.Items.Clear()
        $excludeKrId = ''
        if ($chkMarkDone.Checked -and $cmbKr.SelectedIndex -ge 0) {
            if ($cmbKr.SelectedItem.ToString() -match '\[(KR-\d+)\]') { $excludeKrId = $Matches[1] }
        }
        $krs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false
        foreach ($kr in $krs) {
            if ($excludeKrId -and $kr.KeyResultID -eq $excludeKrId) { continue }
            $cmbNextKr.Items.Add("[$($kr.KeyResultID)] $($kr.Description)") | Out-Null
        }
        $cmbNextKr.Items.Add('[None] Unplanned / Distraction') | Out-Null

        # Default: keep current KR selected if still available
        if ($AppState.CurrentKrId -and $AppState.CurrentKrId -ne $excludeKrId) {
            $escaped    = [regex]::Escape($AppState.CurrentKrId)
            $matchedIdx = -1
            for ($i = 0; $i -lt $cmbNextKr.Items.Count; $i++) {
                if ($cmbNextKr.Items[$i] -match "\[$escaped\]") {
                    $matchedIdx = $i; break
                }
            }
            if ($matchedIdx -ge 0) { $cmbNextKr.SelectedIndex = $matchedIdx; return }
        }
        if ($cmbNextKr.Items.Count -gt 0) { $cmbNextKr.SelectedIndex = 0 }
    }
    & $loadNextCmbKrs
    $form.Controls.Add($cmbNextKr)

    # 5. What do you plan to do next?
    $lblPlan          = New-Object System.Windows.Forms.Label
    $lblPlan.Text     = 'What do you plan to do next?'
    $lblPlan.Location = New-Object System.Drawing.Point(10, 228)
    $lblPlan.AutoSize = $true
    $form.Controls.Add($lblPlan)

    $txtPlan          = New-Object System.Windows.Forms.TextBox
    $txtPlan.Name     = 'txtPlan'
    $txtPlan.Location = New-Object System.Drawing.Point(10, 248)
    $txtPlan.Size     = New-Object System.Drawing.Size(390, 20)
    $form.Controls.Add($txtPlan)

    # 6. Continue previous task checkbox
    $hasPreviousTask  = (-not [string]::IsNullOrWhiteSpace($AppState.LastPlannedTask))
    $chkCont          = New-Object System.Windows.Forms.CheckBox
    $chkCont.Text     = 'Continue previous task'
    $chkCont.Location = New-Object System.Drawing.Point(10, 276)
    $chkCont.Size     = New-Object System.Drawing.Size(200, 20)
    $chkCont.Enabled  = $hasPreviousTask
    $form.Controls.Add($chkCont)

    # Action buttons
    $eyeLabelDur     = if ($AppState.BreakDurationSecs -lt 60) { "$($AppState.BreakDurationSecs)s" } else { "$([math]::Round($AppState.BreakDurationSecs / 60))m" }
    $btnEye          = New-Object System.Windows.Forms.Button
    $btnEye.Text     = "Eye Rest ($eyeLabelDur)"
    $btnEye.Location = New-Object System.Drawing.Point(20, 320)
    $btnEye.Size     = New-Object System.Drawing.Size(120, 40)
    $btnEye.Enabled  = $false
    $form.Controls.Add($btnEye)

    $btnBreak          = New-Object System.Windows.Forms.Button
    $btnBreak.Text     = 'Quick Break'
    $btnBreak.Location = New-Object System.Drawing.Point(145, 320)
    $btnBreak.Size     = New-Object System.Drawing.Size(120, 40)
    $btnBreak.Enabled  = $false
    $form.Controls.Add($btnBreak)

    $btnPause          = New-Object System.Windows.Forms.Button
    $btnPause.Text     = 'Pause / Away'
    $btnPause.Location = New-Object System.Drawing.Point(270, 320)
    $btnPause.Size     = New-Object System.Drawing.Size(120, 40)
    $btnPause.Enabled  = $false
    $form.Controls.Add($btnPause)

    # Validation
    $validateInputs = {
        $hasKr   = ($chkUnplanned.Checked -or $cmbKr.SelectedIndex -ge 0)
        $hasAcc  = (-not [string]::IsNullOrWhiteSpace($txtAcc.Text))
        $hasPlan = ($chkCont.Checked -or (-not [string]::IsNullOrWhiteSpace($txtPlan.Text)))
        $valid   = ($hasKr -and $hasAcc -and $hasPlan)
        $btnEye.Enabled   = $valid
        $btnBreak.Enabled = $valid
        $btnPause.Enabled = $valid

        if (-not $chkUnplanned.Checked -and $cmbKr.SelectedIndex -ge 0) {
            $chkMarkDone.Enabled = $true
        }
        else {
            $chkMarkDone.Enabled = $false
            $chkMarkDone.Checked = $false
        }
    }

    $chkUnplanned.Add_CheckedChanged({
        $cmbKr.Enabled    = -not $this.Checked
        $btnAddKr.Enabled = -not $this.Checked
        if ($this.Checked) { $cmbKr.SelectedIndex = -1 }
        & $validateInputs
    })

    $cmbKr.Add_SelectedIndexChanged({
        & $validateInputs
        $prevSelectedText = if ($cmbNextKr.SelectedItem) { $cmbNextKr.SelectedItem.ToString() } else { '' }
        & $loadNextCmbKrs
        if ($prevSelectedText) {
            $matchedIdx = -1
            for ($i = 0; $i -lt $cmbNextKr.Items.Count; $i++) {
                if ($cmbNextKr.Items[$i].ToString() -eq $prevSelectedText) { $matchedIdx = $i; break }
            }
            if ($matchedIdx -ge 0) { $cmbNextKr.SelectedIndex = $matchedIdx }
            elseif ($cmbNextKr.Items.Count -gt 0) { $cmbNextKr.SelectedIndex = 0 }
        }
    })

    $chkMarkDone.Add_CheckedChanged({
        if ($this.Checked) { $chkCont.Checked = $false; $chkCont.Enabled = $false }
        else               { $chkCont.Enabled = $hasPreviousTask }

        $prevSelectedText = if ($cmbNextKr.SelectedItem) { $cmbNextKr.SelectedItem.ToString() } else { '' }
        & $loadNextCmbKrs
        if ($prevSelectedText) {
            $matchedIdx = -1
            for ($i = 0; $i -lt $cmbNextKr.Items.Count; $i++) {
                if ($cmbNextKr.Items[$i].ToString() -eq $prevSelectedText) { $matchedIdx = $i; break }
            }
            if ($matchedIdx -ge 0) { $cmbNextKr.SelectedIndex = $matchedIdx }
            elseif ($cmbNextKr.Items.Count -gt 0) { $cmbNextKr.SelectedIndex = 0 }
        }
        & $validateInputs
    })

    $txtAcc.Add_TextChanged({ & $validateInputs })
    $txtPlan.Add_TextChanged({ & $validateInputs })

    $txtAcc.Add_KeyDown({
        if ($_.KeyCode -eq 'Enter') {
            $_.SuppressKeyPress = $true
            $form.SelectNextControl($txtAcc, $true, $true, $true, $true) | Out-Null
        }
    })
    $cmbNextKr.Add_KeyDown({
        if ($_.KeyCode -eq 'Enter') {
            $_.SuppressKeyPress = $true
            $txtPlan.Focus() | Out-Null
        }
    })
    $txtPlan.Add_KeyDown({
        if ($_.KeyCode -eq 'Enter') {
            $_.SuppressKeyPress = $true
            if ($btnBreak.Enabled) { $btnBreak.Focus() | Out-Null }
            elseif ($btnEye.Enabled) { $btnEye.Focus() | Out-Null }
        }
    })

    $chkCont.Add_CheckedChanged({
        $targetTxt = $this.Parent.Controls.Find('txtPlan', $false)[0]
        if ($this.Checked) {
            $targetTxt.Tag     = $targetTxt.Text
            $targetTxt.Enabled = $false
            $targetTxt.Text    = $AppState.LastPlannedTask
            if ($cmbKr.SelectedIndex -ge 0) {
                if ($cmbKr.SelectedItem.ToString() -match '\[(KR-\d+)\]') {
                    $escaped = [regex]::Escape($Matches[1])
                    for ($i = 0; $i -lt $cmbNextKr.Items.Count; $i++) {
                        if ($cmbNextKr.Items[$i] -match "\[$escaped\]") {
                            $cmbNextKr.SelectedIndex = $i
                            break
                        }
                    }
                }
            }
        }
        else {
            $targetTxt.Enabled = $true
            $targetTxt.Text    = if ($null -ne $targetTxt.Tag) { [string]$targetTxt.Tag } else { '' }
        }
        & $validateInputs
    })

    # If no KRs exist at all (e.g. removed mid-session or unplanned startup), auto-check Unplanned
    if ($cmbKr.Items.Count -eq 0) {
        $chkUnplanned.Checked = $true
    }
    & $validateInputs

    # Block Alt+F4 / programmatic close until a valid button is clicked (except OS shutdown).
    $global:isValidSubmit = $false
    $form.Add_FormClosing({
        if ($global:isValidSubmit -ne $true -and $_.CloseReason -ne [System.Windows.Forms.CloseReason]::WindowsShutDown) {
            $_.Cancel = $true
        }
    })

    # Active presence detection — nudges user if they keep working in another window.
    $presenceTimer = New-PresenceEnforcementTimer -Form $form

    # Idle timeout watcher — if user walked away during the session and crosses IdleThresholdSecs
    # without having typed into the form, close automatically so the main loop logs Partial (Idle Detected).
    $idleWatchTimer          = New-Object System.Windows.Forms.Timer
    $idleWatchTimer.Interval = 1000
    $idleWatchTimer.Add_Tick({
        $hwIdle = Get-IdleSeconds
        if ($hwIdle -lt 5) {
            $AppState.LastActiveTime = [datetime]::Now.AddSeconds(-$hwIdle)
            return
        }
        $effIdle = Get-EffectiveIdleSeconds -HardwareIdleSeconds $hwIdle -AppState $AppState
        if ($effIdle -ge $AppState.IdleThresholdSecs -and [string]::IsNullOrWhiteSpace($txtAcc.Text)) {
            $global:isValidSubmit = $true
            $form.Tag             = 'IdleTimeout'
            $form.Close()
        }
    })
    $idleWatchTimer.Start()

    $form.Add_FormClosed({
        $idleWatchTimer.Stop()
        $idleWatchTimer.Dispose()
        $presenceTimer.Stop()
        $presenceTimer.Dispose()
    })

    $btnEye.Add_Click({
        $global:isValidSubmit = $true
        $idleWatchTimer.Stop()
        $presenceTimer.Stop()
        $form.DialogResult = [System.Windows.Forms.DialogResult]::Yes
    })
    $btnBreak.Add_Click({
        $global:isValidSubmit = $true
        $idleWatchTimer.Stop()
        $presenceTimer.Stop()
        $form.DialogResult = [System.Windows.Forms.DialogResult]::No
    })
    $btnPause.Add_Click({
        $global:isValidSubmit = $true
        $idleWatchTimer.Stop()
        $presenceTimer.Stop()
        $form.DialogResult = [System.Windows.Forms.DialogResult]::Abort
    })

    $result = $form.ShowDialog()
    $logDur = ([datetime]::Now - $formStart).TotalSeconds

    if ($form.Tag -eq 'IdleTimeout') {
        $form.Dispose()
        return @{ Action = 'IdleTimeout' }
    }

    $action = 'QuickBreak'
    if ($result -eq [System.Windows.Forms.DialogResult]::Yes)       { $action = 'EyeRest' }
    elseif ($result -eq [System.Windows.Forms.DialogResult]::Abort) { $action = 'Pause' }

    $resolvedKr = @{ KeyResultID = ''; GlobalID = '' }
    if (-not $chkUnplanned.Checked -and $cmbKr.SelectedItem) {
        $resolvedKr = Resolve-SelectedKr -SelectedText $cmbKr.SelectedItem.ToString() -AppState $AppState
    }

    $nextSelText    = if ($cmbNextKr.SelectedItem) { $cmbNextKr.SelectedItem.ToString() } else { '' }
    $resolvedNextKr = Resolve-SelectedKr -SelectedText $nextSelText -AppState $AppState

    $accText       = $txtAcc.Text
    $planText      = $txtPlan.Text
    $isDistraction = $chkUnplanned.Checked
    $markDone      = $chkMarkDone.Checked
    $form.Dispose()

    return @{
        Action          = $action
        Accomplished    = $accText
        Planned         = $planText
        LogDuration     = $logDur
        KeyResultID     = $resolvedKr.KeyResultID
        GlobalID        = $resolvedKr.GlobalID
        IsDistraction   = $isDistraction
        MarkDone        = $markDone
        NextKeyResultID = $resolvedNextKr.KeyResultID
        NextGlobalID    = $resolvedNextKr.GlobalID
    }
}

# ---------------------------------------------------------------------------
# Return-from-away / return-from-break form
# ---------------------------------------------------------------------------

function Show-ReturnForm {
    <#
    .SYNOPSIS
        Shown after an away period (idle, quick break, or manual pause).
        Asks the user to categorize what they were doing (unless it was a
        Quick Break, whose category was already chosen before leaving).
    .PARAMETER AppState
        Application state (reads AwayReasons, LastPlannedTask).
    .PARAMETER IdleMinutes
        How long the user was away, in minutes (for display only).
    .PARAMETER IsQuickBreak
        $true to skip the category dropdown and only ask for optional notes.
    .PARAMETER BreakType
        Optional Quick Break category chosen beforehand (for display).
    .PARAMETER RemainingMinutes
        Minutes left in the interrupted focus block (displays resume choice when >= 1 min).
    .OUTPUTS
        @{ Reason; Notes; LogDuration; ContinueBlock }
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState,

        [double]$IdleMinutes      = 0,
        [bool]  $IsQuickBreak     = $false,
        [string]$BreakType        = '',
        [double]$RemainingMinutes = 0
    )

    $showContinueOption   = (-not $IsQuickBreak -and ($RemainingMinutes * 60) -ge 60)
    $formStart            = [datetime]::Now
    $form                 = New-Object System.Windows.Forms.Form
    $form.Text            = if ($IsQuickBreak) { 'Quick Break Over' } else { 'Away Period Logged' }
    $formHeight           = if ($IsQuickBreak) { 235 } elseif ($showContinueOption) { 335 } else { 275 }
    $form.Size            = New-Object System.Drawing.Size(300, $formHeight)
    $form.StartPosition   = 'CenterScreen'
    $form.TopMost         = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox     = $false
    $form.MinimizeBox     = $false
    $form.ControlBox      = $false

    $lblPlanTitle          = New-Object System.Windows.Forms.Label
    $lblPlanTitle.Text     = 'Next planned task:'
    $lblPlanTitle.Location = New-Object System.Drawing.Point(10, 10)
    $lblPlanTitle.AutoSize = $true
    $form.Controls.Add($lblPlanTitle)

    $txtPlanPreview           = New-Object System.Windows.Forms.TextBox
    $txtPlanPreview.Text      = $AppState.LastPlannedTask
    $txtPlanPreview.Location  = New-Object System.Drawing.Point(10, 28)
    $txtPlanPreview.Size      = New-Object System.Drawing.Size(260, 22)
    $txtPlanPreview.ReadOnly  = $true
    $txtPlanPreview.TabStop   = $false
    $txtPlanPreview.Font      = New-Object System.Drawing.Font($form.Font, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($txtPlanPreview)

    $lbl          = New-Object System.Windows.Forms.Label
    $minsRounded  = [math]::Round($IdleMinutes)
    $lbl.Text     = if ($IsQuickBreak) {
        if ($BreakType) { "$BreakType break logged ($minsRounded min)." } else { "Break logged ($minsRounded min)." }
    } else {
        "Away for $minsRounded min. What were you doing?"
    }
    $lbl.Location = New-Object System.Drawing.Point(10, 62)
    $lbl.Size     = New-Object System.Drawing.Size(260, 20)
    $form.Controls.Add($lbl)

    $cmb = $null
    if (-not $IsQuickBreak) {
        $cmb               = New-Object System.Windows.Forms.ComboBox
        $cmb.Items.AddRange($AppState.AwayReasons)
        $cmb.SelectedIndex = 0
        $cmb.Location      = New-Object System.Drawing.Point(10, 87)
        $cmb.Size          = New-Object System.Drawing.Size(260, 20)
        $cmb.DropDownStyle = 'DropDownList'
        $form.Controls.Add($cmb)
    }

    $notesLabelY       = if ($IsQuickBreak) { 92 } else { 117 }
    $notesBoxY         = if ($IsQuickBreak) { 112 } else { 137 }
    $btnY              = if ($IsQuickBreak) { 147 } elseif ($showContinueOption) { 235 } else { 177 }

    $lblNotes          = New-Object System.Windows.Forms.Label
    $lblNotes.Text     = if ($IsQuickBreak) { 'Notes (optional):' } else { 'Notes:' }
    $lblNotes.Location = New-Object System.Drawing.Point(10, $notesLabelY)
    $lblNotes.AutoSize = $true
    $form.Controls.Add($lblNotes)

    $txtNotes          = New-Object System.Windows.Forms.TextBox
    $txtNotes.Location = New-Object System.Drawing.Point(10, $notesBoxY)
    $txtNotes.Size     = New-Object System.Drawing.Size(260, 20)
    $form.Controls.Add($txtNotes)

    $chkContinue = $null
    if ($showContinueOption) {
        $remRounded           = [math]::Round($RemainingMinutes)
        $chkContinue          = New-Object System.Windows.Forms.CheckBox
        $chkContinue.Text     = "Continue focus block ($remRounded min left)"
        $chkContinue.Location = New-Object System.Drawing.Point(10, 168)
        $chkContinue.Size     = New-Object System.Drawing.Size(265, 22)
        $chkContinue.Tag      = $false
        $chkContinue.Add_Click({ $this.Tag = $true })
        $form.Controls.Add($chkContinue)

        $lblContinueHint           = New-Object System.Windows.Forms.Label
        $lblContinueHint.Text      = 'Uncheck if you rested and want a fresh block.'
        $lblContinueHint.Location  = New-Object System.Drawing.Point(28, 192)
        $lblContinueHint.Size      = New-Object System.Drawing.Size(245, 30)
        $lblContinueHint.ForeColor = [System.Drawing.Color]::DimGray
        $form.Controls.Add($lblContinueHint)

        $applyDefaultContinue = {
            if ($chkContinue.Tag -ne $true) {
                $selReason = if ($cmb.SelectedItem) { $cmb.SelectedItem.ToString() } else { '' }
                $chkContinue.Checked = Test-ShouldContinueFocusBlock `
                    -AwaySeconds ($IdleMinutes * 60) `
                    -Reason $selReason `
                    -RemainingSeconds ($RemainingMinutes * 60) `
                    -AppState $AppState
            }
        }
        & $applyDefaultContinue
        $cmb.Add_SelectedIndexChanged({ & $applyDefaultContinue })
    }

    $btn               = New-Object System.Windows.Forms.Button
    $btn.Text          = 'Log and Resume'
    $btn.Location      = New-Object System.Drawing.Point(80, $btnY)
    $btn.Size          = New-Object System.Drawing.Size(120, 30)
    $form.Controls.Add($btn)
    $form.AcceptButton = $btn

    $global:isValidSubmit = $false
    $form.Add_FormClosing({
        if ($global:isValidSubmit -ne $true -and $_.CloseReason -ne [System.Windows.Forms.CloseReason]::WindowsShutDown) {
            $_.Cancel = $true
        }
    })

    $presenceTimer = New-PresenceEnforcementTimer -Form $form
    $form.Add_FormClosed({
        $presenceTimer.Stop()
        $presenceTimer.Dispose()
    })

    $btn.Add_Click({
        $global:isValidSubmit = $true
        $presenceTimer.Stop()
        $form.DialogResult    = [System.Windows.Forms.DialogResult]::OK
    })

    $form.ShowDialog() | Out-Null
    $logDur        = ([datetime]::Now - $formStart).TotalSeconds
    $reason        = if ($IsQuickBreak) { $BreakType } else { $cmb.SelectedItem.ToString() }
    $notesText     = $txtNotes.Text
    $continueBlock = ($null -ne $chkContinue -and $chkContinue.Checked)
    $form.Dispose()

    return @{ Reason = $reason; Notes = $notesText; LogDuration = $logDur; ContinueBlock = $continueBlock }
}

# ---------------------------------------------------------------------------
# Quick break type form
# ---------------------------------------------------------------------------

function Show-QuickBreakForm {
    <#
    .SYNOPSIS
        Asks the user to categorize an upcoming quick physical break.
    .PARAMETER AppState
        Application state (reads QuickBreakReasons).
    .OUTPUTS
        @{ Type; LogDuration }
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $formStart            = [datetime]::Now
    $form                 = New-Object System.Windows.Forms.Form
    $form.Text            = 'Quick Break Type'
    $form.Size            = New-Object System.Drawing.Size(250, 150)
    $form.StartPosition   = 'CenterScreen'
    $form.TopMost         = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox     = $false
    $form.MinimizeBox     = $false
    $form.ControlBox      = $false

    $cmb               = New-Object System.Windows.Forms.ComboBox
    $cmb.Items.AddRange($AppState.QuickBreakReasons)
    $cmb.SelectedIndex = 0
    $cmb.Location      = New-Object System.Drawing.Point(20, 20)
    $cmb.Size          = New-Object System.Drawing.Size(190, 20)
    $cmb.DropDownStyle = 'DropDownList'
    $form.Controls.Add($cmb)

    $btn               = New-Object System.Windows.Forms.Button
    $btn.Text          = 'Go'
    $btn.Location      = New-Object System.Drawing.Point(65, 60)
    $btn.Size          = New-Object System.Drawing.Size(100, 30)
    $form.Controls.Add($btn)
    $form.AcceptButton = $btn

    $global:isValidSubmit = $false
    $form.Add_FormClosing({
        if ($global:isValidSubmit -ne $true -and $_.CloseReason -ne [System.Windows.Forms.CloseReason]::WindowsShutDown) {
            $_.Cancel = $true
        }
    })
    $btn.Add_Click({
        $global:isValidSubmit = $true
        $form.DialogResult    = [System.Windows.Forms.DialogResult]::OK
    })

    $form.ShowDialog() | Out-Null
    $logDur  = ([datetime]::Now - $formStart).TotalSeconds
    $selType = $cmb.SelectedItem.ToString()
    $form.Dispose()

    return @{ Type = $selType; LogDuration = $logDur }
}

# ---------------------------------------------------------------------------
# Idle detected form (live-updating AFK duration)
# ---------------------------------------------------------------------------

function Show-IdleDetectedForm {
    <#
    .SYNOPSIS
        Shown when the idle threshold is reached. Displays a live-updating
        elapsed AFK duration until the user clicks OK to resume.
    .PARAMETER AwayStart
        Timestamp when the user's idle/away period started.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [datetime]$AwayStart
    )

    $form                 = New-Object System.Windows.Forms.Form
    $form.Text            = 'Idle Detected'
    $form.Size            = New-Object System.Drawing.Size(340, 160)
    $form.StartPosition   = 'CenterScreen'
    $form.TopMost         = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox     = $false
    $form.MinimizeBox     = $false
    $form.ControlBox      = $false

    $lbl          = New-Object System.Windows.Forms.Label
    $lbl.Location = New-Object System.Drawing.Point(15, 18)
    $lbl.Size     = New-Object System.Drawing.Size(295, 50)
    $form.Controls.Add($lbl)

    $btn               = New-Object System.Windows.Forms.Button
    $btn.Text          = 'OK'
    $btn.Location      = New-Object System.Drawing.Point(115, 80)
    $btn.Size          = New-Object System.Drawing.Size(95, 30)
    $btn.DialogResult  = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btn)
    $form.AcceptButton = $btn

    $sinceStr    = $AwayStart.ToString('HH:mm')
    $updateLabel = {
        $elapsedSecs = [math]::Max(0, ([datetime]::Now - $AwayStart).TotalSeconds)
        $durStr      = Get-FormattedDuration $elapsedSecs
        $lbl.Text    = "Idle since $sinceStr ($durStr).`n`nMonitoring paused until you click OK."
    }
    & $updateLabel

    $timer          = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.Add_Tick({ & $updateLabel })
    $timer.Start()

    $presenceTimer = New-PresenceEnforcementTimer -Form $form

    $form.Add_FormClosed({
        $timer.Stop()
        $timer.Dispose()
        $presenceTimer.Stop()
        $presenceTimer.Dispose()
    })

    $form.ShowDialog() | Out-Null
    $form.Dispose()
}

# ---------------------------------------------------------------------------
# End of day helper (side-effect: exits the process when reason = "End of Day")
# ---------------------------------------------------------------------------

function Invoke-EndOfDay {
    <#
    .SYNOPSIS
        When the user selects "End of Day" as their away reason, logs a clean
        System / Exit entry, shows a goodbye message, and exits the process.
    .PARAMETER Reason
        The reason string returned by Show-ReturnForm.
    .PARAMETER AppState
        Optional application state hashtable (used to write System / Exit).
    .PARAMETER TrayIcon
        The NotifyIcon to dispose before exiting.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Reason,

        [hashtable]$AppState = $null,

        $TrayIcon = $null
    )

    if ($Reason -eq 'End of Day') {
        if ($AppState) {
            Write-SessionLog -AppState $AppState `
                -EventCategory 'System' -EventDetail 'Exit' `
                -DurationSecs 0 -Notes 'End of Day' -LogDurationSecs 0 `
                -Context (Get-ScheduleContext)
        }

        [System.Windows.Forms.MessageBox]::Show(
            'Great work today! Goodbye, get some rest, and see you soon.',
            'Shift Complete',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null

        if ($TrayIcon) {
            $TrayIcon.Visible = $false
            $TrayIcon.Dispose()
        }
        [System.Environment]::Exit(0)
    }
}

Export-ModuleMember -Function `
    Invoke-EnforcedBreak, `
    Show-KeyResultsForm, `
    Show-QuickAddKRForm, `
    Show-StartSessionForm, `
    Show-ResumedSessionForm, `
    Show-FocusSessionForm, `
    Show-IdleDetectedForm, `
    Show-ReturnForm, `
    Show-QuickBreakForm, `
    Invoke-EndOfDay
