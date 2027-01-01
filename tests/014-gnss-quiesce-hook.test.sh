#!/usr/bin/env bash
# Tests for 05-husky-gnss-quiesce systemd-sleep hook.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
hook_src="${repo_root}/overlay/system/lib/systemd/system-sleep/05-husky-gnss-quiesce"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ -f "${hook_src}" ] || fail "05-husky-gnss-quiesce hook missing"
bash -n "${hook_src}" || fail "hook bash syntax check failed"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

mockbin="${work}/bin"
statedir="${work}/run"
mockstate="${work}/mockstate"
mkdir -p "${mockbin}" "${statedir}" "${mockstate}"

sed 's|^export PATH=.*|export PATH="'"${mockbin}"'":/usr/sbin:/usr/bin:/sbin:/bin|' \
    "${hook_src}" > "${work}/hook.sh"

export MOCK_STATE="${mockstate}"
export HUSKY_GNSS_QUIESCE_STATE_DIR="${statedir}"

cat > "${mockbin}/lxc-attach" <<'EOF'
#!/usr/bin/env bash
# Find token after -- (command) or parse getprop/stop/start args
args=("$@")
n=${#args[@]}
# last two tokens for getprop: getprop init.svc.lhd; for stop/start: <cmd> lhd
if [ "${args[$((n-2))]:-}" = "getprop" ]; then
    cat "${MOCK_STATE}/lhd_prop"
    exit 0
fi
if [ "${args[$((n-1))]:-}" = "lhd" ] && { [ "${args[$((n-2))]:-}" = "stop" ] || [ "${args[$((n-2))]:-}" = "start" ]; }; then
    cmd="${args[$((n-2))]}"
    echo "lxc-$cmd-lhd" >> "${MOCK_STATE}/events"
    if [ "$cmd" = "stop" ]; then echo stopped > "${MOCK_STATE}/lhd_prop"; else echo running > "${MOCK_STATE}/lhd_prop"; fi
    exit 0
fi
exit 0
EOF

cat > "${mockbin}/systemctl" <<'EOF'
#!/usr/bin/env bash
cmd="${1:-}"
target="${2:-}"
if [ "$cmd" = "is-active" ] && [ "$target" = "systemd-suspend.service" ]; then
    n=$(cat "${MOCK_STATE}/sctl-count" 2>/dev/null || echo 0)
    n=$((n+1))
    echo "$n" > "${MOCK_STATE}/sctl-count"
    echo "systemctl-suspend-check" >> "${MOCK_STATE}/events"
    if [ "$n" -le "${MOCK_SCTL_ACTIVE_CALLS:-0}" ]; then echo active; exit 0; fi
    echo inactive; exit 3
fi
if [ "$target" = "husky-gnss-bridge.service" ]; then
    case "$cmd" in
        is-active)
            s=$(cat "${MOCK_STATE}/bridge_state")
            echo "$s"
            [ "$s" = "active" ] && exit 0 || exit 3
            ;;
        stop)
            echo "systemctl-stop-bridge" >> "${MOCK_STATE}/events"
            echo inactive > "${MOCK_STATE}/bridge_state"
            exit 0
            ;;
        restart)
            echo "systemctl-restart-bridge" >> "${MOCK_STATE}/events"
            echo active > "${MOCK_STATE}/bridge_state"
            exit 0
            ;;
    esac
fi
exit 0
EOF

cat > "${mockbin}/systemd-run" <<'EOF'
#!/usr/bin/env bash
echo "systemd-run $*" >> "${MOCK_STATE}/systemd-run-calls"
if [ "${MOCK_SYSTEMD_RUN_FAIL:-0}" = "1" ]; then exit 1; fi
if [ "${MOCK_SYSTEMD_RUN_EXEC:-0}" = "1" ]; then exec "${@: -3}"; fi
exit 0
EOF

cat > "${mockbin}/logger" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "${mockbin}/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "${mockbin}"/*

STATE="${statedir}/husky-gnss-quiesce-pre-state"

