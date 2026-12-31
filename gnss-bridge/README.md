# husky-gnss-bridge

AIDL `android.hardware.gnss.IGnss` → NMEA → pty bridge for the Pixel 8 Pro
(husky) Ubuntu Touch port. Fixes defect #13 (GPS): the stock
`lomiri-location-service` gps provider needs the HIDL-era platform-api glue
that can never bind husky's AIDL-only GNSS HAL, so this bridge feeds the
compiled-in `gpsd::Provider` instead:

```
BCM4776 → vendor gpsd → gnss_service (AIDL IGnss/default)
        → husky-gnss-bridge → NMEA → pty → gpsd → lomiri-location-service
```

## Build

Cross-compiled from Windows with zig cc (see `build.sh` in the dev tree) or
any aarch64-linux-gnu gcc. The bridge is now two translation units:
`husky-gnss-bridge.c` (gbinder, pty, policy) and `gnss_nmea.c` (pure parcel
parser + NMEA GSV/GSA builders).

```
aarch64-linux-gnu-gcc -O2 -o husky-gnss-bridge husky-gnss-bridge.c gnss_nmea.c \
    $(pkg-config --cflags --libs libgbinder libglibutil glib-2.0) -lm
```

Exact zig cross-build used to produce the tracked ARM64 prebuilt
`overlay/system/usr/libexec/husky-gnss-bridge` (run with cwd
`C:\Users\lukes\husky-gnss`; native Windows zig needs `C:/...` paths):

```
"$HOME/husky-gnss/.venv/Scripts/python.exe" -m ziglang cc \
    -target aarch64-linux-gnu.2.35 -O2 -Wall -Wextra -D_GNU_SOURCE \
    -I C:/Users/lukes/husky-gnss/deps/sysroot/usr/include \
    -I C:/Users/lukes/husky-gnss/deps/sysroot/usr/include/gutil \
    -I C:/Users/lukes/husky-gnss/deps/sysroot/usr/include/gbinder \
    -I C:/Users/lukes/husky-gnss/deps/sysroot/usr/include/glib-2.0 \
    -I C:/Users/lukes/husky-gnss/deps/sysroot/usr/lib/aarch64-linux-gnu/glib-2.0/include \
    -L C:/Users/lukes/husky-gnss/libs \
    -o <output-binary> \
    <repo>/gnss-bridge/husky-gnss-bridge.c <repo>/gnss-bridge/gnss_nmea.c \
    -lgbinder -lglibutil -lglib-2.0 -lm
```

Requires `libgbinder-dev` + `libglibutil-dev` (repo.ubports.com) and glib.
The resulting binary is `ELF64 EXEC AArch64`, needs `libgbinder.so.1`,
`libglib-2.0.so.0`, `libc.so.6` and references max `GLIBC_2.34` (≤ 2.35).

## Tests

Pure host unit tests + static integration checks (no gbinder dependency):

```
bash tests/008-gnss-svstatus.test.sh          # or via tests/run-tests.sh
```

Runs on Linux CI with `cc`/`gcc` (plus an optional ASan/UBSan build+run when
the compiler supports it) and on Windows Git Bash with `cc`/`gcc` or
`C:\msys64\mingw64\bin\gcc.exe` (exit 77 SKIP only if no C compiler exists).
Native tests cover token String16 lengths/padding (odd/even/0/non-ASCII BMP),
exact AOSP element marker/size/field layout, forward-compatible trailing
element bytes, malformed/truncated/negative/oversized parcel rejection,
GSV grouping/talkers/checksums/empty C/N0, GSA USED_IN_FIX filter, fix types,
top-12 deterministic selection and checksums. `gnss_nmea.c` was additionally
fuzz-smoke-tested locally (200k mutated parcels, 0 crashes; TESTED on host).

## Usage

```
husky-gnss-bridge            # daemon: forwards HAL NMEA to /run/husky-gnss-pty
husky-gnss-bridge -l         # list AIDL services (debug)
husky-gnss-bridge -i LAT LON # inject coarse location, then exit
```

