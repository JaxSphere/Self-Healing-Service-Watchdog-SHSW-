#!/usr/bin/env bash
# =============================================================================
# install.sh - install SHSW for the current user (no root).
#
#   ./install.sh                 install files
#   ./install.sh --enable-timer  ...and start the every-minute shsw.timer
#
# Layout:
#   ~/.local/bin/shsw                       main script
#   ~/.local/share/shsw/lib/*.sh            modules
#   ~/.config/shsw/shsw.conf                config (never overwritten)
#   ~/.config/systemd/user/shsw.{service,timer}
#   ~/.local/share/man/man1/shsw.1          man page
# =============================================================================
set -euo pipefail

SRC=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BIN_DIR=$HOME/.local/bin
LIB_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/shsw/lib
CONF_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/shsw
UNIT_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
MAN_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/man/man1
ENABLE_TIMER=0

trap 'echo "install.sh: failed at line $LINENO" >&2' ERR

for arg in "$@"; do
    case $arg in
        --enable-timer) ENABLE_TIMER=1 ;;
        -h|--help) sed -n '3,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "install.sh: unknown option $arg" >&2; exit 64 ;;
    esac
done

if [[ $EUID -eq 0 ]]; then
    echo "install.sh: run this as your normal user, not root - SHSW manages systemd --user services" >&2
    exit 64
fi

# Dependency check (warn about optional ones, fail on required ones).
missing=()
for c in bash systemctl journalctl flock logger; do command -v "$c" >/dev/null || missing+=("$c"); done
((${#missing[@]} == 0)) || { echo "install.sh: missing required: ${missing[*]}" >&2; exit 69; }
for c in ss curl notify-send; do
    command -v "$c" >/dev/null || echo "note: optional '$c' not found (needed only for the matching feature)"
done

echo "Installing SHSW from $SRC"
install -d "$BIN_DIR" "$LIB_DIR" "$CONF_DIR" "$UNIT_DIR" "$MAN_DIR"
install -m 0755 "$SRC/shsw" "$BIN_DIR/shsw"
install -m 0644 "$SRC"/lib/*.sh "$LIB_DIR/"
install -m 0644 "$SRC/systemd/shsw.service" "$SRC/systemd/shsw.timer" "$UNIT_DIR/"
install -m 0644 "$SRC/shsw.1" "$MAN_DIR/shsw.1"
echo "  $BIN_DIR/shsw"
echo "  $LIB_DIR/{log,config,health,recover}.sh"
echo "  $UNIT_DIR/shsw.service, shsw.timer"
echo "  $MAN_DIR/shsw.1"

# Never clobber an existing, possibly customised config.
if [[ -e $CONF_DIR/shsw.conf ]]; then
    install -m 0644 "$SRC/shsw.conf" "$CONF_DIR/shsw.conf.example"
    echo "  kept existing $CONF_DIR/shsw.conf (new example: shsw.conf.example)"
else
    install -m 0644 "$SRC/shsw.conf" "$CONF_DIR/shsw.conf"
    echo "  $CONF_DIR/shsw.conf"
fi

systemctl --user daemon-reload

if ((ENABLE_TIMER)); then
    systemctl --user enable --now shsw.timer
    echo "shsw.timer enabled (runs 'shsw check' every minute)"
fi

case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *) echo "NOTE: $BIN_DIR is not in your PATH; add: export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
esac

cat <<EOF

Done. Next steps:
  1. Edit $CONF_DIR/shsw.conf
  2. shsw validate && shsw check
  3. systemctl --user enable --now shsw.timer      (or see cron/shsw.cron)
  Tip: 'loginctl enable-linger $USER' keeps user services and the timer
       running while you are logged out.
EOF
