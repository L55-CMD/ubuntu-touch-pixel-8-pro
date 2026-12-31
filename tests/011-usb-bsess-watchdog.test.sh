#!/usr/bin/env bash
# Unit + mock-sysfs tests for the defect #19 USB b_sess watchdog.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
script="${repo_root}/overlay/system/usr/libexec/lxc-android-config/husky-usb-bsess-watchdog"
unit="${repo_root}/overlay/system/etc/systemd/system/husky-usb-bsess-watchdog.service"
wants="${repo_root}/overlay/system/etc/systemd/system/multi-user.target.wants/husky-usb-bsess-watchdog.service"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ -f "${script}" ] || fail "watchdog script missing"
[ -f "${unit}" ] || fail "watchdog systemd unit missing"
[ -f "${wants}" ] || fail "watchdog wants link payload missing"
[ "$(cat "${wants}")" = "../husky-usb-bsess-watchdog.service" ] || fail "unexpected wants target content"

sh -n "${script}" || fail "watchdog script failed POSIX sh syntax check"
grep -q "^ExecStart=/usr/libexec/lxc-android-config/husky-usb-bsess-watchdog$" "${unit}" \
    || fail "unit ExecStart does not match script install path"
grep -q "^WantedBy=multi-user.target$" "${unit}" || fail "unit missing [Install] WantedBy"

# Watchdog must never touch configfs, UDC unbind, usb-moded, or new_data_role writes.
grep -v '^[[:space:]]*#' "${script}" | grep -q 'usb_data_enabled.*>' \
    && fail "watchdog writes usb_data_enabled" || true
grep -v '^[[:space:]]*#' "${script}" | grep -E 'configfs|/UDC|usb-moded' \
    && fail "watchdog references forbidden configfs/UDC/usb-moded" || true

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

USB_DEV_REL="sys/devices/platform/11210000.usb"

setup_case() {
    local root="$1" role="$2" bsess="$3" online="$4" trole="$5" data_en="$6"
    mkdir -p "${root}/${USB_DEV_REL}" "${root}/sys/class/power_supply/usb" "${root}/sys/class/typec/port0"
    printf '%s' "${role}" > "${root}/${USB_DEV_REL}/new_data_role"
    # Intentionally NO trailing newline on b_sess seed: a stray write that
    # appends or rewrites changes exact byte content and is caught below.
    printf '%s' "${bsess}" > "${root}/${USB_DEV_REL}/dwc3_exynos_otg_b_sess"
    printf '%s' "${online}" > "${root}/sys/class/power_supply/usb/online"
    printf '%s' "${trole}" > "${root}/sys/class/typec/port0/data_role"
    printf '%s' "${data_en}" > "${root}/${USB_DEV_REL}/usb_data_enabled"
}

run_once() {
    local root="$1"
    HUSKY_USB_WATCHDOG_ROOT="${root}" HUSKY_USB_WATCHDOG_ONCE=1 sh "${script}" 2>&1
}

get_bsess() { cat "$1/${USB_DEV_REL}/dwc3_exynos_otg_b_sess"; }

# 1. Stuck #19 signature with cable/VBUS attached -> recovers b_sess=1.
r1="${work}/recover"
setup_case "${r1}" none 0 1 'host [device]' enabled
out1="$(run_once "${r1}")" || fail "watchdog exited nonzero on recovery pass"
[ "$(get_bsess "${r1}")" = "1" ] || fail "recovery case did not write b_sess=1 (got '$(get_bsess "${r1}")')"
echo "${out1}" | grep -q "wrote b_sess=1" || fail "recovery case missing log line (got: ${out1})"

# 2. Already healthy -> must NOT write (would bounce RNDIS).
r2="${work}/healthy"
setup_case "${r2}" device 1 1 'host [device]' enabled
run_once "${r2}" >/dev/null || fail "healthy pass exited nonzero"
[ "$(get_bsess "${r2}")" = "1" ] || fail "healthy case modified b_sess"

# 3. b_sess=0 but role already device (transient settle window) -> must NOT write.
r3="${work}/transient"
setup_case "${r3}" device 0 1 'host [device]' enabled
run_once "${r3}" >/dev/null || fail "transient pass exited nonzero"
[ "$(get_bsess "${r3}")" = "0" ] || fail "transient role=device case wrote b_sess"

# 4. Role none + b_sess=0 but VBUS offline (unplugged) -> must NOT write.
r4="${work}/unplugged"
setup_case "${r4}" none 0 0 'host [device]' enabled
run_once "${r4}" >/dev/null || fail "unplugged pass exited nonzero"
[ "$(get_bsess "${r4}")" = "0" ] || fail "unplugged case wrote b_sess"

# 5. Role none + b_sess=0 + VBUS online but Type-C in host role -> must NOT write.
r5="${work}/hostmode"
setup_case "${r5}" none 0 1 '[host] device' enabled
run_once "${r5}" >/dev/null || fail "host-mode pass exited nonzero"
[ "$(get_bsess "${r5}")" = "0" ] || fail "USB host-mode case wrote b_sess"

# 6. Explicit USB data disabled -> must NOT write.
r6="${work}/data-disabled"
setup_case "${r6}" none 0 1 'host [device]' disabled
run_once "${r6}" >/dev/null || fail "data-disabled pass exited nonzero"
[ "$(get_bsess "${r6}")" = "0" ] || fail "usb_data_enabled=disabled case wrote b_sess"

# 7. Missing sysfs files (early boot or non-husky root) -> must NOT crash/write.
r7="${work}/missing"
mkdir -p "${r7}"
run_once "${r7}" >/dev/null || fail "missing-sysfs pass crashed"

echo "usb b_sess watchdog tests passed"
