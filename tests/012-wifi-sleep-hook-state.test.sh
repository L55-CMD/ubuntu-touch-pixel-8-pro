#!/usr/bin/env bash
# Tests for Wi-Fi systemd-sleep hook snapshot ownership, post deferral, and gates.
# Verifies 00 and 90 own separate state files, 90 post schedules a deferred helper
# via systemd-run --no-block instead of checking NM while asleep, and the helper
# waits for systemd-suspend.service to become inactive before running iw checks.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
hook00_src="${repo_root}/overlay/system/lib/systemd/system-sleep/00-husky-wifi-quiesce"
hook90_src="${repo_root}/overlay/system/lib/systemd/system-sleep/90-husky-wifi-recover"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ -f "${hook00_src}" ] || fail "00-husky-wifi-quiesce missing"
[ -f "${hook90_src}" ] || fail "90-husky-wifi-recover missing"
bash -n "${hook00_src}" || fail "00 script syntax error"
bash -n "${hook90_src}" || fail "90 script syntax error"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

mockbin="${work}/bin"
statedir="${work}/run"
mockstate="${work}/mockstate"
mkdir -p "${mockbin}" "${statedir}" "${mockstate}"

# Render test copies with mock PATH prepended (production PATH untouched on disk).
sed 's|^export PATH=.*|export PATH="'"${mockbin}"'":/usr/sbin:/usr/bin:/sbin:/bin|' \
    "${hook00_src}" > "${work}/00.sh"
sed 's|^export PATH=.*|export PATH="'"${mockbin}"'":/usr/sbin:/usr/bin:/sbin:/bin|' \
    "${hook90_src}" > "${work}/90.sh"

export MOCK_STATE="${mockstate}"
export HUSKY_WIFI_SLEEP_STATE_DIR="${statedir}"

cat > "${mockbin}/nmcli" <<'EOF'
#!/usr/bin/env bash
calls="${MOCK_STATE}/calls"
if [ "${1:-}" = "networking" ] && [ $# -eq 1 ]; then
    cat "${MOCK_STATE}/net"
    exit 0
fi
if [ "${1:-}" = "networking" ] && { [ "${2:-}" = "off" ] || [ "${2:-}" = "on" ]; }; then
    echo "nmcli networking $2" >> "${calls}"
    if [ "$2" = "off" ]; then echo disabled > "${MOCK_STATE}/net"; else echo enabled > "${MOCK_STATE}/net"; fi
    exit 0
fi
fields=""
for a in "$@"; do [ "$a" = "TYPE,STATE" ] || [ "$a" = "DEVICE,TYPE,STATE" ] && fields="$a"; done
net="$(cat "${MOCK_STATE}/net")"
wstate="$(cat "${MOCK_STATE}/wlan0_state")"
if [ "${net}" = "disabled" ]; then wstate="unmanaged"; fi
if [ "${fields}" = "TYPE,STATE" ]; then
    echo "wifi:${wstate}"
    echo "wifi:disconnected"
else
    echo "wlan0:wifi:${wstate}"
    echo "wlan1:wifi:disconnected"
    echo "p2p-dev-wlan0:wifi-p2p:unmanaged"
fi
exit 0
EOF

cat > "${mockbin}/iw" <<'EOF'
#!/usr/bin/env bash
echo "iw:link" >> "${MOCK_STATE}/events"
if [ "${MOCK_IW_MODE:-healthy}" = "healthy" ]; then
    echo 'Interface wlan0
	Connected to 11:22:33:44:55:66 (on wlan0)'
    exit 0
fi
echo "command failed: No such device (-19)" >&2
exit 1
EOF

cat > "${mockbin}/systemctl" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "is-active" ] && [ "${2:-}" = "systemd-suspend.service" ]; then
    n=$(cat "${MOCK_STATE}/sctl-count" 2>/dev/null || echo 0)
    n=$((n+1))
    echo "$n" > "${MOCK_STATE}/sctl-count"
    echo "systemctl:active-check" >> "${MOCK_STATE}/events"
    if [ "$n" -le "${MOCK_SCTL_ACTIVE_CALLS:-0}" ]; then
        echo active
        exit 0
    fi
    echo inactive
    exit 3
fi
echo inactive
exit 3
EOF

cat > "${mockbin}/systemd-run" <<'EOF'
#!/usr/bin/env bash
echo "systemd-run $*" >> "${MOCK_STATE}/systemd-run-calls"
if [ "${MOCK_SYSTEMD_RUN_FAIL:-0}" = "1" ]; then
    exit 1
fi
if [ "${MOCK_SYSTEMD_RUN_EXEC:-0}" = "1" ]; then
    # Last 3 args are /bin/bash <script> helper
    exec "${@: -3}"
fi
exit 0
EOF

