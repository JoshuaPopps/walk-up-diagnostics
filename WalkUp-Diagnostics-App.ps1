# WalkUp-Diagnostics-App.ps1
# Walk-Up Diagnostics window: ticket-ready in three minutes.
# Window wrapper for WalkUp-Diagnostics.ps1 (the engine). Run this file
# to open the Walk-Up Diagnostics window. It does not change the engine;
# it runs it in a background job, shows the HTML report inside the
# window, and offers Update and Optimize buttons.
#
# Buttons:
#   Update   - re-runs the health check and refreshes the report. Safe.
#   Optimize - asks first, then runs exactly 4 safe actions (see below).
#   Open report in browser - opens the current report in the default browser.
#   Copy ticket summary - copies the plain-text summary to the clipboard.
#   Copy name + IP - copies "COMPUTER - 192.168.x.x" for your remote tool.
#   Memory test - opens Windows Memory Diagnostic (reboot to run it).
#   Disk scan - re-runs the check with -DiskScan and adds Largest folders.
#   Ticket box - type the ticket number before Update; it is stamped on
#     the report and the ticket summary.
# The "Compared with the previous report" strip shows what changed since
# the last report on this PC (errors, tightest drive, updates, crashes).
#
# Optimize runs ONLY these 4 actions, nothing else:
#   1. Clear Windows Temp (C:\Windows\Temp) and the user Temp folder,
#      skipping files that are in use.
#   2. Flush the DNS cache (ipconfig /flushdns).
#   3. Empty the Recycle Bin.
#   4. Trim SSDs only (Optimize-Volume -ReTrim). Hard drives are left alone.
# No registry cleaning, no service changes, no user files, no driver
# updates, no chkdsk. Every step is logged in the window and in a text
# file next to the report on the Desktop.
#
# Requires: Windows PowerShell 5.1, .NET Framework (WinForms ships with
# Windows). Run as administrator for the full picture; without admin,
# Optimize is disabled and the checks are limited (same as the engine).
#
# Usage: right-click and choose "Run with PowerShell", or from an admin
# prompt: powershell -ExecutionPolicy Bypass -File .\WalkUp-Diagnostics-App.ps1
# The engine (WalkUp-Diagnostics.ps1) must sit next to this file.
#
# -CheckOnly: pilot mode. The Optimize button is hidden and Optimize
# cannot run; the window only checks and reports. Use this when IT
# approves the read-only check first and wants the cleanup actions
# held back until the pilot proves out.
# Version: 1.5

param([switch]$CheckOnly)

