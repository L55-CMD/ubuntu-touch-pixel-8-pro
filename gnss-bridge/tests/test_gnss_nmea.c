/*
 * Native unit tests for gnss_nmea.c (pure GnssSvInfo[] parser + GSV/GSA).
 * Run via tests/008-gnss-svstatus.test.sh.
 */

#include "../gnss_nmea.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #cond); \
        exit(1); \
    } \
} while (0)

#define CHECK_EQ_INT(a, b) do { \
    long long _va = (long long)(a), _vb = (long long)(b); \
    if (_va != _vb) { \
        fprintf(stderr, "FAIL line %d: %s=%lld expected %s=%lld\n", \
                __LINE__, #a, _va, #b, _vb); \
        exit(1); \
    } \
} while (0)

#define CHECK_STREQ(a, b) do { \
    const char *_sa = (a), *_sb = (b); \
    if (strcmp(_sa, _sb) != 0) { \
        fprintf(stderr, "FAIL line %d:\n  got: %s\n  exp: %s\n", \
                __LINE__, _sa, _sb); \
        exit(1); \
    } \
} while (0)

/* ---- little-endian parcel writer ---- */

typedef struct {
    uint8_t data[131072];
    size_t pos;
} Buf;

static void b_u32(Buf *b, uint32_t v)
{
    CHECK(b->pos + 4 <= sizeof(b->data));
    b->data[b->pos++] = (uint8_t)(v & 0xff);
    b->data[b->pos++] = (uint8_t)((v >> 8) & 0xff);
    b->data[b->pos++] = (uint8_t)((v >> 16) & 0xff);
    b->data[b->pos++] = (uint8_t)((v >> 24) & 0xff);
}

static void b_i32(Buf *b, int32_t v) { b_u32(b, (uint32_t)v); }

static void b_f32(Buf *b, float f)
{
    uint32_t u;
    memcpy(&u, &f, sizeof(u));
    b_u32(b, u);
}

static void b_i64(Buf *b, int64_t v)
{
    uint64_t u = (uint64_t)v;
    b_u32(b, (uint32_t)(u & 0xffffffffu));
    b_u32(b, (uint32_t)(u >> 32));
}

static void b_token(Buf *b, const uint16_t *units, int32_t ilen)
{
    b_i32(b, 0);          /* strict-policy */
    b_i32(b, 0);          /* worksource */
    b_i32(b, 0x01000000); /* token magic */
    b_i32(b, ilen);       /* String16 char count */
    if (ilen >= 0) {
        for (int32_t i = 0; i < ilen; i++) {
            uint16_t u = units[i];
            b->data[b->pos++] = (uint8_t)(u & 0xff);
            b->data[b->pos++] = (uint8_t)(u >> 8);
        }
        b->data[b->pos++] = 0; /* UTF-16 NUL terminator */
        b->data[b->pos++] = 0;
        while (b->pos % 4 != 0)
            b->data[b->pos++] = 0; /* pad4 */
    }
}

/* One GnssSvInfo element on the AOSP wire:
 * int32 marker(1), int32 parcelable_size (includes 4-byte size int32, excludes
 * marker), 36 bytes of declared fields in order, optional trailing bytes. */
typedef struct {
    int svid;
    int con;
    float cn0;
    float bb_cn0;
    float elev;
    float azim;
    int64_t carrier;
    int flags;
    size_t extra_bytes;   /* trailing unknown field bytes inside psize */
} WireSv;

static void b_sv_element(Buf *b, const WireSv *w)
{
    b_i32(b, 1); /* kNonNullParcelableFlag */
    size_t size_pos = b->pos;
    b_i32(b, 0); /* size placeholder */
    b_i32(b, w->svid);
    b_i32(b, w->con);
    b_f32(b, w->cn0);
    b_f32(b, w->bb_cn0);
    b_f32(b, w->elev);
    b_f32(b, w->azim);
    b_i64(b, w->carrier);
    b_i32(b, w->flags);
    for (size_t k = 0; k < w->extra_bytes; k++)
        b->data[b->pos++] = (uint8_t)(0xA0 + (k & 0x3f));

    size_t total = b->pos - size_pos;
    size_t end = b->pos;
    b->pos = size_pos;
    b_i32(b, (int32_t)total);
    b->pos = end;
}

