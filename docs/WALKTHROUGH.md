# Walk-Up Diagnostics — How to Use

Free Windows tool for front-line IT support. Walk up to a problem PC, run one check, get a verdict and a summary that pastes straight into the ticket. Read-only: it installs nothing and changes nothing.

![Walk-Up Diagnostics](screenshots/walk-up-diagnostics.png)

> **Before you start:** Windows 10/11 PC. Nothing to install. Admin rights give the full picture but aren't required.

## Step 1: Get it

Download from [github.com/JoshuaPopps/walk-up-diagnostics](https://github.com/JoshuaPopps/walk-up-diagnostics). Copy the folder to the PC or a USB stick.

<!-- TODO screenshot: folder contents / USB layout -->

## Step 2: Run it

Double-click `Run-WalkUp-Diagnostics.bat`.

For the full picture (drive health, Defender details, some logs), right-click → **Run as administrator**.

<!-- TODO screenshot: Run as administrator / running check -->

> **💡 Tip:** Without admin it still reports most things and marks the rest "limited" — fine for a first look.

## Step 3: Read the verdict

- Health score (0–100)
- The evidence behind it
- Plain-language "likely causes" with the next step for each finding

It checks crashes, updates, drive health, Defender, network, printers, battery, and more.

![verdict / health score / likely causes](screenshots/steps/walk-up-diagnostics-verdict-health.png)

## Step 4: Paste into the ticket

Click **Copy ticket summary**. Type the ticket number in the box first and it's stamped on the report.

**Copy name + IP** grabs the machine name and address.

<!-- TODO screenshot: Copy ticket summary button -->

## Step 5: Find the reports

Written to the Desktop (Documents/Temp if the profile is locked down):

- HTML report
- JSON copy
- Plain-text ticket summary

Machine data only, nothing sent anywhere.

<!-- TODO screenshot: report files on Desktop -->

## Step 6: Run it again later

**Update** re-runs the check. A compare strip shows what changed since the previous report — including "fixed since last run."

<!-- TODO screenshot: compare strip -->

## Step 7: Optional extras

- **Memory test** and **Disk scan**: deeper checks
- **Optimize**: clear Temp, flush DNS, empty Recycle Bin, trim SSDs — runs only if you click it and confirm

> **⚠️ Warning:** Optimize is the only part that changes anything. It never touches the registry, services, user files, or drivers. For a check-only pilot, run `Run-WalkUp-Diagnostics-Pilot.bat` and Optimize is hidden entirely.

<!-- TODO screenshot: Optimize confirm dialog -->

## FAQ / Troubleshooting

**Does it install anything or phone home?**
No. Read-only, no cloud. Remove it by deleting the folder and any reports.

**Why do some checks say "limited"?**
Run as administrator for drive health, Defender details, and some logs.

**HP / Lenovo / Dell machine?**
It also points you to the vendor's own hardware diagnostics and boot key.

## Related

- [GitHub repo](https://github.com/JoshuaPopps/walk-up-diagnostics)
- [Release v1.0.0](https://github.com/JoshuaPopps/walk-up-diagnostics/releases/tag/v1.0.0)