# WinForms needs a single-threaded apartment. Relaunch with -STA if needed.
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $me = $MyInvocation.MyCommand.Path
    if ($me) {
        $relaunchArgs = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$me`"")
        if ($CheckOnly) { $relaunchArgs += '-CheckOnly' }
        Start-Process -FilePath 'powershell.exe' -ArgumentList $relaunchArgs -WindowStyle Normal
    }
    exit
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $scriptDir) { $scriptDir = (Get-Location).Path }
$enginePath = Join-Path $scriptDir 'WalkUp-Diagnostics.ps1'
$desktopPath = [Environment]::GetFolderPath('Desktop')
# The engine writes reports to the first writable folder (Desktop,
# Documents, then Temp) so a locked-down profile still gets a report.
# Search the same folders here so the window always finds them.
$reportDirs = @($desktopPath, [Environment]::GetFolderPath('MyDocuments'), $env:TEMP) |
    Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
function Get-HealthFiles {
    param([string[]]$Filters)
    $found = @()
    foreach ($dir in $reportDirs) {
        foreach ($filter in $Filters) {
            $found += @(Get-ChildItem -Path $dir -Filter $filter -ErrorAction SilentlyContinue)
        }
    }
    return @($found | Sort-Object LastWriteTime -Descending)
}
$computerName = $env:COMPUTERNAME

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

$script:checkJob = $null
$script:optimizeJob = $null
$script:checkStartedAt = $null
$script:currentReport = $null
$script:optimizeLogPath = $null
$script:lastLogText = ''

# ---------- Background jobs (self-contained: they run in their own session) ----------

# Runs the engine with -NoOpen so it writes the report but opens no browser.
# Launched through powershell.exe -ExecutionPolicy Bypass so it works even
# when the machine policy is Restricted.
$checkJobScript = {
    param($EnginePath, $DiskScan, $Ticket)
    if ($DiskScan -and $Ticket) {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$EnginePath" -NoOpen -DiskScan -Ticket "$Ticket"
    } elseif ($DiskScan) {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$EnginePath" -NoOpen -DiskScan
    } elseif ($Ticket) {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$EnginePath" -NoOpen -Ticket "$Ticket"
    } else {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$EnginePath" -NoOpen
    }
}

# Runs exactly the 4 approved Optimize actions and logs each step to $LogPath.
$optimizeJobScript = {
    param($LogPath)
    function Write-OptLog {
        param([string]$Message)
        $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $Message"
        Add-Content -Path $LogPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    Write-OptLog 'Optimize started.'
    # 1. Temp folders (contents only, never the folders themselves).
    foreach ($tempDir in @($env:TEMP, 'C:\Windows\Temp')) {
        if (-not $tempDir -or -not (Test-Path $tempDir)) {
            Write-OptLog "Temp folder not found, skipped: $tempDir"
            continue
        }
        $removed = 0; $skipped = 0
        $items = Get-ChildItem -Path $tempDir -Force -ErrorAction SilentlyContinue
        foreach ($item in $items) {
            try {
                Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop
                $removed++
            } catch {
                $skipped++
            }
        }
        Write-OptLog "Temp folder ${tempDir}: $removed items removed, $skipped skipped (in use)."
    }
    # 2. DNS cache.
    try {
        $dnsOut = & ipconfig.exe /flushdns 2>&1 | Out-String
        Write-OptLog "DNS cache: $(($dnsOut -replace '\s+', ' ').Trim())"
    } catch {
        Write-OptLog "DNS cache: FAILED - $($_.Exception.Message)"
    }
    # 3. Recycle Bin.
    try {
        Clear-RecycleBin -Force -ErrorAction Stop
        Write-OptLog 'Recycle Bin: emptied.'
    } catch {
        Write-OptLog "Recycle Bin: FAILED - $($_.Exception.Message)"
    }
    # 4. Trim SSDs only.
    try {
        $trimmed = @(); $leftAlone = @()
        $vols = Get-Volume -ErrorAction Stop | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' -and $_.FileSystem -eq 'NTFS' }
        foreach ($vol in $vols) {
            try {
                $part = Get-Partition -DriveLetter $vol.DriveLetter -ErrorAction Stop
                $disk = Get-Disk -Number $part.DiskNumber -ErrorAction Stop
                $phys = $disk | Get-PhysicalDisk -ErrorAction Stop
                if ($phys.MediaType -eq 'SSD') {
                    Optimize-Volume -DriveLetter $vol.DriveLetter -ReTrim -ErrorAction Stop | Out-Null
                    $trimmed += "$($vol.DriveLetter):"
                } else {
                    $leftAlone += "$($vol.DriveLetter): ($($phys.MediaType))"
                }
            } catch {
                $leftAlone += "$($vol.DriveLetter): (check failed)"
            }
        }
        if ($trimmed.Count -gt 0) { Write-OptLog "SSD trim: trimmed $($trimmed -join ', ')." }
        else { Write-OptLog 'SSD trim: no SSD volumes found.' }
        if ($leftAlone.Count -gt 0) { Write-OptLog "SSD trim: left alone $($leftAlone -join ', ')." }
    } catch {
        Write-OptLog "SSD trim: FAILED - $($_.Exception.Message)"
    }
    Write-OptLog 'Optimize finished.'
}

# ---------- Window ----------

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Walk-Up Diagnostics'
$form.Size = New-Object System.Drawing.Size(1000, 700)
$form.MinimumSize = New-Object System.Drawing.Size(720, 500)
$form.StartPosition = 'CenterScreen'

$topPanel = New-Object System.Windows.Forms.Panel
$topPanel.Dock = 'Top'
$topPanel.Height = 104
$topPanel.Padding = New-Object System.Windows.Forms.Padding(10, 8, 10, 8)

$btnUpdate = New-Object System.Windows.Forms.Button
$btnUpdate.Text = 'Update'
$btnUpdate.Size = New-Object System.Drawing.Size(100, 30)
$btnUpdate.Location = New-Object System.Drawing.Point(10, 8)

$btnOptimize = New-Object System.Windows.Forms.Button
$btnOptimize.Text = 'Optimize'
$btnOptimize.Size = New-Object System.Drawing.Size(100, 30)
$btnOptimize.Location = New-Object System.Drawing.Point(120, 8)

$btnOpen = New-Object System.Windows.Forms.Button
$btnOpen.Text = 'Open report in browser'
$btnOpen.Size = New-Object System.Drawing.Size(160, 30)
$btnOpen.Location = New-Object System.Drawing.Point(230, 8)
$btnOpen.Enabled = $false

$btnCopySummary = New-Object System.Windows.Forms.Button
$btnCopySummary.Text = 'Copy ticket summary'
$btnCopySummary.Size = New-Object System.Drawing.Size(130, 30)
$btnCopySummary.Location = New-Object System.Drawing.Point(10, 44)

$btnCopyNet = New-Object System.Windows.Forms.Button
$btnCopyNet.Text = 'Copy name + IP'
$btnCopyNet.Size = New-Object System.Drawing.Size(130, 30)
$btnCopyNet.Location = New-Object System.Drawing.Point(150, 44)

$btnMemTest = New-Object System.Windows.Forms.Button
$btnMemTest.Text = 'Memory test'
$btnMemTest.Size = New-Object System.Drawing.Size(110, 30)
$btnMemTest.Location = New-Object System.Drawing.Point(290, 44)

$btnDiskScan = New-Object System.Windows.Forms.Button
$btnDiskScan.Text = 'Disk scan'
$btnDiskScan.Size = New-Object System.Drawing.Size(100, 30)
$btnDiskScan.Location = New-Object System.Drawing.Point(410, 44)
$lblTicket = New-Object System.Windows.Forms.Label
$lblTicket.Text = 'Ticket:'
$lblTicket.AutoSize = $true
$lblTicket.Location = New-Object System.Drawing.Point(525, 51)
$txtTicket = New-Object System.Windows.Forms.TextBox
$txtTicket.Size = New-Object System.Drawing.Size(145, 23)
$txtTicket.Location = New-Object System.Drawing.Point(575, 44)

$lblAdmin = New-Object System.Windows.Forms.Label
$lblAdmin.AutoSize = $true
$lblAdmin.Location = New-Object System.Drawing.Point(410, 15)
$lblAdmin.Text = if ($isAdmin) { 'Running as administrator' } else { 'Not running as administrator' }

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.AutoSize = $true
$lblStatus.Location = New-Object System.Drawing.Point(10, 78)
$lblStatus.MaximumSize = New-Object System.Drawing.Size(960, 0)
$lblStatus.Anchor = 'Left,Right,Top'
$lblStatus.Text = 'Starting...'

$topPanel.Controls.AddRange(@($btnUpdate, $btnOptimize, $btnOpen, $btnCopySummary, $btnCopyNet, $btnMemTest, $btnDiskScan, $lblTicket, $txtTicket, $lblAdmin, $lblStatus))

$logPanel = New-Object System.Windows.Forms.Panel
$logPanel.Dock = 'Bottom'
$logPanel.Height = 140
$logPanel.Padding = New-Object System.Windows.Forms.Padding(10, 4, 10, 10)

$lblLog = New-Object System.Windows.Forms.Label
$lblLog.Text = 'Optimize log'
$lblLog.Dock = 'Top'
$lblLog.Height = 18

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.Dock = 'Fill'
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtLog.Text = 'Optimize has not run yet.'

$logPanel.Controls.Add($txtLog)
$logPanel.Controls.Add($lblLog)

$comparePanel = New-Object System.Windows.Forms.Panel
$comparePanel.Dock = 'Top'
$comparePanel.Height = 58
$comparePanel.Padding = New-Object System.Windows.Forms.Padding(10, 2, 10, 4)

$lblCompare = New-Object System.Windows.Forms.Label
$lblCompare.Text = 'Compared with the previous report'
$lblCompare.Dock = 'Top'
$lblCompare.Height = 16

$txtCompare = New-Object System.Windows.Forms.TextBox
$txtCompare.Multiline = $true
$txtCompare.ReadOnly = $true
$txtCompare.ScrollBars = 'Vertical'
$txtCompare.Dock = 'Fill'
$txtCompare.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtCompare.Text = 'No previous report yet.'

$comparePanel.Controls.Add($txtCompare)
$comparePanel.Controls.Add($lblCompare)

$browser = New-Object System.Windows.Forms.WebBrowser
$browser.Dock = 'Fill'
$browser.ScriptErrorsSuppressed = $true

$form.Controls.Add($topPanel)
$form.Controls.Add($comparePanel)
$form.Controls.Add($logPanel)
$form.Controls.Add($browser)

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000

# ---------- Helpers ----------

function Get-NewestReport {
    $reports = Get-HealthFiles @('WalkUp-Report-*.html', 'PC-Health-Report-*.html')
    if ($reports.Count -gt 0) { return $reports[0] } else { return $null }
}

function Show-Report {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path $Path)) { return }
    $script:currentReport = $Path
    $btnOpen.Enabled = $true
    try {
        # Load the file text and ask the browser control to render it in its
        # newest mode, so the report looks the same as in a real browser.
        $html = [System.IO.File]::ReadAllText($Path)
        if ($html -match '<head>') {
            $html = $html -replace '<head>', '<head><meta http-equiv="X-UA-Compatible" content="IE=edge">'
        }
        $browser.DocumentText = $html
    } catch {
        $browser.Navigate($Path)
    }
}

function Get-ReportOverall {
    param([string]$HtmlPath)
    try {
        $jsonPath = [System.IO.Path]::ChangeExtension($HtmlPath, '.json')
        if (-not (Test-Path $jsonPath)) { return $null }
        $data = [System.IO.File]::ReadAllText($jsonPath) | ConvertFrom-Json
        return $data.overall
    } catch {
        return $null
    }
}

function Get-CompareText {
    $jsons = Get-HealthFiles @('WalkUp-Report-*.json', 'PC-Health-Report-*.json')
    if ($jsons.Count -lt 2) { return 'First run on this PC - nothing to compare with yet.' }
    try {
        $new = [System.IO.File]::ReadAllText($jsons[0].FullName) | ConvertFrom-Json
        $old = [System.IO.File]::ReadAllText($jsons[1].FullName) | ConvertFrom-Json
    } catch {
        return 'Could not read the last two reports to compare.'
    }
    $lines = @()
    # Fixed/new since last run, from the problem+attention name lists
    # (engine v3.5+; older reports do not carry them, so skip cleanly).
    if ($null -ne $new.problems -or $null -ne $new.attention) {
        if ($null -ne $old.problems -or $null -ne $old.attention) {
            $newFlagged = @(@($new.problems) + @($new.attention) | Where-Object { $_ })
            $oldFlagged = @(@($old.problems) + @($old.attention) | Where-Object { $_ })
            $fixedNames = @($oldFlagged | Where-Object { $newFlagged -notcontains $_ })
            $newNames = @($newFlagged | Where-Object { $oldFlagged -notcontains $_ })
            $fixedText = "$($fixedNames.Count) fixed"
            if ($fixedNames.Count -gt 0) { $fixedText += " ($($fixedNames -join ', '))" }
            $newText = "$($newNames.Count) new"
            if ($newNames.Count -gt 0) { $newText += " ($($newNames -join ', '))" }
            $lines += "Since last run: $fixedText, $newText"
        }
    }
    if ($new.overall -ne $old.overall) { $lines += "Verdict: $($old.overall) -> $($new.overall)" }
    $ne = $new.'Errors - last 7 days'.errorCount7d; $oe = $old.'Errors - last 7 days'.errorCount7d
    if ($null -ne $ne -and $null -ne $oe -and $ne -ne $oe) { $lines += "Errors (7d): $oe -> $ne" }
    $nl = $null; $ol = $null
    foreach ($v in $new.Drives) { if ($null -ne $v.freePct -and ($null -eq $nl -or $v.freePct -lt $nl.freePct)) { $nl = $v } }
    foreach ($v in $old.Drives) { if ($null -ne $v.freePct -and ($null -eq $ol -or $v.freePct -lt $ol.freePct)) { $ol = $v } }
    if ($nl -and $ol -and ($nl.freePct -ne $ol.freePct -or $nl.volume -ne $ol.volume)) { $lines += "Tightest drive: $($ol.volume) $($ol.freePct)% free -> $($nl.volume) $($nl.freePct)% free" }
    $nu = $new.'Updates & reboot'; $ou = $old.'Updates & reboot'
    if ($nu -and $ou) {
        if ($nu.failedUpdates30d -ne $ou.failedUpdates30d) { $lines += "Failed updates (30d): $($ou.failedUpdates30d) -> $($nu.failedUpdates30d)" }
        if ($nu.rebootPending -ne $ou.rebootPending) { $lines += "Reboot pending: $(if ($ou.rebootPending) { 'yes' } else { 'no' }) -> $(if ($nu.rebootPending) { 'yes' } else { 'no' })" }
    }
    $nc = $new.'Crashes - last 30 days'.crashCount30d; $oc = $old.'Crashes - last 30 days'.crashCount30d
    if ($null -ne $nc -and $null -ne $oc -and $nc -ne $oc) { $lines += "Blue screens (30d): $oc -> $nc" }
    # PS 5.1 ConvertFrom-Json gives $null for empty JSON arrays, so guard before counting.
    $nf = if ($null -eq $new.'Failed scheduled tasks') { 0 } else { @($new.'Failed scheduled tasks').Count }
    $of = if ($null -eq $old.'Failed scheduled tasks') { 0 } else { @($old.'Failed scheduled tasks').Count }
    if ($nf -ne $of) { $lines += "Failed scheduled tasks: $of -> $nf" }
    $ns = if ($null -eq $new.'Stopped automatic services') { 0 } else { @($new.'Stopped automatic services').Count }
    $os = if ($null -eq $old.'Stopped automatic services') { 0 } else { @($old.'Stopped automatic services').Count }
    if ($ns -ne $os) { $lines += "Stopped automatic services: $os -> $ns" }
    $nr = $new.System.ramUsedPct; $orr = $old.System.ramUsedPct
    if ($null -ne $nr -and $null -ne $orr -and $nr -ne $orr) { $lines += "RAM used: $orr% -> $nr%" }
    $nsc = $new.score; $osc = $old.score
    if ($null -ne $nsc -and $null -ne $osc -and $nsc -ne $osc) { $lines += "Health score: $osc -> $nsc" }
    if ($lines.Count -eq 0) { return "No change since last run ($($jsons[1].LastWriteTime.ToString('MM-dd HH:mm')))." }
    return ($lines -join "`n")
}