static void b_vector(Buf *b, const WireSv *s, size_t n)
{
    b_i32(b, (int32_t)n);
    for (size_t i = 0; i < n; i++)
        b_sv_element(b, &s[i]);
}

/* ---- independent NMEA checksum / field verification ---- */

static unsigned char test_xor(const char *body)
{
    unsigned char x = 0;
    while (*body)
        x ^= (unsigned char)*body++;
    return x;
}

static void make_expected(const char *body, char *out, size_t cap)
{
    int n = snprintf(out, cap, "$%s*%02X", body, test_xor(body));
    CHECK(n > 0 && (size_t)n < cap);
}

static void check_sentence_valid(const char *s)
{
    size_t l = strlen(s);
    CHECK(l >= 6 && l < 120);
    CHECK(s[0] == '$');
    CHECK(s[l - 3] == '*');
    CHECK(strchr(s, '\r') == NULL && strchr(s, '\n') == NULL);
    unsigned char x = 0;
    for (const char *p = s + 1; p < s + l - 3; p++) {
        CHECK(*p != '*');
        x ^= (unsigned char)*p;
    }
    char hex[3];
    hex[0] = s[l - 2];
    hex[1] = s[l - 1];
    hex[2] = 0;
    char *endp = NULL;
    long got = strtol(hex, &endp, 16);
    CHECK(endp == hex + 2);
    CHECK_EQ_INT(got, x);
}

typedef struct {
    char lines[64][192];
    size_t n;
} Collector;

static void collect_cb(void *ctx, const char *sent)
{
    Collector *c = (Collector *)ctx;
    CHECK(c->n < 64);
    size_t l = strlen(sent);
    CHECK(l < sizeof(c->lines[0]));
    memcpy(c->lines[c->n], sent, l + 1);
    c->n++;
}

/* Split '$TTGSA,...*XX' on commas. Field 0 = talker+type, 1 = mode, 2 = fix,
 * 3..14 = 12 SV ID slots, 15..17 = PDOP/HDOP/VDOP (18 fields total). */
static size_t split_fields(char *copy, char *fields[], size_t max_fields)
{
    char *start = copy;
    if (*start == '$')
        start++;
    char *star = strchr(start, '*');
    if (star)
        *star = 0;
    size_t n = 0;
    if (max_fields == 0) {
        return 0;
    }
    fields[n++] = start;
    for (char *p = start; *p; p++) {
        if (*p == ',') {
            *p = 0;
            CHECK(n < max_fields);
            fields[n] = p + 1;
            n++;
        }
    }
    return n;
}

static void check_gsa_layout(const char *sent, const char *talker, int fix_type)
{
    char copy[192], *fields[32];
    memcpy(copy, sent, sizeof(copy));
    size_t nf = split_fields(copy, fields, 32);
    check_sentence_valid(sent);
    CHECK_EQ_INT(nf, 18);
    CHECK_STREQ(fields[0], talker);
    CHECK_STREQ(fields[1], "A");
    char ft[4];
    snprintf(ft, sizeof(ft), "%d", fix_type);
    CHECK_STREQ(fields[2], ft);
    for (int i = 15; i < 18; i++)
        CHECK_STREQ(fields[i], "99.99");
}

/* ---- tests ---- */

static WireSv mk_sv(int svid, int con, float cn0, float elev, float azim,
                    int64_t carrier, int flags)
{
    WireSv w = { svid, con, cn0, cn0, elev, azim, carrier, flags, 0 };
    return w;
}

