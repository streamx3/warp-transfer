# Interop harness

Runs the real Warpinator (Linux Mint's app; we are not affiliated) as an **isolated test
instance** on a Linux machine where it is installed, so warp-core can be tested against it
without touching that machine's own Warpinator settings.

- Settings come from a GSettings *keyfile* under `~/warpcore-interop/config`, not dconf.
- Data/cache dirs, the session bus (`dbus-run-session`) and the display (`broadwayd`, headless)
  are all private to the instance. Received files land in `~/warpcore-interop/inbox`.
- The instance auto-accepts offers (`ask-for-send-permission=false`, `no-overwrite=false`) and
  prefers compression.

```sh
scp Scripts/interop/linux-*.sh user@host:warpcore-interop/
ssh user@host 'nohup ~/warpcore-interop/linux-test-instance.sh MyHomeGroup >/dev/null 2>&1 &'

# Mac -> Linux
swift run warp send --group-code MyHomeGroup --to <host> some/folder file.txt

# Linux -> Mac: start a receiver, then ask the instance to send (over its private D-Bus)
swift run warp run --group-code MyHomeGroup --accept --dir /tmp/inbox -v
ssh user@host 'sh ~/warpcore-interop/linux-send-to.sh <our connect-id from `warp identity`>'

ssh user@host '~/warpcore-interop/linux-stop.sh'
```
