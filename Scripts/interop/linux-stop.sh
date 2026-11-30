#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Stops the isolated test instance started by linux-test-instance.sh, and nothing else: its
# processes are the ones running in $T. The machine's own Warpinator is left alone.
T="$HOME/warpcore-interop"

# Process names (never command lines: a shell in $T whose command mentions warpinator is not
# the instance) -> those that belong to the instance. dbus-run-session's name is cut to 15
# characters.
instance_pids() {
    for p in $(pgrep -u "$USER" "^($1)\$"); do
        [ "$(readlink "/proc/$p/cwd")" = "$T" ] && echo "$p"
    done
}
ALL='warpinator|broadwayd|dbus-daemon|dbus-run-sessio'

# Warpinator first, given time to say goodbye; then its session (dbus-run-session and the
# buses it started) and its display.
for names in warpinator "$ALL"; do
    pids=$(instance_pids "$names")
    [ -n "$pids" ] || continue
    kill $pids
    i=0
    while [ -n "$(instance_pids "$names")" ] && [ $i -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
done

left=$(instance_pids "$ALL")
if [ -n "$left" ]; then
    echo "still running:"
    ps -o pid,args -p "$(echo $left | tr ' ' ',')"
    exit 1
fi
echo stopped
