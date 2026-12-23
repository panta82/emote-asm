#!/bin/sh
# Install emote-asm for the current user, or remove it with --uninstall.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
bin="$HOME/.local/bin"
units="${XDG_DATA_HOME:-$HOME/.local/share}/systemd/user"

if [ "${1:-}" = "--uninstall" ]; then
    systemctl --user disable --now emote-asm.service || true
    rm -f "$bin/emote-asm" "$units/emote-asm.service"
    systemctl --user daemon-reload
    exit
fi

mkdir -p "$bin" "$units"
install -m 755 "$here/emote-asm" "$bin/emote-asm"
sed "s|/usr/bin/|%h/.local/bin/|" "$here/emote-asm.service" > "$units/emote-asm.service"
systemctl --user daemon-reload
systemctl --user enable emote-asm.service
systemctl --user restart emote-asm.service
echo "Installed. Press Ctrl+Super+Space."
