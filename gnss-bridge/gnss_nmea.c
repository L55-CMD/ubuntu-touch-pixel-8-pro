/*
 * gnss_nmea.c — pure GnssSvInfo[] parser + NMEA GSV/GSA builders.
 * No gbinder/glib dependencies; unit-tested natively on host.
 */

#include "gnss_nmea.h"

#include <stdio.h>
#include <string.h>

static uint32_t get_u32le(const uint8_t *p)
{
    return (uint32_t)p[0]
        | ((uint32_t)p[1] << 8)
        | ((uint32_t)p[2] << 16)
        | ((uint32_t)p[3] << 24);
}

static int32_t get_i32le(const uint8_t *p)
{
    return (int32_t)get_u32le(p);
}

static float get_f32le(const uint8_t *p)
{
    uint32_t u = get_u32le(p);
    float f;
    memcpy(&f, &u, sizeof(f));
    return f;
}

static double get_i64le_as_double(const uint8_t *p)
{
    uint64_t lo = get_u32le(p);
    uint64_t hi = get_u32le(p + 4);
    int64_t v = (int64_t)(lo | (hi << 32));
    return (double)v;
}

int gnss_sv_parse_payload(const uint8_t *buf, size_t len,
                          GnssSvInfo *out, size_t out_cap, size_t *out_n)
{
    if (!out_n)
        return GNSS_SV_ERR_TRUNCATED;
    *out_n = 0;
    if (!buf || !out)
        return GNSS_SV_ERR_TRUNCATED;

    /* Token header: 3 x int32 (bytes 0..11) + String16 length at offset 12. */
    if (len < 16)
        return GNSS_SV_ERR_TRUNCATED;
    int32_t ilen = get_i32le(buf + 12);
    if (ilen < 0)
        return GNSS_SV_ERR_IFACE_LEN;

    /* String16 payload: (ilen + 1)*2 bytes starting at byte 16, then pad4.
     * Division form of bounds check avoids size_t overflow for huge ilen. */
    size_t units = (size_t)ilen;
    if (units + 1 > (len - 16) / 2)
        return GNSS_SV_ERR_TRUNCATED;
    size_t off = 16 + (units + 1) * 2;
    off = (off + 3) & ~(size_t)3;
    if (off > len || len - off < 4)
        return GNSS_SV_ERR_TRUNCATED;

    int32_t n = get_i32le(buf + off);
    off += 4;
    if (n < 0 || n > GNSS_SV_PARSE_MAX_COUNT)
        return GNSS_SV_ERR_COUNT;

    size_t stored = 0;
    for (int32_t i = 0; i < n; i++) {
        /* Each std::vector<Parcelable> element per AOSP writeData():
         * int32 non-null marker (1), then writeToParcel size + fields. */
        if (len - off < 8)
            return GNSS_SV_ERR_TRUNCATED;
        int32_t present = get_i32le(buf + off);
        if (present != 1)
            return GNSS_SV_ERR_MARKER;

        /* parcelable_size includes its own 4-byte size int32, measured from
         * the size field (size_field_start = off + 4), excludes marker. */
        int32_t psize = get_i32le(buf + off + 4);
        if (psize < 40 || (psize & 3) != 0)
            return GNSS_SV_ERR_PSIZE;

        size_t size_field_start = off + 4;
        if ((size_t)psize > len - size_field_start)
            return GNSS_SV_ERR_TRUNCATED;
        size_t elem_end = size_field_start + (size_t)psize;

        /* Known 8 fields occupy bytes 4..40 relative to size_field_start;
         * psize >= 40 guarantees all lie inside [size_field_start, elem_end). */
        if (stored < out_cap) {
            GnssSvInfo *dst = &out[stored++];
            dst->svid = get_i32le(buf + size_field_start + 4);
            dst->constellation = get_i32le(buf + size_field_start + 8);
            dst->cn0_dbhz = get_f32le(buf + size_field_start + 12);
            /* basebandCN0DbHz at +16 is not needed for NMEA */
            dst->elev_deg = get_f32le(buf + size_field_start + 20);
            dst->azim_deg = get_f32le(buf + size_field_start + 24);
            dst->carrier_hz = get_i64le_as_double(buf + size_field_start + 28);
            dst->flags = get_i32le(buf + size_field_start + 36);
        }

        /* Forward compatibility: skip trailing unknown fields. */
        off = elem_end;
    }

    *out_n = stored;
    return GNSS_SV_OK;
}

