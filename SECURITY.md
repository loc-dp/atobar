# Security Policy

## Supported versions

Only the latest release on the
[Releases page](https://github.com/loc-dp/atobar/releases) gets security fixes.

## Reporting a vulnerability

Please do **not** open a public issue for a security problem. Report it privately through
GitHub: open the repository's **Security** tab and choose **Report a vulnerability**.

Include the AtoBar version, your macOS version and Mac model, and the steps to reproduce.
AtoBar is maintained by one person in their spare time; expect a first reply within a
week.

## Scope and privileges

AtoBar runs as your normal user. The parts most relevant to security are:

- **Fan and battery helper (optional).** **Enable Fan Control…** or **Install Helper…**
  in the app, or `sudo ./Scripts/install-fan-helper.sh` from source, installs a root-owned
  binary at `/Library/PrivilegedHelperTools/app.atolab.bar.fanctl` and a sudoers entry at
  `/etc/sudoers.d/atobar-fanctl` that lets the installing user run that one binary as root
  without a password. The helper accepts only these commands:

  - `status`, `set <fan> <rpm>` and `auto` for the fans. Speeds are clamped to each fan's own
    limits.
  - `helper-version`, `probe-caps` and `read-temp`, which only read.
  - `battery-restore`, which puts the adapter, the charge inhibit, the charge cap, the 80% hold
    and the MagSafe LED back to what macOS does by itself. It does not touch the sleep setting.
  - `battery-session`, which reads one command per line from its standard input:
    `discharge-on <15-95>`, `discharge-off`, `charge-inhibit on|off`, `charge-cap <20-100>`,
    `hardware-80 on|off`, `magsafe-led system|off|green|amber`, `clamshell-sleep on|off` and
    `ping`.

  Anything that lets another user or process run other commands as root through it, or write
  other AppleSMC keys, is in scope.

  The helper never takes an AppleSMC key or a raw byte from its caller. The keys and values
  behind each command are constants in the helper, and a number outside its range is refused.
  The session rules are enforced by the helper itself, not by the app:

  - One session at a time, through a lock file in `/var/run`. A second one exits at once.
  - A command line is at most 64 bytes; a longer one is dropped with an error.
  - The session ends, and the helper puts back the adapter, the charge inhibit, the charge cap,
    the MagSafe LED and the sleep setting it found, when its input closes (so also when the
    app crashes or is killed), on any of the ending signals, and after 30 seconds awake without
    a line. Time asleep does not count. A hung AtoBar ends the session this way too: it stops
    sending lines about 25 seconds after its battery control last showed a sign of life.
  - When the Mac goes to sleep the helper only turns the adapter back on, and refuses a new
    discharge until the Mac wakes. The session stays open: the charge inhibit, the charge cap,
    the LED and the sleep setting stay as they are until it ends.
  - A discharge ends by itself, which the helper checks every few seconds, when the charge
    reaches the floor or cannot be read, and when the lid is closed unless `clamshell-sleep on`
    was sent. A new one is refused while the Mac is going to sleep.

  With ad-hoc signing the helper cannot check that its caller is AtoBar. It only accepts the
  macOS user who installed it, so **any program running as that user can start a session**.
  The worst it can do is discharge the battery down to 15%, stop the battery from charging for
  as long as it keeps the session running, change the MagSafe LED, keep the Mac awake with the
  lid closed, and leave the 80% hold switched on where the Mac has one (`CHWA`): that one is
  meant to outlive a session, and `battery-restore` clears it. Fans can already be set to any
  speed in the allowed range by the same program through `set`.

  One gap remains. If the root helper itself is killed with SIGKILL, which no signal handler
  can catch, it cannot put anything back. The adapter can stay off, charging can stay stopped
  or capped, the LED can stay changed, and the sleep setting can stay on "never sleep". AtoBar
  writes a marker file before each change, so its next launch undoes what its own killed session
  or helper left. The 80% hold is the exception, because it is meant to stay on while the Mac
  sleeps and after AtoBar has quit. While its option is on, the next launch releases the hold
  because of that option, without a marker. When the option is switched off and the helper cannot
  release the hold, AtoBar writes the marker, and the hold is released as soon as the helper works
  again, also after a relaunch. For a session that another program started, run this by hand:

  ```bash
  sudo /Library/PrivilegedHelperTools/app.atolab.bar.fanctl battery-restore
  ```

  That covers everything but the sleep setting. If `pmset -g` shows `SleepDisabled 1` and you
  did not set it yourself, turn it off with `sudo pmset -a disablesleep 0`. (The helper sets and
  reads that same setting; `man pmset` does not list it, but `pmset` itself knows it.) Only root
  can send SIGKILL to the helper.

  Release builds carry the helper's SHA-256 inside the app's executable. The installer copies
  the helper into a root-owned folder and installs that copy only if the hash matches. This
  stops a swapped helper, not a modified app: without a Developer ID signature, malware that
  already runs as your user could replace all of AtoBar.app and wait for you to enter your
  admin password. Check the DMG against `SHA256SUMS.txt`, and do not install the helper if
  you do not need it.
- **Control links (optional, off by default).** Any web page can open an `atobar://` link, so
  AtoBar ignores them until you turn on **Allow control links** in **Settings > Battery**. With
  them on, a page can, without asking you:

  - set the charge limit (20 to 100%, or the nearest limit the Mac offers), start or stop a Top Up, turn Sailing on or off and change
    the MagSafe light;
  - stop a discharge or a calibration that is running.

  A page cannot make AtoBar do any of these:

  - Turn battery control on. A link while control is off does nothing, apart from one
    notification per launch that says so.
  - Start a discharge or a calibration without a click. Those links show a question first, with
    Cancel as the default button, and the question names the link as the source. Once you
    cancel, AtoBar ignores links that ask for 5 minutes, so a page cannot keep the question on
    the screen.
  - Turn on control links, lid-closed operation or "Disconnect power when hot", or install,
    update or remove the helper.
  - End an activity that is running by starting another one. A link that would do so is refused.

  A link is accepted only in the exact forms listed in the README. Anything else, such as a
  limit outside 20 to 100, an extra path part, a query or an unknown name, is dropped, and a link
  opened more than a minute ago, or twice while one is waiting, is not run. A profile you import
  never changes your control links setting. If a page opens links you did not expect, turn
  the setting off.
- **Process and port actions.** AtoBar can send quit and kill signals to your own
  processes. It cannot signal processes of other users.
- **Local data.** Settings and history, including the names of the busiest apps, are stored
  unencrypted in `~/Library/Application Support/AtoBar`.
- **Network.** The only hosts AtoBar contacts are listed in the README under
  "Network and privacy".
- **Distribution.** Release builds are signed ad-hoc and not notarized. Each release
  publishes `SHA256SUMS.txt`; a DMG that does not match it did not come from this project.
