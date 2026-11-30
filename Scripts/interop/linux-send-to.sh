#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Builds a test tree and asks the isolated Warpinator instance to send it to a peer over D-Bus.
T="$HOME/warpcore-interop"; S="$T/outbox"
rm -rf "$S"; mkdir -p "$S/linux-tree/a/b" "$S/linux-tree/empty"
head -c 5242880 /dev/urandom > "$S/linux-tree/five-mib-exact.bin"
head -c 3000001 /dev/urandom > "$S/linux-tree/a/odd.bin"
echo "hello from mint" > "$S/linux-tree/a/b/hello.txt"
: > "$S/linux-tree/a/b/empty.txt"
ln -s ../odd.bin "$S/linux-tree/a/b/rel-link"
chmod 700 "$S/linux-tree/a/odd.bin"
printf 'Grüße ünïcödé\n' > "$S/naïve café.txt"
(cd "$S" && find . -type f -exec sha256sum {} \; | sort -k2) > "$T/laptop-sums.txt"
# The instance's own Warpinator, found by its working directory: the first "warpinator" could
# be the machine's own app, which would then send these files to the peer itself.
PID=""
for p in $(pgrep -u "$USER" -x warpinator); do
    [ "$(readlink "/proc/$p/cwd")" = "$T" ] && PID=$p && break
done
[ -n "$PID" ] || { echo "the test instance is not running" >&2; exit 1; }
export "$(tr '\0' '\n' < "/proc/$PID/environ" | grep ^DBUS_SESSION_BUS_ADDRESS=)"
echo "online remotes:"; gdbus call --session --dest org.x.Warpinator --object-path /org/x/Warpinator --method org.x.Warpinator.ListRemotes
gdbus call --session --dest org.x.Warpinator --object-path /org/x/Warpinator --method org.x.Warpinator.SendFiles "$1" "['file://$S/linux-tree', 'file://$S/na%C3%AFve%20caf%C3%A9.txt']"
