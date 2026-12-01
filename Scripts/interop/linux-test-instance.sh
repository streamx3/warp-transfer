#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Isolated Warpinator test instance for warp-transfer interop testing.
# Own settings (GSettings keyfile backend), own data dirs, private session bus, headless
# (broadway) display and its own ports, so it runs beside the machine's own Warpinator without
# touching it. Stop with ./linux-stop.sh.
#
# Everything it starts runs in $T: the other scripts find the instance by that working
# directory, never by process name alone, so the machine's own Warpinator is never stopped or
# used.
T="$HOME/warpcore-interop"
CODE="${1:-MyHomeGroup}"
# Not 42000/42001: grpc listens with SO_REUSEPORT, so a second Warpinator on the same ports
# starts without an error and the kernel splits connections between the two at random.
PORT="${WARP_TEST_PORT:-42100}"
REG_PORT=$((PORT + 1))

mkdir -p "$T/config/glib-2.0/settings" "$T/data" "$T/cache" "$T/inbox" && cd "$T" || exit 1

# Process names (never command lines: a shell in $T whose command mentions warpinator is not
# the instance) -> those that belong to the instance. dbus-run-session's name is cut to 15
# characters.
instance_pids() {
    for p in $(pgrep -u "$USER" "^($1)\$"); do
        [ "$(readlink "/proc/$p/cwd")" = "$T" ] && echo "$p"
    done
}
if [ -n "$(instance_pids warpinator)" ]; then
    echo "already running; stop it with ./linux-stop.sh" >&2
    exit 1
fi
# What an instance that was killed rather than stopped can leave: its display and its buses.
left=$(instance_pids 'broadwayd|dbus-daemon|dbus-run-sessio')
[ -n "$left" ] && kill $left && sleep 1
for p in "$PORT" "$REG_PORT"; do
    if [ -n "$(ss -ltnH "sport = :$p" 2>/dev/null)" ]; then
        echo "port $p is taken; set WARP_TEST_PORT to another base port" >&2
        exit 1
    fi
done

# Keep the identifier of an earlier run, or every start would be a new device to its peers.
KEYFILE="$T/config/glib-2.0/settings/keyfile"
ID=$(sed -n 's/^connect-id=//p' "$KEYFILE" 2>/dev/null | head -1)
cat > "$KEYFILE" <<KEYS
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
port=$PORT
reg-port=$REG_PORT
${ID:+connect-id=$ID}

KEYS

# Localhost only: the window is reachable through an SSH tunnel (ssh -L 8087:127.0.0.1:8087), not from the LAN.
broadwayd --address 127.0.0.1 :7 > "$T/broadway.log" 2>&1 &
sleep 1
unset DISPLAY WAYLAND_DISPLAY
export GDK_BACKEND=broadway BROADWAY_DISPLAY=:7 GSETTINGS_BACKEND=keyfile
export XDG_CONFIG_HOME="$T/config" XDG_DATA_HOME="$T/data" XDG_CACHE_HOME="$T/cache"
export WARPINATOR_DEBUG=1
exec dbus-run-session -- warpinator --debug --mode legacy > "$T/warpinator.log" 2>&1