static unsigned char nmea_xor(const char *body)
{
    unsigned char c = 0;
    for (const char *p = body; *p; p++)
        c ^= (unsigned char)*p;
    return c;
}

static int emit_finished(const char *body, gnss_nmea_emit_fn emit, void *ctx)
{
    char sent[192];
    int n = snprintf(sent, sizeof(sent), "$%s*%02X", body, nmea_xor(body));
    if (n <= 0 || (size_t)n >= sizeof(sent))
        return 0;
    emit(ctx, sent);
    return 1;
}

/* Maps AOSP GnssConstellationType to NMEA GSV talker (NULL = skip).
 * SBAS(2) is intentionally skipped: AIDL svid for SBAS is PRN 120-151/183-192
 * whereas NMEA GPGSV conventionally numbers SBAS as NMEA-ID 33-51 (gpsd doc). */
static const char *gsv_talker_for(int constellation)
{
    switch (constellation) {
    case GNSS_CONST_GPS: return "GP";
    case GNSS_CONST_GLONASS: return "GL";
    case GNSS_CONST_QZSS: return "QZ";
    case GNSS_CONST_BEIDOU: return "BD";
    case GNSS_CONST_GALILEO: return "GA";
    case GNSS_CONST_IRNSS: return "GI";
    default: return NULL;
    }
}

static const char *gsa_talker_for(int constellation)
{
    switch (constellation) {
    case GNSS_CONST_GPS: return "GP";
    case GNSS_CONST_GLONASS: return "GL";
    case GNSS_CONST_GALILEO: return "GA";
    case GNSS_CONST_BEIDOU: return "BD";
    default: return NULL;
    }
}

static int valid_svid(int svid)
{
    return svid > 0 && svid <= 999;
}

size_t gnss_nmea_emit_gsv(const GnssSvInfo *svs, size_t count,
                          gnss_nmea_emit_fn emit, void *ctx)
{
    static const int constellations[] = {
        GNSS_CONST_GPS, GNSS_CONST_GLONASS, GNSS_CONST_QZSS,
        GNSS_CONST_BEIDOU, GNSS_CONST_GALILEO, GNSS_CONST_IRNSS
    };
    size_t emitted = 0;
    if (!svs || !emit)
        return 0;

    for (size_t c = 0; c < sizeof(constellations) / sizeof(constellations[0]); c++) {
        int con = constellations[c];
        const char *talker = gsv_talker_for(con);
        const GnssSvInfo *group[GNSS_SV_PARSE_MAX_COUNT];
        size_t gn = 0;

        /* Group per constellation, deduplicating (constellation, svid) which
         * AOSP permits for dual-frequency L1+L5 reports, keeping max C/N0. */
        for (size_t i = 0; i < count && i < GNSS_SV_PARSE_MAX_COUNT; i++) {
            const GnssSvInfo *s = &svs[i];
            if (s->constellation != con || !valid_svid(s->svid))
                continue;
            size_t j;
            for (j = 0; j < gn; j++) {
                if (group[j]->svid == s->svid)
                    break;
            }
            if (j < gn) {
                if (s->cn0_dbhz > group[j]->cn0_dbhz)
                    group[j] = s;
            } else if (gn < GNSS_SV_PARSE_MAX_COUNT) {
                group[gn++] = s;
            }
        }

        if (gn == 0)
            continue;
        size_t total_msgs = (gn + 3) / 4;
        for (size_t m = 0; m < total_msgs; m++) {
            char body[160];
            int r = snprintf(body, sizeof(body), "%sGSV,%zu,%zu,%zu",
                             talker, total_msgs, m + 1, gn);
            if (r < 0 || (size_t)r >= sizeof(body))
                break;
            size_t used = (size_t)r;

            size_t first = m * 4;
            int ok = 1;
            for (size_t k = 0; k < 4 && first + k < gn; k++) {
                const GnssSvInfo *s = group[first + k];
                char gbuf[64];
                int gr;
                if (s->cn0_dbhz > 0.0f)
                    gr = snprintf(gbuf, sizeof(gbuf), ",%d,%.0f,%.0f,%.1f",
                                  s->svid, (double)s->elev_deg,
                                  (double)s->azim_deg, (double)s->cn0_dbhz);
                else
                    gr = snprintf(gbuf, sizeof(gbuf), ",%d,%.0f,%.0f,",
                                  s->svid, (double)s->elev_deg,
                                  (double)s->azim_deg);
                if (gr < 0 || (size_t)gr >= sizeof(gbuf)
                        || (size_t)gr >= sizeof(body) - used) {
                    ok = 0;
                    break;
                }
                memcpy(body + used, gbuf, (size_t)gr + 1);
                used += (size_t)gr;
            }
            if (ok && emit_finished(body, emit, ctx))
                emitted++;
        }
    }
    return emitted;
}

