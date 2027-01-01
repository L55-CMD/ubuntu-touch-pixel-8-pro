#!/usr/bin/env bash
# Tests for husky-repowerd-suspend-policy script and repowerd.service drop-in.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
script_src="${repo_root}/overlay/system/usr/libexec/lxc-android-config/husky-repowerd-suspend-policy"
dropin_src="${repo_root}/overlay/system/etc/systemd/system/repowerd.service.d/20-husky-suspend-policy.conf"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ -f "${script_src}" ] || fail "policy script missing"
[ -x "${script_src}" ] || fail "policy script not executable"
if git -C "${repo_root}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    mode=$(git -C "${repo_root}" ls-files -s -- "overlay/system/usr/libexec/lxc-android-config/husky-repowerd-suspend-policy" | awk '{print $1}')
    [ "${mode}" = "100755" ] || fail "policy script git index mode is ${mode}, expected 100755 (chmod on Windows git needs update-index --chmod=+x)"
fi
[ -f "${dropin_src}" ] || fail "repowerd drop-in missing"
sh -n "${script_src}" || fail "policy script sh syntax check failed"

grep -q $'\r' "${script_src}" && fail "policy script has CRLF line endings"
grep -q $'\r' "${dropin_src}" && fail "drop-in has CRLF line endings"
grep -qxF 'ExecStartPost=/usr/libexec/lxc-android-config/husky-repowerd-suspend-policy' "${dropin_src}" \
    || fail "drop-in ExecStartPost path wrong"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

mockbus="${work}/mock-busctl"
mocksleep="${work}/mock-sleep"

cat > "${mocksleep}" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "${mocksleep}"

# Mock busctl: records SetInactivityBehavior calls; Ping fails first MOCK_PING_FAILS times,
# or always if MOCK_PING_ALWAYS_FAIL=1.
make_mockbus() {
    cat > "${mockbus}" <<'EOF'
#!/usr/bin/env bash
count_file="${MOCK_DIR}/ping-count"
if [ "${1:-}" = "call" ] && [ "${4:-}" = "org.freedesktop.DBus.Peer" ]; then
    n=$(cat "${count_file}" 2>/dev/null || echo 0)
    n=$((n + 1))
    echo "$n" > "${count_file}"
    if [ "${MOCK_PING_ALWAYS_FAIL:-0}" = "1" ] || [ "$n" -le "${MOCK_PING_FAILS:-0}" ]; then
        exit 1
    fi
    exit 0
fi
echo "$*" >> "${MOCK_DIR}/calls"
exit "${MOCK_SET_RC:-0}"
EOF
    chmod +x "${mockbus}"
}
make_mockbus

export HUSKY_REPOWERD_POLICY_BUSCTL="${mockbus}"
export HUSKY_REPOWERD_POLICY_SLEEP_CMD="${mocksleep}"

# 1. Normal path: bus ready immediately -> exact 3 calls, battery suspend present, line-power suspend absent.
d1="${work}/case1"
mkdir -p "${d1}"
MOCK_DIR="${d1}" HUSKY_REPOWERD_POLICY_BUSCTL="${mockbus}" bash "${script_src}" > "${d1}/out" 2>&1 \
    || fail "case1 exited nonzero"
calls1="$(cat "${d1}/calls")"
[ "$(wc -l < "${d1}/calls")" -eq 3 ] || fail "case1 expected exactly 3 SetInactivityBehavior calls: ${calls1}"
grep -q 'SetInactivityBehavior ssi display-off battery 60$' "${d1}/calls" || fail "missing display-off battery 60"
grep -q 'SetInactivityBehavior ssi suspend battery 120$' "${d1}/calls" || fail "missing suspend battery 120"
grep -q 'SetInactivityBehavior ssi display-off line-power 60$' "${d1}/calls" || fail "missing display-off line-power 60"
grep -q 'suspend line-power' "${d1}/calls" && fail "case1 set line-power suspend (must never happen)"

# 2. Delayed bus: Ping fails twice then succeeds -> still applies all 3 calls.
d2="${work}/case2"
mkdir -p "${d2}"
MOCK_DIR="${d2}" MOCK_PING_FAILS=2 HUSKY_REPOWERD_POLICY_BUSCTL="${mockbus}" bash "${script_src}" > "${d2}/out" 2>&1 \
    || fail "case2 exited nonzero"
[ "$(wc -l < "${d2}/calls")" -eq 3 ] || fail "case2 did not apply calls after delayed bus"

# 3. Bus never appears: exits 0, no SetInactivityBehavior calls, logs WARN.
d3="${work}/case3"
mkdir -p "${d3}"
MOCK_DIR="${d3}" MOCK_PING_ALWAYS_FAIL=1 HUSKY_REPOWERD_POLICY_BUSCTL="${mockbus}" HUSKY_REPOWERD_POLICY_BUS_WAIT_SEC=3 \
    bash "${script_src}" > "${d3}/out" 2>&1 || fail "case3 exited nonzero on missing bus"
[ ! -e "${d3}/calls" ] || fail "case3 set behavior despite missing bus"
grep -q 'WARN' "${d3}/out" || fail "case3 missing WARN log"

# 4. Invalid timeout values are skipped without failing the unit, valid ones still applied.
d4="${work}/case4"
mkdir -p "${d4}"
MOCK_DIR="${d4}" HUSKY_REPOWERD_POLICY_BUSCTL="${mockbus}" HUSKY_REPOWERD_POLICY_SUSPEND_BATTERY_SEC=0 \
    bash "${script_src}" > "${d4}/out" 2>&1 || fail "case4 exited nonzero"
! grep -q 'suspend battery' "${d4}/calls" || fail "case4 applied 0 suspend timeout"
grep -q 'display-off battery 60' "${d4}/calls" || fail "case4 skipped valid display-off battery"

# 5. Individual busctl failure still exits 0 (never fails repowerd.service ExecStartPost).
d5="${work}/case5"
mkdir -p "${d5}"
MOCK_DIR="${d5}" MOCK_SET_RC=1 HUSKY_REPOWERD_POLICY_BUSCTL="${mockbus}" bash "${script_src}" > "${d5}/out" 2>&1 \
    || fail "case5 exited nonzero on busctl SetInactivityBehavior failure"

echo "repowerd suspend policy tests passed"