static void test_token_padding_and_fields(void)
{
    const uint16_t nonascii[] = { 0x4E2D, 0x00E9, 0x03B1, 0xFFFD };

    /* Char counts 0,1,2,3,4,5,6,7,8,9 cover odd/even lengths and pad0/pad2. */
    for (int ilen = 0; ilen <= 9; ilen++) {
        Buf b = { {0}, 0 };
        uint16_t units[16];
        for (int i = 0; i < 16; i++)
            units[i] = nonascii[i % 4]; /* non-ASCII BMP code units skipped */
        b_token(&b, units, ilen);

        WireSv s[3] = {
            mk_sv(7, GNSS_CONST_GPS, 38.25f, 45.0f, 210.0f, 1575420000LL,
                  GNSS_SV_FLAG_USED_IN_FIX | GNSS_SV_FLAG_HAS_CARRIER_FREQUENCY),
            mk_sv(12, GNSS_CONST_GALILEO, 29.5f, -10.5f, 359.0f, 1575420000LL,
                  GNSS_SV_FLAG_HAS_EPHEMERIS),
            mk_sv(24, GNSS_CONST_GLONASS, 0.0f, 5.0f, 15.0f, 1602000000LL,
                  GNSS_SV_FLAG_NONE)
        };
        b_vector(&b, s, 3);

        GnssSvInfo out[8];
        size_t out_n = 999;
        CHECK_EQ_INT(gnss_sv_parse_payload(b.data, b.pos, out, 8, &out_n),
                     GNSS_SV_OK);
        CHECK_EQ_INT(out_n, 3);
        CHECK_EQ_INT(out[0].svid, 7);
        CHECK_EQ_INT(out[0].constellation, GNSS_CONST_GPS);
        CHECK(out[0].cn0_dbhz > 38.24f && out[0].cn0_dbhz < 38.26f);
        CHECK(out[0].elev_deg == 45.0f && out[0].azim_deg == 210.0f);
        CHECK(out[0].carrier_hz == 1575420000.0);
        CHECK_EQ_INT(out[0].flags, 12);
        CHECK_EQ_INT(out[1].svid, 12);
        CHECK_EQ_INT(out[1].constellation, GNSS_CONST_GALILEO);
        CHECK(out[1].elev_deg == -10.5f);
        CHECK_EQ_INT(out[1].flags, GNSS_SV_FLAG_HAS_EPHEMERIS);
        CHECK_EQ_INT(out[2].flags, 0);
        CHECK_EQ_INT(gnss_sv_count_used(out, out_n), 1);

        /* out_cap smaller than n: stores out_cap, still validates all n */
        GnssSvInfo small[2];
        size_t small_n = 0;
        CHECK_EQ_INT(gnss_sv_parse_payload(b.data, b.pos, small, 2, &small_n),
                     GNSS_SV_OK);
        CHECK_EQ_INT(small_n, 2);
        CHECK_EQ_INT(small[1].svid, 12);
    }
}

static void test_forward_compat_trailing_bytes(void)
{
    Buf b = { {0}, 0 };
    b_token(&b, NULL, 0);

    WireSv s[3] = {
        mk_sv(3, GNSS_CONST_GPS, 31.0f, 40.0f, 100.0f, 1575420000LL, 4),
        mk_sv(22, GNSS_CONST_BEIDOU, 42.0f, 60.0f, 200.0f, 1561098000LL, 4),
        mk_sv(9, GNSS_CONST_QZSS, 25.0f, 20.0f, 300.0f, 1575420000LL, 0)
    };
    s[0].extra_bytes = 4;
    s[1].extra_bytes = 16; /* e.g. newer Android trailing fields */
    s[2].extra_bytes = 12; /* trailing bytes on last element too */
    b_vector(&b, s, 3);

    GnssSvInfo out[8];
    size_t out_n = 0;
    CHECK_EQ_INT(gnss_sv_parse_payload(b.data, b.pos, out, 8, &out_n), GNSS_SV_OK);
    CHECK_EQ_INT(out_n, 3);
    CHECK_EQ_INT(out[0].svid, 3);
    CHECK_EQ_INT(out[1].svid, 22);
    CHECK_EQ_INT(out[1].constellation, GNSS_CONST_BEIDOU);
    CHECK(out[1].cn0_dbhz == 42.0f);
    CHECK_EQ_INT(out[2].svid, 9);
    CHECK_EQ_INT(out[2].constellation, GNSS_CONST_QZSS);
}