Then point gpsd at the pty: `gpsd -N -n /run/husky-gnss-pty`.

`start-gnss.sh` is a dev launcher; production uses systemd units (TODO:
integrate into image build together with the container-side fixes below).

## `CB_svStatus` (`gnssSvStatusCb`) wire format (verified from AOSP sources)

### Sources (all `?format=TEXT` base64-decoded from android.googlesource.com)

Note: `hardware/interfaces` is served under `platform/hardware/interfaces`
on googlesource (`/hardware/interfaces/...` returns 404 Repository not found).

- Interface & types: `platform/hardware/interfaces` tag `android-16.0.0_r1`,
  commit `5688f7eb1e117ed26e642a695de300b7683acb87`:
  - `https://android.googlesource.com/platform/hardware/interfaces/+/5688f7eb1e117ed26e642a695de300b7683acb87/gnss/aidl/android/hardware/gnss/IGnssCallback.aidl`
    (`GnssSvInfo` and `GnssSvFlags` are **nested declarations inside
    `IGnssCallback.aidl`** — there are no separate `GnssSvInfo.aidl` or
    `GnssSvFlags.aidl` files).
  - `.../gnss/aidl/android/hardware/gnss/GnssConstellationType.aidl` (same
    commit; standalone file).
  - Frozen API snapshots `.../gnss/aidl/aidl_api/android.hardware.gnss/{2,3,4,5,6}/android/hardware/gnss/IGnssCallback.aidl`:
    `GnssSvInfo` field list is identical across frozen versions 2, 3, 4, 5
    and 6, and on `main` at time of review (no trailing fields added yet;
    parser still skips trailing bytes for forward compatibility).
- Parcel container rules: `platform/frameworks/native` tag
  `android-16.0.0_r1`, commit `2827a4a16b0340ecd07c2d5a6c89991799b362bb`:
  - `.../libs/binder/include/binder/Parcel.h` (`writeData(const Parcelable&)`
    and `writeData(const std::vector<T>&)`, alignment comment §1, `readData`).
  - `.../libs/binder/Parcel.cpp` (`Parcel::writeString16` writes int32 char
    count + UTF-16 units + uint16 NUL via `writeInplace`).
- AIDL C++ parcelable codegen: `platform/system/tools/aidl` tag
  `android-16.0.0_r1`, commit `5bde6fcffe8e3ac6feca449f7bc3502eed5fc0f5`:
  - `.../generate_cpp.cpp` (`GenerateWriteToParcel` / `GenerateReadFromParcel`)
    and `.../aidl_to_cpp.cpp` (`RawParcelMethod` maps `GnssSvInfo[]` to
    `writeParcelableVector` → `writeData(vector)`).

### Method code and husky VINTF version

`IGnssCallback.aidl` method order (1-based Binder transaction codes):
1 `gnssSetCapabilitiesCb`, 2 `gnssStatusCb`, 3 `gnssSvStatusCb(in GnssSvInfo[]
svInfoList)`, 4 `gnssLocationCb`, 5 `gnssNmeaCb` — matching existing `CB_*`
codes (`CB_svStatus = 3` was already observed on device; unchanged). The
bridge preserves the existing reply handling unchanged (returns NULL for
`GBINDER_TX_FLAG_ONEWAY`, else writes int32(0) reply and sets `*status = 0`).

Husky VINTF version evidence: read-only byte scan of local
`C:\Users\lukes\husky-flash\dt2w3\super.img` found AIDL `<hal>` blocks for
`android.hardware.gnss` / `IGnss` / `default` declaring `<version>2-4</version>`
and `<version>2-6</version>` (and compatibility matrix entries). That is AIDL
interface **major version 2** (with `major-minor` version tags), and frozen
`aidl_api` major version 2 has the exact `GnssSvInfo` field layout documented
below (identical through v6). Whether each XML fragment belonged to the vendor
manifest vs FCM file was not individually mapped inside super.img (`UNKNOWN`),
but both declare major version 2 and share the same `GnssSvInfo` layout.