function Set-ButtonsIdle {
    if (-not $script:checkJob -and -not $script:optimizeJob) {
        $btnUpdate.Enabled = $true
        $btnDiskScan.Enabled = $true
        $btnCopySummary.Enabled = $true
        $btnCopyNet.Enabled = $true
        $btnMemTest.Enabled = $true
        if ($isAdmin) { $btnOptimize.Enabled = $true }
    }
}

function Start-Check {
    param([switch]$DiskScan)
    if ($script:checkJob -and $script:checkJob.State -eq 'Running') { return }
    if (-not (Test-Path $enginePath)) {
        $lblStatus.Text = "Engine not found: $enginePath"
        return
    }
    $btnUpdate.Enabled = $false
    $btnOptimize.Enabled = $false
    $btnCopySummary.Enabled = $false
    $btnCopyNet.Enabled = $false
    $btnMemTest.Enabled = $false
    $btnDiskScan.Enabled = $false
    if ($DiskScan) { $lblStatus.Text = 'Running health check + disk scan... this can take a few extra minutes.' }
    else { $lblStatus.Text = 'Running health check... please wait.' }
    $script:checkStartedAt = Get-Date
    $ticket = $txtTicket.Text.Trim()
    if ($ticket.Length -gt 40) { $ticket = $ticket.Substring(0, 40) }
    $script:checkJob = Start-Job -ScriptBlock $checkJobScript -ArgumentList $enginePath, $DiskScan, $ticket
}

