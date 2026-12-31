#!/usr/bin/env bash
# Tests for #17 experiment A1: pre-init android.hidl.manager VINTF fragment
# instead of post-start manifest.xml sed + hwservicemanager class_restart,
# and for the no-op surfaceflinger dummy service contract.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

fragment="${repo_root}/overlay/system/usr/share/halium-overlay/system/etc/vintf/manifest/android.hidl.manager.xml"
[ -f "${fragment}" ] || fail "missing VINTF fragment ${fragment}"

grep -q 'type="framework"' "${fragment}" || fail "fragment is not type=framework"
grep -q '<name>android.hidl.manager</name>' "${fragment}" || fail "fragment missing android.hidl.manager name"
grep -q '<transport>hwbinder</transport>' "${fragment}" || fail "fragment missing hwbinder transport"
grep -q '<version>1.2</version>' "${fragment}" || fail "fragment missing version 1.2"
grep -q '<name>IServiceManager</name>' "${fragment}" || fail "fragment missing IServiceManager interface"
grep -q '<instance>default</instance>' "${fragment}" || fail "fragment missing default instance"

# Well-formed XML check when a real Python XML parser is available. The
# WindowsApps python3 stub fails -c execution, so probe before using it.
py=""
for cand in python3 python; do
    if command -v "${cand}" >/dev/null 2>&1 && "${cand}" -c 'import xml.etree.ElementTree' >/dev/null 2>&1; then
        py="${cand}"
        break
    fi
done
if [ -n "${py}" ]; then
    "${py}" - "${fragment}" <<'PY'
import sys
import xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
assert root.tag == "manifest" and root.attrib.get("type") == "framework", root
hals = [h for h in root.findall("hal") if h.findtext("name") == "android.hidl.manager"]
assert len(hals) == 1, f"expected exactly 1 android.hidl.manager hal, got {len(hals)}"
PY
    echo "XML parse: OK (${py})"
else
    echo "XML parser unavailable (python stub); structural grep checks used instead"
fi

device_hacks="${repo_root}/overlay/system/usr/libexec/lxc-android-config/device-hacks"
# Strip comment lines so negative guards apply to executable code only.
dh_code="$(grep -v '^[[:space:]]*#' "${device_hacks}" || true)"
grep -q 'ctl.restart hwservicemanager' <<< "${dh_code}" && fail "device-hacks still runs ctl.restart hwservicemanager"
grep -q 'ctl.start hwservicemanager' <<< "${dh_code}" && fail "device-hacks still runs ctl.start hwservicemanager"
grep -q 'hwservicemanager.disabled' <<< "${dh_code}" && fail "device-hacks still writes hwservicemanager.disabled"
if grep -i 'sed' <<< "${dh_code}" | grep -q 'manifest\.xml'; then
    fail "device-hacks still patches /system/etc/vintf/manifest.xml via sed"
fi
# VINTF overlap guard (verified on husky 2026-12-29 with Android libvintf via
# `vintf fm`): having android.hidl.manager in BOTH manifest.xml and the
# manifest/ fragment makes libvintf emit an EMPTY merged framework manifest
# (0 bytes) despite vintf exiting 0. The pre-init fragment above must be the
# ONLY source; device-hacks executable code must never reference it.
if grep -q 'android\.hidl\.manager' <<< "${dh_code}"; then
    fail "device-hacks code references android.hidl.manager (VINTF overlap blanks merged manifest)"
fi
if grep -E 'vintf/manifest' <<< "${dh_code}" | grep -Eq '(sed|tee|>>|>)'; then
    fail "device-hacks code writes into vintf manifest files outside pre-init overlay"
fi
grep -q 'ctl.restart vendor.google.radioext@1.0' <<< "${dh_code}" || fail "A1 scope: radioext restart must be kept"
grep -q 'ctl.restart ril-daemon' <<< "${dh_code}" || fail "A1 scope: ril-daemon restart must be kept"
grep -q 'ctl.restart gpsd' <<< "${dh_code}" || fail "A1 scope: gpsd restart must be kept"

