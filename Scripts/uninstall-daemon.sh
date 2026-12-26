#!/bin/bash
# uninstall-daemon.sh — removes the Veil privileged helper for this fork only. Run as root (one admin prompt).
set -uo pipefail

LABEL="io.github.eg5or.northwake.mac.helper"
PLIST="/Library/LaunchDaemons/${LABEL}.plist"
INSTALL_DIR="/Library/Application Support/Northwake/helper"

log() { echo "[uninstall-daemon] $*"; }

if [ "$(id -u)" != "0" ]; then
  log "ERROR: must run as root"; exit 1
fi

# Ask the helper's own teardown to run before the daemon goes away: booting it
# out with a tunnel up would leave the machine without a default route.
if /bin/launchctl print "system/${LABEL}" >/dev/null 2>&1; then
  /bin/launchctl bootout "system/${LABEL}" 2>/dev/null || true
  log "unloaded ${LABEL}"
fi

/bin/rm -f "${PLIST}"
/bin/rm -rf "${INSTALL_DIR}"
/bin/rmdir "/Library/Application Support/Northwake" 2>/dev/null || true

log "Helper removed."