function Start-Optimize {
    if ($CheckOnly) { return }
    if (-not $isAdmin) { return }
    if (($script:checkJob -and $script:checkJob.State -eq 'Running') -or
        ($script:optimizeJob -and $script:optimizeJob.State -eq 'Running')) { return }
    $actions = "Optimize will run these 4 actions and nothing else:`n`n1. Clear Windows Temp (C:\Windows\Temp) and your Temp folder (in-use files skipped).`n2. Flush the DNS cache.`n3. Empty the Recycle Bin.`n4. Trim SSDs only (hard drives are left alone).`n`nRun Optimize now?"
    $answer = [System.Windows.Forms.MessageBox]::Show($actions, 'Confirm Optimize', 'YesNo', 'Warning')
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $stamp = Get-Date -Format 'yyyy-MM-dd_HHmm'
    $script:optimizeLogPath = Join-Path $desktopPath "WalkUp-Optimize-$computerName-$stamp.txt"
    $script:lastLogText = ''
    $txtLog.Text = ''
    $btnUpdate.Enabled = $false
    $btnOptimize.Enabled = $false
    $btnCopySummary.Enabled = $false
    $btnCopyNet.Enabled = $false
    $btnMemTest.Enabled = $false
    $btnDiskScan.Enabled = $false
    $lblStatus.Text = 'Optimize running... progress is in the log below.'
    $script:optimizeJob = Start-Job -ScriptBlock $optimizeJobScript -ArgumentList $script:optimizeLogPath
}

