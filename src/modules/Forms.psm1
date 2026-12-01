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

function New-PresenceEnforcementTimer {
    <#
    .SYNOPSIS
        Creates and starts a WinForms Timer that pulls a dialog back to the
        foreground (beep + taskbar flash) if the user works in another window.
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
        if ((Get-IdleSeconds) -lt 2.5) {
            $screen               = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
            $targetForm.Location  = New-Object System.Drawing.Point(
                [int](($screen.Width  - $targetForm.Width)  / 2),
                [int](($screen.Height - $targetForm.Height) / 2)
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

    $global:sessionLocked   = Invoke-LockWorkStation
    $global:sessionUnlocked = $false

    if ($DurationSecs -le 0 -and (-not $WaitForReturn -or -not $global:sessionLocked)) { return }

    $breakStart = [datetime]::Now

    $handler = Register-ObjectEvent -InputObject ([Microsoft.Win32.SystemEvents]) `
        -EventName 'SessionSwitch' -Action {
            if ($Event.SourceEventArgs.Reason -eq 'SessionLock') {
                $global:sessionLocked = $true
            }
            elseif ($Event.SourceEventArgs.Reason -eq 'SessionUnlock') {
                $global:sessionLocked   = $false
                $global:sessionUnlocked = $true
            }
        }

    try {
        while ($true) {
            [System.Windows.Forms.Application]::DoEvents()

            $elapsed = ([datetime]::Now - $breakStart).TotalSeconds
            if ($elapsed -ge $DurationSecs) {
                if (-not $WaitForReturn -or -not $global:sessionLocked) { break }
            }
            elseif ($global:sessionUnlocked) {
                $global:sessionUnlocked = $false
                $remaining = [math]::Round($DurationSecs - $elapsed)

                $form = New-Object System.Windows.Forms.Form
                $form.Size            = New-Object System.Drawing.Size(350, 180)
                $form.StartPosition   = 'CenterScreen'
                $form.TopMost         = $true
                $form.FormBorderStyle = 'FixedDialog'
                $form.MaximizeBox     = $false
                $form.MinimizeBox     = $false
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
                    $alertElapsed   = ([datetime]::Now - $alertStart).TotalSeconds
                    $alertRemaining = 5 - $alertElapsed
                    if ($alertRemaining -le 0) { $form.Close(); break }

                    $lbl.Text = if ($Context -eq 'Pause') {
                        "The minimum pause duration has not elapsed yet. $remaining seconds remaining.`n`nLocking again in $([math]::Ceiling($alertRemaining))s..."
                    } else {
                        "Your break is not over yet. $remaining seconds remaining.`n`nLocking again in $([math]::Ceiling($alertRemaining))s..."
                    }
                    Start-Sleep -Milliseconds 100
                }

                $form.Dispose()
                $global:sessionLocked = Invoke-LockWorkStation
            }

            Start-Sleep -Milliseconds 500
        }
    }
    finally {
        Unregister-Event -SourceIdentifier $handler.Name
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
        if ($IsStartup) {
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
    return $form.Tag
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
    $form.Size            = New-Object System.Drawing.Size(380, 240)
    $form.StartPosition   = 'CenterScreen'
    $form.TopMost         = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox     = $false
    $form.MinimizeBox     = $false

    $lbl          = New-Object System.Windows.Forms.Label
    $lbl.Text     = 'Select your starting Key Result and task:'
    $lbl.Location = New-Object System.Drawing.Point(10, 10)
    $lbl.Size     = New-Object System.Drawing.Size(340, 35)
    $form.Controls.Add($lbl)

    $lblKr          = New-Object System.Windows.Forms.Label
    $lblKr.Text     = 'Key Result:'
    $lblKr.Location = New-Object System.Drawing.Point(10, 60)
    $lblKr.Size     = New-Object System.Drawing.Size(80, 20)
    $form.Controls.Add($lblKr)

    $cmbKr               = New-Object System.Windows.Forms.ComboBox
    $cmbKr.Location      = New-Object System.Drawing.Point(100, 58)
    $cmbKr.Size          = New-Object System.Drawing.Size(250, 20)
    $cmbKr.DropDownStyle = 'DropDownList'
    $krs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false
    foreach ($kr in $krs) {
        $cmbKr.Items.Add("[$($kr.KeyResultID)] $($kr.Description)") | Out-Null
    }
    $cmbKr.Items.Add('[None] Unplanned / Distraction') | Out-Null
    $cmbKr.SelectedIndex = 0
    $form.Controls.Add($cmbKr)

    $lblPlan          = New-Object System.Windows.Forms.Label
    $lblPlan.Text     = 'Plan:'
    $lblPlan.Location = New-Object System.Drawing.Point(10, 95)
    $lblPlan.Size     = New-Object System.Drawing.Size(80, 20)
    $form.Controls.Add($lblPlan)

    $txtPlan          = New-Object System.Windows.Forms.TextBox
    $txtPlan.Location = New-Object System.Drawing.Point(100, 93)
    $txtPlan.Size     = New-Object System.Drawing.Size(250, 20)
    $form.Controls.Add($txtPlan)

    $btn               = New-Object System.Windows.Forms.Button
    $btn.Text          = 'Start Focus'
    $btn.Location      = New-Object System.Drawing.Point(130, 140)
    $btn.Size          = New-Object System.Drawing.Size(100, 30)
    $btn.DialogResult  = [System.Windows.Forms.DialogResult]::OK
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

    $form.ShowDialog() | Out-Null

    $selectedKrId   = ''
    $selectedGlobalId = ''
    if ($cmbKr.SelectedItem -and $cmbKr.SelectedItem.ToString() -ne '[None] Unplanned / Distraction') {
        if ($cmbKr.SelectedItem.ToString() -match '\[(.*?)\]') {
            $selectedKrId  = $Matches[1]
            $todayKrs      = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
            $matched       = $todayKrs | Where-Object { $_.KeyResultID -eq $selectedKrId }
            if ($matched) { $selectedGlobalId = $matched.GlobalID }
        }
    }

    return @{ KeyResultID = $selectedKrId; GlobalID = $selectedGlobalId; Planned = $txtPlan.Text }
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
    $cmbKr.Size          = New-Object System.Drawing.Size(340, 20)
    $cmbKr.DropDownStyle = 'DropDownList'
    $krs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false
    foreach ($kr in $krs) {
        $cmbKr.Items.Add("[$($kr.KeyResultID)] $($kr.Description)") | Out-Null
    }
    $cmbKr.Items.Add('[None] Unplanned / Distraction') | Out-Null
    $cmbKr.SelectedIndex = 0
    $form.Controls.Add($cmbKr)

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
    $btn.DialogResult  = [System.Windows.Forms.DialogResult]::OK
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

    $form.ShowDialog() | Out-Null
    $logDur = ([datetime]::Now - $formStart).TotalSeconds

    $selectedKrId     = ''
    $selectedGlobalId = ''
    if ($cmbKr.SelectedItem -and $cmbKr.SelectedItem.ToString() -ne '[None] Unplanned / Distraction') {
        if ($cmbKr.SelectedItem.ToString() -match '\[(.*?)\]') {
            $selectedKrId = $Matches[1]
            $todayKrs     = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
            $matched      = $todayKrs | Where-Object { $_.KeyResultID -eq $selectedKrId }
            if ($matched) { $selectedGlobalId = $matched.GlobalID }
        }
    }

    return @{
        Context     = $txtContext.Text
        LogDuration = $logDur
        KeyResultID = $selectedKrId
        GlobalID    = $selectedGlobalId
        Planned     = $txtPlan.Text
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
    .PARAMETER AppState
        Application state (reads CurrentKrId, LastPlannedTask, KRCategories).
    .OUTPUTS
        @{ Action; Accomplished; Planned; LogDuration; KeyResultID; GlobalID;
           IsDistraction; MarkDone; NextKeyResultID; NextGlobalID }
        Action is one of: 'EyeRest', 'QuickBreak', 'Pause'
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$AppState
    )

    $formStart            = [datetime]::Now
    $form                 = New-Object System.Windows.Forms.Form
    $focusTimeStr         = Get-FormattedDuration $AppState.FocusSessionSecs
    $form.Text            = "Focus Session Complete! ($focusTimeStr)"
    $form.Size            = New-Object System.Drawing.Size(430, 385)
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

        # Ensure the KR from the just-finished session is always in the list.
        if ($AppState.CurrentKrId) {
            $exists = $false
            foreach ($kr in $krs) {
                if ($kr.KeyResultID -eq $AppState.CurrentKrId) { $exists = $true; break }
            }
            if (-not $exists) {
                $matchedToday = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true |
                    Where-Object { $_.KeyResultID -eq $AppState.CurrentKrId }
                if ($matchedToday) { $krs += $matchedToday }
            }
        }

        foreach ($kr in $krs) {
            $statusPrefix = if ($kr.Status -eq 'Done') { '[Done] ' } else { '' }
            $cmbKr.Items.Add("$statusPrefix[$($kr.KeyResultID)] $($kr.Description)") | Out-Null
        }

        if ($AppState.CurrentKrId) {
            for ($i = 0; $i -lt $cmbKr.Items.Count; $i++) {
                if ($cmbKr.Items[$i] -match "\[$($AppState.CurrentKrId)\]") {
                    $cmbKr.SelectedIndex = $i
                    break
                }
            }
        }
    }
    & $loadCmbKrs
    $form.Controls.Add($cmbKr)

    $btnAddKr          = New-Object System.Windows.Forms.Button
    $btnAddKr.Text     = '+'
    $btnAddKr.Location = New-Object System.Drawing.Point(370, 29)
    $btnAddKr.Size     = New-Object System.Drawing.Size(30, 22)
    $btnAddKr.Add_Click({
        $newId = Show-QuickAddKRForm -AppState $AppState
        if ($newId) {
            & $loadCmbKrs
            for ($i = 0; $i -lt $cmbKr.Items.Count; $i++) {
                if ($cmbKr.Items[$i] -match "\[$newId\]") {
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

    # 3. What did you accomplish?
    $lblAcc          = New-Object System.Windows.Forms.Label
    $lblAcc.Text     = 'What did you accomplish?'
    $lblAcc.Location = New-Object System.Drawing.Point(10, 85)
    $lblAcc.AutoSize = $true
    $form.Controls.Add($lblAcc)

    $txtAcc          = New-Object System.Windows.Forms.TextBox
    $txtAcc.Location = New-Object System.Drawing.Point(10, 105)
    $txtAcc.Size     = New-Object System.Drawing.Size(390, 20)
    $form.Controls.Add($txtAcc)

    # 4. Plan: next Key Result
    $lblNextKr          = New-Object System.Windows.Forms.Label
    $lblNextKr.Text     = 'Plan to focus on next Key Result:'
    $lblNextKr.Location = New-Object System.Drawing.Point(10, 135)
    $lblNextKr.AutoSize = $true
    $form.Controls.Add($lblNextKr)

    $cmbNextKr               = New-Object System.Windows.Forms.ComboBox
    $cmbNextKr.Location      = New-Object System.Drawing.Point(10, 155)
    $cmbNextKr.Size          = New-Object System.Drawing.Size(390, 20)
    $cmbNextKr.DropDownStyle = 'DropDownList'

    $loadNextCmbKrs = {
        $cmbNextKr.Items.Clear()
        $excludeKrId = ''
        if ($chkMarkDone.Checked -and $cmbKr.SelectedIndex -ge 0) {
            if ($cmbKr.SelectedItem.ToString() -match '\[(.*?)\]') { $excludeKrId = $Matches[1] }
        }
        $krs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $false
        foreach ($kr in $krs) {
            if ($excludeKrId -and $kr.KeyResultID -eq $excludeKrId) { continue }
            $cmbNextKr.Items.Add("[$($kr.KeyResultID)] $($kr.Description)") | Out-Null
        }
        $cmbNextKr.Items.Add('[None] Unplanned / Distraction') | Out-Null

        # Default: keep current KR selected if still available
        if ($AppState.CurrentKrId -and $AppState.CurrentKrId -ne $excludeKrId) {
            $matchedIdx = -1
            for ($i = 0; $i -lt $cmbNextKr.Items.Count; $i++) {
                if ($cmbNextKr.Items[$i] -match "\[$($AppState.CurrentKrId)\]") {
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
    $lblPlan.Location = New-Object System.Drawing.Point(10, 185)
    $lblPlan.AutoSize = $true
    $form.Controls.Add($lblPlan)

    $txtPlan          = New-Object System.Windows.Forms.TextBox
    $txtPlan.Name     = 'txtPlan'
    $txtPlan.Location = New-Object System.Drawing.Point(10, 205)
    $txtPlan.Size     = New-Object System.Drawing.Size(390, 20)
    $form.Controls.Add($txtPlan)

    # 6. Continue previous task checkbox
    $chkCont          = New-Object System.Windows.Forms.CheckBox
    $chkCont.Text     = 'Continue previous task'
    $chkCont.Location = New-Object System.Drawing.Point(10, 235)
    $chkCont.Size     = New-Object System.Drawing.Size(200, 20)
    $form.Controls.Add($chkCont)

    # Action buttons
    $btnEye          = New-Object System.Windows.Forms.Button
    $btnEye.Text     = 'Eye Rest (20s)'
    $btnEye.Location = New-Object System.Drawing.Point(20, 285)
    $btnEye.Size     = New-Object System.Drawing.Size(120, 40)
    $btnEye.Enabled  = $false
    $form.Controls.Add($btnEye)

    $btnBreak          = New-Object System.Windows.Forms.Button
    $btnBreak.Text     = 'Quick Break'
    $btnBreak.Location = New-Object System.Drawing.Point(145, 285)
    $btnBreak.Size     = New-Object System.Drawing.Size(120, 40)
    $btnBreak.Enabled  = $false
    $form.Controls.Add($btnBreak)

    $btnPause          = New-Object System.Windows.Forms.Button
    $btnPause.Text     = 'Pause / Away'
    $btnPause.Location = New-Object System.Drawing.Point(270, 285)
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
            $chkMarkDone.Enabled  = $false
            $chkMarkDone.Checked  = $false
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
        else               { $chkCont.Enabled = $true }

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
            $targetTxt.Enabled = $false
            $targetTxt.Text    = 'Continuing previous task'
            if ($cmbKr.SelectedIndex -ge 0) {
                $krIdToMatch = ''
                if ($cmbKr.SelectedItem.ToString() -match '\[(.*?)\]') {
                    $krIdToMatch = $Matches[1]
                }
                if ($krIdToMatch) {
                    for ($i = 0; $i -lt $cmbNextKr.Items.Count; $i++) {
                        if ($cmbNextKr.Items[$i] -match "\[$krIdToMatch\]") {
                            $cmbNextKr.SelectedIndex = $i
                            break
                        }
                    }
                }
            }
        }
        else {
            $targetTxt.Enabled = $true
            $targetTxt.Text    = ''
        }
        & $validateInputs
    })

    # Block Alt+F4 / programmatic close until a valid button is clicked.
    $global:isValidSubmit = $false
    $form.Add_FormClosing({
        if ($global:isValidSubmit -ne $true) { $_.Cancel = $true }
    })

    # Active presence detection — nudges user if they keep working in another window.
    $presenceTimer = New-PresenceEnforcementTimer -Form $form

    $form.Add_FormClosed({
        $presenceTimer.Stop()
        $presenceTimer.Dispose()
    })

    $btnEye.Add_Click({
        $global:isValidSubmit = $true
        $presenceTimer.Stop()
        $form.DialogResult = [System.Windows.Forms.DialogResult]::Yes
    })
    $btnBreak.Add_Click({
        $global:isValidSubmit = $true
        $presenceTimer.Stop()
        $form.DialogResult = [System.Windows.Forms.DialogResult]::No
    })
    $btnPause.Add_Click({
        $global:isValidSubmit = $true
        $presenceTimer.Stop()
        $form.DialogResult = [System.Windows.Forms.DialogResult]::Abort
    })

    $result = $form.ShowDialog()
    $logDur = ([datetime]::Now - $formStart).TotalSeconds

    $action = 'QuickBreak'
    if ($result -eq [System.Windows.Forms.DialogResult]::Yes)   { $action = 'EyeRest' }
    elseif ($result -eq [System.Windows.Forms.DialogResult]::Abort) { $action = 'Pause' }

    $selectedKrId     = ''
    $selectedGlobalId = ''
    if (-not $chkUnplanned.Checked -and $cmbKr.SelectedItem) {
        if ($cmbKr.SelectedItem.ToString() -match '\[(.*?)\]') {
            $selectedKrId = $Matches[1]
            $todayKrs     = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
            $matched      = $todayKrs | Where-Object { $_.KeyResultID -eq $selectedKrId }
            if ($matched) { $selectedGlobalId = $matched.GlobalID }
        }
    }

    $nextKrId     = ''
    $nextGlobalId = ''
    if ($cmbNextKr.SelectedItem -and $cmbNextKr.SelectedItem.ToString() -ne '[None] Unplanned / Distraction') {
        if ($cmbNextKr.SelectedItem.ToString() -match '\[(.*?)\]') {
            $nextKrId = $Matches[1]
            $todayKrs = Get-TodayKeyResults -AppState $AppState -IncludeCompleted $true
            $matched  = $todayKrs | Where-Object { $_.KeyResultID -eq $nextKrId }
            if ($matched) { $nextGlobalId = $matched.GlobalID }
        }
    }

    return @{
        Action          = $action
        Accomplished    = $txtAcc.Text
        Planned         = $txtPlan.Text
        LogDuration     = $logDur
        KeyResultID     = $selectedKrId
        GlobalID        = $selectedGlobalId
        IsDistraction   = $chkUnplanned.Checked
        MarkDone        = $chkMarkDone.Checked
        NextKeyResultID = $nextKrId
        NextGlobalID    = $nextGlobalId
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
    $btn.DialogResult  = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btn)
    $form.AcceptButton = $btn

    $form.ShowDialog() | Out-Null
    $logDur        = ([datetime]::Now - $formStart).TotalSeconds
    $reason        = if ($IsQuickBreak) { $BreakType } else { $cmb.SelectedItem.ToString() }
    $continueBlock = ($null -ne $chkContinue -and $chkContinue.Checked)

    return @{ Reason = $reason; Notes = $txtNotes.Text; LogDuration = $logDur; ContinueBlock = $continueBlock }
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
    $btn.DialogResult  = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btn)
    $form.AcceptButton = $btn

    $form.ShowDialog() | Out-Null
    $logDur = ([datetime]::Now - $formStart).TotalSeconds

    return @{ Type = $cmb.SelectedItem.ToString(); LogDuration = $logDur }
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
        When the user selects "End of Day" as their away reason, shows a
        goodbye message and exits the process.
    .PARAMETER Reason
        The reason string returned by Show-ReturnForm.
    .PARAMETER TrayIcon
        The NotifyIcon to dispose before exiting.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Reason,

        $TrayIcon = $null
    )

    if ($Reason -eq 'End of Day') {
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