# Pre-init enablement and ordering: fixup-overlay-husky must run before
# lxc-android-config starts the Android container and be enabled in sysinit.
fixup_unit="${repo_root}/overlay/system/etc/systemd/system/fixup-overlay-husky.service"
[ -f "${fixup_unit}" ] || fail "missing ${fixup_unit}"
grep -E '^Before=.*lxc-android-config\.service' "${fixup_unit}" >/dev/null \
    || fail "fixup-overlay-husky.service must be Before=lxc-android-config.service"
grep -E '^WantedBy=sysinit\.target([[:space:]]|$)' "${fixup_unit}" >/dev/null \
    || fail "fixup-overlay-husky.service missing WantedBy=sysinit.target"

wants_entry=""
for d in "${repo_root}"/overlay/system/etc/systemd/system/*.wants; do
    [ -d "${d}" ] || continue
    for e in "${d}"/fixup-overlay-husky.service; do
        [ -e "${e}" ] && wants_entry="${e}" && break 2
    done
done
[ -n "${wants_entry}" ] || fail "no fixup-overlay-husky.service wants entry under overlay sysinit/*.wants"
wants_target="$(tr -d '\r\n[:space:]' < "${wants_entry}")"
case "${wants_target}" in
    /*)
        resolved="${repo_root}/overlay/system${wants_target}"
        ;;
    ../*)
        resolved="$(dirname "${wants_entry}")/${wants_target}"
        ;;
    *)
        fail "unexpected wants target '${wants_target}' in ${wants_entry}"
        ;;
esac
[ -f "${resolved}" ] || fail "wants entry ${wants_entry} -> ${wants_target} does not resolve to a file"
[ "$(basename "${resolved}")" = "fixup-overlay-husky.service" ] \
    || fail "wants entry resolves to ${resolved}, expected fixup-overlay-husky.service"

fixup_script="${repo_root}/overlay/system/usr/libexec/lxc-android-config/fixup-overlay-husky"
grep -q 'rsync -a /usr/share/halium-overlay/system/ /android/system/' "${fixup_script}" \
    || fail "fixup-overlay-husky must rsync halium-overlay/system/ into /android/system/ pre-init"

# Dummy surfaceflinger service: oneshot+disabled, no zygote bounce, and runs
# a guaranteed binary (/system/bin/sh) rather than the 0644 dummy binary.
sf_rc="${repo_root}/overlay/system/usr/share/halium-overlay/system/etc/init/surfaceflinger.rc"
sf_code="$(grep -v '^[[:space:]]*#' "${sf_rc}" || true)"
grep -E '^[[:space:]]+oneshot([[:space:]]|$)' <<< "${sf_code}" >/dev/null || fail "surfaceflinger.rc missing oneshot"
grep -E '^[[:space:]]+disabled([[:space:]]|$)' <<< "${sf_code}" >/dev/null || fail "surfaceflinger.rc missing disabled"
grep -q 'onrestart' <<< "${sf_code}" && fail "surfaceflinger.rc still has onrestart"
grep -q 'zygote' <<< "${sf_code}" && fail "surfaceflinger.rc still references zygote"
grep -E '^service surfaceflinger ' <<< "${sf_code}" | grep -q '/system/bin/surfaceflinger' \
    && fail "surfaceflinger.rc still execs /system/bin/surfaceflinger"
grep -E '^service surfaceflinger ' <<< "${sf_code}" | grep -q '/system/bin/' \
    || fail "surfaceflinger.rc must exec a valid /system/bin/ binary"

sh -n "${device_hacks}" || fail "device-hacks failed sh -n"
bash -n "${repo_root}/ramdisk-overlay/scripts/halium" || fail "halium failed bash -n"
sh -n "${repo_root}/ramdisk-overlay/scripts/halium" || fail "halium failed sh -n"

echo "PASS"
