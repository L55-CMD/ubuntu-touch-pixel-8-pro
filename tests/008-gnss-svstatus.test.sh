#!/usr/bin/env bash
# Unit tests for the pure GnssSvInfo[] parser / GSV / GSA builders plus
# static integration checks on husky-gnss-bridge.c.
# Runs on Linux CI (gcc/cc) and Windows Git Bash (cc/gcc or MSYS2 MinGW gcc).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

cc_bin=""
if command -v cc >/dev/null 2>&1; then
    cc_bin="$(command -v cc)"
elif command -v gcc >/dev/null 2>&1; then
    cc_bin="$(command -v gcc)"
elif [ -x /c/msys64/mingw64/bin/gcc.exe ]; then
    cc_bin="/c/msys64/mingw64/bin/gcc.exe"
elif [ -x /usr/bin/clang ]; then
    cc_bin="/usr/bin/clang"
fi

if [ -z "${cc_bin}" ]; then
    echo "SKIP: no C compiler (cc/gcc/clang/MSYS2 MinGW gcc) available"
    exit 77
fi

# MinGW cc1/as need DLLs from the compiler's own bin directory on PATH when
# invoked from Git Bash (where /mingw64/bin is Git's runtime, not MSYS2's).
cc_dir="$(cd "$(dirname "${cc_bin}")" && pwd -P)"
export PATH="${cc_dir}:${PATH}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

native_path() {
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1"
    else
        printf '%s' "$1"
    fi
}

src_c="$(native_path "${repo_root}/gnss-bridge/gnss_nmea.c")"
test_c="$(native_path "${repo_root}/gnss-bridge/tests/test_gnss_nmea.c")"
inc_dir="$(native_path "${repo_root}/gnss-bridge")"

out_bin="${work}/test_gnss_nmea"
case "${cc_bin}" in
    *.exe) out_bin="${work}/test_gnss_nmea.exe" ;;
esac
out_native="$(native_path "${out_bin}")"

"${cc_bin}" -std=c99 -O2 -Wall -Wextra -Werror \
    -I "${inc_dir}" "${src_c}" "${test_c}" -o "${out_native}"
"${out_bin}"

# Optional Linux ASan/UBSan run (never mandatory on Windows/MinGW).
if [ "$(uname -s)" = "Linux" ]; then
    asan_bin="${work}/test_gnss_nmea_asan"
    if "${cc_bin}" -std=c99 -O1 -g -Wall -Wextra -Werror \
        -fsanitize=address,undefined -fno-omit-frame-pointer \
        -I "${inc_dir}" "${src_c}" "${test_c}" -o "${asan_bin}" 2>"${work}/asan-build.log"; then
        "${asan_bin}"
        echo "ASan/UBSan native run passed"
    else
        echo "ASan/UBSan compile not supported by ${cc_bin}; skipped"
    fi
fi

# --- static integration checks on husky-gnss-bridge.c ---
main_c="${repo_root}/gnss-bridge/husky-gnss-bridge.c"

sv_case="$(awk '/case CB_svStatus:/{f=1} f{print} f&&/^    case CB_setCapabilities:/{exit}' "${main_c}")"
[ -n "${sv_case}" ] || { echo "CB_svStatus case missing"; exit 1; }
printf '%s\n' "${sv_case}" | grep -q 'gnss_sv_parse_payload' \
    || { echo "CB_svStatus does not call gnss_sv_parse_payload"; exit 1; }
printf '%s\n' "${sv_case}" | grep -q 'gnss_nmea_emit_gsv' \
    || { echo "CB_svStatus does not call gnss_nmea_emit_gsv"; exit 1; }
printf '%s\n' "${sv_case}" | grep -q 'gnss_nmea_emit_gsa' \
    || { echo "CB_svStatus does not call gnss_nmea_emit_gsa"; exit 1; }

nmea_case="$(awk '/case CB_nmea:/{f=1} f{print} f&&/case CB_location:/{exit}' "${main_c}")"
printf '%s\n' "${nmea_case}" | grep -Fq 'nmea_emit(buf)' \
    || { echo "CB_nmea no longer forwards via nmea_emit(buf)"; exit 1; }

if grep -Fq 'logmsg("cb code=%u flags=%x", code, flags);' "${main_c}"; then
    echo "unconditional hot-path cb code log still present"; exit 1
fi
if grep -Fq ',1,08,0.9,' "${main_c}"; then
    echo "synth_from_location GGA still hardcodes fix quality 1 and 08 sats"; exit 1
fi

# Double-skip regression guard (found live on husky 2026-12-29):
# gbinder_remote_request_init_reader already advances past the RPC header
# (self->header_size). Re-skipping a token on that reader double-skipped payload
# and crashed in gbinder_reader_skip_string16 on real satellite loads.
if grep -Eq 'skip_token[[:space:]]*\(|gbinder_reader_skip_string16[[:space:]]*\(' "${main_c}"; then
    echo "reader double-skip (skip_token/skip_string16) present on request reader"; exit 1
fi
loc_case="$(awk '/case CB_location:/{f=1} f{print} f&&/case CB_status:/{exit}' "${main_c}")"
[ -n "${loc_case}" ] || { echo "CB_location case missing"; exit 1; }
printf '%s\n' "${loc_case}" | grep -q 'size >= 88' \
    || { echo "CB_location missing parcelable size sanity guard"; exit 1; }
printf '%s\n' "${loc_case}" | grep -q 'f.lat >= -90.0' \
    || { echo "CB_location missing latitude range guard"; exit 1; }

echo "PASS"