### Exact byte layout in `GBinderReader` data

`gbinder_reader_get_data` returns the full transaction parcel starting at
byte 0 (strict-policy header — no interface descriptor before it):

1. Token header (same skip as `skip_token`, bounds-checked on raw bytes):
   - bytes 0..3: int32 strict-policy
   - bytes 4..7: int32 worksource
   - bytes 8..11: int32 token magic
   - bytes 12..15: int32 `ilen` = UTF-16 code-unit count (`ilen >= 0` required)
   - byte 16: `ilen` UTF-16LE code units (2 bytes each) + `uint16` NUL terminator,
     zero-padded to next 4-byte boundary: `off = align4(16 + (ilen+1)*2)`.
2. Vector (`GnssSvInfo[]` → `writeParcelableVector` → `writeData`):
   - at `off`: int32 element count `n` (must satisfy `0 <= n <= 512`).
   - Each of the `n` elements (4-byte aligned):
     - int32 non-null marker: **must be `1`** (`kNonNullParcelableFlag`).
       `writeData(vector<T>)` calls `writeData(t)` per element, and
       `writeData(const Parcelable&)` prepends `int32(1)` before
       `writeToParcel`. Array elements are **not** bare size-only structs.
     - int32 `parcelable_size`: **includes this 4-byte size int32 itself**,
       excludes the non-null marker (codegen writes
       `end_pos - start_pos` where `start_pos` is before writing size, and
       rejects `size < 4`). For the 8 known fields below, `parcelable_size`
       is **40** (4 size bytes + 36 field bytes); parser requires `size >= 40`
       and `size % 4 == 0`.
     - Fields in `.aidl` declaration order (offsets below relative to start
       of fields = `size_field_start + 4`; must lie inside declared span):
       | field | AIDL type | field offset | size | notes |
       |---|---|---:|---:|---|
       | `svid` | `int` (int32) | 0 | 4 | PRN/slot/OSN (see below) |
       | `constellation` | `GnssConstellationType` | 4 | 4 | enum backed by int32 |
       | `cN0Dbhz` | `float` | 8 | 4 | carrier-to-noise dB-Hz |
       | `basebandCN0DbHz` | `float` | 12 | 4 | read/skipped (not in GSV) |
       | `elevationDegrees` | `float` | 16 | 4 | degrees |
       | `azimuthDegrees` | `float` | 20 | 4 | degrees |
       | `carrierFrequencyHz` | `long` (int64) | 24 | 8 | Hz, NOT float; stored as exact double |
       | `svFlag` | `int` (int32) | 32 | 4 | `GnssSvFlags` bitmask |

     `Parcel.h` alignment rule: all parcel writes end on 4-byte multiples and
     8-byte primitives use **4-byte** alignment (field offset 24 for the int64
     satisfies both 4- and 8-byte alignment here).
     - `elem_end = size_field_start + parcelable_size`. After reading known
       fields, parser advances directly to `elem_end`, skipping any trailing
       unknown bytes in the declared span (newer AIDL trailing fields cannot
       misalign the next element). Truncation anywhere, `size < 40`,
       unaligned size, marker != 1, `n < 0` or `n > 512` returns a negative
       error code, sets `*out_n = 0` and suppresses synthesized output (never
       reads out of bounds or emits partial/corrupt NMEA).

### Verified enum / flag integer values

`GnssConstellationType.aidl` (`@Backing(type="int")`):
- `UNKNOWN = 0`, `GPS = 1`, `SBAS = 2`, `GLONASS = 3`, `QZSS = 4`,
  `BEIDOU = 5`, `GALILEO = 6`, `IRNSS = 7`.
- **Correction of earlier sketch**: `GLONASS` is `3` (not 2), `QZSS` is `4`,
  `BEIDOU` is `5`, `GALILEO` is `6`, `IRNSS` is `7`; value `2` is `SBAS`.

