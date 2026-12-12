#requires -Version 5.1
<#
.SYNOPSIS
  WalkUp-Diagnostics.ps1 - Walk-Up Diagnostics: ticket-ready in three
  minutes. Read-only diagnostics for a Windows PC. Run it ON the
  problem computer. It changes nothing.

  Writes an HTML report (plus a JSON copy and a plain-text ticket
  summary) to the Desktop, then opens it. If the Desktop is not
  writable (locked-down or redirected profile), it falls back to
  Documents, then Temp, so a run always leaves its reports somewhere
  the tech can find.
  Run as administrator for the full picture (drive health, Defender status,
  some event logs). Without admin it still reports most things and marks
  what it could not read as "limited".

  How to run:
    Right-click the file -> "Run with PowerShell"
    (or from an admin prompt: powershell -ExecutionPolicy Bypass -File .\WalkUp-Diagnostics.ps1)

  What it checks (v3.5 - ideas stolen from Windows Admin Center, Tactical RMM,
  Action1, MeshCentral, Sysinternals PsTools, CrystalDiskInfo, WhoCrashed):
    System info, serial + BIOS, Windows install date + activation, uptime
    (flagged if over 30 days), CPU / RAM load, memory errors (per-stick
    status, slots used, past memory-test results, WHEA hardware errors),
    drive health + free space + SMART detail (temperature, SSD wear,
    read/write errors, power-on hours), disk errors (NTFS / controller /
    bad-block events + chkdsk, last 30 days), device problems (Device
    Manager errors), TPM / Secure Boot / BitLocker, crash history (blue
    screens + minidumps + display driver crashes, last 30 days), boot
    time + unexpected shutdowns, temporary profile logons, recent
    critical/error events (last 7 days), last Windows update + pending
    updates + failed updates (last 30 days), pending reboot, network +
    internet, remote-access readiness (RDP, WinRM, network + firewall
    profiles), installed apps (newest first), startup programs, logged-on
    users, local administrators, stopped automatic services, failed
    scheduled tasks (last 7 days), top processes, battery health (wear %,
    cycles, charge), Windows Defender status + last scan dates, graphics
    (GPU status, driver age, load snapshot, NVIDIA temp via nvidia-smi).
    Service-desk pack (v3.5): printers + spooler + stuck jobs, OneDrive
    account/process/known-folder state, domain trust (secure channel),
    Group Policy last application, user profile size, certificates
    expired or expiring within 30 days, time sync offset (Kerberos
    breaks at 5 minutes of skew), camera + microphone presence,
    pending-reboot reasons named, Windows Update last successful
    scan/install times.
    Also writes a plain-text ticket summary next to the report, and with
    -DiskScan lists the largest folders on the system drive.

  Safety: read-only. It sends nothing anywhere (only local pings + one DNS
  lookup to test connectivity), collects no user/customer data, installs
  nothing, and changes nothing on the PC. The only files it writes are
  the three reports, a temporary battery file it deletes, and a one-line
  write-test file it deletes while picking a writable report folder.
#>
param([switch]$NoOpen, [switch]$DiskScan, [string]$Ticket)  # -NoOpen: skip opening the report in the browser (for remote/detached runs); -DiskScan: also list the largest folders on the system drive (slower); -Ticket: ticket number stamped on the report and summary

$ErrorActionPreference = 'Continue'
$computer = $env:COMPUTERNAME
$stamp = Get-Date -Format 'yyyy-MM-dd_HHmm'
$reportName = "WalkUp-Report-$computer-$stamp"
$desktop = [Environment]::GetFolderPath('Desktop')
# Fleet profiles can redirect or lock the Desktop. Pick the first folder
# we can actually write to: Desktop, Documents, then Temp.
foreach ($candidate in @($desktop, [Environment]::GetFolderPath('MyDocuments'), $env:TEMP)) {
    if (-not $candidate) { continue }
    $probe = Join-Path $candidate ('.walkup-write-test-' + $PID + '.tmp')
    try {
        [IO.File]::WriteAllText($probe, 'test')
        Remove-Item $probe -Force -ErrorAction SilentlyContinue
        $desktop = $candidate
        break
    } catch { }
}
$htmlPath = Join-Path $desktop "$reportName.html"
$jsonPath  = Join-Path $desktop "$reportName.json"
$now = Get-Date

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

function Html([string]$s) { [System.Net.WebUtility]::HtmlEncode($s) }

function Safe {
    param([scriptblock]$Block)
    try { & $Block } catch { $null }
}

function FmtGB([double]$bytes) { '{0:N1} GB' -f ($bytes / 1GB) }
function FmtMB([double]$bytes) { '{0:N0} MB' -f ($bytes / 1MB) }

# Section results: name, status (ok/warn/bad/info), html body, json data
$sections = @()
$data = [ordered]@{ computer = $computer; generated = $now.ToString('yyyy-MM-dd HH:mm'); runAsAdmin = $isAdmin }

function Add-Section {
    param([string]$Title, [string]$Status, [string]$Body, $Json)
    $script:sections += @{ title = $Title; status = $Status; body = $Body }
    $script:data[$Title] = $Json
}

function TableHtml {
    param([array]$Rows)  # each row: @(name, value)
    if (-not $Rows -or $Rows.Count -eq 0) { return '<p class="muted">Nothing to show.</p>' }
    $out = '<table>'
    # PowerShell flattens @( @('a','b'), @('c','d') ) into a flat name/value
    # list when passed as an argument, so handle both shapes: a flat list
    # of strings gets chunked into pairs, nested arrays are used as-is.
    if ($Rows[0] -is [string]) {
        for ($i = 0; $i + 1 -lt $Rows.Count; $i += 2) {
            $out += "<tr><th>$(Html $Rows[$i])</th><td>$(Html $Rows[$i+1])</td></tr>"
        }
    } else {
        foreach ($r in $Rows) {
            $out += "<tr><th>$(Html $r[0])</th><td>$(Html $r[1])</td></tr>"
        }
    }
    return $out + '</table>'
}