static void test_malformed_rejected(void)
{
    GnssSvInfo out[8];
    size_t out_n = 123;
    WireSv one = mk_sv(5, GNSS_CONST_GPS, 30.0f, 40.0f, 100.0f, 1575420000LL, 4);
    const uint16_t iface3[] = { 'a', 'b', 0x4E2D };

    CHECK(gnss_sv_parse_payload(NULL, 64, out, 8, &out_n) != GNSS_SV_OK);
    CHECK_EQ_INT(out_n, 0);
    CHECK(gnss_sv_parse_payload((const uint8_t *)out, 64, NULL, 0, &out_n) != GNSS_SV_OK);
    CHECK(gnss_sv_parse_payload((const uint8_t *)out, 64, out, 8, NULL) != GNSS_SV_OK);

    Buf full = { {0}, 0 };
    b_token(&full, iface3, 3);
    b_vector(&full, &one, 1);

    /* Every truncation point before full parcel must fail cleanly (except
     * cuts inside trailing pad? None here: iface len 3 -> 16+4+8=28 aligned). */
    for (size_t cut = 0; cut < full.pos; cut++) {
        out_n = 77;
        int rc = gnss_sv_parse_payload(full.data, cut, out, 8, &out_n);
        CHECK(rc != GNSS_SV_OK);
        CHECK_EQ_INT(out_n, 0);
    }

    /* Negative iface String16 length */
    Buf b = { {0}, 0 };
    b_token(&b, iface3, 3);
    b.data[12] = 0xff; b.data[13] = 0xff; b.data[14] = 0xff; b.data[15] = 0xff;
    CHECK_EQ_INT(gnss_sv_parse_payload(b.data, b.pos, out, 8, &out_n),
                 GNSS_SV_ERR_IFACE_LEN);

    /* Negative / excessive vector counts */
    int32_t bad_counts[] = { -1, 513, 1000000, 2147483647 };
    for (size_t i = 0; i < sizeof(bad_counts) / sizeof(bad_counts[0]); i++) {
        Buf bc = { {0}, 0 };
        b_token(&bc, NULL, 0);
        b_i32(&bc, bad_counts[i]);
        CHECK_EQ_INT(gnss_sv_parse_payload(bc.data, bc.pos, out, 8, &out_n),
                     GNSS_SV_ERR_COUNT);
        CHECK_EQ_INT(out_n, 0);
    }

    /* n=0 is valid and emits nothing */
    Buf bz = { {0}, 0 };
    b_token(&bz, NULL, 0);
    b_i32(&bz, 0);
    Collector col = { { {0} }, 0 };
    CHECK_EQ_INT(gnss_sv_parse_payload(bz.data, bz.pos, out, 8, &out_n), GNSS_SV_OK);
    CHECK_EQ_INT(out_n, 0);
    CHECK_EQ_INT(gnss_nmea_emit_gsv(out, out_n, collect_cb, &col), 0);
    CHECK_EQ_INT(gnss_nmea_emit_gsa(out, out_n, collect_cb, &col), 0);
    CHECK_EQ_INT(col.n, 0);

    /* Element marker != 1 */
    Buf bm = { {0}, 0 };
    b_token(&bm, NULL, 0);
    b_i32(&bm, 1); /* count */
    b_i32(&bm, 0); /* present = 0 */
    b_i32(&bm, 40);
    for (int i = 0; i < 9; i++) b_i32(&bm, 0);
    CHECK_EQ_INT(gnss_sv_parse_payload(bm.data, bm.pos, out, 8, &out_n),
                 GNSS_SV_ERR_MARKER);
    CHECK_EQ_INT(out_n, 0);

    /* Undersized, unaligned or negative parcelable_size */
    int32_t bad_ps[] = { -40, 0, 4, 36, 39, 41, 43 };
    for (size_t i = 0; i < sizeof(bad_ps) / sizeof(bad_ps[0]); i++) {
        Buf bp = { {0}, 0 };
        b_token(&bp, NULL, 0);
        b_i32(&bp, 1);
        b_i32(&bp, 1); /* marker */
        b_i32(&bp, bad_ps[i]);
        for (int k = 0; k < 20; k++) b_i32(&bp, 0);
        CHECK_EQ_INT(gnss_sv_parse_payload(bp.data, bp.pos, out, 8, &out_n),
                     GNSS_SV_ERR_PSIZE);
        CHECK_EQ_INT(out_n, 0);
    }

    /* Huge element span beyond buffer */
    Buf bh = { {0}, 0 };
    b_token(&bh, NULL, 0);
    b_i32(&bh, 1); b_i32(&bh, 1); b_i32(&bh, 400);
    for (int k = 0; k < 10; k++) b_i32(&bh, 0);
    CHECK_EQ_INT(gnss_sv_parse_payload(bh.data, bh.pos, out, 8, &out_n),
                 GNSS_SV_ERR_TRUNCATED);

    /* 2nd element declared span runs past EOF */
    Buf b2 = { {0}, 0 };
    b_token(&b2, NULL, 0);
    b_i32(&b2, 2);
    b_sv_element(&b2, &one);
    b_i32(&b2, 1);
    b_i32(&b2, 120);
    b_i32(&b2, 5); b_i32(&b2, 1); b_f32(&b2, 20.0f);
    CHECK(gnss_sv_parse_payload(b2.data, b2.pos, out, 8, &out_n) != GNSS_SV_OK);
    CHECK_EQ_INT(out_n, 0);
}