`IGnssCallback.GnssSvFlags`:
- `NONE = 0`, `HAS_EPHEMERIS_DATA = 1`, `HAS_ALMANAC_DATA = 2`,
  **`USED_IN_FIX = 4` (`1 << 2`)**, `HAS_CARRIER_FREQUENCY = 8` (`1 << 3`).

AIDL `svid` is **constellation-specific** SVID/PRN/slot, not a single global
NMEA number space: per AOSP doc GPS `1–32`, SBAS `120–151, 183–192`, GLONASS
OSN `1–25` (or FCN offset by 100 → `93–106`), QZSS `183–206`, Galileo `1–36`,
BeiDou `1–63`, IRNSS `1–14`. We pass `svid` through as the GSV/GSA satellite ID
(gpsd's NMEA doc documents QZSS GSV IDs in the 193–202/194+ range within this
range and handles per-constellation mapping).

### Synthesized NMEA policy (GSV / GSA)

- GSV per constellation (classic 4 satellite groups, no NMEA 4.11 signal ID
  trailer so older gpsd parsers see standard `svid,elev,azim,cn0` groups):
  - Talker mapping: `GPS(1) → GP`, `GLONASS(3) → GL`, `QZSS(4) → QZ`,
    `BEIDOU(5) → BD`, `GALILEO(6) → GA`, `IRNSS(7) → GI`. gpsd's official NMEA
    doc (`https://gpsd.gitlab.io/gpsd/NMEA.html`, Talker IDs table & GSV system
    ID table) lists both `BD` and `GB` for BeiDou and `$QZ` for QZSS; `BD` and
    `QZ` were chosen as widely accepted.
  - `UNKNOWN(0)` and unmapped constellations are skipped. `SBAS(2)` is also
    skipped in GSV intentionally: AIDL reports SBAS PRNs `120–151/183–192`
    whereas `GPGSV` conventionally uses NMEA-IDs `33–51` (gpsd NMEA doc
    satellite ID table), so emitting raw AIDL SBAS `svid` could mislabel IDs.
  - Format `$TTGSV,total,msg,totalSats,svid,elev,azim,cn0,...*XX` (`totalSats`
    is satellites in that talker group; elevation/azimuth `%.0f`, C/N0 `%.1f`,
    C/N0 `<= 0` → empty field). `svid` must be `1..999`.
- Dual-frequency dedup: AOSP `GnssSvInfo` docs note L1+L5 tracking produces
  two structs with the same `(constellation, svid)`. Both GSV and GSA dedup by
  `(constellation, svid)` keeping the highest-C/N0 entry; `gnss_sv_count_used`
  also counts distinct used `(constellation, svid)` pairs.
- GSA per constellation: only `GP` (GPS), `GL` (GLONASS), `GA` (Galileo),
  `BD` (BeiDou) GSA sentences are emitted (clean gpsd mapping; only emitted if
  that constellation has ≥1 `USED_IN_FIX` satellite). QZSS/NavIC satellites
  appear in GSV but are not put into per-constellation GSA.
  - Field 2 mode = `A` (automatic), field 3 fix type = `3` (≥4 used), `2` (3
    used), `1` (1–2 used).
  - Max 12 SV IDs in NMEA positions 4–15 (18 comma-separated fields total
    before checksum, DOPs at fields 16–18). If >12 unique used satellites for
    one constellation, deterministic top 12 by highest C/N0 (ties broken by
    lower `svid`) are used.
  - PDOP/HDOP/VDOP are **`99.99,99.99,99.99`**: `CB_svStatus` carries no DOP
    values, and `99.99` is the honest NMEA "unknown" placeholder (not fake
    precision). gpsd populates `sats_used` from the GSA SV ID list. When HAL
    NMEA GSA is active, HAL's GSA (with real DOPs) is forwarded and our GSA is
    suppressed instead of mixed in.

### Deduplication against live HAL NMEA

