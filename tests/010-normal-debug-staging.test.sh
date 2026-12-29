#!/usr/bin/env bash
# Tests for normal vs debug overlay/ramdisk staging (urfkill drop-in, sleep
# hooks, executable bits) and debug-only initrd hung_task panic forensics.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=scripts/build-helpers.sh
source "${repo_root}/scripts/build-helpers.sh"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# --- Real repo layout checks ------------------------------------------------
[ -f "${repo_root}/overlay/system/etc/systemd/system/urfkill.service.d/rfkill-wait.conf" ] \
    || fail "urfkill rfkill-wait.conf missing from common overlay"
[ ! -e "${repo_root}/overlay-debug/system/etc/systemd/system/urfkill.service.d/rfkill-wait.conf" ] \
    || fail "urfkill rfkill-wait.conf still present in overlay-debug"

for h in 00-husky-bt-quiesce 00-husky-wifi-quiesce 90-husky-wifi-recover; do
    [ -f "${repo_root}/overlay/system/lib/systemd/system-sleep/${h}" ] \
        || fail "sleep hook ${h} missing from common overlay"
    [ ! -e "${repo_root}/overlay-debug/system/lib/systemd/system-sleep/${h}" ] \
        || fail "sleep hook ${h} still present in overlay-debug"
    [ -x "${repo_root}/overlay/system/lib/systemd/system-sleep/${h}" ] \
        || fail "sleep hook ${h} is not executable in working tree"
done
[ ! -e "${repo_root}/ramdisk-overlay/husky-debug-initrd" ] \
    || fail "husky-debug-initrd marker must never exist in repo ramdisk-overlay"

# --- Sandbox fixtures for stage_variant_overlays ----------------------------
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

fake_repo="${work}/repo"
pt="${work}/port-tree"
mkdir -p "${fake_repo}/overlay-debug/system/lib/systemd/system-sleep"
mkdir -p "${pt}/overlay/system/lib/systemd/system-sleep" "${pt}/ramdisk-overlay/scripts"

printf 'debug-only\n' > "${fake_repo}/overlay-debug/debug-only.marker"
printf 'debug-override\n' > "${fake_repo}/overlay-debug/override.txt"
# Shebang so MSYS2/Git Bash -x reflects executable intent on NTFS too.
printf '#!/bin/sh\n' > "${fake_repo}/overlay-debug/system/lib/systemd/system-sleep/99-debug-hook"
chmod 0644 "${fake_repo}/overlay-debug/system/lib/systemd/system-sleep/99-debug-hook"

printf 'base\n' > "${pt}/overlay/override.txt"
printf '#!/bin/sh\n' > "${pt}/overlay/system/lib/systemd/system-sleep/00-base-hook"
chmod 0644 "${pt}/overlay/system/lib/systemd/system-sleep/00-base-hook"
printf '#!/bin/sh\n' > "${pt}/ramdisk-overlay/scripts/halium"
chmod 0644 "${pt}/ramdisk-overlay/scripts/halium"

# normal: common overlay untouched, debug files not merged, marker removed.
touch "${pt}/ramdisk-overlay/husky-debug-initrd"
stage_variant_overlays "${fake_repo}" "${pt}" normal
[ "$(cat "${pt}/overlay/override.txt")" = "base" ] || fail "normal overwrote base overlay file"
[ ! -e "${pt}/overlay/debug-only.marker" ] || fail "normal copied overlay-debug marker"
[ ! -e "${pt}/ramdisk-overlay/husky-debug-initrd" ] || fail "normal left husky-debug-initrd marker"
[ -x "${pt}/overlay/system/lib/systemd/system-sleep/00-base-hook" ] || fail "normal hook not executable"
[ -x "${pt}/ramdisk-overlay/scripts/halium" ] || fail "normal halium script not executable"

# debug: overlay-debug merged, initrd marker created, sleep hook modes fixed
# AFTER merge (99-debug-hook was 0644 in overlay-debug).
stage_variant_overlays "${fake_repo}" "${pt}" debug
[ "$(cat "${pt}/overlay/override.txt")" = "debug-override" ] || fail "debug did not apply overlay-debug override"
[ -f "${pt}/overlay/debug-only.marker" ] || fail "debug did not merge debug-only marker"
[ -f "${pt}/ramdisk-overlay/husky-debug-initrd" ] || fail "debug missing husky-debug-initrd marker"
[ -x "${pt}/overlay/system/lib/systemd/system-sleep/99-debug-hook" ] || fail "debug-merged sleep hook not executable"
[ -x "${pt}/ramdisk-overlay/scripts/halium" ] || fail "debug halium script not executable"

# Switching back to normal clears the debug marker and restores nothing stale.
rm -f "${pt}/overlay/debug-only.marker"
printf 'base\n' > "${pt}/overlay/override.txt"
stage_variant_overlays "${fake_repo}" "${pt}" normal
[ ! -e "${pt}/ramdisk-overlay/husky-debug-initrd" ] || fail "normal failed to remove stale debug marker"