reset_mocks() {
    echo active > "${mockstate}/bridge_state"
    echo running > "${mockstate}/lhd_prop"
    echo 0 > "${mockstate}/sctl-count"
    : > "${mockstate}/events"
    : > "${mockstate}/systemd-run-calls"
    rm -f "${statedir}"/*
}

# 1. Pre with active bridge + running lhd: snapshot flags 1/1, bridge stopped BEFORE lhd.
reset_mocks
bash "${work}/hook.sh" pre > "${work}/pre-out" 2>&1 || fail "pre failed"
[ -f "${STATE}" ] || fail "pre did not write snapshot"
grep -q '^bridge_active=1$' "${STATE}" && grep -q '^lhd_running=1$' "${STATE}" || fail "pre snapshot flags wrong"
stop_b_line=$(grep -n '^systemctl-stop-bridge$' "${mockstate}/events" | cut -d: -f1)
stop_l_line=$(grep -n '^lxc-stop-lhd$' "${mockstate}/events" | cut -d: -f1)
[ -n "${stop_b_line}" ] && [ -n "${stop_l_line}" ] || fail "pre did not stop bridge and lhd"
[ "${stop_b_line}" -lt "${stop_l_line}" ] || fail "pre did not stop bridge before lhd"
[ "$(cat "${mockstate}/lhd_prop")" = "stopped" ] || fail "lhd mock still running after pre"
[ "$(cat "${mockstate}/bridge_state")" = "inactive" ] || fail "bridge mock still active after pre"

# 2. Post schedules deferred systemd-run and leaves snapshot for helper.
bash "${work}/hook.sh" post > "${work}/post-out" 2>&1 || fail "post failed"
grep -q -- '--no-block' "${mockstate}/systemd-run-calls" || fail "post systemd-run missing --no-block"
grep -q 'helper' "${mockstate}/systemd-run-calls" || fail "post systemd-run missing helper"
grep -q 'HUSKY_GNSS_QUIESCE_STATE_DIR=' "${mockstate}/systemd-run-calls" || fail "post systemd-run missing STATE_DIR setenv (helper would lose path)"
[ -f "${STATE}" ] || fail "post deleted snapshot before helper"

# 3. Helper waits for systemd-suspend inactive BEFORE restoring lhd or bridge, then cleans up.
export MOCK_SCTL_ACTIVE_CALLS=2
bash "${work}/hook.sh" helper > "${work}/helper-out" 2>&1 || fail "helper failed"
last_chk=$(grep -n '^systemctl-suspend-check$' "${mockstate}/events" | tail -1 | cut -d: -f1)
start_l=$(grep -n '^lxc-start-lhd$' "${mockstate}/events" | tail -1 | cut -d: -f1)
rest_b=$(grep -n '^systemctl-restart-bridge$' "${mockstate}/events" | tail -1 | cut -d: -f1)
[ -n "${start_l}" ] && [ -n "${rest_b}" ] || fail "helper did not restore lhd and bridge"
[ "${last_chk}" -lt "${start_l}" ] || fail "helper started lhd before systemd-suspend inactive"
[ "${start_l}" -lt "${rest_b}" ] || fail "helper restarted bridge before starting lhd"
[ ! -e "${STATE}" ] || fail "helper did not remove snapshot"
[ "$(cat "${mockstate}/lhd_prop")" = "running" ] && [ "$(cat "${mockstate}/bridge_state")" = "active" ] || fail "restored states wrong"

# 4. Pre-state preservation: bridge inactive + lhd already stopped -> touch nothing, clean snapshot.
reset_mocks
echo inactive > "${mockstate}/bridge_state"
echo stopped > "${mockstate}/lhd_prop"
bash "${work}/hook.sh" pre >/dev/null 2>&1 || fail "pre inactive case failed"
grep -q 'systemctl-stop-bridge\|lxc-stop-lhd' "${mockstate}/events" && fail "pre stopped things that were not running"
bash "${work}/hook.sh" helper > "${work}/helper-inactive" 2>&1 || fail "helper inactive case failed"
grep -q 'lxc-start-lhd\|systemctl-restart-bridge' "${mockstate}/events" && fail "helper started services that were stopped pre-suspend"
[ ! -e "${STATE}" ] || fail "helper did not clean snapshot in inactive case"
[ "$(cat "${mockstate}/lhd_prop")" = "stopped" ] && [ "$(cat "${mockstate}/bridge_state")" = "inactive" ] || fail "user pre-stopped state changed"

# 5. Missing snapshot is conservative no-op (never starts anything, exits 0).
reset_mocks
rm -f "${STATE}"
bash "${work}/hook.sh" helper > "${work}/helper-nosnap" 2>&1 || fail "helper no-snapshot failed"
grep -q 'no snapshot file' "${work}/helper-nosnap" || fail "helper missing-snapshot log missing"
grep -q 'lxc-start-lhd\|systemctl-restart-bridge' "${mockstate}/events" && fail "no-snapshot helper started services"

# 6. systemd-run failure in post runs inline restore fallback and exits 0.
reset_mocks
export MOCK_SCTL_ACTIVE_CALLS=0
bash "${work}/hook.sh" pre >/dev/null 2>&1
export MOCK_SYSTEMD_RUN_FAIL=1
bash "${work}/hook.sh" post > "${work}/post-fallback" 2>&1 || fail "post fallback exited nonzero"
grep -q 'WARN' "${work}/post-fallback" || fail "fallback WARN log missing"
grep -q 'lxc-start-lhd' "${mockstate}/events" || fail "fallback did not start lhd"
grep -q 'systemctl-restart-bridge' "${mockstate}/events" || fail "fallback did not restart bridge"
[ ! -e "${STATE}" ] || fail "fallback left snapshot file behind"

echo "GNSS/lhd quiesce hook tests passed"
