<div align="center">

<a href="https://loc-dp.github.io/atobar/">
  <img src="site/public/apple-touch-icon.png" alt="AtoBar icon" width="108" height="108" />
</a>

# AtoBar

**A free, native Swift macOS menu bar cockpit — live hardware telemetry, listening ports & containers, battery charge limiting, fan curves, and a floating HUD.**

<p>
  <a href="https://github.com/loc-dp/atobar/releases"><img src="https://img.shields.io/github/v/release/loc-dp/atobar?style=flat-square&label=release&color=FF5500" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/macOS-13.5%2B_(Apple_Silicon)-18181B?style=flat-square&logo=apple&logoColor=white" alt="macOS 13.5+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Swift-Zero_Dependencies-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift Zero Dependencies" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL_v3-blue?style=flat-square" alt="GNU GPLv3 License" /></a>
  <a href="https://loc-dp.github.io/atobar/"><img src="https://img.shields.io/badge/Website-Live_Demo-FF5500?style=flat-square" alt="Website & Live Demo" /></a>
  <a href="https://loc-dp.github.io/atobar/vi/"><img src="https://img.shields.io/badge/Tiếng_Việt-100%25-2E7D32?style=flat-square" alt="Vietnamese version" /></a>
</p>

<p>
  <a href="https://loc-dp.github.io/atobar/">Live Demo</a> &nbsp;•&nbsp;
  <a href="#features">Features</a> &nbsp;•&nbsp;
  <a href="#installing">Installing</a> &nbsp;•&nbsp;
  <a href="#fan-control-optional">Fan Control</a> &nbsp;•&nbsp;
  <a href="#battery-control-optional">Battery Control</a> &nbsp;•&nbsp;
  <a href="#network-and-privacy">Privacy</a> &nbsp;•&nbsp;
  <a href="#building-from-source">Build</a> &nbsp;•&nbsp;
  <a href="#license">License</a>
</p>

<a href="https://loc-dp.github.io/atobar/">
  <img src="docs/images/hero.png" alt="AtoBar menu bar, running projects, CPU, Battery popovers, and Floating HUD" width="920" />
</a>

<sub>100% free and open source under GNU GPLv3 — no accounts, no telemetry, no paywalled Pro tier.</sub>

</div>

---

## Features

| Pillar | What you get |
| --- | --- |
| **Menu bar & popovers** | 9 modular items (**CPU, GPU, Memory, Disks, Network, Sensors, Power, Time, Weather**) rendered as text, sparklines, bars, or pies in your choice of colors. |
| **Developer tools** | **Running projects**: dev servers, workers and **Docker / OrbStack / Colima / Podman** containers grouped by project folder, with their ports and memory, and one button to stop the whole project. Switch to the flat list of **listening TCP ports** to open, pin or stop a single one, plus app-grouped process search & quit/force quit. |
| **Battery control** | Optional battery charge limiting (**Apple PowerUI 80–100%** + **Direct SMC 20–100%**), **Sailing**, **Run on the charger**, Top Up, Discharge, Calibration, Heat Protection, MagSafe LED, Schedules, `atobar://` control links, and Bluetooth accessory batteries. |
| **Hardware & fans** | Per-core P/E CPU load, GPU & package power, SMC temperatures & fan RPM, SSD S.M.A.R.T. health, plus optional **one-click bundled fan control** with presets and custom curves. |
| **30-day local history** | Long-term SQLite history stored locally on your Mac. Click any spike on the 24h, 7d, or 30d CPU, memory, or temperature chart to see the apps behind it, or export to CSV. |
| **Floating HUD & rules** | Always-on-top customizable HUD pill, plus automation rules triggered by CPU, temperature, battery, free space, network changes, or a global hotkey. |
| **Lightweight & bilingual** | **~4 MB `.dmg`**, pure native Swift with **zero third-party dependencies**, full **English & Vietnamese** localization. |

---

## See it in action

<div align="center">
  <a href="https://loc-dp.github.io/atobar/">
    <img src="docs/images/preview.webp" alt="AtoBar animated preview showing menu bar popovers, stopping a whole project, battery charge limit, custom fan curves, spike history, and Light/Dark themes" width="880" />
  </a>
  <br />
  <sub>Click to try the interactive menu bar demo on <a href="https://loc-dp.github.io/atobar/">loc-dp.github.io/atobar</a> (<a href="https://loc-dp.github.io/atobar/vi/">Tiếng Việt</a>).</sub>