# Unknown variant returns exactly 64 and writes a diagnostic to stderr.
set +e
stage_variant_overlays "${fake_repo}" "${pt}" bogus > "${work}/bogus.out" 2> "${work}/bogus.err"
rc=$?
set -e
[ "${rc}" -eq 64 ] || fail "bogus variant returned ${rc}, expected 64"
[ -s "${work}/bogus.err" ] || fail "bogus variant printed no stderr diagnostic"

# Caller default in prepare-device-tarball.sh stays normal and sources helper first.
pt_script="${repo_root}/scripts/prepare-device-tarball.sh"
grep -q 'build_variant="${HUSKY_BUILD_VARIANT:-normal}"' "${pt_script}" \
    || fail "prepare-device-tarball.sh default variant is not normal"
src_line="$(grep -n 'source "${repo_root}/scripts/build-helpers.sh"' "${pt_script}" | cut -d: -f1)"
call_line="$(grep -n '^stage_variant_overlays ' "${pt_script}" | cut -d: -f1)"
[ -n "${src_line}" ] && [ -n "${call_line}" ] && [ "${src_line}" -lt "${call_line}" ] \
    || fail "build-helpers.sh must be sourced before stage_variant_overlays call"
[ "$(grep -c 'source "${repo_root}/scripts/build-helpers.sh"' "${pt_script}")" -eq 1 ] \
    || fail "build-helpers.sh sourced more than once"

# --- Static + dynamic checks of debug-guarded initrd blocks -----------------
halium="${repo_root}/ramdisk-overlay/scripts/halium"
# Extract the hung_task if/elif/else/fi block and run it in `sh` against
# redirected temp files, with and without the debug marker.
mapfile -t h_lines < <(grep -n 'if \[ -f /husky-debug-initrd \]; then' "${halium}" | cut -d: -f1)
start=""
for ln in "${h_lines[@]}"; do
    if sed -n "${ln},$((ln + 15))p" "${halium}" | grep -q 'hung_task_panic'; then
        start="${ln}"
        break
    fi
done
[ -n "${start}" ] || fail "could not locate hung_task /husky-debug-initrd block"
end=$((start))
while [ "${end}" -le $((start + 20)) ]; do
    [ "$(sed -n "${end}p" "${halium}")" = $'\t''fi' ] && break
    end=$((end + 1))
done
[ "${end}" -lt $((start + 20)) ] || fail "could not find end of hung_task block"

block="${work}/hung-block.sh"
sed -n "${start},${end}p" "${halium}" \
    | sed -e "s|/proc/sys/kernel/hung_task_timeout_secs|${work}/timeout|g" \
          -e "s|/proc/sys/kernel/hung_task_panic|${work}/panic|g" \
          -e "s|/dev/pmsg0|${work}/pmsg|g" \
          -e "s|/husky-debug-initrd|${work}/marker|g" > "${block}"

echo 99 > "${work}/timeout"
echo 99 > "${work}/panic"
sh "${block}"
[ "$(cat "${work}/panic")" = "0" ] || fail "normal initrd branch did not set hung_task_panic=0"
[ "$(cat "${work}/timeout")" = "0" ] || fail "normal initrd branch did not set hung_task_timeout_secs=0"

touch "${work}/marker"
sh "${block}"
[ "$(cat "${work}/panic")" = "1" ] || fail "debug initrd branch did not set hung_task_panic=1"
[ "$(cat "${work}/timeout")" = "60" ] || fail "debug initrd branch did not set hung_task_timeout_secs=60"

# Watchdog block (+25s/+60s) must sit inside a /husky-debug-initrd guard.
wd_line="$(grep -n 'QL WATCHDOG-FIRE' "${halium}" | head -1 | cut -d: -f1)"
guard_line="$(head -n "${wd_line}" "${halium}" | grep -n 'if \[ -f /husky-debug-initrd \]; then' | tail -1 | cut -d: -f1)"
wd_end="$(grep -n 'QL WATCHDOG2-ALIVE' "${halium}" | head -1 | cut -d: -f1)"
[ -n "${guard_line}" ] && [ "${guard_line}" -lt "${wd_line}" ] || fail "WATCHDOG block lacks preceding debug guard"
sed -n "${guard_line},${wd_end}p" "${halium}" | grep -q '^[[:space:]]*fi' \
    && fail "debug guard closed before WATCHDOG2 block ended"
sed -n "$((wd_end + 1))p" "${halium}" | grep -q $'\t''fi' \
    || fail "debug guard missing closing fi right after WATCHDOG2 block"

bash -n "${halium}" || fail "halium bash -n failed"
sh -n "${halium}" || fail "halium sh -n failed"

echo "PASS"
