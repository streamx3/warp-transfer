# Interop harness

Runs the real Warpinator (Linux Mint's app; we are not affiliated) as an **isolated test
instance** on a Linux machine where it is installed, so warp-transfer can be tested against it
without touching that machine's own Warpinator settings.

- Settings come from a GSettings *keyfile* under `~/warpcore-interop/config`, not dconf.
- Data/cache dirs, the session bus (`dbus-run-session`) and the display (`broadwayd`, headless)
  are all private to the instance. Received files land in `~/warpcore-interop/inbox`.
- The instance auto-accepts offers (`ask-for-send-permission=false`, `no-overwrite=false`) and
  prefers compression.
- It listens on its **own ports, 42100/42101** (`WARP_TEST_PORT` changes the base). grpc listens
  with `SO_REUSEPORT`, so a second Warpinator on 42000/42001 starts without an error and the kernel
  splits connections between it and the machine's own Warpinator at random.
- The scripts find the instance by its working directory (`~/warpcore-interop`), never by process
  name alone: `linux-stop.sh` stops only the instance and `linux-send-to.sh` sends only from it,
  even while the machine's own Warpinator runs. It keeps its identifier across restarts.
- Both may announce the same host name: address the instance by its identifier
  (`connect-id` in `~/warpcore-interop/config/glib-2.0/settings/keyfile`), not by host name.

```sh
scp Scripts/interop/linux-*.sh user@host:warpcore-interop/
ssh user@host 'nohup ~/warpcore-interop/linux-test-instance.sh MyHomeGroup >/dev/null 2>&1 &'
ssh user@host 'grep connect-id ~/warpcore-interop/config/glib-2.0/settings/keyfile'

# Mac -> Linux
swift run warp send --group-code MyHomeGroup --to <its connect-id> some/folder file.txt

# Linux -> Mac: start a receiver, then ask the instance to send (over its private D-Bus)
swift run warp run --group-code MyHomeGroup --accept --dir /tmp/inbox -v
ssh user@host 'sh ~/warpcore-interop/linux-send-to.sh <our connect-id from `warp identity`>'

ssh user@host '~/warpcore-interop/linux-stop.sh'
```
