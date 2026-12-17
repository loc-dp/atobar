#!/usr/bin/env bash
# Installs (or removes) AtoBar's optional helper for fans and battery.
#
# For people building AtoBar from source: it builds the helper from this folder and needs
# your admin password once. A downloaded AtoBar.app does not need it: Settings > Sensors & Fans >
# Enable Fan Control… installs the same helper from inside the app.
#
#   sudo ./Scripts/install-fan-helper.sh             # build + install
#   sudo ./Scripts/install-fan-helper.sh --uninstall # restore auto fans + remove
#
# What it installs:
#   /Library/PrivilegedHelperTools/app.atolab.bar.fanctl  root-owned helper binary
#   /etc/sudoers.d/atobar-fanctl                          lets your user run only that
#                                                          binary as root without a password
#
# It also removes the helper from the app's old name (StatBar), if present.
#
# The helper accepts only `status`, `set <fan> <rpm>`, `auto`, `helper-version`, `probe-caps`,
# `read-temp`, `battery-restore` and `battery-session`, and clamps every fan speed to the fan's own
# min/max RPM.
set -euo pipefail

HELPER_DIR="/Library/PrivilegedHelperTools"
HELPER="$HELPER_DIR/app.atolab.bar.fanctl"
# sudo ignores files in sudoers.d whose name contains a dot, so no dot here.
SUDOERS_FILE="/etc/sudoers.d/atobar-fanctl"
LEGACY_HELPER="$HELPER_DIR/com.statbar.fanctl"
LEGACY_SUDOERS="/etc/sudoers.d/statbar-fanctl"

remove_legacy() {
    if [[ -e "$LEGACY_HELPER" || -e "$LEGACY_SUDOERS" ]]; then
        rm -f "$LEGACY_SUDOERS" "$LEGACY_HELPER"
        echo "Removed the old StatBar helper."
    fi
}

if [[ "$(id -u)" -ne 0 ]]; then
    echo "Run with sudo: sudo $0 ${1:-}" >&2
    exit 1
fi

TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
    echo "Run this through sudo from your own user account (SUDO_USER is not set)." >&2
    exit 1
fi

if [[ "${1:-}" == "--uninstall" ]]; then
    result="AtoBar helper removed."
    if [[ -x "$HELPER" ]]; then
        # Battery first, so it is back to normal even if the fans fail. A helper from before battery
        # control exits 64 here: it never changed the battery, so that is not worth a warning.
        # Its usage message is kept out of the terminal for 64; any other failure shows its own error.
        battery_errors="$(mktemp)"
        battery_status=0
        "$HELPER" battery-restore 2>"$battery_errors" || battery_status=$?
        if [[ "$battery_status" -ne 64 ]]; then
            cat "$battery_errors" >&2
        fi
        rm -f "$battery_errors"
        fans_status=0
        "$HELPER" auto || fans_status=$?
        if [[ "$fans_status" -ne 0 ]]; then
            echo "warning: could not restore automatic fans" >&2
        fi
        if [[ "$battery_status" -ne 0 && "$battery_status" -ne 64 ]]; then
            # Only the helper can put the battery back, so it stays until that has worked.
            cat >&2 <<EOF
Battery charging could not be put back to normal, so the AtoBar helper was not removed.
Quit AtoBar, try the restore by hand, then run this script again:
  sudo $HELPER battery-restore
Removing the helper before that can leave the charger off. To remove it anyway:
  sudo rm -f $SUDOERS_FILE $HELPER
EOF
            exit 1
        fi
        if [[ "$fans_status" -eq 0 ]]; then
            result="$result Fans and battery charging are back to normal."
        else
            result="$result Battery charging is back to normal."
        fi
    fi
    rm -f "$SUDOERS_FILE" "$HELPER"
    remove_legacy
    echo "$result"
    exit 0
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# Build as the normal user so .build/ does not end up owned by root.
sudo -H -u "$TARGET_USER" swift build -c release --product atobar-fanctl
BIN_DIR="$(sudo -H -u "$TARGET_USER" swift build -c release --show-bin-path)"

# The helper directory must not be writable by anyone but root, otherwise the
# binary could be swapped for something else that sudo would then run as root.
[[ -d "$HELPER_DIR" ]] || install -d -o root -g wheel -m 755 "$HELPER_DIR"
if [[ "$(stat -f '%Su' "$HELPER_DIR")" != "root" ]] || [[ -n "$(find "$HELPER_DIR" -maxdepth 0 -perm -g+w -o -maxdepth 0 -perm -o+w)" ]]; then
    echo "$HELPER_DIR must be owned by root and not group/world writable." >&2
    exit 1
fi
install -o root -g wheel -m 755 "$BIN_DIR/atobar-fanctl" "$HELPER"

TMP_SUDOERS="$(mktemp)"
trap 'rm -f "$TMP_SUDOERS"' EXIT
printf '%s ALL=(root) NOPASSWD: %s\n' "$TARGET_USER" "$HELPER" > "$TMP_SUDOERS"
visudo -cf "$TMP_SUDOERS" >/dev/null
install -o root -g wheel -m 440 "$TMP_SUDOERS" "$SUDOERS_FILE"
remove_legacy

# Confirm the app will be able to run the helper without a password prompt.
if sudo -u "$TARGET_USER" sudo -n "$HELPER" status; then
    echo "AtoBar helper installed. In AtoBar, open the Sensors menu and click \"Check Again\" (or restart the app)."
else
    echo "Helper installed, but 'sudo -n' still asks for a password. Check that /etc/sudoers includes /private/etc/sudoers.d." >&2
    exit 1
fi
