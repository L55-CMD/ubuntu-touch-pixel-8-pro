#!/usr/bin/env bash
# Tests for husky-biometryd-guard wrapper and biometryd.service drop-in.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
guard="${repo_root}/overlay/system/usr/libexec/lxc-android-config/husky-biometryd-guard"
dropin="${repo_root}/overlay/system/etc/systemd/system/biometryd.service.d/20-backend-guard.conf"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ -f "${guard}" ] || fail "guard script missing"
[ -f "${dropin}" ] || fail "biometryd drop-in missing"
sh -n "${guard}" || fail "guard failed POSIX sh syntax check"

# Drop-in must clear stock ExecStart before setting the wrapper and not alter identity/security.
grep -q '^ExecStart=$' "${dropin}" || fail "drop-in missing empty ExecStart= reset line"
grep -q '^ExecStart=/usr/libexec/lxc-android-config/husky-biometryd-guard run$' "${dropin}" \
    || fail "drop-in ExecStart does not point to guard wrapper"
grep -E '^(BusName|Restart|User|SuccessExitStatus|RestartPreventExitStatus)=' "${dropin}" \
    && fail "drop-in unexpectedly overrides unit identity/restart/security fields" || true

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# Mock biometryd binary to verify it is NOT run on missing backend and IS exec'd with args when present.
cat > "${work}/mock-biometryd" <<'EOF'
#!/bin/sh
echo "$*" > "${MOCK_CALL_FILE}"
exit "${MOCK_BIO_RC:-0}"
EOF
chmod +x "${work}/mock-biometryd"
export MOCK_CALL_FILE="${work}/calls"

# 1. Missing backend library -> exit 78, biometryd NOT executed, warning printed.
out="$(HUSKY_BIOMETRYD_FP_LIB="${work}/missing.so" HUSKY_BIOMETRYD_BIN="${work}/mock-biometryd" sh "${guard}" run 2>&1)" && rc=0 || rc=$?
[ "${rc}" -eq 78 ] || fail "expected exit 78 for missing backend, got ${rc} (${out})"
[ ! -e "${MOCK_CALL_FILE}" ] || fail "guard executed biometryd despite missing backend"
echo "${out}" | grep -q 'exiting 78' || fail "missing explanatory log on exit 78 (got: ${out})"

# 2. Backend present -> exec real biometryd with original args and pass through its exit code.
touch "${work}/libbiometry_fp_api.so"
rc=0
HUSKY_BIOMETRYD_FP_LIB="${work}/libbiometry_fp_api.so" HUSKY_BIOMETRYD_BIN="${work}/mock-biometryd" \
    MOCK_BIO_RC=42 sh "${guard}" run || rc=$?
[ "${rc}" -eq 42 ] || fail "backend-present pass-through exit code not propagated (got ${rc}, expected 42)"
[ "$(cat "${MOCK_CALL_FILE}")" = "run" ] || fail "biometryd not invoked with expected args (got '$(cat "${MOCK_CALL_FILE}")')"

echo "biometryd backend guard tests passed"