# ---------- Timer: watches both jobs, refreshes the report and the log ----------

$timer.Add_Tick({
    # Check job finished?
    if ($script:checkJob) {
        $state = $script:checkJob.State
        if ($state -eq 'Completed' -or $state -eq 'Failed' -or $state -eq 'Stopped') {
            Receive-Job -Job $script:checkJob -ErrorAction SilentlyContinue | Out-Null
            Remove-Job -Job $script:checkJob -Force -ErrorAction SilentlyContinue
            $script:checkJob = $null
            $newest = Get-NewestReport
            if ($newest) {
                Show-Report $newest.FullName
                $overall = Get-ReportOverall $newest.FullName
                $fresh = $newest.LastWriteTime -ge $script:checkStartedAt.AddSeconds(-10)
                if ($fresh) {
                    if ($overall) { $lblStatus.Text = "Report ready: $overall - $($newest.Name)" }
                    else { $lblStatus.Text = "Report ready - $($newest.Name)" }
                } else {
                    $lblStatus.Text = "Showing previous report ($($newest.Name)) - the latest check wrote nothing new."
                }
            } else {
                $lblStatus.Text = 'Health check finished, but no report was found on the Desktop.'
            }
            $txtCompare.Text = Get-CompareText
            Set-ButtonsIdle
        }
    }
    # Optimize log: show new lines as the job writes them.
    if ($script:optimizeLogPath -and (Test-Path $script:optimizeLogPath)) {
        try {
            $text = [System.IO.File]::ReadAllText($script:optimizeLogPath)
            if ($text -ne $script:lastLogText) {
                $script:lastLogText = $text
                $txtLog.Text = $text
                $txtLog.SelectionStart = $txtLog.Text.Length
                $txtLog.ScrollToCaret()
            }
        } catch {
            # File is being written right now; try again next tick.
        }
    }
    # Optimize job finished?
    if ($script:optimizeJob) {
        $state = $script:optimizeJob.State
        if ($state -eq 'Completed' -or $state -eq 'Failed' -or $state -eq 'Stopped') {
            Receive-Job -Job $script:optimizeJob -ErrorAction SilentlyContinue | Out-Null
            Remove-Job -Job $script:optimizeJob -Force -ErrorAction SilentlyContinue
            $script:optimizeJob = $null
            $lblStatus.Text = "Optimize finished - log saved to $(Split-Path $script:optimizeLogPath -Leaf)"
            Set-ButtonsIdle
        }
    }
})

