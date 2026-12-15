# Walk-Up Diagnostics
![walk-up-diagnostics screenshot](docs/screenshots/walk-up-diagnostics.png)
## How to use

**[Step-by-step walkthrough with pictures](docs/WALKTHROUGH.md)**



[![CI](https://github.com/JoshuaPopps/walk-up-diagnostics/actions/workflows/ci.yml/badge.svg)](https://github.com/JoshuaPopps/walk-up-diagnostics/actions/workflows/ci.yml)

*Ticket-ready in three minutes.*

![Walk-Up Diagnostics report](docs/walkup-demo.png)

A read-only diagnostics tool for a Windows PC, built for service-desk
work: walk up to the problem computer with a USB stick, run one check,
and get a verdict, the evidence behind it, and a plain-text summary
that pastes straight into the ticket.

Vendor tools (HP Support Assistant, Lenovo Vantage, Dell SupportAssist)
check the hardware. Walk-Up Diagnostics checks the Windows half they
don't: event logs, crashes, updates, Defender, security posture — and
points you at the right vendor tool for the deep hardware test.

## What it checks

- System info, serial + BIOS, Windows version + activation, uptime
- CPU / RAM load (averaged over 3 samples), memory errors, per-stick
  status, past memory-test results, WHEA hardware errors
- Drive health + SMART detail (temperature, SSD wear and life
  remaining, read/write errors, power-on hours), disk errors (30 days),
  a quick disk read-speed test, optional largest-folders scan
- Crash history with blue-screen stop codes, boot time, unexpected
  shutdowns, temporary-profile logons
- Critical/error events (7 days), pending updates listed by name and KB
  number, failed updates (30 days), pending reboot
- Network adapters, IP/gateway/DNS, mapped drives, listening ports,
  remote-access readiness (RDP, WinRM, firewall profiles)
- TPM / Secure Boot / BitLocker, Defender status and scan ages, a
  security-posture roll-up, Device Manager errors
- Battery health (wear %, charge, cycles), motherboard temperatures,
  GPU status and driver age
- Installed apps, startup programs, local administrators, stopped
  automatic services, failed scheduled tasks, top processes
- On HP, Lenovo, and Dell machines: the vendor diagnostics tool,
  whether it is installed, the boot-diagnostics key, and the serial
  number for warranty lookup
- Service-desk pack: printers + spooler + stuck jobs, OneDrive state,
  domain trust (secure channel), Group Policy freshness, user profile
  size, expired/expiring certificates, time-sync offset (Kerberos
  limit), camera + microphone presence, pending-reboot reasons named,
  Windows Update last successful scan
- A health score (0-100) and a plain-language "likely causes" section
  naming the next step for each finding

## How to run

Copy the folder to the PC or run it from USB. Double-click
`Run-WalkUp-Diagnostics.bat`. Right-click and choose "Run as
administrator" for the full picture (drive health, Defender details,
some logs); without admin it still reports most things and marks the
rest "limited".

The window offers Update (re-run the check), Copy ticket summary, Copy
name + IP, Memory test, Disk scan, a ticket-number box (stamped on the
report and summary), a "compared with the previous report" strip, and
Optimize (below). Reports — one HTML report, one JSON copy, one
plain-text ticket summary — are written to the Desktop, with a
Documents/Temp fallback on locked-down profiles.

Requirements: Windows 10/11, PowerShell 5.1 (built in). No installer,
no server, no account, no cost.

## Safety

The check is read-only. It installs nothing, changes nothing, and sends
nothing anywhere (local pings plus one DNS lookup to test
connectivity). No telemetry, no cloud, no user data — reports hold
machine data only and stay on the local machine. The only files
written are the three reports, a temporary battery file that is
deleted, and a one-line write-test file that is deleted while picking
a writable report folder. Remove it by deleting the folder and any
reports. Nothing else to uninstall.

**Optimize** (window only) runs only when the tech clicks it and
confirms a dialog listing the actions: clear Windows Temp and user
Temp (in-use files skipped), flush the DNS cache, empty the Recycle
Bin, trim SSDs only. Every step is logged. It never touches the
registry, services, user files, or drivers.

**Check-only mode:** `Run-WalkUp-Diagnostics-Pilot.bat` launches the
window with `-CheckOnly` — the Optimize button is hidden and Optimize
cannot run. Built for piloting the read-only check first.

## Testing

Run on real Windows 11 Pro machines; reports verified against each
machine's actual state. Battery health and the OEM diagnostics pointer
verified live on a laptop. Two features are syntax-checked only:
blue-screen stop codes (no crashes on the test machines) and mapped
drives (none on the test machines). The disk scan reports folders it
could not measure in time as "not measured" rather than stalling.

## Version history

- v1 — first build.
- v2 — fixed a report table rendering bug and a false memory alarm.
- v3 — redesigned report (verdict banner, headline numbers); fixed
  seven issues found in code review.
- v3.1 — ticket summary file, `-DiskScan` largest-folders section,
  compare strip, copy/memory/disk-scan buttons.
- v3.2 — pending update titles, temperatures, listening ports, ticket
  box, security-posture roll-up, sampled CPU/RAM, mapped drives,
  likely-causes section, stop codes, health score, SSD life remaining,
  disk read-speed test.
- v3.3 — OEM diagnostics pointer (HP / Lenovo / Dell), report-folder
  fallback for locked-down profiles, `-CheckOnly` pilot mode.
- v3.4 — renamed Walk-Up Diagnostics.
- v3.5 — service-desk checks pack (printers, OneDrive, domain trust,
  Group Policy, profile size, certificates, time sync, camera/mic,
  reboot reasons, update scan age); "fixed since last run" compare
  line; CI (PSScriptAnalyzer) + Pester tests.

## Licence

MIT. See [LICENSE](LICENSE).