# ---------- System ----------
$os = Safe { Get-CimInstance Win32_OperatingSystem }
$cs = Safe { Get-CimInstance Win32_ComputerSystem }
$uptime = $null
if ($os -and $os.LastBootUpTime) { $uptime = $now - $os.LastBootUpTime }
$uptimeText = if ($uptime) { '{0}d {1}h {2}m' -f $uptime.Days, $uptime.Hours, $uptime.Minutes } else { 'Unknown' }
# CPU load and RAM use: average of 3 samples, 1 second apart, so a
# one-second spike does not set the headline numbers.
$cpuSamples = @(); $ramSamples = @()
for ($i = 0; $i -lt 3; $i++) {
    $c = Safe { (Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average }
    if ($null -ne $c) { $cpuSamples += $c }
    $o = Safe { Get-CimInstance Win32_OperatingSystem }
    if ($o -and $o.TotalVisibleMemorySize -gt 0) { $ramSamples += [math]::Round((($o.TotalVisibleMemorySize - $o.FreePhysicalMemory) / $o.TotalVisibleMemorySize) * 100) }
    if ($i -lt 2) { Start-Sleep -Seconds 1 }
}
$cpuLoad = if ($cpuSamples.Count -gt 0) { [math]::Round(($cpuSamples | Measure-Object -Average).Average) } else { $null }
$ramUsedPct = if ($ramSamples.Count -gt 0) { [math]::Round(($ramSamples | Measure-Object -Average).Average) } else { $null }
$cpuText = if ($null -ne $cpuLoad) { "$([math]::Round($cpuLoad))%" } else { 'Unknown' }
$ramText = if ($null -ne $ramUsedPct) { "$ramUsedPct% used" } else { 'Unknown' }
$bios = Safe { Get-CimInstance Win32_BIOS }
$sysStatus = 'ok'
if ($ramUsedPct -ge 90 -or ($cpuLoad -ge 90)) { $sysStatus = 'warn' }
$lic = Safe { Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ef3f16059f' AND PartialProductKey IS NOT NULL" -ErrorAction Stop | Select-Object -First 1 }
$activationText = 'Unknown'
if ($lic) {
    $activationText = if ($lic.LicenseStatus -eq 1) { 'Activated' } else { "Not activated (status $($lic.LicenseStatus))" }
    if ($lic.LicenseStatus -ne 1) { $sysStatus = 'warn' }
}
if ($uptime -and $uptime.Days -ge 30) { $sysStatus = 'warn' }
$uptimeRow = $uptimeText
if ($uptime -and $uptime.Days -ge 30) { $uptimeRow = "$uptimeText - long uptime, a reboot is overdue" }
# OEM diagnostics pointer: HP, Lenovo, and Dell machines ship with a
# vendor hardware tool (HP Support Assistant, Lenovo Vantage, Dell
# SupportAssist). This check covers the Windows half; point the tech
# at the vendor tool for deep hardware tests and warranty lookup.
$oemRow = $null
$oemJson = $null
$mfr = if ($cs) { "$($cs.Manufacturer)" } else { '' }
$oem = $null
if ($mfr -match 'HP|Hewlett') { $oem = @{ vendor = 'HP'; tool = 'HP Support Assistant'; alt = 'HP PC Hardware Diagnostics'; key = 'F2'; match = 'HP Support Assistant|HP PC Hardware Diagnostics'; appx = $null } }
elseif ($mfr -match 'Lenovo') { $oem = @{ vendor = 'Lenovo'; tool = 'Lenovo Vantage'; alt = 'Lenovo Diagnostics'; key = 'F10'; match = 'Lenovo Vantage|Lenovo Diagnostics'; appx = @('*LenovoCompanion*', '*LenovoVantage*') } }
elseif ($mfr -match 'Dell') { $oem = @{ vendor = 'Dell'; tool = 'Dell SupportAssist'; alt = 'Dell diagnostics'; key = 'F12'; match = 'SupportAssist'; appx = $null } }
if ($oem) {
    $oemInstalled = $false
    $reg = Safe { Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match $oem.match } | Select-Object -First 1 }
    if ($reg) { $oemInstalled = $true }
    # Lenovo Vantage is often a Store app, which never registers in the
    # Uninstall keys, so also check the AppX packages.
    if (-not $oemInstalled -and $oem.appx) {
        foreach ($pat in $oem.appx) {
            $pkg = Safe { Get-AppxPackage -Name $pat -ErrorAction SilentlyContinue }
            if ($pkg) { $oemInstalled = $true; break }
        }
    }
    $oemState = if ($oemInstalled) { 'installed' } else { 'not found on this PC' }
    $serialText = if ($bios -and $bios.SerialNumber) { $bios.SerialNumber } else { 'unknown' }
    $oemRow = "$($oem.tool) ($oemState) - or $($oem.alt), $($oem.key) at boot. Serial $serialText for warranty lookup."
    $oemJson = @{ vendor = $oem.vendor; tool = $oem.tool; installed = $oemInstalled; bootKey = $oem.key }
}
$sysRows = @(
    @('Computer', $computer)
    @('Model', $(if ($cs) { "$($cs.Manufacturer) $($cs.Model)" } else { 'Unknown' }))
    @('Serial number', $(if ($bios -and $bios.SerialNumber) { $bios.SerialNumber } else { 'Unknown' }))
    @('BIOS', $(if ($bios -and $bios.ReleaseDate) { "$($bios.SMBIOSBIOSVersion) ($($bios.ReleaseDate.ToString('yyyy-MM-dd')))" } elseif ($bios) { "$($bios.SMBIOSBIOSVersion)" } else { 'Unknown' }))
    @('Windows', $(if ($os) { "$($os.Caption) (build $($os.BuildNumber))" } else { 'Unknown' }))
    @('Windows installed', $(if ($os -and $os.InstallDate) { $os.InstallDate.ToString('yyyy-MM-dd') } else { 'Unknown' }))
    @('Activation', $activationText)
    @('Logged-in user', $env:USERNAME)
    @('Uptime', $uptimeRow)
    @('Last boot', $(if ($os -and $os.LastBootUpTime) { $os.LastBootUpTime.ToString('yyyy-MM-dd HH:mm') } else { 'Unknown' }))
    @('CPU load (right now)', $cpuText)
    @('RAM', $ramText)
    @('Run as administrator', $(if ($isAdmin) { 'Yes' } else { 'No - some checks are limited' }))
)
if ($oemRow) { $sysRows += @('OEM diagnostics', $oemRow) }
Add-Section 'System' $sysStatus (TableHtml $sysRows) @{
    model = $(if ($cs) { "$($cs.Manufacturer) $($cs.Model)" } else { $null })
    serial = $(if ($bios -and $bios.SerialNumber) { $bios.SerialNumber } else { $null })
    windows = $(if ($os) { "$($os.Caption) (build $($os.BuildNumber))" } else { $null })
    uptime = $uptimeText; cpuLoadPct = $cpuLoad; ramUsedPct = $ramUsedPct; runAsAdmin = $isAdmin
    oemTool = $oemJson
}

# ---------- Drives ----------
$disks = Safe { Get-PhysicalDisk }
$vols = Safe { Get-Volume | Where-Object { $_.DriveLetter } }
$diskRows = @()
$diskStatus = 'ok'
$diskJson = @()
if ($disks) {
    foreach ($d in $disks) {
        $health = $d.HealthStatus
        if ($health -ne 'Healthy') { $diskStatus = 'bad' }
        $diskRows += @("Drive: $($d.FriendlyName)", "$health - $($d.MediaType), $(FmtGB $d.Size), $($d.OperationalStatus)")
        $diskJson += @{ name = $d.FriendlyName; mediaType = "$($d.MediaType)"; health = "$health"; sizeGB = [math]::Round($d.Size / 1GB, 1) }
        $rel = Safe { Get-StorageReliabilityCounter -PhysicalDisk $d -ErrorAction Stop }
        if ($rel) {
            $detail = @()
            if ($rel.Temperature -gt 0) {
                $detail += "temp $($rel.Temperature)C"
                if ($rel.Temperature -ge 70) { $diskStatus = 'bad' }
                elseif ($rel.Temperature -ge 60 -and $diskStatus -ne 'bad') { $diskStatus = 'warn' }
            }
            if ($null -ne $rel.Wear) {
                $detail += "wear $($rel.Wear)% (life left $(100 - $rel.Wear)%)"
                if ($rel.Wear -ge 90 -and $diskStatus -ne 'bad') { $diskStatus = 'warn' }
            }
            if ($rel.ReadErrorsTotal -gt 0 -or $rel.WriteErrorsTotal -gt 0) {
                $detail += "read errors $($rel.ReadErrorsTotal), write errors $($rel.WriteErrorsTotal)"
                $diskStatus = 'bad'
            }
            if ($rel.PowerOnHours -gt 0) { $detail += "power-on $($rel.PowerOnHours)h" }
            if ($detail.Count -gt 0) { $diskRows += @("SMART detail: $($d.FriendlyName)", ($detail -join ', ')) }
        }
    }
} else {
    $diskRows += @('Drive health', 'Could not read (needs admin)')
    if (-not $isAdmin) { $diskStatus = 'warn' }
}
if ($vols) {
    foreach ($v in $vols) {
        $freePct = if ($v.Size -gt 0) { [math]::Round(($v.SizeRemaining / $v.Size) * 100) } else { 0 }
        if ($freePct -lt 10) { $diskStatus = 'bad' }
        elseif ($freePct -lt 20 -and $diskStatus -ne 'bad') { $diskStatus = 'warn' }
        $diskRows += @("Volume $($v.DriveLetter): ($($v.FileSystemLabel))", "$freePct% free - $(FmtGB $v.SizeRemaining) of $(FmtGB $v.Size)")
        $diskJson += @{ volume = "$($v.DriveLetter):"; freePct = $freePct }
    }
}
Add-Section 'Drives' $diskStatus (TableHtml $diskRows) $diskJson

# ---------- Disk speed (quick read test, read-only) ----------
# Reads a chunk of the largest file in System32 and times it. Read-only:
# nothing is written, and the file is opened read-only. A slow number
# here is the answer to "this PC feels slow" when everything else
# looks fine. (BurnInTest steal, lite version.)
$speedJson = @{ file = $null; mbRead = $null; seconds = $null; mbPerSec = $null }
$speedFile = Safe { Get-ChildItem "$env:SystemRoot\System32" -File -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 1 }
if ($speedFile -and $speedFile.Length -gt 10MB) {
    $speedResult = Safe {
        $target = [math]::Min($speedFile.Length, 256MB)
        $fs = [System.IO.File]::OpenRead($speedFile.FullName)
        $buf = New-Object byte[] 1MB
        $read = 0
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($read -lt $target) {
            $n = $fs.Read($buf, 0, [math]::Min($buf.Length, $target - $read))
            if ($n -le 0) { break }
            $read += $n
        }
        $sw.Stop()
        $fs.Close()
        @{ mb = [math]::Round($read / 1MB, 1); sec = [math]::Round($sw.Elapsed.TotalSeconds, 1); mbps = [math]::Round(($read / 1MB) / $sw.Elapsed.TotalSeconds) }
    }
    if ($speedResult -and $speedResult.mbps -gt 0) {
        $speedJson = @{ file = $speedFile.Name; mbRead = $speedResult.mb; seconds = $speedResult.sec; mbPerSec = $speedResult.mbps }
        Add-Section 'Disk speed' 'info' ((TableHtml @(
            @('Read test', "$($speedResult.mb) MB read from $($speedFile.Name) in $($speedResult.sec)s")
            @('Read speed', "$($speedResult.mbps) MB/s")
        )) + '<p class="muted">Rough signal only: on repeat runs the file may come from cache and read far faster than the disk.</p>') $speedJson
    } else {
        Add-Section 'Disk speed' 'info' '<p class="muted">Could not run the read test (file locked, or too small).</p>' $speedJson
    }
} else {
    Add-Section 'Disk speed' 'info' '<p class="muted">No file large enough to test in System32.</p>' $speedJson
}

# ---------- Errors: event logs, last 7 days ----------
$since = $now.AddDays(-7)
$events = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'System', 'Application'; Level = 1, 2; StartTime = $since } `
        -MaxEvents 500 -ErrorAction Stop
}
$errStatus = 'ok'
$errBody = ''
$errJson = @{ criticalErrorCount7d = $null; errorCount7d = $null; topErrors = @(); recent = @() }
if ($events) {
    $critCount = ($events | Where-Object { $_.Level -eq 1 }).Count
    $errCount = $events.Count
    $errJson.criticalErrorCount7d = $critCount; $errJson.errorCount7d = $errCount
    if ($errCount -gt 5) { $errStatus = 'bad' } elseif ($errCount -gt 0) { $errStatus = 'warn' }
    $grouped = $events | Group-Object { "$($_.ProviderName) / $($_.Id)" } | Sort-Object Count -Descending | Select-Object -First 10
    $rows = @(
        @('Critical + error events, last 7 days', "$errCount ($critCount critical)")
    )
    foreach ($g in $grouped) {
        $latest = ($g.Group | Sort-Object TimeCreated -Descending | Select-Object -First 1)
        $msg = ([string]$latest.Message -replace '\s+', ' ').Trim()
        if ($msg.Length -gt 140) { $msg = $msg.Substring(0, 140) + '...' }
        $rows += @("$($g.Name)  (x$($g.Count))", "$($latest.TimeCreated.ToString('MM-dd HH:mm')) - $msg")
    }
    $errBody = TableHtml $rows
    $errJson.topErrors = @($grouped | ForEach-Object { @{ name = $_.Name; count = $_.Count } })
    $recent = $events | Sort-Object TimeCreated -Descending | Select-Object -First 5
    $errJson.recent = @($recent | ForEach-Object {
        @{ time = $_.TimeCreated.ToString('yyyy-MM-dd HH:mm'); source = $_.ProviderName; id = $_.Id;
           message = (([string]$_.Message -replace '\s+', ' ').Trim()) }
    })
} else {
    $errBody = '<p class="muted">Could not read the event logs (needs admin, or no errors found in the last 7 days).</p>'
    if (-not $isAdmin) { $errStatus = 'warn' }
}
Add-Section 'Errors - last 7 days' $errStatus $errBody $errJson

# ---------- Device Manager errors (yellow-bang devices) ----------
$badDevices = Safe { Get-CimInstance Win32_PnPEntity -ErrorAction Stop | Where-Object { $_.ConfigManagerErrorCode -ne 0 } }
$devStatus = 'ok'
if ($badDevices -and $badDevices.Count -gt 0) {
    $devStatus = 'warn'
    $devRows = @($badDevices | Select-Object -First 10 | ForEach-Object { @($_.Name, "error code $($_.ConfigManagerErrorCode) - $($_.Status)") })
    Add-Section 'Device problems' $devStatus (TableHtml $devRows) @($badDevices | ForEach-Object { $_.Name })
} else {
    Add-Section 'Device problems' 'ok' '<p class="muted">No devices reporting errors in Device Manager.</p>' @()
}

# ---------- TPM, Secure Boot, BitLocker ----------
$tpm = Safe { Get-Tpm -ErrorAction Stop }
$secureBoot = Safe { Confirm-SecureBootUEFI -ErrorAction Stop }
$bitlocker = Safe { Get-BitLockerVolume -ErrorAction Stop | Where-Object { $_.VolumeType -eq 'OperatingSystem' } }
$secRows = @()
$secStatus = 'info'
if ($tpm) {
    $secRows += @('TPM present', "$($tpm.TpmPresent)")
    $secRows += @('TPM ready', "$($tpm.TpmReady)")
    $secRows += @('TPM enabled', "$($tpm.TpmEnabled)")
    if ($tpm.TpmPresent -and -not $tpm.TpmReady) { $secStatus = 'warn' }
} else {
    $secRows += @('TPM', 'Could not read')
}
$secRows += @('Secure Boot', $(if ($null -ne $secureBoot) { if ($secureBoot) { 'On' } else { 'Off' } } else { 'Unknown (not UEFI, or could not read)' }))
if ($bitlocker) {
    foreach ($bl in $bitlocker) {
        $secRows += @("BitLocker $($bl.MountPoint)", "$($bl.ProtectionStatus) - $($bl.EncryptionPercentage)% encrypted")
        if ("$($bl.ProtectionStatus)" -ne 'On') { $secStatus = 'warn' }
    }
} else {
    $secRows += @('BitLocker', 'No OS volume info (needs admin, or not encrypted)')
}
Add-Section 'TPM / Secure Boot / BitLocker' $secStatus (TableHtml $secRows) @{
    tpmPresent = $(if ($tpm) { [bool]$tpm.TpmPresent } else { $null })
    tpmReady = $(if ($tpm) { [bool]$tpm.TpmReady } else { $null })
    secureBoot = $secureBoot
    bitLocker = $(if ($bitlocker) { "$($bitlocker.ProtectionStatus)" } else { $null })
}

# ---------- Graphics (GPU) ----------
$video = Safe { Get-CimInstance Win32_VideoController -ErrorAction Stop }
$gpuStatus = 'ok'
$gpuRows = @()
$gpuJson = @{ gpus = @(); loadSnapshotPct = $null }
if ($video) {
    foreach ($vc in $video) {
        $vcStatus = "$($vc.Status)"
        if ($vcStatus -ne 'OK') { $gpuStatus = 'warn' }
        $drvDate = $vc.DriverDate
        $drvText = 'Unknown'
        if ($drvDate) {
            $drvAgeDays = ($now - $drvDate).TotalDays
            $drvText = "$($vc.DriverVersion) ($($drvDate.ToString('yyyy-MM-dd')))"
            if ($drvAgeDays -gt 365 -and $gpuStatus -ne 'warn') { $gpuStatus = 'warn' }
        }
        $resText = ''
        if ($vc.CurrentHorizontalResolution -and $vc.CurrentVerticalResolution) {
            $resText = " - $($vc.CurrentHorizontalResolution)x$($vc.CurrentVerticalResolution)"
            if ($vc.CurrentRefreshRate) { $resText += " @ $($vc.CurrentRefreshRate) Hz" }
        }
        $vramText = ''
        if ($vc.AdapterRAM -and $vc.AdapterRAM -gt 0) { $vramText = ", $(FmtGB $vc.AdapterRAM) VRAM" }
        $gpuRows += @("GPU: $($vc.Name)", "$vcStatus - driver $drvText$vramText$resText")
        $gpuJson.gpus += @{ name = "$($vc.Name)"; status = $vcStatus; driver = "$($vc.DriverVersion)"; driverDate = $(if ($drvDate) { $drvDate.ToString('yyyy-MM-dd') } else { $null }) }
    }
    $gpuLoad = Safe {
        $samples = Get-Counter '\GPU Engine(*)\Utilization Percentage' -SampleInterval 1 -MaxSamples 2 -ErrorAction Stop
        $all = @()
        foreach ($s in $samples) { $all += $s.CounterSamples }
        $live = @($all | Where-Object { $_.CookedValue -gt 0 })
        if ($live.Count -gt 0) { [math]::Round(($live | Measure-Object -Property CookedValue -Maximum).Maximum) } else { $null }
    }
    if ($null -ne $gpuLoad) {
        $gpuRows += @('GPU load (1s snapshot)', "$gpuLoad% peak engine")
        $gpuJson.loadSnapshotPct = $gpuLoad
    }
    $nv = Safe {
        $out = & nvidia-smi --query-gpu=temperature.gpu,utilization.gpu,memory.used,memory.total --format=csv,noheader 2>$null
        if ($out) { ($out -split ',') | ForEach-Object { $_.Trim() } } else { $null }
    }
    if ($nv -and $nv.Count -ge 4) {
        $gpuRows += @('NVIDIA (nvidia-smi)', "temp $($nv[0])C, load $($nv[1]), VRAM $($nv[2]) of $($nv[3])")
        $gpuJson['nvidia'] = "temp $($nv[0])C, load $($nv[1]), VRAM $($nv[2]) / $($nv[3])"
        $nvTemp = Safe { [int]($nv[0] -replace '\D', '') }
        if ($nvTemp -and $nvTemp -ge 85) { $gpuStatus = 'warn' }
    }
    Add-Section 'Graphics (GPU)' $gpuStatus (TableHtml $gpuRows) $gpuJson
} else {
    Add-Section 'Graphics (GPU)' 'info' '<p class="muted">Could not read graphics adapters.</p>' $gpuJson
}

# ---------- Temperatures (thermal zones; HWiNFO/Speccy steal, native version) ----------
# Windows exposes motherboard thermal zones but not CPU core temps, so
# this is what we can read without extra software. Drive temperatures
# are in the Drives section.
$zones = Safe { Get-CimInstance -Namespace root/WMI -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop }
$tempRows = @()
$tempJson = @{ zones = @() }
$tempStatus = 'info'
if ($zones) {
    foreach ($z in $zones) {
        $c = [math]::Round($z.CurrentTemperature / 10 - 273.15, 1)
        $tempRows += @("Thermal zone: $($z.InstanceName)", "$c C")
        $tempJson.zones += @{ name = "$($z.InstanceName)"; tempC = $c }
        if ($c -ge 80) { $tempStatus = 'warn' }
    }
    $tempRows += @('Note', 'These are motherboard thermal zones, not CPU core temperatures. Windows does not expose core temps without extra software.')
} else {
    $tempRows += @('Thermal zones', 'Could not read (not exposed on this PC)')
}
Add-Section 'Temperatures' $tempStatus (TableHtml $tempRows) $tempJson

# ---------- Crashes: blue screens + minidumps, last 30 days (WhoCrashed steal) ----------
$crashSince = $now.AddDays(-30)
$crashes = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'BugCheck'; Id = 1001; StartTime = $crashSince } `
        -MaxEvents 100 -ErrorAction Stop
}
$minidumps = Safe { Get-ChildItem "$env:SystemRoot\Minidump\*.dmp" -ErrorAction Stop | Sort-Object LastWriteTime -Descending }
$dispCrashes = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Display'; Id = 4101; StartTime = $crashSince } `
        -MaxEvents 50 -ErrorAction Stop
}
$crashStatus = 'ok'
$crashRows = @()
$crashJson = @{ crashCount30d = 0; minidumpCount = 0; displayCrashes30d = 0 }
if ($crashes -or $minidumps -or $dispCrashes) {
    $cCount = if ($crashes) { $crashes.Count } else { 0 }
    $crashJson.crashCount30d = $cCount
    $crashJson.minidumpCount = if ($minidumps) { $minidumps.Count } else { 0 }
    $lastCrash = if ($crashes) { ($crashes | Sort-Object TimeCreated -Descending | Select-Object -First 1) } else { $null }
    if ($lastCrash -and $lastCrash.TimeCreated -gt $now.AddDays(-7)) { $crashStatus = 'bad' }
    elseif ($cCount -gt 0) { $crashStatus = 'warn' }
    $crashRows += @('Blue screens, last 30 days', "$cCount")
    if ($lastCrash) {
        $cMsg = ([string]$lastCrash.Message -replace '\s+', ' ').Trim()
        $code = [regex]::Match($cMsg, '0x[0-9a-fA-F]+')
        if ($code.Success) { $cMsg = "Stop code $($code.Value) - $cMsg"; $crashJson['lastStopCode'] = $code.Value }
        if ($cMsg.Length -gt 140) { $cMsg = $cMsg.Substring(0, 140) + '...' }
        $crashRows += @('Most recent crash', "$($lastCrash.TimeCreated.ToString('yyyy-MM-dd HH:mm')) - $cMsg")
    }
    if ($minidumps) {
        $crashRows += @('Minidump files', "$($minidumps.Count) in C:\Windows\Minidump")
        foreach ($md in ($minidumps | Select-Object -First 5)) {
            $crashRows += @($md.Name, "$($md.LastWriteTime.ToString('yyyy-MM-dd HH:mm')) - $(FmtMB $md.Length)")
        }
    }
    if ($dispCrashes) {
        $crashJson['displayCrashes30d'] = $dispCrashes.Count
        if ($crashStatus -eq 'ok') { $crashStatus = 'warn' }
        $crashRows += @('Display driver crashes, last 30 days', "$($dispCrashes.Count)")
        $latestDc = ($dispCrashes | Sort-Object TimeCreated -Descending | Select-Object -First 1)
        $dcMsg = ([string]$latestDc.Message -replace '\s+', ' ').Trim()
        if ($dcMsg.Length -gt 140) { $dcMsg = $dcMsg.Substring(0, 140) + '...' }
        $crashRows += @('Most recent display crash', "$($latestDc.TimeCreated.ToString('yyyy-MM-dd HH:mm')) - $dcMsg")
    }
    Add-Section 'Crashes - last 30 days' $crashStatus (TableHtml $crashRows) $crashJson
} elseif ($isAdmin) {
    Add-Section 'Crashes - last 30 days' 'ok' '<p class="muted">No blue screens, display crashes, or minidumps in the last 30 days.</p>' $crashJson
} else {
    $crashJson.crashCount30d = $null; $crashJson.minidumpCount = $null; $crashJson.displayCrashes30d = $null
    Add-Section 'Crashes - last 30 days' 'warn' '<p class="muted">Could not read the crash logs (needs admin).</p>' $crashJson
}