</div>

---

## Installing

> [!IMPORTANT]
> **First launch (unsigned open-source build):** AtoBar is signed ad-hoc and is **not notarized by Apple**, because this free project does not yet have a paid Apple Developer account ($99/year). macOS Gatekeeper will warn that it cannot verify the developer — this refers strictly to the [lack of Apple notarization](https://support.apple.com/en-us/102445), not malware. You can verify the download checksum below or [build AtoBar from source](#building-from-source). You only need to allow it once.

1. Download **`AtoBar.dmg`** and **`SHA256SUMS.txt`** from [GitHub Releases](https://github.com/loc-dp/atobar/releases). Only download AtoBar from that page. *(The release DMG targets Apple silicon; on an Intel Mac, [build from source](#building-from-source) — Intel is untested.)*
2. Verify the checksum in the folder where you saved both files:

   ```bash
   shasum -a 256 -c SHA256SUMS.txt
   ```

   Confirm it prints `AtoBar.dmg: OK`.
3. Open `AtoBar.dmg` and drag **AtoBar** into **Applications**.
4. Allow AtoBar once on first launch:
   - **Via System Settings (macOS 15+):** Open AtoBar → click **Done** (or **OK**) on the Gatekeeper dialog → open **System Settings > Privacy & Security**, scroll to **Security**, click **Open Anyway** next to AtoBar, and confirm with Touch ID or your password. *(On macOS 14 and earlier, right-click AtoBar in Applications and choose **Open**.)*
   - **Via Terminal (fastest, after checking `SHA256SUMS.txt`):**

     ```bash
     xattr -dr com.apple.quarantine /Applications/AtoBar.app
     ```

<details>
<summary>Notes on Homebrew & macOS menu bar visibility</summary>

- **Homebrew Cask:** AtoBar is not in the official `homebrew/cask` repository yet because Homebrew requires Apple notarization for casks.
- **Icons not showing on macOS 26+:** Make sure AtoBar is toggled on under **System Settings > Menu Bar**, and check that your MacBook's notch is not hiding overflow menu bar items.

</details>

### Updates

In **Settings > About**, you can check GitHub for a newer release manually or enable the weekly check. AtoBar only notifies you when a newer version is available and links to its Releases page; it never downloads or installs anything itself.

---

## Permissions

Every permission is optional. Without it, only the specific feature listed below is unavailable.

| Permission | Used for | Without it |
| --- | --- | --- |
| **Location** | Local weather, sunrise and sunset, Wi-Fi network name | Pick a city manually; Wi-Fi name shows as unknown |
| **Calendars** | Upcoming events in the Time menu | No calendar events listed |
| **Bluetooth** | Battery levels of connected Bluetooth accessories (AirPods, mice, keyboards) | No accessory batteries |
| **Notifications** | Rule notifications | Notification rules stay silent |

If you denied a permission and want to grant it later, enable AtoBar in **System Settings > Privacy & Security**.

---

## Network and privacy

AtoBar has **no account, no analytics, and no telemetry**. Settings and history stay on your Mac: history and most settings live in `~/Library/Application Support/AtoBar`, while language, menu bar positions, and chart range live in `app.atolab.bar` defaults. History records the names of the top CPU and memory apps for up to 30 days; you can disable or delete it anytime in Settings.

AtoBar only contacts these hosts:

| Host | When | What is sent |
| --- | --- | --- |
| `api.open-meteo.com` | Weather module is on | The coordinates of your location or chosen city |
| `geocoding-api.open-meteo.com` | You search for a city | The text you typed |
| Apple (geocoding) | Weather uses your current location | Your coordinates, to name the place |
| `api.ipify.org` | Only if you turn on "public IP" (off by default) | A plain request; the reply is your public IP |
| `api.github.com` | You check for updates, or turn on the weekly check | A request for the latest AtoBar release |
| Ping host (default `1.1.1.1`) | Network module measures latency | ICMP ping; change the host in Settings |

Container details are read from the local Docker/OrbStack/Colima/Podman socket and never leave your Mac.

---

## Fan control (optional)

Temperatures, power, and fan speeds are read from AppleSMC as your normal user, so **monitoring works without installing anything**. **Changing** fan speeds requires root privileges, so it stays off unless you enable the small helper bundled inside `AtoBar.app`.

- **From `AtoBar.dmg` (one click — no Terminal or Xcode needed):** Click **Enable…** in the Sensors popover, the Setup Wizard, or **Settings > Sensors & Fans > Enable Fan Control…**. macOS asks for your administrator password (or Touch ID) once. Remove it anytime via **Settings > Sensors & Fans > Remove Helper…** (or **Settings > Battery > Advanced**).
- **From source in Terminal (optional):**

  ```bash
  git clone https://github.com/loc-dp/atobar.git && cd atobar
  sudo ./Scripts/install-fan-helper.sh
  ```

**What the helper installs & allows:**

- Installs `atobar-fanctl` (root-owned) at `/Library/PrivilegedHelperTools/app.atolab.bar.fanctl`.
- Adds `/etc/sudoers.d/atobar-fanctl` (validated with `visudo`), allowing **only your user** to run **only that binary** without a password prompt.
- Accepts only a fixed allowlist of commands: `status`, `set <fan> <rpm>`, `auto`, `helper-version`, `probe-caps`, `read-temp`, `battery-restore`, and `battery-session`. Every fan speed is clamped to the fan's hardware minimum and maximum. Battery commands take named operations and bounded numbers — never raw AppleSMC keys or bytes — and a battery session is automatically undone if the app exits. See [SECURITY.md](SECURITY.md) for the full specification.

AtoBar restores fans to automatic whenever it quits, when a fan-curve rule stops applying, and on next launch if it crashed while fans were manual.

> [!WARNING]
> Forcing fans too low can allow your Mac to run hot. macOS still enforces hardware thermal protection, but use manual fan control at your own risk.

If the helper itself was ever killed with `SIGKILL` mid-battery-session and your Mac does not resume charging, run:

```bash
sudo /Library/PrivilegedHelperTools/app.atolab.bar.fanctl battery-restore
```

*(AtoBar also writes a marker file before each change and automatically restores on next launch; reinstalling the helper in **Settings > Battery > Advanced** also restores charging.)*

To remove the helper from Terminal (if built from source):

```bash
sudo ./Scripts/install-fan-helper.sh --uninstall
```

---

## Battery control (optional)

AtoBar can cap charging at a limit you choose to reduce battery wear. It stays **off until you turn Battery control on** in **Settings > Battery** — nothing else turns it on (not an update, imported profile, schedule, or control link). Enabling it shows the Power item in the menu bar and adds the Charging card with **Top Up**, **Discharge**, and **Calibrate** actions.

- **Charge limit:** Stops charging at your chosen target — **80% to 100%** via macOS's native limit, or **20% to 100%** where AtoBar manages the limit directly (see [Which Macs](#which-macs)).
- **Sailing:** Lets the battery drop a few percentage points below the limit before topping back up (ideal for Macs frequently unplugged). Configure under **Settings > Battery > When plugged in > When the limit is reached**.
- **Run on the charger:** While plugged in, holds the battery at its current level (or the next macOS-offered step above it, up to 100% above 95%) so your Mac runs from adapter power without cycling the battery. Replaces the limit and Sailing while active, and hands your limit back when AtoBar quits. Needs the helper on direct-backend Macs.
- **Top Up:** Charges to 100% once, then returns to your limit. If macOS Optimized Battery Charging is holding the battery back, Top Up and calibration ask macOS to charge now.
- **Optimized Battery Charging:** Shows macOS's real state and offers a one-click toggle (**Turn Off Optimized Charging** on the card, or **Let macOS optimize charging** under **Settings > Battery > Advanced**). AtoBar only changes it when you click.
- **Discharge:** Runs the Mac on battery down to your limit even while plugged in. Automatic discharge is off by default (**Settings > Battery > Advanced**).
- **Calibrate:** See [Calibration](#calibration).
- **Heat protection:** See [Heat protection](#heat-protection) (**Settings > Battery > Protection > Pause charging when hotter than**).
- **MagSafe light:** System, Off, Green, Amber, or Automatic (amber while charging, green while holding, off while discharging) on supported Macs.

### Which Macs

AtoBar detects which backend your Mac supports (if neither is available, Battery control is disabled and Settings explains why):

- **The Apple limit (PowerUI):** Uses macOS's built-in charge limit (normally 80–100% in steps of 5%). macOS continues holding the limit while sleeping and after AtoBar quits, and changes made in System Settings sync automatically. Charge limit, Sailing, Top Up, and heat protection at ≥80% work **without the helper**.
- **Direct (AppleSMC):** For Macs exposing direct charge keys in AppleSMC (including Intel Macs). Supports **20–100% in steps of 1%** while AtoBar is running. Requires the helper.

### The helper

Discharge, calibration, the MagSafe light, keeping active with the lid closed, and "Disconnect power when hot" use the same bundled helper as [Fan control](#fan-control-optional). Install or remove it with one click under **Settings > Battery > Advanced** (**Install Helper…** / **Remove Helper…**). Removing it restores normal charging first.

The helper automatically reverts its changes if AtoBar quits, crashes, or hangs, and re-enables the charger before sleep. If charging ever stays paused after the helper itself was force-killed, run:

```bash
sudo /Library/PrivilegedHelperTools/app.atolab.bar.fanctl battery-restore
```

### Heat protection

Enabled by default at **38 °C** (configurable 30–45 °C). Acts only while plugged in and clears 2 °C below the threshold:

- **Apple limit (battery ≥80%):** Lowers the limit to the minimum your Mac offers (typically 80%) until cooled.
- **Apple limit (battery <80%):** macOS cannot pause charging directly; if you enable **Disconnect power when hot** (off by default), AtoBar runs on battery until cooled or down by 10 points (never below 30%).
- **Direct:** Pauses charging immediately until cooled.

AtoBar will not start a discharge or calibration without a valid battery temperature reading.

### Discharge and calibration

> [!CAUTION]
> **Discharging while plugged in warms the battery** because the Mac runs off battery power without adapter assistance. Keep your Mac out of sleeves/bags and off soft surfaces. Discharge, calibration, and "Disconnect power when hot" pause when the lid closes unless you explicitly opt into **Keep going with the lid closed** in **Settings > Battery > Advanced**.

#### Calibration

Charges to 100%, discharges to 15%, charges back to 100%, holds for one hour, then returns to your charge limit. **Costs at least one full battery cycle** and takes ~8 hours or more, so AtoBar asks for confirmation first. Keep the charger connected; unplugging, heat, or closing the lid pauses it, and it ends with a notification upon completion, cancellation, or after 24 hours.

### Schedules

**Settings > Battery > Automation > Schedules** (**Edit…**) runs Top Up, set limit, or calibrate daily or on selected weekdays:

- Runs missed by up to 10 minutes (e.g., while asleep) still execute; older missed runs are skipped.
- A scheduled action never overrides an already-running activity (e.g., Top Up during calibration is skipped).
- Calibration scheduled while unplugged is skipped with a notification.
- Does nothing when Battery control is off; imported profiles preserve your local schedules.

### Shortcuts

AtoBar does not expose native App Intent actions in the release download because macOS requires an Apple Developer Team ID to run them (the source includes them via `./Scripts/build-app.sh --shortcuts` if you sign with your own Team ID).

To automate AtoBar from Apple Shortcuts today, use [Control links](#control-links) with the **Open URLs** action:

1. Enable **Settings > Battery > Automation > Allow control links**.
2. Create a shortcut with **Open URLs** pointing to a link such as `atobar://limit/80`.
3. Run it. Destructive/long-running actions (`discharge`, `calibrate`) always ask for confirmation first.

### Control links

Control links are **off by default** because any web page can trigger a custom URL scheme. Enable them in **Settings > Battery > Automation > Allow control links**. The host after `atobar://` is case-insensitive; path segments must be lowercase:

| Link | Action |
| --- | --- |
| `atobar://limit/80` | Sets charge limit (20–100, or nearest step offered by your Mac) |
| `atobar://topup`, `atobar://topup/stop` | Starts or stops a Top Up |
| `atobar://discharge`, `atobar://discharge/stop` | Starts or stops a discharge (always prompts before starting) |
| `atobar://calibrate`, `atobar://calibrate/stop` | Starts or stops calibration (always prompts before starting) |
| `atobar://sailing/on`, `atobar://sailing/off` | Toggles Sailing (enabling turns Run on the charger off) |
| `atobar://magsafe/system`, `off`, `green`, `amber`, `automatic` | Sets MagSafe LED behavior |

When enabled, a web page can adjust the limit, Sailing, MagSafe LED, or Top Up without prompting, and can stop an active session. `discharge` and `calibrate` always ask first (default button: **Cancel**; canceling suppresses prompting links for 5 minutes). Links can never enable Battery control, and unrecognized URLs are ignored.

---

## Uninstalling

1. If you enabled Battery control, turn **Battery control** off in **Settings > Battery** first to restore your original macOS charge limit.
2. If you installed the helper, click **Remove Helper…** in **Settings > Sensors & Fans** or **Settings > Battery > Advanced** (or run `sudo ./Scripts/install-fan-helper.sh --uninstall` from the repo).
3. Quit AtoBar and move `/Applications/AtoBar.app` to the Trash.
4. Remove local settings, history, and preferences:

   ```bash
   rm -rf "$HOME/Library/Application Support/AtoBar"
   defaults delete app.atolab.bar
   ```

---

## Building from source

Requires **macOS 13.5+** and **Xcode 15.3+** (Swift 5.10+). Zero external SwiftPM dependencies.

```bash
git clone https://github.com/loc-dp/atobar.git && cd atobar
swift test                         # run the full unit test suite (1,800+ tests)
swift run AtoBar                   # run a debug build
./Scripts/build-app.sh             # build dist/AtoBar.app (signed ad-hoc)
./Scripts/build-app.sh --install   # also copy to /Applications and relaunch
./Scripts/build-app.sh --dmg       # build dist/AtoBar.dmg + dist/SHA256SUMS.txt
```

You can also open `Package.swift` directly in Xcode. Hardware-dependent tests run on demand with `ATOBAR_HW_TESTS=1 swift test`.

---

## Languages

AtoBar ships in **English** (default) and **Vietnamese**. Switch languages in **Settings > General > Language**, then relaunch.

Community translations are very welcome. English strings in code act as keys, and each locale lives in `Bundle/Localization/<code>.lproj/Localizable.strings`. Check translation completeness with:

```bash
python3 Scripts/check-strings.py
```

---

## Moving from StatBar

AtoBar was previously named **StatBar**. On first launch, AtoBar copies `~/Library/Application Support/StatBar/config.json` and your menu bar layout while leaving the old files untouched. macOS will re-prompt for Location and Calendar access because the bundle identifier changed to `app.atolab.bar`.

---

## Support AtoBar

AtoBar is free and open source, and a donation is optional: it changes nothing in the app. If it is useful to you, you can support it on [Ko-fi](https://ko-fi.com/locdp).

The goal is **$99 a year** for an Apple Developer ID. With it AtoBar can be signed and notarized, which removes the Gatekeeper warning on first launch, lets AtoBar list its own actions in Shortcuts and allows an official Homebrew Cask.

<details>
<summary>In Vietnam: donate by bank transfer (VietQR)</summary>

<br>

<img src="docs/images/vietqr.png" alt="VietQR code for donating to AtoBar by bank transfer" width="200">

</details>

---

## Contributing

Bug reports, hardware compatibility notes, and translations are always welcome. For new features, please open an issue to discuss the design before writing code.

- Contribution guide: [CONTRIBUTING.md](CONTRIBUTING.md)
- Security policy & helper threat model: [SECURITY.md](SECURITY.md)
- Landing page & interactive web demo: [`site/`](site/README.md) → [loc-dp.github.io/atobar](https://loc-dp.github.io/atobar/)

---

## License

AtoBar is free and open-source software licensed under the **[GNU General Public License v3.0](LICENSE)** (`GPL-3.0`).

You are free to use, study, modify, and redistribute AtoBar under the terms of the GPLv3. Any modified version or derivative work that you distribute must also be licensed under GPLv3 with its complete corresponding source code made available.

- **Trademarks:** AtoBar is an independent project. It is not affiliated with, endorsed by, or sponsored by Apple, Bjango (iStat Menus), or the authors of Stats. These and other product names are trademarks of their respective owners and appear only to describe how AtoBar compares.

- **Third-party font:** Display headings use [Be Vietnam Pro](https://github.com/bettergui/BeVietnamPro), bundled under the [SIL Open Font License 1.1](Bundle/Fonts/OFL.txt).

---

<div align="center">
  <sub>Made by <strong>Ato Lab</strong> — also check out <a href="https://atodeck.com">AtoDeck</a>.</sub>
</div>