`CB_nmea` behavior is unchanged: every parsed HAL NMEA sentence is still
forwarded via `nmea_emit(buf)` with its own checksum intact. While forwarding,
if the sentence starts with `$` and address positions 3..5 are `GSV` (or `GSA`)
followed by `,` or `*` (covers `$GPGSV`, `$GNGSV`, `$BDGSV`, etc.), the bridge
records `g_hal_last_gsv_t` / `g_hal_last_gsa_t` from `CLOCK_MONOTONIC`.
In `CB_svStatus`:
- synthesized GSV is emitted only if no HAL GSV was seen in the last **5 s**
  (or none since bridge start);
- synthesized GSA is emitted only if no HAL GSA was seen in the last **5 s**
  (or none since bridge start).

If HAL already supplies complete GSV/GSA, this bridge adds nothing; if HAL
NMEA omits GSV/GSA (the suspected Dec 7 failure mode), SV status fills them.

### Fallback GGA, logging and threading notes

- `synth_from_location` fallback (only active when `g_synth_enabled` after 15 s
  with zero HAL NMEA) previously hardcoded GGA fix quality `1` and `08`
  satellites. It now uses `fix_q = (g_used_sats_count > 0) ? 1 : 0`,
  `numSV = min(g_used_sats_count, 12)` formatted `%02d`, and placeholder HDOP
  `1.5` (`g_used_sats_count` updated from `CB_svStatus` via deduplicated
  `USED_IN_FIX` count; 0 if no SV status has arrived). Fix quality 0 when no
  satellites are used avoids reporting a fake GGA fix in total signal absence.
- Logging hot-path cleanup: removed unconditional
  `logmsg("cb code=%u flags=%x", ...)` on every callback. Unknown callback
  codes log `unhandled cb code=...` at most once per 60 s; `sv status: N
  satellites (U used)` logs at most once per 5 s; `sv status parse rejected`
  warnings at most once per 60 s. Existing first-5 `nmea out` log, lifecycle
  logs, and ~1 Hz location log are unchanged.
- Threading: bridge keeps existing lock-free global state pattern (gbinder
  callbacks update `g_svs`/`g_used_sats_count` just as they already updated
  `g_pty_master`/`g_last_nmea`).

### Verification status of SV-status change

- **TESTED (host/unit + cross toolchain)**: `gnss_nmea.c` parser & NMEA
  builders pass native unit tests (`tests/008-gnss-svstatus.test.sh`) and a
  200k-case malformed/mutated parcel fuzz smoke test with zero crashes;
  cross-compiled ARM64 ELF header/NEEDED/GLIBC symbol checks pass. AOSP parcel
  layout is verified from official AOSP codegen/libbinder source (above),
  **not** yet by hex-dumping a live `CB_svStatus` parcel on husky.
- **TESTED on husky device (2026-12-29, RAM-only bridge run on windowsill)**:
  `CB_svStatus` delivered non-empty arrays of **15–18 satellites (5–7 used)**;
  `gnss_sv_parse_payload` parsed them with **0 parse rejects**. Cross-compiled
  static musl ARM64 `test_gnss_nmea` also passed on-device in exec tmpfs.
  gpsd reported `nSat=33`, **`uSat=9`**, max signal **34 dB-Hz**, and **`TPV` mode
  3 (3D fix)** at the window (~95 s continuous fixed-bridge soak, bridge PID
  unchanged, 0 segfaults). Bridge GSV anti-duplication gate also verified active
  (defers while HAL NMEA GSV flows). HAL NMEA was active during soak, so live
  bridge-emitted GSV fallback during a HAL GSV outage was exercised in unit
  tests/ARM64 binary tests rather than observed during an outage.