function Get-BootSeconds($ev) {
    $ms = $null
    if ($ev.Message) {
        $mm = [regex]::Match($ev.Message, 'Boot Duration\s*:\s*(\d+)')
        if ($mm.Success) { $ms = [int]$mm.Groups[1].Value }
    }
    if (-not $ms) {
        $x = Safe { [xml]$ev.ToXml() }
        if ($x -and $x.Event.EventData.Data) {
            $node = @($x.Event.EventData.Data | Where-Object { $_.Name -eq 'BootDuration' -or $_.Name -eq 'BootTime' }) | Select-Object -First 1
            if ($node -and $node.'#text' -match '^\d+$') { $ms = [int]$node.'#text' }
        }
    }
    if ($ms) { [math]::Round($ms / 1000, 1) } else { $null }
}

# ---------- Boot time + unexpected shutdowns ----------
$bootEvents = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Diagnostics-Performance/Operational'; Id = 100; StartTime = $now.AddDays(-30) } `
        -MaxEvents 50 -ErrorAction Stop
}
$shutdowns = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 6008; StartTime = $now.AddDays(-30) } `
        -MaxEvents 50 -ErrorAction Stop
}
$bootStatus = 'ok'
$bootRows = @()
$bootJson = @{ lastBootSeconds = $null; slowBoots30d = $null; unexpectedShutdowns30d = $null }
if ($bootEvents) {
    $latestBoot = ($bootEvents | Sort-Object TimeCreated -Descending | Select-Object -First 1)
    $lastBootSec = Get-BootSeconds $latestBoot
    $bootJson.lastBootSeconds = $lastBootSec
    $slowCount = 0
    foreach ($b in $bootEvents) { $s = Get-BootSeconds $b; if ($s -and $s -gt 60) { $slowCount++ } }
    $bootJson.slowBoots30d = $slowCount
    if ($lastBootSec) {
        $bootRows += @('Last boot time', "$lastBootSec seconds ($($latestBoot.TimeCreated.ToString('yyyy-MM-dd HH:mm')))")
        if ($lastBootSec -gt 120) { $bootStatus = 'bad' }
        elseif ($lastBootSec -gt 60) { $bootStatus = 'warn' }
    }
    if ($slowCount -gt 0) { $bootRows += @('Slow boots (over 60s), last 30 days', "$slowCount of $($bootEvents.Count)") }
}
if ($shutdowns) {
    $bootJson.unexpectedShutdowns30d = $shutdowns.Count
    $bootRows += @('Unexpected shutdowns, last 30 days', "$($shutdowns.Count)")
    if ($shutdowns.Count -gt 0 -and $bootStatus -eq 'ok') { $bootStatus = 'warn' }
    $latestSd = ($shutdowns | Sort-Object TimeCreated -Descending | Select-Object -First 1)
    $bootRows += @('Most recent unexpected shutdown', "$($latestSd.TimeCreated.ToString('yyyy-MM-dd HH:mm'))")
} elseif ($isAdmin) {
    # Get-WinEvent throws when no events match, so on an admin run a
    # null result means zero unexpected shutdowns, not "unknown".
    $bootJson.unexpectedShutdowns30d = 0
}
if ($bootRows.Count -eq 0) {
    if ($isAdmin) {
        Add-Section 'Boot & shutdown' 'ok' '<p class="muted">No boot-time or unexpected-shutdown data in the last 30 days.</p>' $bootJson
    } else {
        Add-Section 'Boot & shutdown' 'warn' '<p class="muted">Could not read boot performance data (needs admin).</p>' $bootJson
    }
} else {
    Add-Section 'Boot & shutdown' $bootStatus (TableHtml $bootRows) $bootJson
}

# ---------- Temporary profile logons ----------
$tempProfiles = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = 1511, 1515; StartTime = $now.AddDays(-30) } `
        -MaxEvents 50 -ErrorAction Stop
}
if ($tempProfiles) {
    $tpRows = @()
    $tpRows += @('Temporary profile logons, last 30 days', "$($tempProfiles.Count)")
    $latestTp = ($tempProfiles | Sort-Object TimeCreated -Descending | Select-Object -First 1)
    $tpMsg = ([string]$latestTp.Message -replace '\s+', ' ').Trim()
    if ($tpMsg.Length -gt 140) { $tpMsg = $tpMsg.Substring(0, 140) + '...' }
    $tpRows += @('Most recent', "$($latestTp.TimeCreated.ToString('yyyy-MM-dd HH:mm')) - $tpMsg")
    Add-Section 'Profile problems' 'bad' (TableHtml $tpRows) @{ tempProfileLogons30d = $tempProfiles.Count }
} else {
    Add-Section 'Profile problems' 'ok' '<p class="muted">No temporary-profile logons in the last 30 days.</p>' @{ tempProfileLogons30d = 0 }
}

# ---------- Memory errors (RAM) ----------
$memSticks = Safe { Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop }
$mdResults = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results'; Id = 1101, 1201; StartTime = $now.AddDays(-30) } `
        -MaxEvents 20 -ErrorAction Stop
}
$whea = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; Id = 18, 19, 20; StartTime = $now.AddDays(-30) } `
        -MaxEvents 100 -ErrorAction Stop
}
$memStatus = 'ok'
$memRows = @()
$memJson = @{ sticks = @(); sticksNotOk = 0; memoryTestRuns30d = $null; memoryTestErrors = $null; wheaCount30d = $null }
if ($memSticks) {
    foreach ($s in $memSticks) {
        $st = "$($s.Status)"
        # Win32_PhysicalMemory.Status is blank on many systems - blank
        # means unknown, not bad. Only a real non-OK value warns.
        if ($st -and $st -ne 'OK') { $memStatus = 'warn' }
        $stText = if ($st) { $st } else { 'Unknown' }
        $memRows += @("RAM stick: $($s.DeviceLocator)", "$stText - $(FmtGB $s.Capacity), $($s.Speed) MHz, $($s.Manufacturer) $($s.PartNumber)")
        $memJson.sticks += @{ slot = "$($s.DeviceLocator)"; status = $stText; sizeGB = [math]::Round($s.Capacity / 1GB, 1) }
    }
    $memJson.sticksNotOk = @($memSticks | Where-Object { "$($_.Status)" -and "$($_.Status)" -ne 'OK' }).Count
}
$memArray = Safe { Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction Stop }
if ($memArray) {
    $totalSlots = ($memArray | Measure-Object -Property MemoryDevices -Sum).Sum
    $usedSlots = if ($memSticks) { $memSticks.Count } else { 0 }
    $memRows += @('Memory slots', "$usedSlots of $totalSlots used")
}
if ($mdResults) {
    $memJson.memoryTestRuns30d = $mdResults.Count
    $errRuns = @($mdResults | Where-Object { $_.Message -match 'hardware errors' })
    $memJson.memoryTestErrors = $errRuns.Count
    if ($errRuns.Count -gt 0) { $memStatus = 'bad' }
    $latestMd = ($mdResults | Sort-Object TimeCreated -Descending | Select-Object -First 1)
    $mdMsg = ([string]$latestMd.Message -replace '\s+', ' ').Trim()
    if ($mdMsg.Length -gt 140) { $mdMsg = $mdMsg.Substring(0, 140) + '...' }
    $memRows += @('Windows Memory Diagnostic, last 30 days', "$($mdResults.Count) run(s), $($errRuns.Count) found errors")
    $memRows += @('Most recent memory test', "$($latestMd.TimeCreated.ToString('yyyy-MM-dd HH:mm')) - $mdMsg")
} else {
    $memRows += @('Windows Memory Diagnostic, last 30 days', 'No test runs logged (mdsched needs a reboot to run)')
}
if ($whea) {
    $memJson.wheaCount30d = $whea.Count
    $uncorrected = @($whea | Where-Object { $_.Id -eq 18 })
    if ($uncorrected.Count -gt 0) { $memStatus = 'bad' }
    elseif ($whea.Count -gt 0 -and $memStatus -ne 'bad') { $memStatus = 'warn' }
    $memRows += @('Hardware errors (WHEA), last 30 days', "$($whea.Count) ($($uncorrected.Count) uncorrected)")
    $wTop = $whea | Group-Object { "$($_.ProviderName) / $($_.Id)" } | Sort-Object Count -Descending | Select-Object -First 3
    foreach ($g in $wTop) {
        $latest = ($g.Group | Sort-Object TimeCreated -Descending | Select-Object -First 1)
        $wMsg = ([string]$latest.Message -replace '\s+', ' ').Trim()
        if ($wMsg.Length -gt 140) { $wMsg = $wMsg.Substring(0, 140) + '...' }
        $memRows += @("$($g.Name) (x$($g.Count))", "$($latest.TimeCreated.ToString('MM-dd HH:mm')) - $wMsg")
    }
}
if (-not $memSticks -and -not $mdResults -and -not $whea -and -not $isAdmin) { $memStatus = 'warn' }
$memBody = (TableHtml $memRows) + '<p class="muted">Note: a full memory test needs a reboot (mdsched). This section reports past test results, per-stick status, and hardware errors Windows already logged. For a deeper test, MemTest86 Free boots from USB outside Windows: https://www.memtest86.com/</p>'
Add-Section 'Memory errors' $memStatus $memBody $memJson

# ---------- Disk errors: NTFS / controller / bad blocks, last 30 days ----------
$diskErrIds = 7, 11, 51, 55, 98, 129, 140, 153, 154
$diskErrs = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = $diskErrIds; StartTime = $now.AddDays(-30) } `
        -MaxEvents 200 -ErrorAction Stop
}
$chkdsk = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Microsoft-Windows-Wininit'; Id = 1001; StartTime = $now.AddDays(-30) } `
        -MaxEvents 20 -ErrorAction Stop
}
$dErrStatus = 'ok'
$dErrRows = @()
$dErrJson = @{ diskErrorCount30d = $null; chkdskRuns30d = $null }
if ($diskErrs) {
    $dErrJson.diskErrorCount30d = $diskErrs.Count
    $badIds = 7, 11, 55, 98
    $recentBad = @($diskErrs | Where-Object { $badIds -contains $_.Id -and $_.TimeCreated -gt $now.AddDays(-7) })
    if ($recentBad.Count -gt 0) { $dErrStatus = 'bad' } else { $dErrStatus = 'warn' }
    $dErrRows += @('Disk errors, last 30 days', "$($diskErrs.Count)")
    $dGroups = $diskErrs | Group-Object { "$($_.ProviderName) / $($_.Id)" } | Sort-Object Count -Descending | Select-Object -First 10
    foreach ($g in $dGroups) {
        $latest = ($g.Group | Sort-Object TimeCreated -Descending | Select-Object -First 1)
        $dMsg = ([string]$latest.Message -replace '\s+', ' ').Trim()
        if ($dMsg.Length -gt 140) { $dMsg = $dMsg.Substring(0, 140) + '...' }
        $dErrRows += @("$($g.Name) (x$($g.Count))", "$($latest.TimeCreated.ToString('MM-dd HH:mm')) - $dMsg")
    }
}
if ($chkdsk) {
    $dErrJson.chkdskRuns30d = $chkdsk.Count
    $latestCk = ($chkdsk | Sort-Object TimeCreated -Descending | Select-Object -First 1)
    $ckMsg = ([string]$latestCk.Message -replace '\s+', ' ').Trim()
    if ($ckMsg.Length -gt 200) { $ckMsg = $ckMsg.Substring(0, 200) + '...' }
    $dErrRows += @('Last chkdsk result', "$($latestCk.TimeCreated.ToString('yyyy-MM-dd HH:mm')) - $ckMsg")
}
if ($dErrRows.Count -eq 0) {
    if ($isAdmin) {
        Add-Section 'Disk errors - last 30 days' 'ok' '<p class="muted">No NTFS, controller, or bad-block errors in the last 30 days, and no chkdsk runs logged.</p>' $dErrJson
    } else {
        Add-Section 'Disk errors - last 30 days' 'warn' '<p class="muted">Could not read the disk-error logs (needs admin).</p>' $dErrJson
    }
} else {
    Add-Section 'Disk errors - last 30 days' $dErrStatus (TableHtml $dErrRows) $dErrJson
}