static void test_gsv_formatting(void)
{
    Collector col = { { {0} }, 0 };
    char exp[192];

    CHECK_EQ_INT(gnss_nmea_emit_gsv(NULL, 0, collect_cb, &col), 0);
    CHECK_EQ_INT(col.n, 0);

    GnssSvInfo one[1] = { { 5, GNSS_CONST_GPS, 1575420000.0, 45.0f, 123.0f, 32.5f, 4 } };
    col.n = 0;
    CHECK_EQ_INT(gnss_nmea_emit_gsv(one, 1, collect_cb, &col), 1);
    make_expected("GPGSV,1,1,1,5,45,123,32.5", exp, sizeof(exp));
    CHECK_STREQ(col.lines[0], exp);
    check_sentence_valid(col.lines[0]);

    GnssSvInfo four[4] = {
        { 1, GNSS_CONST_GPS, 0.0, 10.0f, 20.0f, 40.0f, 4 },
        { 2, GNSS_CONST_GPS, 0.0, 20.0f, 40.0f, 41.5f, 4 },
        { 3, GNSS_CONST_GPS, 0.0, 30.0f, 60.0f, 0.0f, 0 }, /* cn0<=0 -> empty */
        { 4, GNSS_CONST_GPS, 0.0, 40.0f, 80.0f, 35.0f, 4 }
    };
    col.n = 0;
    CHECK_EQ_INT(gnss_nmea_emit_gsv(four, 4, collect_cb, &col), 1);
    make_expected("GPGSV,1,1,4,1,10,20,40.0,2,20,40,41.5,3,30,60,,4,40,80,35.0",
                  exp, sizeof(exp));
    CHECK_STREQ(col.lines[0], exp);
    check_sentence_valid(col.lines[0]);

    GnssSvInfo five[5];
    for (int i = 0; i < 5; i++)
        five[i] = (GnssSvInfo){ i + 1, GNSS_CONST_GPS, 0.0, 45.0f, 90.0f, 30.0f, 4 };
    col.n = 0;
    CHECK_EQ_INT(gnss_nmea_emit_gsv(five, 5, collect_cb, &col), 2);
    make_expected("GPGSV,2,1,5,1,45,90,30.0,2,45,90,30.0,3,45,90,30.0,4,45,90,30.0",
                  exp, sizeof(exp));
    CHECK_STREQ(col.lines[0], exp);
    make_expected("GPGSV,2,2,5,5,45,90,30.0", exp, sizeof(exp));
    CHECK_STREQ(col.lines[1], exp);
    check_sentence_valid(col.lines[0]);
    check_sentence_valid(col.lines[1]);

    GnssSvInfo multi[] = {
        { 33, GNSS_CONST_QZSS, 0.0, 50.0f, 120.0f, 0.0f, 4 },
        { 12, GNSS_CONST_GALILEO, 0.0, 25.0f, 80.0f, 33.26f, 4 },
        { 3, GNSS_CONST_GPS, 0.0, 10.0f, 45.0f, 31.0f, 4 },
        { 8, GNSS_CONST_GLONASS, 0.0, 15.0f, 55.0f, 28.0f, 4 },
        { 44, GNSS_CONST_BEIDOU, 0.0, 60.0f, 180.0f, 44.0f, 4 },
        { 5, GNSS_CONST_IRNSS, 0.0, 70.0f, 220.0f, 36.0f, 4 },
        { 1, GNSS_CONST_UNKNOWN, 0.0, 10.0f, 10.0f, 30.0f, 4 },
        { 130, GNSS_CONST_SBAS, 0.0, 10.0f, 10.0f, 30.0f, 4 },
        { 2, 99, 0.0, 10.0f, 10.0f, 30.0f, 4 },
        { 0, GNSS_CONST_GPS, 0.0, 10.0f, 10.0f, 30.0f, 4 }
    };
    col.n = 0;
    CHECK_EQ_INT(gnss_nmea_emit_gsv(multi, sizeof(multi) / sizeof(multi[0]),
                                    collect_cb, &col), 6);
    const char *want_bodies[6] = {
        "GPGSV,1,1,1,3,10,45,31.0",
        "GLGSV,1,1,1,8,15,55,28.0",
        "QZGSV,1,1,1,33,50,120,",
        "BDGSV,1,1,1,44,60,180,44.0",
        "GAGSV,1,1,1,12,25,80,33.3",
        "GIGSV,1,1,1,5,70,220,36.0"
    };
    for (int i = 0; i < 6; i++) {
        make_expected(want_bodies[i], exp, sizeof(exp));
        CHECK_STREQ(col.lines[i], exp);
        check_sentence_valid(col.lines[i]);
    }

    /* Dual-frequency duplicate (constellation, svid): dedup, keep max C/N0 */
    GnssSvInfo dual[2] = {
        { 7, GNSS_CONST_GPS, 0.0, 40.0f, 100.0f, 28.0f, 4 },
        { 7, GNSS_CONST_GPS, 0.0, 41.0f, 101.0f, 39.5f, 4 }
    };
    col.n = 0;
    CHECK_EQ_INT(gnss_nmea_emit_gsv(dual, 2, collect_cb, &col), 1);
    make_expected("GPGSV,1,1,1,7,41,101,39.5", exp, sizeof(exp));
    CHECK_STREQ(col.lines[0], exp);
}

