#!/usr/bin/env bash
# Tests for Wi-Fi systemd-sleep hook snapshot ownership and race safety.
# Verifies 00 and 90 own separate state files, survive concurrent post execution
# (systemd-sleep executes hooks in parallel), and keep 90's recovery snapshot gate.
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
# Device listing forms: respect requested -f TYPE,STATE vs DEVICE,TYPE,STATE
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
if [ "${MOCK_IW_MODE:-healthy}" = "healthy" ]; then
    echo 'Interface '"$3"'
	Connected to 11:22:33:44:55:66 (on wlan0)'
    exit 0
fi
echo "command failed: No such device (-19)" >&2
exit 1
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
    : > "${mockstate}/calls"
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
grep -q '^nmcli networking off$' "${mockstate}/calls" || fail "00 pre did not quiesce networking"
compgen -G "${statedir}/*.tmp.*" >/dev/null && fail "leftover temp snapshot files"

# 2. 00 post cleans only its own file; concurrent 90 post still reads its snapshot
# while live nmcli shows wlan0 still reconnecting (configuring).
echo configuring > "${mockstate}/wlan0_state"
: > "${mockstate}/calls"
bash "${work}/00.sh" post > "${work}/out00" 2>&1 &
p0=$!
bash "${work}/90.sh" post > "${work}/out90" 2>&1 &
p90=$!
wait "${p0}" || fail "00 post failed"
wait "${p90}" || fail "90 post failed"

grep -q 'restored networking=on per snapshot' "${work}/out00" || fail "00 did not restore networking"
grep -q 'healthy after resume' "${work}/out90" || fail "90 did not use snapshot wlan0 (output: $(cat "${work}/out90"))"
grep -q 'no pre-suspend connected wifi' "${work}/out90" && fail "90 lost pre_conn snapshot (race still present)"
[ ! -e "${STATE}" ] || fail "00 STATE not cleaned"
[ ! -e "${RSTATE}" ] || fail "90 RECOVER_STATE not cleaned"

# 3. Recovery safety gate uses in-memory PRE_NET even if snapshot file removed later.
printf 'networking=disabled\nwlan0:wifi:connected\n' > "${RSTATE}"
export MOCK_IW_MODE=unhealthy
: > "${mockstate}/calls"
bash "${work}/90.sh" post > "${work}/out90gate" 2>&1 || fail "90 gated run exited nonzero"
grep -q 'recovery SKIPPED' "${work}/out90gate" || fail "90 ignored snapshot networking=disabled"
grep -q 'nmcli networking' "${mockstate}/calls" && fail "90 ran nmcli off/on despite networking disabled"
[ ! -e "${RSTATE}" ] || fail "90 did not clean its snapshot on gated exit"
export MOCK_IW_MODE=healthy

# 4. Missing 90 snapshot falls back to live state and cleans nothing of 00's.
reset_mocks
bash "${work}/90.sh" post > "${work}/out90fallback" 2>&1 || fail "90 fallback exited nonzero"
grep -q 'healthy after resume' "${work}/out90fallback" || fail "90 fallback failed to verify live connected wifi"

echo "wifi sleep hook snapshot tests passed"