# ---------- Updates & pending reboot ----------
$hotfix = Safe { Get-HotFix | Sort-Object InstalledOn -Descending | Select-Object -First 1 }
$rebootKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
    'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
)
$pendingReboot = $false
$rebootReasons = @()
if (Test-Path $rebootKeys[0]) { $pendingReboot = $true; $rebootReasons += 'Component Based Servicing (CBS)' }
if (Test-Path $rebootKeys[1]) { $pendingReboot = $true; $rebootReasons += 'Windows Update' }
$pendingRename = Safe { (Get-ItemProperty $rebootKeys[2] -Name PendingFileRenameOperations -ErrorAction Stop) -ne $null }
if ($pendingRename) { $pendingReboot = $true; $rebootReasons += 'Pending file rename operations' }
# SCCM/ConfigMgr client keeps its own reboot-pending flag. No client
# means the namespace does not exist and Safe returns null.
$sccmReboot = Safe {
    $ccmUtil = [wmiclass]'\\.\root\ccm\ClientSDK:CCM_ClientUtilities'
    $ccmResult = $ccmUtil.DetermineIfRebootPending()
    [bool]$ccmResult.RebootPending
}
if ($sccmReboot) { $pendingReboot = $true; $rebootReasons += 'SCCM/ConfigMgr client' }
$pendingUpdates = $null
$updTimedOut = $false
try {
    $pendingTitles = @()
    # The update search can hang on a loaded or stuck Windows Update
    # service, so run it in a job and give up after 120 seconds. The job
    # returns the count and the first 10 titles, so the report can name
    # the pending updates instead of just counting them.
    $job = Start-Job -ScriptBlock {
        $session = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $updates = $searcher.Search('IsInstalled=0').Updates
        @{ count = $updates.Count; titles = @($updates | Select-Object -First 10 | ForEach-Object { "$($_.Title)" }) }
    }
    if (Wait-Job $job -Timeout 120) {
        $updResult = Receive-Job $job
        $pendingUpdates = $updResult.count
        $pendingTitles = @($updResult.titles)
    } else { $updTimedOut = $true }
    Remove-Job $job -Force -ErrorAction SilentlyContinue
} catch { $pendingUpdates = $null }
$failedUpd = Safe {
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WindowsUpdateClient'; Id = 20; StartTime = $now.AddDays(-30) } `
        -MaxEvents 100 -ErrorAction Stop
}
$failedUpdCount = if ($failedUpd) { $failedUpd.Count } else { 0 }
# Last successful update scan/install. A machine that has not completed
# a scan in weeks is not patched, whatever the pending count says.
$wuDetectText = Safe { (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\Results\Detect' -Name LastSuccessTime -ErrorAction Stop).LastSuccessTime }
$wuInstallText = Safe { (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\Results\Install' -Name LastSuccessTime -ErrorAction Stop).LastSuccessTime }
$wuDetect = Safe { [datetime]::Parse("$wuDetectText") }
$wuInstall = Safe { [datetime]::Parse("$wuInstallText") }
$wuDetectAgeDays = if ($wuDetect) { [math]::Round(($now - $wuDetect).TotalDays, 1) } else { $null }
$updStatus = 'ok'
if ($pendingReboot) { $updStatus = 'warn' }
if ($null -ne $pendingUpdates -and $pendingUpdates -gt 10) { $updStatus = 'warn' }
if ($failedUpdCount -gt 0) { $updStatus = 'warn' }
if ($null -ne $wuDetectAgeDays -and $wuDetectAgeDays -gt 14) { $updStatus = 'warn' }
$updRows = @(
    @('Last installed update', $(if ($hotfix) { "$($hotfix.HotFixID) - $($hotfix.InstalledOn.ToString('yyyy-MM-dd'))" } else { 'Unknown' }))
    @('Pending updates', $(if ($null -ne $pendingUpdates) { "$pendingUpdates" } elseif ($updTimedOut) { 'Unknown (search timed out)' } else { 'Unknown (could not check)' }))
    @('Reboot pending', $(if ($pendingReboot) { 'Yes' } else { 'No' }))
    @('Failed updates, last 30 days', "$failedUpdCount")
    @('Last successful update scan', $(if ($wuDetect) { "$($wuDetect.ToString('yyyy-MM-dd HH:mm')) ($wuDetectAgeDays day(s) ago)" } else { 'Unknown (no scan on record)' }))
    @('Last successful update install', $(if ($wuInstall) { $wuInstall.ToString('yyyy-MM-dd HH:mm') } else { 'Unknown (no install on record)' }))
)
if ($rebootReasons.Count -gt 0) { $updRows += @('Reboot reasons', ($rebootReasons -join '; ')) }
if ($pendingTitles.Count -gt 0) {
    $short = @($pendingTitles | ForEach-Object { if ($_.Length -gt 100) { $_.Substring(0, 100) + '...' } else { $_ } })
    $updRows += @('Pending update titles', ($short -join '; '))
}
Add-Section 'Updates & reboot' $updStatus (TableHtml $updRows) @{
    lastUpdate = $(if ($hotfix) { "$($hotfix.HotFixID) $($hotfix.InstalledOn.ToString('yyyy-MM-dd'))" } else { $null })
    pendingUpdates = $pendingUpdates; pendingTitles = @($pendingTitles); timedOut = $updTimedOut; rebootPending = $pendingReboot; rebootReasons = @($rebootReasons); failedUpdates30d = $failedUpdCount
    lastDetectSuccess = $(if ($wuDetect) { $wuDetect.ToString('yyyy-MM-dd HH:mm') } else { $null }); detectAgeDays = $wuDetectAgeDays
    lastInstallSuccess = $(if ($wuInstall) { $wuInstall.ToString('yyyy-MM-dd HH:mm') } else { $null })
}

# ---------- Network ----------
$adapters = Safe { Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } }
$netRows = @()
$netStatus = 'ok'
$netJson = @{ adapters = @(); mappedDrives = @(); gatewayPing = $null; internetPing = $null; dns = $null }
$gateway = $null
if ($adapters) {
    foreach ($a in $adapters) {
        $cfg = Safe { Get-NetIPConfiguration -InterfaceIndex $a.ifIndex }
        $ip = if ($cfg -and $cfg.IPv4Address) { $cfg.IPv4Address.IPAddress } else { 'No IPv4' }
        $gw = if ($cfg -and $cfg.IPv4DefaultGateway) { $cfg.IPv4DefaultGateway.NextHop } else { '' }
        if ($gw) { $gateway = $gw }
        $dns = if ($cfg -and $cfg.DNSServer) { ($cfg.DNSServer.ServerAddresses -join ', ') } else { '' }
        $netRows += @("Adapter: $($a.Name)", "$ip - $($a.LinkSpeed), gateway $gw, DNS $dns")
        $netJson.adapters += @{ name = $a.Name; ip = $ip; gateway = $gw }
    }
} else {
    $netRows += @('Network adapters', 'No adapter up, or could not read')
    $netStatus = 'bad'
}
$mapped = Safe { Get-PSDrive -PSProvider FileSystem -ErrorAction Stop | Where-Object { $_.DisplayRoot } }
if ($mapped) {
    foreach ($m in $mapped) {
        $netRows += @("Mapped drive $($m.Name):", "$($m.DisplayRoot)")
        $netJson.mappedDrives += "$($m.Name): $($m.DisplayRoot)"
    }
}
if ($gateway) {
    $gwOk = Safe { Test-Connection -ComputerName $gateway -Count 1 -Quiet -ErrorAction Stop }
    $netJson.gatewayPing = [bool]$gwOk
    if (-not $gwOk) { $netStatus = 'bad' }
    $netRows += @('Ping gateway', $(if ($gwOk) { 'OK' } else { 'FAILED' }))
}
$inetOk = Safe { Test-Connection -ComputerName 8.8.8.8 -Count 1 -Quiet -ErrorAction Stop }
$netJson.internetPing = [bool]$inetOk
if (-not $inetOk) { $netStatus = 'bad' }
$netRows += @('Ping internet (8.8.8.8)', $(if ($inetOk) { 'OK' } else { 'FAILED' }))
$dnsOk = Safe { [bool](Resolve-DnsName -Name 'www.google.com' -ErrorAction Stop) }
$netJson.dns = [bool]$dnsOk
if (-not $dnsOk) { $netStatus = 'bad' }
$netRows += @('DNS resolve (google.com)', $(if ($dnsOk) { 'OK' } else { 'FAILED' }))
Add-Section 'Network' $netStatus (TableHtml $netRows) $netJson

# ---------- Remote access readiness (MeshCentral / Windows Admin Center steal) ----------
$rdpVal = Safe { (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -ErrorAction Stop).fDenyTSConnections }
$rdpOn = ($rdpVal -eq 0)
$winrmSvc = Safe { Get-Service WinRM -ErrorAction Stop }
$connProfiles = Safe { Get-NetConnectionProfile -ErrorAction Stop }
$fwProfiles = Safe { Get-NetFirewallProfile -ErrorAction Stop }
$raRows = @()
$raStatus = 'info'
$raRows += @('Remote Desktop (RDP)', $(if ($rdpOn) { 'Enabled - you can remote in' } else { 'Disabled' }))
$raRows += @('WinRM service', $(if ($winrmSvc) { "$($winrmSvc.Status)" } else { 'Unknown' }))
$publicNet = $false
if ($connProfiles) {
    foreach ($cp in $connProfiles) {
        $raRows += @("Network: $($cp.Name)", "$($cp.NetworkCategory) - $($cp.InterfaceAlias)")
        if ("$($cp.NetworkCategory)" -eq 'Public') { $publicNet = $true }
    }
}
if ($fwProfiles) {
    foreach ($fp in $fwProfiles) {
        $raRows += @("Firewall: $($fp.Name)", $(if ($fp.Enabled) { 'On' } else { 'OFF' }))
    }
}
if ($rdpOn -and $publicNet) { $raStatus = 'warn' }
Add-Section 'Remote access' $raStatus (TableHtml $raRows) @{
    rdpEnabled = [bool]$rdpOn; winRM = $(if ($winrmSvc) { "$($winrmSvc.Status)" } else { $null }); publicNetwork = $publicNet
}

# ---------- Listening ports (SIW steal) ----------
# Which TCP ports are listening, and which process owns each. Read-only.
$listeners = Safe { Get-NetTCPConnection -State Listen -ErrorAction Stop | Sort-Object LocalPort }
$listenRows = @()
$listenJson = @()
if ($listeners) {
    foreach ($l in ($listeners | Select-Object -First 15)) {
        $proc = Safe { (Get-Process -Id $l.OwningProcess -ErrorAction Stop).ProcessName }
        $who = if ($proc) { $proc } else { "PID $($l.OwningProcess)" }
        $listenRows += @("Port $($l.LocalPort) ($($l.LocalAddress))", "process $who")
        $listenJson += @{ port = $l.LocalPort; process = $who }
    }
    if ($listeners.Count -gt 15) { $listenRows += @('More listening ports', "$($listeners.Count - 15) more (showing 15)") }
    Add-Section 'Listening ports' 'info' (TableHtml $listenRows) $listenJson
} else {
    Add-Section 'Listening ports' 'info' '<p class="muted">No listening TCP ports found, or could not read them.</p>' @()
}

# ---------- Stopped automatic services ----------
# Trigger-start services stop by design, so they are not a problem. The
# TriggerInfo registry key marks them; without admin it cannot be read and
# the service stays listed (same as before).
$stopped = Safe {
    Get-Service | Where-Object { $_.StartType -eq 'Automatic' -and $_.Status -ne 'Running' } |
        Where-Object { -not (Test-Path "HKLM:\SYSTEM\CurrentControlSet\Services\$($_.Name)\TriggerInfo") } |
        Select-Object -First 10
}
$svcStatus = 'ok'
$svcBody = ''
if ($stopped -and $stopped.Count -gt 0) {
    $svcStatus = 'warn'
    $svcBody = TableHtml @($stopped | ForEach-Object { @($_.DisplayName, "$($_.Status) - start type $($_.StartType)") })
} else {
    $svcBody = '<p class="muted">No stopped automatic services (trigger-start services excluded - they stop by design).</p>'
}
Add-Section 'Stopped automatic services' $svcStatus $svcBody @($stopped | ForEach-Object { $_.Name })

# ---------- Installed apps, newest first (Windows Admin Center / Action1 steal) ----------
$uninstallPaths = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
$appsRaw = Safe { Get-ItemProperty $uninstallPaths -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName } }
$appRows = @()
$appJson = @{ totalInstalled = $null; newest = @(); installedLast7d = 0 }
if ($appsRaw) {
    $appList = @()
    foreach ($a in $appsRaw) {
        $d = $null
        if ($a.InstallDate -match '^\d{8}$') {
            $d = Safe { [datetime]::ParseExact($a.InstallDate, 'yyyyMMdd', $null) }
        }
        $appList += @{ name = "$($a.DisplayName)"; version = "$($a.DisplayVersion)"; date = $d }
    }
    $sorted = $appList | Sort-Object { if ($_.date) { $_.date } else { [datetime]'1900-01-01' } } -Descending
    $recentApps = @($sorted | Where-Object { $_.date -and $_.date -gt $now.AddDays(-7) })
    $appJson.totalInstalled = $appList.Count
    $appJson.installedLast7d = $recentApps.Count
    $appRows += @('Installed applications', "$($appList.Count) total, $($recentApps.Count) installed in the last 7 days")
    foreach ($a in ($sorted | Select-Object -First 15)) {
        $dText = if ($a.date) { $a.date.ToString('yyyy-MM-dd') } else { 'date unknown' }
        $appRows += @($a.name, "$($a.version) - installed $dText")
    }
    $appJson.newest = @($sorted | Select-Object -First 15 | ForEach-Object { $_.name })
    Add-Section 'Installed apps' 'info' (TableHtml $appRows) $appJson
} else {
    Add-Section 'Installed apps' 'info' '<p class="muted">Could not read the installed-apps list.</p>' $appJson
}

# ---------- Startup programs (Task Manager steal) ----------
$startup = Safe { Get-CimInstance Win32_StartupCommand -ErrorAction Stop | Select-Object -First 15 }
if ($startup) {
    $stRows = @($startup | ForEach-Object { @($_.Name, "$($_.Location) - $($_.User)") })
    Add-Section 'Startup programs' 'info' (TableHtml $stRows) @($startup | ForEach-Object { $_.Name })
} else {
    Add-Section 'Startup programs' 'info' '<p class="muted">No startup programs found, or could not read them.</p>' @()
}

# ---------- Logged-on users (PsTools PsLoggedOn steal) ----------
$logonProfiles = Safe { Get-CimInstance Win32_NetworkLoginProfile -ErrorAction Stop | Where-Object { $_.LastLogon } | Sort-Object LastLogon -Descending | Select-Object -First 5 }
$userRows = @(@('Currently logged in', $env:USERNAME))
if ($logonProfiles) {
    foreach ($lp in $logonProfiles) {
        $userRows += @($lp.Name, "last logon $($lp.LastLogon.ToString('yyyy-MM-dd HH:mm'))")
    }
}
Add-Section 'Users' 'info' (TableHtml $userRows) @($logonProfiles | ForEach-Object { $_.Name })

# ---------- Local administrators ----------
$localAdmins = Safe { Get-LocalGroupMember -Group 'Administrators' -ErrorAction Stop }
if ($localAdmins) {
    $laRows = @($localAdmins | ForEach-Object { @($_.Name, "$($_.ObjectClass) - $($_.PrincipalSource)") })
    Add-Section 'Local administrators' 'info' (TableHtml $laRows) @($localAdmins | ForEach-Object { $_.Name })
} else {
    Add-Section 'Local administrators' 'info' '<p class="muted">Could not read the Administrators group (needs admin).</p>' @()
}

# ---------- Failed scheduled tasks, last 7 days (Windows Admin Center steal) ----------
$taskSince = $now.AddDays(-7)
$failedTasks = Safe {
    Get-ScheduledTask -ErrorAction Stop | ForEach-Object {
        $t = $_
        $info = Safe { Get-ScheduledTaskInfo -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction Stop }
        # 267008-267016 are scheduler states (ready/running/never run/terminated),
        # not failures. Microsoft maintenance tasks fail routinely with COM noise,
        # so only application tasks are listed.
        if ($info -and $info.LastRunTime -and $info.LastRunTime -gt $taskSince -and $info.LastTaskResult -ne 0 -and ($info.LastTaskResult -lt 267008 -or $info.LastTaskResult -gt 267016) -and $t.TaskPath -notlike '\Microsoft\Windows\*') {
            @{ name = $t.TaskName; path = $t.TaskPath; lastRun = $info.LastRunTime; result = $info.LastTaskResult }
        }
    }
}
$taskStatus = 'ok'
if ($failedTasks -and $failedTasks.Count -gt 0) {
    $taskStatus = 'warn'
    $tRows = @($failedTasks | ForEach-Object { @($_.name, ("last ran {0}, result 0x{1:X}" -f $_.lastRun.ToString('yyyy-MM-dd HH:mm'), $_.result)) })
    Add-Section 'Failed scheduled tasks' $taskStatus (TableHtml $tRows) @($failedTasks | ForEach-Object { $_.name })
} else {
    Add-Section 'Failed scheduled tasks' $taskStatus '<p class="muted">No failed scheduled tasks in the last 7 days (Microsoft maintenance tasks excluded).</p>' @()
}

# ---------- Top processes ----------
$topCpu = Safe { Get-Process | Sort-Object CPU -Descending | Select-Object -First 5 }
$topMem = Safe { Get-Process | Sort-Object WorkingSet -Descending | Select-Object -First 5 }
$procRows = @()
if ($topCpu) { foreach ($p in $topCpu) { $procRows += @("CPU: $($p.ProcessName)", "$([math]::Round($p.CPU, 1))s CPU time - $(FmtMB $p.WorkingSet) RAM") } }
if ($topMem) { foreach ($p in $topMem) { $procRows += @("RAM: $($p.ProcessName)", "$(FmtMB $p.WorkingSet)") } }
Add-Section 'Top processes' 'info' (TableHtml $procRows) @{
    topCpu = @($topCpu | ForEach-Object { $_.ProcessName }); topMem = @($topMem | ForEach-Object { $_.ProcessName })
}

# ---------- Battery (laptops) ----------
$batt = Safe { Get-CimInstance Win32_Battery }
if ($batt) {
    $charge = $batt.EstimatedChargeRemaining
    $bStatus = 'ok'
    if ($charge -lt 20) { $bStatus = 'warn' }
    $battRows = @(
        @('Charge', "$charge%")
        @('Status', "$($batt.BatteryStatus)")
    )
    $battJson = @{ chargePct = $charge }
    $battXmlPath = Join-Path $env:TEMP "walkup-battery-$PID.xml"
    $battReport = Safe {
        Start-Process -FilePath 'powercfg.exe' -ArgumentList "/batteryreport /output `"$battXmlPath`" /xml" -Wait -NoNewWindow -ErrorAction Stop
        [xml](Get-Content $battXmlPath -Raw -ErrorAction Stop)
    }
    if ($battReport) {
        $bNode = @($battReport.BatteryReport.Batteries.Battery) | Select-Object -First 1
        if ($bNode) {
            $design = if ($bNode.DesignCapacity -match '^\d+$') { [int]$bNode.DesignCapacity } else { 0 }
            $full = if ($bNode.FullChargeCapacity -match '^\d+$') { [int]$bNode.FullChargeCapacity } else { 0 }
            $cycles = if ($bNode.CycleCount -match '^\d+$') { [int]$bNode.CycleCount } else { 0 }
            if ($design -gt 0 -and $full -gt 0) {
                $wearPct = [math]::Round(($full / $design) * 100)
                $battRows += @('Battery health', "$wearPct% of original capacity ($full mWh of $design mWh)")
                if ($wearPct -lt 60) { $bStatus = 'bad' }
                elseif ($wearPct -lt 80 -and $bStatus -ne 'bad') { $bStatus = 'warn' }
                $battJson['healthPct'] = $wearPct
            }
            if ($cycles -gt 0) { $battRows += @('Cycle count', "$cycles"); $battJson['cycleCount'] = $cycles }
        }
        Safe { Remove-Item $battXmlPath -ErrorAction Stop }
    }
    Add-Section 'Battery' $bStatus (TableHtml $battRows) $battJson
}

# ---------- Windows Defender ----------
$def = Safe { Get-MpComputerStatus -ErrorAction Stop }
if ($def) {
    $dStatus = 'ok'
    if (-not $def.RealTimeProtectionEnabled -or -not $def.AntivirusEnabled) { $dStatus = 'bad' }
    if ($null -ne $def.FullScanAge -and $def.FullScanAge -gt 90 -and $dStatus -ne 'bad') { $dStatus = 'warn' }
    Add-Section 'Windows Defender' $dStatus (TableHtml @(
        @('Real-time protection', "$($def.RealTimeProtectionEnabled)")
        @('Antivirus enabled', "$($def.AntivirusEnabled)")
        @('Signatures last updated', $(if ($def.AntivirusSignatureLastUpdated) { $def.AntivirusSignatureLastUpdated.ToString('yyyy-MM-dd HH:mm') } else { 'Unknown' }))
        @('Last quick scan', $(if ($null -ne $def.QuickScanAge) { "$($def.QuickScanAge) day(s) ago" } else { 'Unknown' }))
        @('Last full scan', $(if ($null -ne $def.FullScanAge) { "$($def.FullScanAge) day(s) ago" } else { 'Unknown' }))
    )) @{ realTime = [bool]$def.RealTimeProtectionEnabled; signatures = "$($def.AntivirusSignatureLastUpdated)"; quickScanAgeDays = $def.QuickScanAge; fullScanAgeDays = $def.FullScanAge }
} else {
    Add-Section 'Windows Defender' 'info' '<p class="muted">Could not read (needs admin).</p>' $null
}

# ---------- Security posture (Belarc benchmark steal: one roll-up) ----------
# One verdict from the checks a tech hunts through five sections for:
# TPM, Secure Boot, BitLocker, Defender real-time, firewall, UAC.
$sec = $data['TPM / Secure Boot / BitLocker']
$secUac = Safe { (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name EnableLUA -ErrorAction Stop).EnableLUA }
$secFwOn = $null
if ($fwProfiles) { $secFwOn = @($fwProfiles | Where-Object { -not $_.Enabled }).Count -eq 0 }
$secChecks = @(
    @{ name = 'TPM ready'; pass = $(if ($sec -and $null -ne $sec.tpmReady) { [bool]$sec.tpmReady } else { $null }) }
    @{ name = 'Secure Boot on'; pass = $(if ($sec -and $null -ne $sec.secureBoot) { [bool]$sec.secureBoot } else { $null }) }
    @{ name = 'BitLocker on'; pass = $(if ($sec -and $null -ne $sec.bitLocker) { "$($sec.bitLocker)" -eq 'On' } else { $null }) }
    @{ name = 'Defender real-time on'; pass = $(if ($def) { [bool]$def.RealTimeProtectionEnabled } else { $null }) }
    @{ name = 'Firewall on (all profiles)'; pass = $secFwOn }
    @{ name = 'UAC on'; pass = $(if ($null -ne $secUac) { [bool]$secUac } else { $null }) }
)
$secPass = @($secChecks | Where-Object { $_.pass -eq $true }).Count
$secFail = @($secChecks | Where-Object { $_.pass -eq $false }).Count
$secStatus = if ($secFail -gt 0) { 'warn' } else { 'ok' }
$secRows = @()
foreach ($c in $secChecks) {
    $secRows += @($c.name, $(if ($null -eq $c.pass) { 'Unknown' } elseif ($c.pass) { 'Yes' } else { 'No' }))
}
Add-Section 'Security posture' $secStatus (TableHtml $secRows) @{ passCount = $secPass; failCount = $secFail; totalCount = $secChecks.Count }

# ---------- Service-desk pack (v3.5) ----------
# The checks behind the everyday tickets: printing, OneDrive, domain
# trust, Group Policy, profile bloat, expiring certs, clock skew,
# camera/mic for Teams calls. All read-only, all degrade gracefully.

# ---------- Printers ----------
$prnSvc = Safe { Get-Service -Name Spooler -ErrorAction Stop }
$prnList = Safe { Get-Printer -ErrorAction Stop }
$prnDefault = Safe { Get-CimInstance Win32_Printer -ErrorAction Stop | Where-Object { $_.Default } | Select-Object -First 1 }
$prnStatus = 'ok'
$prnRows = @()
$prnJson = @{ spooler = $null; printerCount = $null; printers = @(); defaultPrinter = $null; stuckJobs = $null }
$prnSpoolerRunning = ($prnSvc -and "$($prnSvc.Status)" -eq 'Running')
$prnJson.spooler = if ($prnSvc) { "$($prnSvc.Status)" } else { $null }
if (-not $prnSpoolerRunning) { $prnStatus = 'warn' }
$prnRows += @('Print Spooler service', $(if ($prnSvc) { "$($prnSvc.Status) (start type $($prnSvc.StartType))" } else { 'Could not read' }))
if ($prnList) {
    $prnJson.printerCount = @($prnList).Count
    $prnJson.printers = @($prnList | ForEach-Object { "$($_.Name)" })
    $prnNames = @($prnList | Select-Object -First 10 | ForEach-Object { "$($_.Name)" })
    $prnRows += @('Installed printers', "$(@($prnList).Count) - $($prnNames -join '; ')")
} else {
    $prnRows += @('Installed printers', 'None found, or could not read')
}
if ($prnDefault) {
    $prnJson.defaultPrinter = "$($prnDefault.Name)"
    $prnRows += @('Default printer', "$($prnDefault.Name)")
}
$prnStuck = @()
if ($prnList -and $prnSpoolerRunning) {
    foreach ($prn in $prnList) {
        $prnJobs = Safe { Get-PrintJob -PrinterName $prn.Name -ErrorAction Stop }
        foreach ($prnJob in @($prnJobs)) {
            $prnJobAgeMin = if ($prnJob.SubmittedTime) { ($now - $prnJob.SubmittedTime).TotalMinutes } else { 0 }
            if ("$($prnJob.JobStatus)" -match 'Error|Offline|PaperOut|Blocked|UserIntervention' -or $prnJobAgeMin -gt 60) {
                $prnStuck += @{ printer = "$($prn.Name)"; document = "$($prnJob.DocumentName)"; status = "$($prnJob.JobStatus)"; ageMinutes = [math]::Round($prnJobAgeMin) }
            }
        }
    }
}
$prnJson.stuckJobs = $prnStuck.Count
if ($prnStuck.Count -gt 0) { $prnStatus = 'warn' }
$prnRows += @('Stuck print jobs', "$($prnStuck.Count) (error state, or queued over 60 minutes)")
foreach ($prnStuckJob in ($prnStuck | Select-Object -First 5)) {
    $prnRows += @("Stuck on $($prnStuckJob.printer)", "$($prnStuckJob.document) - $($prnStuckJob.status), queued $($prnStuckJob.ageMinutes) minute(s)")
}
Add-Section 'Printers' $prnStatus (TableHtml $prnRows) $prnJson

# ---------- OneDrive ----------
# Honest limits: Windows has no clean OneDrive sync-state API a script
# can read, so this reports what is knowable - process running, account
# configured, known folders redirected - not "sync is healthy".
$odProc = Safe { Get-Process -Name OneDrive -ErrorAction Stop }
$odAccounts = Safe { Get-ChildItem 'HKCU:\Software\Microsoft\OneDrive\Accounts' -ErrorAction Stop }
$odShellFolders = Safe { Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -ErrorAction Stop }
$odRedirected = @()
if ($odShellFolders) {
    foreach ($odFolderName in @('Desktop', 'Personal', 'My Pictures')) {
        $odFolderPath = "$($odShellFolders.$odFolderName)"
        if ($odFolderPath -match 'OneDrive') { $odRedirected += $odFolderName }
    }
}
$odConfigured = ($odAccounts -and @($odAccounts).Count -gt 0)
$odStatus = 'info'
if ($odConfigured -and $odProc) { $odStatus = 'ok' }
elseif ($odConfigured -and -not $odProc) { $odStatus = 'warn' }
$odRows = @(
    @('OneDrive process', $(if ($odProc) { 'Running' } else { 'Not running' }))
    @('Account configured', $(if ($odConfigured) { "Yes ($( @($odAccounts).Count ) account(s))" } else { 'No' }))
    @('Known folders redirected to OneDrive', $(if ($odRedirected.Count -gt 0) { $odRedirected -join ', ' } else { 'None detected' }))
    @('Note', 'Sync health itself has no readable API; this shows process, account, and folder redirection only.')
)
Add-Section 'OneDrive' $odStatus (TableHtml $odRows) @{
    processRunning = [bool]$odProc; accountConfigured = [bool]$odConfigured
    accountCount = $(if ($odAccounts) { @($odAccounts).Count } else { 0 }); redirectedFolders = @($odRedirected)
}

# ---------- Domain trust ----------
$domJoined = [bool]($cs -and $cs.PartOfDomain)
$domRows = @()
$domJson = @{ domainJoined = $domJoined; domain = $null; workgroup = $null; secureChannel = $null }
if ($domJoined) {
    $domJson.domain = "$($cs.Domain)"
    $domTrust = Safe { Test-ComputerSecureChannel -ErrorAction Stop }
    $domJson.secureChannel = if ($null -eq $domTrust) { $null } else { [bool]$domTrust }
    $domStatus = if ($domTrust -eq $false) { 'bad' } elseif ($null -eq $domTrust) { 'warn' } else { 'ok' }
    $domRows += @('Domain', "$($cs.Domain)")
    $domRows += @('Secure channel (trust)', $(if ($domTrust -eq $true) { 'Healthy' } elseif ($domTrust -eq $false) { 'BROKEN - trust relationship failed' } else { 'Could not test (limited)' }))
    Add-Section 'Domain trust' $domStatus (TableHtml $domRows) $domJson
} else {
    $domJson.workgroup = if ($cs) { "$($cs.Workgroup)" } else { $null }
    $domRows += @('Domain', "Not domain-joined (workgroup: $($domJson.workgroup))")
    $domRows += @('Note', 'Workgroup machine - domain trust and Group Policy checks do not apply.')
    Add-Section 'Domain trust' 'info' (TableHtml $domRows) $domJson
}

# ---------- Group Policy last application ----------
if ($domJoined) {
    $gpoEvents = Safe {
        Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-GroupPolicy/Operational'; ProviderName = 'Microsoft-Windows-GroupPolicy'; Id = 1500, 1501, 1502 } `
            -MaxEvents 20 -ErrorAction Stop
    }
    $gpoJson = @{ lastApplied = $null; ageDays = $null }
    if ($gpoEvents) {
        $gpoLatest = ($gpoEvents | Sort-Object TimeCreated -Descending | Select-Object -First 1)
        $gpoAgeDays = [math]::Round(($now - $gpoLatest.TimeCreated).TotalDays, 1)
        $gpoJson.lastApplied = $gpoLatest.TimeCreated.ToString('yyyy-MM-dd HH:mm')
        $gpoJson.ageDays = $gpoAgeDays
        $gpoStatus = if ($gpoAgeDays -gt 7) { 'warn' } else { 'ok' }
        Add-Section 'Group Policy' $gpoStatus (TableHtml @(
            @('Last successful computer policy', "$($gpoJson.lastApplied) ($gpoAgeDays day(s) ago)")
        )) $gpoJson
    } else {
        Add-Section 'Group Policy' 'warn' '<p class="muted">No successful Group Policy application found in the event log (or could not read it).</p>' $gpoJson
    }
} else {
    Add-Section 'Group Policy' 'info' '<p class="muted">Not domain-joined - Group Policy does not apply.</p>' @{ lastApplied = $null; ageDays = $null }
}

# ---------- User profile ----------
$profList = Safe { Get-CimInstance Win32_UserProfile -ErrorAction Stop | Where-Object { -not $_.Special } }
$profCount = if ($profList) { @($profList).Count } else { $null }
$profPath = $env:USERPROFILE
$profSizeBytes = $null
if ($profPath -and (Test-Path $profPath)) {
    # Timeout-guarded like the disk scan: a huge profile is reported as
    # not measured instead of stalling the whole check.
    $profJob = Start-Job -ScriptBlock {
        param($p)
        $sum = (Get-ChildItem -Path $p -Recurse -File -Force -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum -ErrorAction SilentlyContinue).Sum
        if ($null -eq $sum) { 0 } else { $sum }
    } -ArgumentList $profPath
    if (Wait-Job $profJob -Timeout 20) { $profSizeBytes = Receive-Job $profJob }
    Remove-Job $profJob -Force -ErrorAction SilentlyContinue
}
$profRows = @(
    @('Current profile', "$profPath")
    @('Current profile size', $(if ($null -ne $profSizeBytes) { FmtGB $profSizeBytes } else { 'Not measured (too slow, 20s limit)' }))
    @('Profiles on this PC', $(if ($null -ne $profCount) { "$profCount" } else { 'Unknown' }))
)
Add-Section 'User profile' 'info' (TableHtml $profRows) @{
    profilePath = $profPath
    profileSizeGB = $(if ($null -ne $profSizeBytes) { [math]::Round($profSizeBytes / 1GB, 2) } else { $null })
    profileCount = $profCount
}

# ---------- Certificates ----------
$certSoon = @()
foreach ($certStore in @('Cert:\LocalMachine\My', 'Cert:\CurrentUser\My')) {
    $certList = Safe { Get-ChildItem $certStore -ErrorAction Stop }
    foreach ($certItem in @($certList)) {
        if ($certItem.NotAfter -lt $now.AddDays(30)) {
            $certSubject = "$($certItem.Subject)"
            $certCn = [regex]::Match($certSubject, 'CN=([^,]+)')
            if ($certCn.Success) { $certSubject = $certCn.Groups[1].Value }
            $certSoon += @{
                subject = $certSubject; store = $certStore
                expires = $certItem.NotAfter.ToString('yyyy-MM-dd')
                expired = [bool]($certItem.NotAfter -lt $now)
                daysLeft = [math]::Round(($certItem.NotAfter - $now).TotalDays)
            }
        }
    }
}
$certSoon = @($certSoon | Sort-Object { $_.expires })
$certExpiredCount = @($certSoon | Where-Object { $_.expired }).Count
$certStatus = if ($certSoon.Count -gt 0) { 'warn' } else { 'ok' }
$certRows = @()
if ($certSoon.Count -gt 0) {
    $certRows += @('Expired or expiring within 30 days', "$($certSoon.Count) ($certExpiredCount already expired)")
    foreach ($certEntry in ($certSoon | Select-Object -First 10)) {
        $certWhen = if ($certEntry.expired) { "EXPIRED $($certEntry.expires)" } else { "expires $($certEntry.expires) ($($certEntry.daysLeft) day(s))" }
        $certRows += @($certEntry.subject, "$certWhen - $($certEntry.store)")
    }
    if ($certSoon.Count -gt 10) { $certRows += @('More certificates', "$($certSoon.Count - 10) more (showing 10)") }
} else {
    $certRows += @('Certificates', 'None expired or expiring within 30 days (LocalMachine\My + CurrentUser\My)')
}
Add-Section 'Certificates' $certStatus (TableHtml $certRows) @{
    expiredCount = $certExpiredCount; expiringSoonCount = $certSoon.Count; certificates = @($certSoon | Select-Object -First 10)
}

# ---------- Time sync ----------
# Kerberos refuses logons past 5 minutes of clock skew, so offset is a
# service-desk number, not trivia. w32tm phase offset is what Windows
# itself reports.
# /verbose is required: plain /query /status omits the Phase Offset
# line on some builds (verified on the Dell, Dec 11 2026).
$tsyncOut = Safe { (& w32tm.exe /query /status /verbose 2>&1 | Out-String) }
$tsyncSource = $null; $tsyncLast = $null; $tsyncOffset = $null
if ($tsyncOut) {
    $tsyncSrcMatch = [regex]::Match($tsyncOut, 'Source:\s*(.+)')
    if ($tsyncSrcMatch.Success) { $tsyncSource = $tsyncSrcMatch.Groups[1].Value.Trim() }
    $tsyncLastMatch = [regex]::Match($tsyncOut, 'Last Successful Sync Time:\s*(.+)')
    if ($tsyncLastMatch.Success) { $tsyncLast = $tsyncLastMatch.Groups[1].Value.Trim() }
    $tsyncOffMatch = [regex]::Match($tsyncOut, 'Phase Offset:\s*(-?[\d\.]+)s')
    if ($tsyncOffMatch.Success) { $tsyncOffset = Safe { [double]$tsyncOffMatch.Groups[1].Value } }
}
$tsyncAbs = if ($null -ne $tsyncOffset) { [math]::Abs($tsyncOffset) } else { $null }
$tsyncStatus = 'ok'
if ($null -eq $tsyncOffset) { $tsyncStatus = 'warn' }
elseif ($tsyncAbs -gt 240) { $tsyncStatus = 'bad' }
elseif ($tsyncAbs -gt 60) { $tsyncStatus = 'warn' }
$tsyncRows = @(
    @('Time source', $(if ($tsyncSource) { $tsyncSource } else { 'Unknown (w32tm could not be read)' }))
    @('Last successful sync', $(if ($tsyncLast) { $tsyncLast } else { 'Unknown' }))
    @('Phase offset', $(if ($null -ne $tsyncOffset) { "$tsyncOffset seconds" } else { 'Unknown' }))
)
if ($null -ne $tsyncAbs -and $tsyncAbs -gt 60) {
    $tsyncRows += @('Note', 'Kerberos logons fail past 300 seconds (5 minutes) of clock skew.')
}
Add-Section 'Time sync' $tsyncStatus (TableHtml $tsyncRows) @{
    source = $tsyncSource; lastSync = $tsyncLast; phaseOffsetSec = $tsyncOffset
}

# ---------- Camera + microphone (Teams-ticket check) ----------
# -PresentOnly drops ghost devices (unplugged webcams/headsets Windows
# still remembers); Status Unknown on a present device is not an error.
$avCams = Safe { Get-PnpDevice -Class Camera, Image -PresentOnly -ErrorAction Stop }
$avEndpoints = Safe { Get-PnpDevice -Class AudioEndpoint -PresentOnly -ErrorAction Stop }
$avMics = @($avEndpoints | Where-Object { "$($_.FriendlyName)" -match 'Microphone|Mic\b|Mic ' })
$avCamList = @($avCams)
$avStatus = 'ok'
if ($avCamList.Count -eq 0 -or $avMics.Count -eq 0) { $avStatus = 'warn' }
if (@($avCamList | Where-Object { "$($_.Status)" -ne 'OK' -and "$($_.Status)" -ne 'Unknown' }).Count -gt 0) { $avStatus = 'warn' }
if (@($avMics | Where-Object { "$($_.Status)" -ne 'OK' -and "$($_.Status)" -ne 'Unknown' }).Count -gt 0) { $avStatus = 'warn' }
$avRows = @()
if ($avCamList.Count -gt 0) {
    foreach ($avCam in ($avCamList | Select-Object -First 5)) {
        $avRows += @("Camera: $($avCam.FriendlyName)", "$($avCam.Status)")
    }
} else {
    $avRows += @('Camera', 'None detected')
}
if ($avMics.Count -gt 0) {
    foreach ($avMic in ($avMics | Select-Object -First 5)) {
        $avRows += @("Microphone: $($avMic.FriendlyName)", "$($avMic.Status)")
    }
} else {
    $avRows += @('Microphone', 'None detected')
}
Add-Section 'Camera & microphone' $avStatus (TableHtml $avRows) @{
    cameras = @($avCamList | ForEach-Object { @{ name = "$($_.FriendlyName)"; status = "$($_.Status)" } })
    microphones = @($avMics | ForEach-Object { @{ name = "$($_.FriendlyName)"; status = "$($_.Status)" } })
}

# ---------- Largest folders on the system drive (opt-in: -DiskScan) ----------
# Read-only size scan. Each top-level folder gets up to 25 seconds; slow
# folders are listed as not measured instead of stalling the whole check.
function Measure-FolderSize([string]$Path, [int]$TimeoutSec) {
    $job = Start-Job -ScriptBlock {
        param($p)
        $sum = (Get-ChildItem -Path $p -Recurse -File -Force -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum -ErrorAction SilentlyContinue).Sum
        if ($null -eq $sum) { 0 } else { $sum }
    } -ArgumentList $Path
    if (Wait-Job $job -Timeout $TimeoutSec) {
        $v = Receive-Job $job
        Remove-Job $job -Force -ErrorAction SilentlyContinue
        return $v
    }
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    return $null
}

if ($DiskScan) {
    $scanDrive = $env:SystemDrive
    $scanBudgetSec = 180
    $scanSw = [System.Diagnostics.Stopwatch]::StartNew()
    # skip reparse points (junctions like Documents and Settings, which just
    # point back into Users and would be measured twice, slowly)
    $scanTop = Safe { Get-ChildItem -Path "$scanDrive\" -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) } }
    $scanSizes = @()
    $scanSkipped = @()
    if ($scanTop) {
        foreach ($dir in $scanTop) {
            if ($scanSw.Elapsed.TotalSeconds -gt $scanBudgetSec) { $scanSkipped += "$($dir.FullName) (time budget reached)"; continue }
            $sz = Measure-FolderSize $dir.FullName 60
            if ($null -ne $sz) { $scanSizes += @{ path = $dir.FullName; sizeGB = [math]::Round($sz / 1GB, 2); sizeBytes = $sz } }
            else { $scanSkipped += "$($dir.FullName) (too slow to measure)" }
        }
    }
    $scanSw.Stop()
    $scanRows = @()
    $scanJson = @{ drive = $scanDrive; seconds = [math]::Round($scanSw.Elapsed.TotalSeconds); folders = @(); skipped = @($scanSkipped) }
    if ($scanSizes.Count -gt 0) {
        $scanTop12 = $scanSizes | Sort-Object { $_.sizeGB } -Descending | Select-Object -First 12
        foreach ($f in $scanTop12) { $scanRows += @($f.path, (FmtGB $f.sizeBytes)) }
        $scanJson.folders = @($scanTop12)
        $scanRows += @('Scan time', "$([math]::Round($scanSw.Elapsed.TotalSeconds)) seconds (top-level folders on $scanDrive, 60s each max)")
    } else {
        $scanRows += @('Largest folders', 'Could not measure any folders on ' + $scanDrive)
    }
    if ($scanSkipped.Count -gt 0) {
        $scanRows += @('Not measured', (($scanSkipped | Select-Object -First 5) -join '; '))
    }
    Add-Section "Largest folders on $scanDrive" 'info' (TableHtml $scanRows) $scanJson
}

# ---------- Overall ----------
$rank = @{ ok = 0; info = 0; warn = 1; bad = 2 }
$worst = 'ok'
foreach ($s in $sections) { if ($rank[$s.status] -gt $rank[$worst]) { $worst = $s.status } }
$overallText = @{ ok = 'Looks healthy'; warn = 'Needs attention'; bad = 'Problems found'; info = 'Checked' }[$worst]
$data['overall'] = $overallText

# Worst sections, for the verdict line
$badNames = @($sections | Where-Object { $_.status -eq 'bad' } | ForEach-Object { $_.title })
$warnNames = @($sections | Where-Object { $_.status -eq 'warn' } | ForEach-Object { $_.title })
# Name lists in the JSON so the window compare strip can say what was
# fixed and what is new since the last run.
$data['problems'] = $badNames
$data['attention'] = $warnNames
$whyParts = @()
if ($badNames.Count -gt 0) { $whyParts += 'Problems in: ' + ($badNames -join ', ') }
if ($warnNames.Count -gt 0) { $whyParts += 'Needs attention: ' + ($warnNames -join ', ') }
$whyText = if ($whyParts.Count -gt 0) { $whyParts -join '  |  ' } else { 'Everything checked came back clean.' }

# Summary tiles (all null-guarded: a limited run shows Unknown, never errors)
$errCount7 = $null
if ($data['Errors - last 7 days']) { $errCount7 = $data['Errors - last 7 days'].errorCount7d }
$errTileClass = if ($null -eq $errCount7) { 'info' } elseif ($errCount7 -gt 5) { 'bad' } elseif ($errCount7 -gt 0) { 'warn' } else { 'ok' }
$errTileValue = if ($null -eq $errCount7) { 'Unknown' } else { "$errCount7" }

$lowVol = $null
if ($data['Drives']) { $lowVol = @($data['Drives'] | Where-Object { $_.freePct -ne $null } | Sort-Object { $_.freePct } | Select-Object -First 1)[0] }
$driveTileClass = 'ok'; $driveTileValue = 'Unknown'; $driveTileSub = 'no volume data'
if ($lowVol) {
    $driveTileValue = "$($lowVol.volume) $($lowVol.freePct)% free"
    $driveTileClass = if ($lowVol.freePct -lt 10) { 'bad' } elseif ($lowVol.freePct -lt 20) { 'warn' } else { 'ok' }
    $driveTileSub = 'tightest drive'
}

$upd = $data['Updates & reboot']
$rebootTileClass = 'ok'; $rebootTileValue = 'Unknown'; $rebootTileSub = 'failed updates: ?'
if ($upd) {
    $rebootTileValue = if ($upd.rebootPending) { 'Pending' } else { 'Not needed' }
    $rebootTileClass = if ($upd.rebootPending) { 'warn' } else { 'ok' }
    if ($upd.failedUpdates30d -gt 0) { $rebootTileClass = 'warn' }
    $rebootTileSub = "failed updates, 30 days: $($upd.failedUpdates30d)"
}

$def = $data['Windows Defender']
$defTileClass = 'info'; $defTileValue = 'Unknown'; $defTileSub = 'signatures'
if ($def) {
    $defTileValue = if ($def.realTime) { 'On' } else { 'Off' }
    $defTileClass = if ($def.realTime) { 'ok' } else { 'bad' }
    if ($def.signatures) { $defTileSub = "signatures $($def.signatures)" }
}

# Health score (VerdictPC grade steal): 100 minus 15 per problem
# section, 5 per attention section. Our own heuristic, not a benchmark.
$badCount = @($sections | Where-Object { $_.status -eq 'bad' }).Count
$warnCount = @($sections | Where-Object { $_.status -eq 'warn' }).Count
$score = [math]::Max(0, 100 - (15 * $badCount) - (5 * $warnCount))
$data['score'] = $score
$data['ticket'] = if ($Ticket) { $Ticket } else { $null }

# ---------- Likely causes (VerdictPC problem-solver steal) ----------
# Plain-language next steps, from the findings above. Rules only read
# data this run already collected; nothing here is a diagnosis.
$causeRows = @()
$causeJson = @()
function Add-Cause($finding, $next) {
    $script:causeRows += @($finding, $next)
    $script:causeJson += @{ finding = $finding; next = $next }
}
if ($lowVol -and $lowVol.freePct -lt 10) { Add-Cause "Drive $($lowVol.volume) is $($lowVol.freePct)% free" 'Free space now - a full drive causes crashes and failed updates. Back up files, then clear space.' }
if ($data['Disk errors - last 30 days'] -and $data['Disk errors - last 30 days'].diskErrorCount30d -gt 0) { Add-Cause "$($data['Disk errors - last 30 days'].diskErrorCount30d) disk errors in 30 days" 'Back up the data on the affected drive first, then check the cable/port (external drives) or replace the drive.' }
if ($data['Crashes - last 30 days'] -and $data['Crashes - last 30 days'].crashCount30d -gt 0) { Add-Cause "$($data['Crashes - last 30 days'].crashCount30d) blue screen(s) in 30 days" 'Note the stop code in the Crashes section and search it - the faulting driver is usually named in the crash.' }
if ($data['Memory errors'] -and $data['Memory errors'].wheaCount30d -gt 0) { Add-Cause "$($data['Memory errors'].wheaCount30d) hardware error(s) in 30 days" 'Usually RAM or CPU. Run the memory test (Memory test button).' }
if ($upd -and $upd.rebootPending -and $upd.failedUpdates30d -gt 0) { Add-Cause 'Reboot pending and updates failing' 'Reboot, then check for updates again.' }
if ($null -ne $ramUsedPct -and $ramUsedPct -ge 90) { Add-Cause "RAM $ramUsedPct% used" 'Close apps, or this PC likely needs more memory.' }
if ($data['Battery'] -and $null -ne $data['Battery'].healthPct -and $data['Battery'].healthPct -lt 80) { Add-Cause "Battery health $($data['Battery'].healthPct)%" 'Battery is worn - plan a replacement.' }
if ($def -and -not $def.realTime) { Add-Cause 'Defender real-time protection is off' 'Turn real-time protection back on.' }
if ($data['Stopped automatic services'] -and $data['Stopped automatic services'].Count -gt 0) { Add-Cause "$($data['Stopped automatic services'].Count) automatic service(s) stopped" 'Check the named service - it may need a reinstall or a permission fix.' }
if ($data['Failed scheduled tasks'] -and $data['Failed scheduled tasks'].Count -gt 0) { Add-Cause "$($data['Failed scheduled tasks'].Count) scheduled task(s) failing" 'Check the named task.' }
if ($data['Time sync'] -and $null -ne $data['Time sync'].phaseOffsetSec -and [math]::Abs($data['Time sync'].phaseOffsetSec) -gt 60) { Add-Cause "Clock offset $($data['Time sync'].phaseOffsetSec) seconds" 'Time skew breaks Kerberos logons past 5 minutes. Check the time source, then resync (w32tm /resync).' }
if ($data['Printers'] -and $data['Printers'].spooler -and $data['Printers'].spooler -ne 'Running') { Add-Cause "Print Spooler is $($data['Printers'].spooler)" 'Printing is down until the spooler runs. Start the Print Spooler service; if it keeps stopping, a bad driver or stuck job is usually why.' }
if ($data['Printers'] -and $data['Printers'].stuckJobs -gt 0) { Add-Cause "$($data['Printers'].stuckJobs) stuck print job(s)" 'Clear the stuck job(s) from the print queue, then restart the Print Spooler if the queue does not drain.' }
if ($data['Domain trust'] -and $data['Domain trust'].secureChannel -eq $false) { Add-Cause 'Domain trust (secure channel) is broken' 'The trust relationship failed - logons and Group Policy will fail. Reset the machine account password or rejoin the domain.' }
if ($data['Group Policy'] -and $null -ne $data['Group Policy'].ageDays -and $data['Group Policy'].ageDays -gt 7) { Add-Cause "Group Policy last applied $($data['Group Policy'].ageDays) day(s) ago" 'Policy is stale. Check domain connectivity and the secure channel, then gpupdate /force.' }
if ($data['Certificates'] -and $data['Certificates'].expiredCount -gt 0) { Add-Cause "$($data['Certificates'].expiredCount) expired certificate(s)" 'Expired certs break VPN, Wi-Fi, and app sign-in. Renew or remove the named certificate(s).' }
if ($upd -and $null -ne $upd.detectAgeDays -and $upd.detectAgeDays -gt 14) { Add-Cause "No successful update scan in $($upd.detectAgeDays) day(s)" 'This PC is not checking for updates. Check the Windows Update service and WSUS/source reachability.' }
if ($data['OneDrive'] -and $data['OneDrive'].accountConfigured -and -not $data['OneDrive'].processRunning) { Add-Cause 'OneDrive account configured but process not running' 'Files are not syncing. Start OneDrive and check for a sign-in or sync error.' }
if ($data['Camera & microphone'] -and (@($data['Camera & microphone'].cameras).Count -eq 0 -or @($data['Camera & microphone'].microphones).Count -eq 0)) { Add-Cause 'Camera or microphone not detected' 'Teams/Zoom will fail. Check the privacy shutter, device manager, and Windows camera/microphone privacy settings.' }
if ($causeRows.Count -eq 0) { $causeRows += @('No action needed from these findings', 'Everything checked came back clean, or nothing here points at a next step.') }
Add-Section 'Likely causes' 'info' (TableHtml $causeRows) $causeJson

# ---------- HTML ----------
$css = @'
body{font-family:Segoe UI,Arial,sans-serif;margin:0;background:#e8ebee;color:#1f2937}
.wrap{max-width:960px;margin:0 auto;padding:0 16px 24px}
.topbar{background:#1f2937;color:#fff;padding:18px 0 14px}
.topbar .inner{max-width:960px;margin:0 auto;padding:0 16px}
.topbar h1{font-size:24px;margin:0}
.topbar .meta{color:#cbd5e1;font-size:13px;margin:4px 0 0}
.verdict{color:#fff;padding:16px 18px;border-radius:0 0 10px 10px;margin-bottom:14px}
.verdict.ok{background:#2e7d32}.verdict.warn{background:#e65100}.verdict.bad{background:#b71c1c}.verdict.info{background:#546e7a}
.verdict .big{font-size:26px;font-weight:800;margin:0}
.verdict .why{font-size:14px;margin:6px 0 0;opacity:.92}
.tiles{display:flex;gap:12px;flex-wrap:wrap;margin-bottom:14px}
.tile{flex:1;min-width:180px;background:#fff;border:1px solid #d6dce2;border-radius:8px;padding:12px 14px}
.tile .lbl{font-size:12px;font-weight:700;text-transform:uppercase;letter-spacing:.04em;color:#6b7280}
.tile .val{font-size:22px;font-weight:800;margin:4px 0 2px}
.tile .val.ok{color:#2e7d32}.tile .val.warn{color:#e65100}.tile .val.bad{color:#b71c1c}.tile .val.info{color:#546e7a}
.tile .sub{font-size:12px;color:#6b7280}
.card{background:#fff;border:1px solid #d6dce2;border-left:5px solid #9ca3af;border-radius:8px;padding:14px 16px;margin-bottom:12px}
.card.ok{border-left-color:#2e7d32}.card.warn{border-left-color:#e65100}.card.bad{border-left-color:#b71c1c}.card.info{border-left-color:#546e7a}
.card h2{font-size:16px;margin:0 0 8px;display:flex;justify-content:space-between;align-items:center}
.pill{font-size:12px;font-weight:700;padding:3px 10px;border-radius:20px;color:#fff;white-space:nowrap}
.pill.ok{background:#2e7d32}.pill.warn{background:#e65100}.pill.bad{background:#b71c1c}.pill.info{background:#546e7a}
table{width:100%;border-collapse:collapse;font-size:14px}
th{text-align:left;width:38%;vertical-align:top;padding:5px 8px 5px 0;color:#374151;font-weight:600}
td{padding:5px 0;vertical-align:top}
tr{border-top:1px solid #e5e7eb}
.muted{color:#6b7280}
.foot{color:#6b7280;font-size:12px;margin-top:8px}
@media print{body{background:#fff}.topbar{background:#1f2937 !important;-webkit-print-color-adjust:exact;print-color-adjust:exact}.verdict,.pill,.tile .val{-webkit-print-color-adjust:exact;print-color-adjust:exact}.card{break-inside:avoid}}
'@
$html = @"
<!DOCTYPE html><html><head><meta charset="utf-8"><title>Walk-Up Diagnostics - $(Html $computer)</title><style>$css</style></head><body>
<div class="topbar"><div class="inner"><h1>Walk-Up Diagnostics</h1><p class="meta">$(Html $computer)$(if ($Ticket) { " | Ticket: $(Html $Ticket)" } else { '' }) | Generated $(Html $now.ToString('yyyy-MM-dd HH:mm')) | Run as admin: $(if ($isAdmin) { 'yes' } else { 'no' }) | Read-only, nothing was changed.</p></div></div>
<div class="wrap">
<div class="verdict $worst"><p class="big">$(Html $overallText)</p><p class="why">$(Html $whyText)</p><p class="why">Health score: $score/100</p></div>
<div class="tiles">
<div class="tile"><div class="lbl">Errors, last 7 days</div><div class="val $errTileClass">$(Html $errTileValue)</div><div class="sub">critical + error events</div></div>
<div class="tile"><div class="lbl">Tightest drive</div><div class="val $driveTileClass">$(Html $driveTileValue)</div><div class="sub">$(Html $driveTileSub)</div></div>
<div class="tile"><div class="lbl">Reboot</div><div class="val $rebootTileClass">$(Html $rebootTileValue)</div><div class="sub">$(Html $rebootTileSub)</div></div>
<div class="tile"><div class="lbl">Defender real-time</div><div class="val $defTileClass">$(Html $defTileValue)</div><div class="sub">$(Html $defTileSub)</div></div>
</div>
"@
foreach ($s in $sections) {
    $label = @{ ok = 'OK'; warn = 'Attention'; bad = 'Problem'; info = 'Info' }[$s.status]
    $html += "<div class=`"card $($s.status)`"><h2>$(Html $s.title) <span class=`"pill $($s.status)`">$(Html $label)</span></h2>$($s.body)</div>`n"
}
$html += "<p class=`"foot`">WalkUp-Diagnostics.ps1 v3.5 | Sections marked 'limited' need admin rights. Event counts cover the last 7 days; 'Attention' at 1-5 errors and 'Problem' above 5 are triage heuristics, not a diagnosis. Crash, disk-error, memory-error, and failed-update counts cover 30 days. Health score is 100 minus 15 per problem section and 5 per attention section.</p></div></body></html>"

$html | Out-File -FilePath $htmlPath -Encoding utf8
$data | ConvertTo-Json -Depth 4 | Out-File -FilePath $jsonPath -Encoding utf8

# ---------- Ticket summary (plain text, for pasting into a ticket) ----------
$summaryPath = Join-Path $desktop "WalkUp-Summary-$computer-$stamp.txt"
$summaryLines = @()
$summaryLines += "Walk-Up Diagnostics - $computer - $($now.ToString('yyyy-MM-dd HH:mm'))"
if ($Ticket) { $summaryLines += "Ticket: $Ticket" }
$summaryLines += "Verdict: $overallText"
$summaryLines += "Admin: $(if ($isAdmin) { 'yes' } else { 'no' }) | Uptime: $uptimeText | RAM: $ramText"
$summaryLines += "Errors (7d): $(if ($null -eq $errCount7) { 'Unknown' } else { $errCount7 }) | Tightest drive: $driveTileValue | Reboot: $rebootTileValue | Defender: $defTileValue | Score: $score/100"
$summaryLines += ''
function Summary-Detail([string]$Title) {
    switch -Wildcard ($Title) {
        'Drives' { if ($lowVol) { "$($lowVol.volume) $($lowVol.freePct)% free" } else { '' } }
        'Errors - last 7 days' { if ($null -ne $errCount7) { "$errCount7 critical + error events in 7 days" } else { '' } }
        'Updates & reboot' { if ($upd) { "reboot $(if ($upd.rebootPending) { 'pending' } else { 'not needed' })$(if ($upd.rebootReasons -and @($upd.rebootReasons).Count -gt 0) { " ($($upd.rebootReasons -join '; '))" } else { '' }), $($upd.failedUpdates30d) failed updates (30d)$(if ($null -ne $upd.detectAgeDays -and $upd.detectAgeDays -gt 14) { ", last update scan $($upd.detectAgeDays) day(s) ago" } else { '' })" } else { '' } }
        'Crashes - last 30 days' { $c = $data['Crashes - last 30 days']; if ($c -and $null -ne $c.crashCount30d) { "$($c.crashCount30d) blue screens (30d)" } else { '' } }
        'Disk errors - last 30 days' { $d = $data['Disk errors - last 30 days']; if ($d -and $null -ne $d.diskErrorCount30d) { "$($d.diskErrorCount30d) disk errors (30d)" } else { '' } }
        'Memory errors' { $m = $data['Memory errors']; if ($m -and $null -ne $m.wheaCount30d) { "$($m.wheaCount30d) hardware errors (30d)" } else { '' } }
        'Stopped automatic services' { "$((@($data['Stopped automatic services'])).Count) stopped" }
        'Failed scheduled tasks' { "$((@($data['Failed scheduled tasks'])).Count) failed" }
        'Device problems' { "$((@($data['Device problems'])).Count) devices with errors" }
        'Battery' { $b = $data['Battery']; if ($b -and $b.healthPct) { "$($b.healthPct)% of original capacity" } else { '' } }
        'System' { "$ramText, uptime $uptimeText" }
        'TPM / Secure Boot / BitLocker' { $t = $data['TPM / Secure Boot / BitLocker']; if ($t) { "Secure Boot $(if ($t.secureBoot) { 'on' } else { 'off' }), BitLocker $($t.bitLocker)" } else { '' } }
        'Graphics (GPU)' { $g = $data['Graphics (GPU)']; if ($g -and $g.gpus) { "$($g.gpus.Count) GPU(s)" } else { '' } }
        'Boot & shutdown' { $b = $data['Boot & shutdown']; if ($b) { "last boot $(if ($b.lastBootSeconds) { "$($b.lastBootSeconds)s" } else { 'unknown' }), $(if ($null -ne $b.unexpectedShutdowns30d) { $b.unexpectedShutdowns30d } else { 'unknown' }) unexpected shutdowns (30d)" } else { '' } }
        'Windows Defender' { $d = $data['Windows Defender']; if ($d) { if (-not $d.realTime) { 'real-time off' } elseif ($null -ne $d.fullScanAgeDays -and $d.fullScanAgeDays -gt 3650) { 'real-time on, no full scan on record' } elseif ($null -ne $d.fullScanAgeDays -and $d.fullScanAgeDays -gt 90) { "real-time on, last full scan $($d.fullScanAgeDays) day(s) ago" } else { 'real-time on' } } else { '' } }
        'Temperatures' { $t = $data['Temperatures']; if ($t -and $t.zones) { (($t.zones | ForEach-Object { "$($_.tempC)C" }) -join ', ') } else { '' } }
        'Disk speed' { $s = $data['Disk speed']; if ($s -and $s.mbPerSec) { "$($s.mbPerSec) MB/s" } else { '' } }
        'Security posture' { $s = $data['Security posture']; if ($s) { "$($s.passCount) of $($s.totalCount) checks pass" } else { '' } }
        'Largest folders*' { $f = $data[$Title]; if ($f -and $f.folders -and $f.folders.Count -gt 0) { "largest: $($f.folders[0].path) $($f.folders[0].sizeGB) GB" } else { '' } }
        'Printers' { $p = $data['Printers']; if ($p) { "spooler $($p.spooler), $($p.printerCount) printer(s), $($p.stuckJobs) stuck job(s)" } else { '' } }
        'OneDrive' { $o = $data['OneDrive']; if ($o) { if (-not $o.accountConfigured) { 'no account configured' } elseif (-not $o.processRunning) { 'account configured, process not running' } else { 'running' } } else { '' } }
        'Domain trust' { $d = $data['Domain trust']; if ($d) { if (-not $d.domainJoined) { "workgroup ($($d.workgroup))" } elseif ($d.secureChannel -eq $false) { "secure channel BROKEN ($($d.domain))" } elseif ($null -eq $d.secureChannel) { "secure channel could not be tested ($($d.domain))" } else { "healthy ($($d.domain))" } } else { '' } }
        'Group Policy' { $g = $data['Group Policy']; if ($g -and $null -ne $g.ageDays) { "last applied $($g.ageDays) day(s) ago" } else { 'no successful application on record' } }
        'User profile' { $p = $data['User profile']; if ($p) { "$(if ($null -ne $p.profileSizeGB) { "$($p.profileSizeGB) GB" } else { 'size not measured' }), $($p.profileCount) profile(s) on PC" } else { '' } }
        'Certificates' { $c = $data['Certificates']; if ($c) { "$($c.expiredCount) expired, $($c.expiringSoonCount) expired/expiring within 30 days" } else { '' } }
        'Time sync' { $t = $data['Time sync']; if ($t -and $null -ne $t.phaseOffsetSec) { "offset $($t.phaseOffsetSec)s, source $($t.source)" } else { 'could not read w32tm' } }
        'Camera & microphone' { $a = $data['Camera & microphone']; if ($a) { "$(@($a.cameras).Count) camera(s), $(@($a.microphones).Count) microphone(s)" } else { '' } }
        default { '' }
    }
}
foreach ($st in @('bad', 'warn')) {
    $hits = @($sections | Where-Object { $_.status -eq $st })
    if ($hits.Count -gt 0) {
        $summaryLines += if ($st -eq 'bad') { 'PROBLEMS:' } else { 'NEEDS ATTENTION:' }
        foreach ($s in $hits) {
            $det = Summary-Detail $s.title
            if ($det) { $summaryLines += "- $($s.title): $det" } else { $summaryLines += "- $($s.title)" }
        }
        $summaryLines += ''
    }
}
$summaryLines | Out-File -FilePath $summaryPath -Encoding utf8

Write-Host "Report: $htmlPath"
Write-Host "JSON:   $jsonPath"
Write-Host "Overall: $overallText"
if (-not $NoOpen) { Start-Process $htmlPath }