static void test_gsa_formatting(void)
{
    Collector col = { { {0} }, 0 };
    char exp[192];

    /* Only USED_IN_FIX (value 4) included */
    GnssSvInfo flags_mix[3] = {
        { 1, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 3 }, /* ephem+almanac, unused */
        { 2, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 31.0f, 0 },
        { 3, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 32.0f, 5 }  /* used|ephem */
    };
    col.n = 0;
    CHECK_EQ_INT(gnss_nmea_emit_gsa(flags_mix, 3, collect_cb, &col), 1);
    check_gsa_layout(col.lines[0], "GPGSA", 1);
    make_expected("GPGSA,A,1,3,,,,,,,,,,,,99.99,99.99,99.99", exp, sizeof(exp));
    CHECK_STREQ(col.lines[0], exp);

    GnssSvInfo four[4] = {
        { 11, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 40.0f, 4 },
        { 12, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 39.0f, 4 },
        { 13, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 38.0f, 4 },
        { 14, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 37.0f, 4 }
    };
    struct { size_t n; int ft; const char *body; } cases[3] = {
        { 2, 1, "GPGSA,A,1,11,12,,,,,,,,,,,99.99,99.99,99.99" },
        { 3, 2, "GPGSA,A,2,11,12,13,,,,,,,,,,99.99,99.99,99.99" },
        { 4, 3, "GPGSA,A,3,11,12,13,14,,,,,,,,,99.99,99.99,99.99" }
    };
    for (int i = 0; i < 3; i++) {
        col.n = 0;
        CHECK_EQ_INT(gnss_nmea_emit_gsa(four, cases[i].n, collect_cb, &col), 1);
        check_gsa_layout(col.lines[0], "GPGSA", cases[i].ft);
        make_expected(cases[i].body, exp, sizeof(exp));
        CHECK_STREQ(col.lines[0], exp);
    }

    /* 0 used sats for a constellation -> no GSA for it */
    col.n = 0;
    GnssSvInfo unused1[1] = { { 1, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 1 } };
    CHECK_EQ_INT(gnss_nmea_emit_gsa(unused1, 1, collect_cb, &col), 0);

    /* >12 used sats: deterministic top-12 by highest C/N0 */
    GnssSvInfo many[15];
    for (int i = 0; i < 15; i++)
        many[i] = (GnssSvInfo){ 100 + i, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f,
                                20.0f + (float)i, 4 };
    col.n = 0;
    CHECK_EQ_INT(gnss_nmea_emit_gsa(many, 15, collect_cb, &col), 1);
    check_gsa_layout(col.lines[0], "GPGSA", 3);
    char first_got[192];
    memcpy(first_got, col.lines[0], sizeof(first_got));
    char copybuf[192], *fields[32];
    memcpy(copybuf, col.lines[0], sizeof(copybuf));
    CHECK_EQ_INT(split_fields(copybuf, fields, 32), 18);
    /* Highest 12 C/N0 are indices 14..3 -> svid 114..103 in C/N0-desc order */
    for (int i = 0; i < 12; i++) {
        char want_id[16];
        snprintf(want_id, sizeof(want_id), "%d", 114 - i);
        CHECK_STREQ(fields[3 + i], want_id);
    }
    Collector col2 = { { {0} }, 0 };
    gnss_nmea_emit_gsa(many, 15, collect_cb, &col2);
    CHECK_STREQ(col2.lines[0], first_got);

    /* Tie-break by svid ascending makes result independent of input order */
    GnssSvInfo ties_a[4] = {
        { 20, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 4 },
        { 10, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 4 },
        { 30, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 4 },
        { 15, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 4 }
    };
    GnssSvInfo ties_b[4] = { ties_a[2], ties_a[0], ties_a[3], ties_a[1] };
    Collector ca = { { {0} }, 0 }, cb = { { {0} }, 0 };
    gnss_nmea_emit_gsa(ties_a, 4, collect_cb, &ca);
    gnss_nmea_emit_gsa(ties_b, 4, collect_cb, &cb);
    CHECK_STREQ(ca.lines[0], cb.lines[0]);

    /* Per-constellation GSA talkers; QZSS has no synthesized GSA */
    GnssSvInfo multi[5] = {
        { 7, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 4 },
        { 8, GNSS_CONST_GLONASS, 0.0, 0.0f, 0.0f, 30.0f, 4 },
        { 9, GNSS_CONST_GALILEO, 0.0, 0.0f, 0.0f, 30.0f, 4 },
        { 21, GNSS_CONST_BEIDOU, 0.0, 0.0f, 0.0f, 30.0f, 4 },
        { 194, GNSS_CONST_QZSS, 0.0, 0.0f, 0.0f, 30.0f, 4 }
    };
    col.n = 0;
    CHECK_EQ_INT(gnss_nmea_emit_gsa(multi, 5, collect_cb, &col), 4);
    const char *want_t[4] = { "GPGSA", "GLGSA", "GAGSA", "BDGSA" };
    const char *want_sv[4] = { "7", "8", "9", "21" };
    for (int i = 0; i < 4; i++) {
        check_gsa_layout(col.lines[i], want_t[i], 1);
        char *f2[32];
        memcpy(copybuf, col.lines[i], sizeof(copybuf));
        split_fields(copybuf, f2, 32);
        CHECK_STREQ(f2[3], want_sv[i]);
    }

    /* gnss_sv_count_used dedups by (constellation, svid) and filters USED_IN_FIX */
    GnssSvInfo uc[5] = {
        { 5, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 4 },
        { 5, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 40.0f, 5 },
        { 5, GNSS_CONST_GALILEO, 0.0, 0.0f, 0.0f, 30.0f, 4 },
        { 6, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 1 },
        { 7, GNSS_CONST_GPS, 0.0, 0.0f, 0.0f, 30.0f, 12 }
    };
    CHECK_EQ_INT(gnss_sv_count_used(uc, 5), 3);
}

int main(void)
{
    test_token_padding_and_fields();
    test_forward_compat_trailing_bytes();
    test_malformed_rejected();
    test_gsv_formatting();
    test_gsa_formatting();
    printf("PASS test_gnss_nmea\n");
    return 0;
}
