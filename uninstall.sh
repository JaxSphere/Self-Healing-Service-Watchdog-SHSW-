#!/usr/bin/env bash
# =============================================================================
# uninstall.sh - remove SHSW for the current user.
#
#   ./uninstall.sh          remove program, modules, units, man page
#   ./uninstall.sh --purge  ...also remove ~/.config/shsw and ~/.local/state/shsw
# =============================================================================
set -euo pipefail

BIN=$HOME/.local/bin/shsw
SHARE_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/shsw
CONF_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/shsw
UNIT_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
MAN=${XDG_DATA_HOME:-$HOME/.local/share}/man/man1/shsw.1
STATE_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/shsw
PURGE=0

for arg in "$@"; do
    case $arg in
        --purge) PURGE=1 ;;
        -h|--help) sed -n '3,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "uninstall.sh: unknown option $arg" >&2; exit 64 ;;
    esac
done

# Stop the timer first so it cannot fire half-way through the removal.
systemctl --user disable --now shsw.timer 2>/dev/null || true
systemctl --user stop shsw.service 2>/dev/null || true

rm -f -- "$BIN" "$UNIT_DIR/shsw.service" "$UNIT_DIR/shsw.timer" "$MAN"
rm -rf -- "${SHARE_DIR:?}/lib"
rmdir -- "$SHARE_DIR" 2>/dev/null || true   # only if now empty (demo may live there)
systemctl --user daemon-reload
echo "Removed shsw program, modules, systemd units and man page."

if ((PURGE)); then
    rm -rf -- "$CONF_DIR" "$STATE_DIR"
    echo "Purged $CONF_DIR and $STATE_DIR."
else
    echo "Kept config ($CONF_DIR) and logs/state ($STATE_DIR); use --purge to delete them."
fi
echo "If you added the cron line from cron/shsw.cron, remove it with 'crontab -e'."