# ---------- Button wiring ----------

$btnUpdate.Add_Click({ Start-Check })
$btnOptimize.Add_Click({ Start-Optimize })
$btnOpen.Add_Click({ if ($script:currentReport) { Start-Process $script:currentReport } })
$btnDiskScan.Add_Click({ Start-Check -DiskScan })
$btnCopySummary.Add_Click({
    $sum = Get-HealthFiles @('WalkUp-Summary-*.txt', 'PC-Health-Summary-*.txt') | Select-Object -First 1
    if ($sum) {
        try {
            [System.Windows.Forms.Clipboard]::SetText([System.IO.File]::ReadAllText($sum.FullName))
            $lblStatus.Text = "Ticket summary copied to clipboard ($($sum.Name))."
        } catch {
            $lblStatus.Text = 'Could not copy to clipboard.'
        }
    } else {
        $lblStatus.Text = 'No summary file yet - run Update first.'
    }
})
$btnCopyNet.Add_Click({
    $newest = Get-NewestReport
    if (-not $newest) { $lblStatus.Text = 'No report yet - run Update first.'; return }
    try {
        $jsonPath = [System.IO.Path]::ChangeExtension($newest.FullName, '.json')
        $data = [System.IO.File]::ReadAllText($jsonPath) | ConvertFrom-Json
        $ip = $null
        foreach ($a in $data.Network.adapters) { if ($a.ip -and $a.ip -ne 'No IPv4') { $ip = $a.ip; break } }
        $text = if ($ip) { "$($data.computer) - $ip" } else { "$($data.computer)" }
        [System.Windows.Forms.Clipboard]::SetText($text)
        $lblStatus.Text = "Copied to clipboard: $text"
    } catch {
        $lblStatus.Text = 'Could not read the latest report.'
    }
})
$btnMemTest.Add_Click({
    try {
        Start-Process -FilePath 'mdsched.exe' -ErrorAction Stop
        $lblStatus.Text = 'Windows Memory Diagnostic opened - choose "Restart now" or check on next boot.'
    } catch {
        $lblStatus.Text = 'Could not open Windows Memory Diagnostic.'
    }
})

