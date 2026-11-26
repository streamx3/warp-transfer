#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Isolated Warpinator test instance for warp-core interop testing.
# Own settings (GSettings keyfile backend), own data dirs, private session bus, headless
# (broadway) display. Never touches the regular dconf settings. Stop with ./stop.sh
T="$HOME/warpcore-interop"
CODE="${1:-MyHomeGroup}"
mkdir -p "$T/config/glib-2.0/settings" "$T/data" "$T/cache" "$T/inbox"
cat > "$T/config/glib-2.0/settings/keyfile" <<KEYS
[org/x/warpinator/preferences]
group-code='$CODE'
receiving-folder='file://$T/inbox'
ask-for-send-permission=false
no-overwrite=false
start-with-window=true
use-tray-icon=false
show-notifications=false
use-compression=true
autostart=false

KEYS
pkill -u "$USER" -x broadwayd 2>/dev/null
# Localhost only: the window is reachable through an SSH tunnel (ssh -L 8087:127.0.0.1:8087), not from the LAN.
broadwayd --address 127.0.0.1 :7 > "$T/broadway.log" 2>&1 &
sleep 1
unset DISPLAY WAYLAND_DISPLAY
export GDK_BACKEND=broadway BROADWAY_DISPLAY=:7 GSETTINGS_BACKEND=keyfile
export XDG_CONFIG_HOME="$T/config" XDG_DATA_HOME="$T/data" XDG_CACHE_HOME="$T/cache"
export WARPINATOR_DEBUG=1
exec dbus-run-session -- warpinator --debug --mode legacy > "$T/warpinator.log" 2>&1
