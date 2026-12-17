#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
#
# Build numbers for the apps: one counter per platform, raised by one on every build (owner,
# 2026-12-17: "Their numbers should grow separately ... It can be useful for debugging").
#
#   build-number.sh next ios|mac     Raise the counter, record the build, write the number for the
#                                    build to read (Apps/Config/BuildNumber.<platform>.xcconfig).
#                                    The iOS and Mac schemes run this before every build.
#   build-number.sh show ios|mac [N] Where build N came from (commit, time, configuration...);
#                                    without N, the last ten.
#   build-number.sh current ios|mac  The last number given out.
#
# The counters and the log are kept outside the repository, so that a clean checkout does not
# start again at 1 (App Store Connect refuses a build number it has seen for that version):
# ~/Library/Application Support/Warp Transfer Builds/, or $WT_BUILD_STATE.
# Part of Warp Transfer, a third-party, Warpinator-compatible app.
# Not affiliated with Linux Mint or the Warpinator developers.

set -eu

command=${1:-}
platform=${2:-}
case "$platform" in
    ios | mac) ;;
    *) echo "usage: $0 next|show|current ios|mac [N]" >&2; exit 2 ;;
esac

root=$(cd "$(dirname "$0")/.." && pwd)
state=${WT_BUILD_STATE:-"$HOME/Library/Application Support/Warp Transfer Builds"}
counter="$state/$platform.last"
log="$state/$platform.log"
xcconfig="$root/Apps/Config/BuildNumber.$platform.xcconfig"

# Where the counters start: the last number used before this tool. iOS 0.1.0 (1) and
# 0.1.1 (77) were uploaded by hand; the Mac app has none.
case "$platform" in
    ios) floor=77 ;;
    mac) floor=0 ;;
esac

last() {
    n=$(cat "$counter" 2>/dev/null || true)
    case "$n" in '' | *[!0-9]*) n=$floor ;; esac
    [ "$n" -ge "$floor" ] || n=$floor
    echo "$n"
}

case "$command" in
current)
    last
    ;;
show)
    [ -f "$log" ] || { echo "no builds recorded for $platform" >&2; exit 1; }
    printf 'build\ttime\tcommit\ttree\tconfiguration\tplatform\taction\tswitches\n'
    if [ -n "${3:-}" ]; then
        awk -F '\t' -v n="$3" '$1 == n' "$log"
    else
        tail -n 10 "$log"
    fi
    ;;
next)
    mkdir -p "$state"
    # One build at a time takes a number: a lock directory, given up on after 30 s (a build that
    # died holding it).
    lock="$state/$platform.lock"
    tries=0
    until mkdir "$lock" 2>/dev/null; do
        tries=$((tries + 1))
        if [ $tries -ge 300 ]; then rmdir "$lock" 2>/dev/null || true; tries=0; fi
        sleep 0.1
    done
    trap 'rmdir "$lock" 2>/dev/null || true' EXIT

    n=$(( $(last) + 1 ))
    printf '%s\n' "$n" > "$counter.tmp" && mv "$counter.tmp" "$counter"

    commit=$(git -C "$root" rev-parse --short HEAD 2>/dev/null || echo unknown)
    tree=$( [ -z "$(git -C "$root" status --porcelain --untracked-files=no 2>/dev/null)" ] && echo clean || echo dirty)
    switches=""
    [ "${WT_CHOOSE_OPENS_APP:-NO}" = YES ] && switches="WT_CHOOSE_OPENS_APP=YES"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$(date +%Y-%m-%dT%H:%M:%S%z)" "$commit" "$tree" \
        "${CONFIGURATION:-?}" "${PLATFORM_NAME:-?}" "${ACTION:-${XCODE_ACTION:-build}}" "$switches" >> "$log"

    printf '// Written by Scripts/build-number.sh before each build; not in git.\nCURRENT_PROJECT_VERSION = %s\n' "$n" \
        > "$xcconfig.tmp" && mv "$xcconfig.tmp" "$xcconfig"
    echo "$n"
    ;;
*)
    echo "usage: $0 next|show|current ios|mac [N]" >&2
    exit 2
    ;;
esac