$form.Add_FormClosing({
    $timer.Stop()
    if ($script:checkJob) {
        Stop-Job $script:checkJob -ErrorAction SilentlyContinue
        Remove-Job $script:checkJob -Force -ErrorAction SilentlyContinue
    }
    if ($script:optimizeJob) {
        Stop-Job $script:optimizeJob -ErrorAction SilentlyContinue
        Remove-Job $script:optimizeJob -Force -ErrorAction SilentlyContinue
    }
})

# ---------- Launch ----------

if (-not $isAdmin) {
    $btnOptimize.Enabled = $false
    $lblStatus.Text = 'Not running as administrator - Optimize is disabled and checks will be limited.'
} else {
    $btnOptimize.Enabled = $true
}
if ($CheckOnly) {
    $btnOptimize.Visible = $false
    $form.Text = 'Walk-Up Diagnostics (check-only pilot)'
    $lblAdmin.Text = $lblAdmin.Text + ' - check-only mode'
}
if (-not (Test-Path $enginePath)) {
    $btnUpdate.Enabled = $false
    $btnDiskScan.Enabled = $false
    $lblStatus.Text = "Engine not found next to this app: $enginePath"
} else {
    Start-Check
}
$txtCompare.Text = Get-CompareText
$timer.Start()
[void]$form.ShowDialog()