/* Deterministic order: highest C/N0 first, then lowest svid. */
static int sv_better_for_gsa(const GnssSvInfo *a, const GnssSvInfo *b)
{
    if (a->cn0_dbhz != b->cn0_dbhz)
        return a->cn0_dbhz > b->cn0_dbhz;
    return a->svid < b->svid;
}

size_t gnss_nmea_emit_gsa(const GnssSvInfo *svs, size_t count,
                          gnss_nmea_emit_fn emit, void *ctx)
{
    static const int constellations[] = {
        GNSS_CONST_GPS, GNSS_CONST_GLONASS,
        GNSS_CONST_GALILEO, GNSS_CONST_BEIDOU
    };
    size_t emitted = 0;
    if (!svs || !emit)
        return 0;

    for (size_t c = 0; c < sizeof(constellations) / sizeof(constellations[0]); c++) {
        int con = constellations[c];
        const char *talker = gsa_talker_for(con);
        const GnssSvInfo *used[GNSS_SV_PARSE_MAX_COUNT];
        size_t un = 0;

        for (size_t i = 0; i < count && i < GNSS_SV_PARSE_MAX_COUNT; i++) {
            const GnssSvInfo *s = &svs[i];
            if (s->constellation != con || !valid_svid(s->svid))
                continue;
            if (!(s->flags & GNSS_SV_FLAG_USED_IN_FIX))
                continue;
            size_t j;
            for (j = 0; j < un; j++) {
                if (used[j]->svid == s->svid)
                    break;
            }
            if (j < un) {
                if (s->cn0_dbhz > used[j]->cn0_dbhz)
                    used[j] = s;
            } else if (un < GNSS_SV_PARSE_MAX_COUNT) {
                used[un++] = s;
            }
        }

        if (un == 0)
            continue;

        /* Insertion sort by (C/N0 desc, svid asc); un <= 512 so O(n^2) is tiny. */
        for (size_t i = 1; i < un; i++) {
            const GnssSvInfo *key = used[i];
            size_t j = i;
            while (j > 0 && sv_better_for_gsa(key, used[j - 1])) {
                used[j] = used[j - 1];
                j--;
            }
            used[j] = key;
        }

        size_t take = un > 12 ? 12 : un;
        int fix_type = take >= 4 ? 3 : (take == 3 ? 2 : 1);

        char body[160];
        int r = snprintf(body, sizeof(body), "%sGSA,A,%d", talker, fix_type);
        if (r < 0 || (size_t)r >= sizeof(body))
            continue;
        size_t pos = (size_t)r;

        int ok = 1;
        for (size_t slot = 0; slot < 12; slot++) {
            int w;
            if (slot < take)
                w = snprintf(body + pos, sizeof(body) - pos, ",%d", used[slot]->svid);
            else
                w = snprintf(body + pos, sizeof(body) - pos, ",");
            if (w < 0 || (size_t)w >= sizeof(body) - pos) {
                ok = 0;
                break;
            }
            pos += (size_t)w;
        }
        if (!ok)
            continue;
        int dr = snprintf(body + pos, sizeof(body) - pos, ",99.99,99.99,99.99");
        if (dr < 0 || (size_t)dr >= sizeof(body) - pos)
            continue;

        if (emit_finished(body, emit, ctx))
            emitted++;
    }
    return emitted;
}

size_t gnss_sv_count_used(const GnssSvInfo *svs, size_t count)
{
    size_t n = 0;
    if (!svs)
        return 0;
    for (size_t i = 0; i < count; i++) {
        if (!(svs[i].flags & GNSS_SV_FLAG_USED_IN_FIX) || svs[i].svid <= 0)
            continue;
        size_t j;
        for (j = 0; j < i; j++) {
            if ((svs[j].flags & GNSS_SV_FLAG_USED_IN_FIX)
                    && svs[j].constellation == svs[i].constellation
                    && svs[j].svid == svs[i].svid)
                break;
        }
        if (j == i)
            n++;
    }
    return n;
}
