/*
 * gnss_nmea.h — pure, gbinder-free GnssSvInfo[] parcel parser and NMEA GSV/GSA
 * builders for husky-gnss-bridge.
 *
 * Wire format verified against AOSP hardware/interfaces tag android-16.0.0_r1
 * (commit 5688f7eb1e117ed26e642a695de300b7683acb87), frameworks/native
 * Parcel.h/Parcel.cpp (2827a4a16b0340ecd07c2d5a6c89991799b362bb) and
 * system/tools/aidl generate_cpp.cpp (5bde6fcffe8e3ac6feca449f7bc3502eed5fc0f5).
 * See gnss-bridge/README.md for exact URLs and field offsets.
 */

#ifndef GNSS_NMEA_H
#define GNSS_NMEA_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* AOSP GnssConstellationType.aidl (@Backing(type="int")). */
enum {
    GNSS_CONST_UNKNOWN = 0,
    GNSS_CONST_GPS = 1,
    GNSS_CONST_SBAS = 2,
    GNSS_CONST_GLONASS = 3,
    GNSS_CONST_QZSS = 4,
    GNSS_CONST_BEIDOU = 5,
    GNSS_CONST_GALILEO = 6,
    GNSS_CONST_IRNSS = 7
};

/* AOSP IGnssCallback.aidl nested enum GnssSvFlags. */
enum {
    GNSS_SV_FLAG_NONE = 0,
    GNSS_SV_FLAG_HAS_EPHEMERIS = 1 << 0,
    GNSS_SV_FLAG_HAS_ALMANAC = 1 << 1,
    GNSS_SV_FLAG_USED_IN_FIX = 1 << 2,
    GNSS_SV_FLAG_HAS_CARRIER_FREQUENCY = 1 << 3
};

/* Parser bounds: at most 512 vector elements per CB_svStatus parcel. */
#define GNSS_SV_PARSE_MAX_COUNT 512

/*
 * Plain satellite record. carrier_hz is exact (int64 carrierFrequencyHz in Hz
 * represented as double, which is exact for 32-bit integer frequencies).
 */
typedef struct {
    int svid;
    int constellation;
    double carrier_hz;
    float elev_deg;
    float azim_deg;
    float cn0_dbhz;
    int flags;
} GnssSvInfo;

enum {
    GNSS_SV_OK = 0,
    GNSS_SV_ERR_TRUNCATED = -1, /* buffer too small for a declared field/span */
    GNSS_SV_ERR_IFACE_LEN = -2, /* negative String16 interface length */
    GNSS_SV_ERR_COUNT = -3,     /* vector count <0 or >512 */
    GNSS_SV_ERR_MARKER = -4,    /* element non-null parcelable marker != 1 */
    GNSS_SV_ERR_PSIZE = -5      /* element size <40, unaligned, or span OOB */
};

/*
 * Parse a full CB_svStatus request data buffer starting at byte 0 of the
 * GBinderReader data (strict-policy header at offset 0):
 *   int32 strict-policy, int32 worksource, int32 token magic,
 *   String16 iface (int32 UTF-16 code-unit count, UTF-16LE + uint16 NUL, pad4),
 *   int32 svInfoList count n (0..512),
 *   n times:
 *     int32 non-null marker (1),
 *     int32 parcelable_size (includes this 4-byte size int32, excludes marker),
 *     fields in declaration order (offsets below relative to start of fields,
 *     i.e. size_field + 4, inside [size_field + 4, size_field + size)):
 *       0  int32 svid
 *       4  int32 constellation (GnssConstellationType)
 *       8  float cN0Dbhz
 *      12  float basebandCN0DbHz (ignored here)
 *      16  float elevationDegrees
 *      20  float azimuthDegrees
 *      24  int64 carrierFrequencyHz
 *      32  int32 svFlag
 *     any trailing bytes up to element_end are skipped.
 *
 * Returns GNSS_SV_OK (0) on success, negative error code on rejection. On error
 * *out_n is set to 0 and callers must not emit sentences from partial output.
 * Stores up to out_cap satellites (all n elements are still validated).
 */
int gnss_sv_parse_payload(const uint8_t *buf, size_t len,
                          GnssSvInfo *out, size_t out_cap, size_t *out_n);

/* Emit callback: receives complete '$TT...*XX' sentence WITHOUT CRLF. */
typedef void (*gnss_nmea_emit_fn)(void *ctx, const char *sentence);

/* Returns number of GSV sentences emitted. */
size_t gnss_nmea_emit_gsv(const GnssSvInfo *svs, size_t count,
                          gnss_nmea_emit_fn emit, void *ctx);

/* Returns number of GSA sentences emitted. */
size_t gnss_nmea_emit_gsa(const GnssSvInfo *svs, size_t count,
                          gnss_nmea_emit_fn emit, void *ctx);

/* Number of distinct (constellation, svid) satellites with USED_IN_FIX. */
size_t gnss_sv_count_used(const GnssSvInfo *svs, size_t count);

#ifdef __cplusplus
}
#endif

#endif /* GNSS_NMEA_H */