cat > "${mockbin}/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "${mockbin}/logger" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "${mockbin}/dmesg" <<'EOF'
#!/usr/bin/env bash
echo "mock dhd line"
EOF
chmod +x "${mockbin}"/*

reset_mocks() {
    echo enabled > "${mockstate}/net"
    echo connected > "${mockstate}/wlan0_state"
    echo 0 > "${mockstate}/sctl-count"
    : > "${mockstate}/calls"
    : > "${mockstate}/events"
    : > "${mockstate}/systemd-run-calls"
    rm -f "${statedir}"/*
}

STATE="${statedir}/husky-sleep-pre-state"
RSTATE="${statedir}/husky-sleep-pre-wifi-recover"

# 1. Pre writes both atomic snapshots with identical pre-quiesce state.
reset_mocks
bash "${work}/00.sh" pre >/dev/null || fail "00 pre exited nonzero"
[ -f "${STATE}" ] || fail "00 pre did not write STATE"
[ -f "${RSTATE}" ] || fail "00 pre did not write RECOVER_STATE"
cmp -s "${STATE}" "${RSTATE}" || fail "00/90 snapshots differ"
grep -q '^networking=enabled$' "${RSTATE}" || fail "snapshot missing networking=enabled"
grep -q 'wlan0:wifi:connected' "${RSTATE}" || fail "snapshot missing wlan0 connected"

# 2. 00 post + 90 post run concurrently: 00 restores and cleans only STATE;
# 90 post schedules deferred systemd-run and leaves RECOVER_STATE for helper.
bash "${work}/00.sh" post > "${work}/out00" 2>&1 &
p0=$!
bash "${work}/90.sh" post > "${work}/out90post" 2>&1 &
p90=$!
wait "${p0}" || fail "00 post failed"
wait "${p90}" || fail "90 post failed"

grep -q 'restored networking=on per snapshot' "${work}/out00" || fail "00 did not restore networking"
grep -q 'scheduled deferred Wi-Fi post-resume check' "${work}/out90post" || fail "90 post did not log deferral"
grep -q -- '--no-block' "${mockstate}/systemd-run-calls" || fail "systemd-run missing --no-block"
grep -q 'helper' "${mockstate}/systemd-run-calls" || fail "systemd-run missing helper arg"
[ ! -e "${STATE}" ] || fail "00 STATE not cleaned"
[ -f "${RSTATE}" ] || fail "90 post prematurely removed RECOVER_STATE (helper needs it)"

# 3. Helper waits for systemd-suspend inactive before iw checks and uses snapshot
# even while live nmcli still shows wlan0 as configuring.
echo configuring > "${mockstate}/wlan0_state"
export MOCK_SCTL_ACTIVE_CALLS=3
export MOCK_IW_MODE=healthy
bash "${work}/90.sh" helper > "${work}/out90helper" 2>&1 || fail "90 helper exited nonzero"

grep -q 'healthy after resume' "${work}/out90helper" || fail "helper did not use snapshot wlan0 (output: $(cat "${work}/out90helper"))"
grep -q 'no pre-suspend connected wifi' "${work}/out90helper" && fail "helper lost pre_conn snapshot"
[ ! -e "${RSTATE}" ] || fail "helper did not clean its snapshot"
last_sctl_line=$(grep -n 'systemctl:active-check' "${mockstate}/events" | tail -1 | cut -d: -f1)
first_iw_line=$(grep -n 'iw:link' "${mockstate}/events" | head -1 | cut -d: -f1)
[ -n "${last_sctl_line}" ] && [ -n "${first_iw_line}" ] || fail "missing events in event log"
[ "${last_sctl_line}" -lt "${first_iw_line}" ] || fail "helper ran iw checks before systemd-suspend became inactive"

# 4. Recovery safety gate uses in-memory PRE_NET even though snapshot file removed early.
printf 'networking=disabled\nwlan0:wifi:connected\n' > "${RSTATE}"
export MOCK_IW_MODE=unhealthy
export MOCK_SCTL_ACTIVE_CALLS=0
: > "${mockstate}/calls"
bash "${work}/90.sh" helper > "${work}/out90gate" 2>&1 || fail "90 gated helper exited nonzero"
grep -q 'recovery SKIPPED' "${work}/out90gate" || fail "helper ignored snapshot networking=disabled"
grep -q 'nmcli networking' "${mockstate}/calls" && fail "helper ran nmcli off/on despite networking disabled"
[ ! -e "${RSTATE}" ] || fail "helper did not clean snapshot on gated exit"
export MOCK_IW_MODE=healthy

# 5. Missing 90 snapshot falls back to live state in helper.
reset_mocks
bash "${work}/90.sh" helper > "${work}/out90fallback" 2>&1 || fail "helper fallback exited nonzero"
grep -q 'healthy after resume' "${work}/out90fallback" || fail "helper fallback failed to verify live connected wifi"

# 6. systemd-run failure never fails post hook and logs WARN.
reset_mocks
export MOCK_SYSTEMD_RUN_FAIL=1
bash "${work}/90.sh" post > "${work}/out90fail" 2>&1 || fail "90 post failed when systemd-run failed"
grep -q 'WARN failed to schedule deferred Wi-Fi check' "${work}/out90fail" || fail "missing WARN on systemd-run failure"

echo "wifi sleep hook snapshot and deferred timing tests passed"