- **Bug found & fixed during on-device soak (`CB_location`/`CB_status` double-skip
  SIGSEGV):** first RAM build segfault-looped at 13–18 satellites (core dump:
  fault inside `libgbinder` `gbinder_reader_read_nullable_string16_utf16` called
  from `skip_token` via `gbinder_reader_skip_string16`). Stock `49ce2ede...`
  binary ALSO crashed intermittently under the same load — shared `skip_token`
  bug. Root cause: `gbinder_remote_request_init_reader` sets `p->start` at
  `self->header_size` (RPC token already consumed by `read_rpc_header` in
  `gbinder_remote_request_set_data`), so `skip_token` double-skipped 12 payload
  bytes -> garbage `location:` doubles or bogus String16 length -> libgbinder
  32-bit length overflow SIGSEGV. Fixed by removing `skip_token` and adding
  bounds/size/lat-lon range validation on `CB_location`/`CB_status`, with a
  `tests/008` regression guard forbidding request-reader token/string16 skips.

## Wire-format notes (hard-won, do not regress)

- AIDL servicemanager on /dev/binder speaks dialect `aidl6` on Android 16;
  older dialects connect but return empty service lists.
- Top-level parcelable method args carry a presence marker: `int32(1)` then
  `int32(size)`. Inside `GnssSvInfo[]`, each element also has marker `1` then
  size, and `size` includes the 4-byte size int32 (verified above).
- `gbinder_reader_get_data(reader)` returns the RAW buffer from byte 0 (including
  the 3×int32 + String16 token) — `gnss_sv_parse_payload` and `CB_nmea` skip that
  token themselves and work correctly.
- In contrast, `gbinder_remote_request_init_reader` positions `reader` at
  `self->header_size` (token ALREADY skipped by libgbinder's `read_rpc_header`).
  NEVER call `skip_string16` / token-skips on that reader (double-skips payload;
  `gbinder_reader_skip_string16` also overflows/crashes on non-string payload).
- NMEA arrives as String16 (UTF-16) despite `@utf8InCpp`. gbinder's
  `read_string16`/`read_string8` both fail on these parcels; the bridge
  parses the raw parcel bytes itself (see CB_nmea handler). `CB_svStatus` also
  parses raw parcel bytes directly rather than via gbinder string helpers.
- `injectTime` timeReferenceMs must be CLOCK_BOOTTIME (elapsedRealtime),
  not wall clock — wrong values assert the Broadcom position engine
  (glpe_datetime.h).
- Local callback object needs `GBINDER_STABILITY_VINTF`.

## Hardware test checklist (still required on husky)

1. Flash/update `/usr/libexec/husky-gnss-bridge` with the rebuilt ARM64 binary
   and restart bridge + gpsd outdoors with clear sky view.
2. Confirm `sv status: N satellites (U used)` logs show `U > 0` once GPS locks
   satellites (if `parse rejected` logs appear, capture one raw `CB_svStatus`
   parcel hexdump to compare against layout above).
3. Confirm pty output (`gpsd -n -N /run/husky-gnss-pty` or `gpspipe -w`) shows
   `$GPGSV`/`$GLGSV`/etc. and `$GPGSA` when HAL NMEA omits them, and no
   duplicate GSV/GSA bursts when HAL NMEA includes them.
4. Check gpsd reports `sats_used > 0` and achieves an outdoor 3D fix, then
   verify lomiri-location-service consumes it (defect #13 / GPS outdoor fix).
   Until steps 2–4 pass on-device, outdoor fix improvement remains **INFERRED**.

## Required container-side fixes (currently runtime-only, TODO persist)

The vendor `gpsd` daemon crash-loops without these (defect #13 root cause 2):

1. `setprop hwservicemanager.disabled false` + `start hwservicemanager`
   (vendor API level 34 makes init disable it, but the vendor manifest still
   declares HIDL `vendor.samsung_slsi.telephony.hardware.radioExternal`,
   which `BipChMgr` inside gpsd requires).
2. Add `android.hidl.manager@1.2::IServiceManager/default` to the framework
   VINTF manifest (`/system/etc/vintf/manifest.xml`) or hwservicemanager
   refuses to run ("HIDL is not supported on this device").
3. Restart order after enabling: `vendor.google.radioext@1.0` →
   `ril-daemon` (registers radioExternal) → `gpsd`.
