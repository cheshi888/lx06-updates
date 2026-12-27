/*
 * clouddecode - small lossless-audio decoder for LX06 (Amlogic A113X).
 *
 * stdin : ALAC (.m4a/MP4, CAF), Monkey's Audio (.ape >= 3.93),
 *         DSD (DSF/DFF, decimated to PCM), FLAC, WAV/AIFF PCM.
 * stdout: WAV PCM s16le/s24le (or raw PCM with --raw), sample rate and
 *         channel count preserved (DSD is decimated, see stderr report).
 * stderr: one "clouddecode: format=... rate=... channels=... bits=..."
 *         report line plus warnings.
 *
 * Written from the public format descriptions (FLAC RFC 9639, Apple
 * ALAC magic-cookie description, DSF/DSDIFF chunk layouts and the
 * Monkey's Audio file-format description at fileformats.org).
 * No third-party decoder source is included.
 *
 * The whole input is read into memory first: MP4/APE containers need
 * random access (moov may follow mdat, APE frames are seek-table
 * addressed).  Decoded audio is streamed out frame by frame.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>
#include <errno.h>
#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static const uint8_t *g_in;
static size_t g_inlen;
static int g_force_bits;          /* 0 = preserve, 16 or 24 */
static int g_raw;
static int g_dsd_max_rate;        /* 0 = default cap 176400 */
static int g_out_bits;
static int g_channels;
static uint32_t g_rate;
static uint64_t g_frames_out;
static int g_header_written;
static char g_format[32];

static void die_oom(void) { fprintf(stderr, "clouddecode: out of memory\n"); exit(1); }
static void *xmalloc(size_t n) { void *p = malloc(n ? n : 1); if (!p) die_oom(); return p; }
static void *xcalloc(size_t n, size_t s) { void *p = calloc(n ? n : 1, s); if (!p) die_oom(); return p; }
static void *xrealloc(void *o, size_t n) { void *p = realloc(o, n ? n : 1); if (!p) die_oom(); return p; }

static uint16_t rd16le(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint32_t rd32le(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static uint64_t rd64le(const uint8_t *p) { return rd32le(p) | ((uint64_t)rd32le(p + 4) << 32); }
static uint16_t rd16be(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static uint32_t rd32be(const uint8_t *p) { return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]; }
static uint64_t rd64be(const uint8_t *p) { return ((uint64_t)rd32be(p) << 32) | rd32be(p + 4); }
static int32_t sext(uint32_t v, int bits) {
    if (bits >= 32) return (int32_t)v;
    if (v & (1u << (bits - 1))) return (int32_t)(v - (1u << bits));
    return (int32_t)v;
}
static int32_t wrap32(int64_t v) { return (int32_t)(uint32_t)v; }
static int64_t floor_shr(int64_t v, int s) {
    if (s <= 0) return v << (-s);
    if (v >= 0) return v >> s;
    return -(((-v) + ((1LL << s) - 1)) >> s);
}
static int32_t wrap_bits(int64_t v, int bits) {
    if (bits >= 32) return wrap32(v);
    uint32_t m = (1u << bits) - 1;
    return sext((uint32_t)v & m, bits);
}

/* ---------------- output ---------------- */
static void out_bytes(const void *buf, size_t n) {
    if (n && fwrite(buf, 1, n, stdout) != n) {
        fprintf(stderr, "clouddecode: write to stdout failed: %s\n", strerror(errno));
        exit(1);
    }
}
static void begin_stream(const char *fmt, uint32_t rate, int channels, int src_bits,
                         int64_t total_frames, const char *extra) {
    snprintf(g_format, sizeof(g_format), "%s", fmt);
    g_rate = rate; g_channels = channels;
    g_out_bits = g_force_bits ? g_force_bits : (src_bits <= 16 ? 16 : 24);
    fprintf(stderr, "clouddecode: format=%s rate=%u channels=%d src_bits=%d out_bits=%d frames=%lld%s%s\n",
            fmt, rate, channels, src_bits, g_out_bits, (long long)total_frames,
            extra ? " " : "", extra ? extra : "");
    if (!g_raw && !g_header_written) {
        uint8_t h[44]; memset(h, 0, sizeof(h));
        int bytes = g_out_bits / 8;
        uint64_t data = total_frames > 0 ? (uint64_t)total_frames * channels * bytes : 0;
        uint32_t data32 = (total_frames > 0 && data <= 0xfffff000ULL) ? (uint32_t)data : 0xffffffffu;
        memcpy(h, "RIFF", 4);
        uint32_t riff = data32 == 0xffffffffu ? 0xffffffffu : data32 + 36;
        h[4] = riff; h[5] = riff >> 8; h[6] = riff >> 16; h[7] = riff >> 24;
        memcpy(h + 8, "WAVEfmt ", 8);
        h[16] = 16; h[20] = 1;                       /* PCM */
        h[22] = channels; h[23] = channels >> 8;
        h[24] = rate; h[25] = rate >> 8; h[26] = rate >> 16; h[27] = rate >> 24;
        uint32_t br = rate * channels * bytes;
        h[28] = br; h[29] = br >> 8; h[30] = br >> 16; h[31] = br >> 24;
        h[32] = channels * bytes; h[33] = (channels * bytes) >> 8;
        h[34] = g_out_bits; h[35] = g_out_bits >> 8;
        memcpy(h + 36, "data", 4);
        h[40] = data32; h[41] = data32 >> 8; h[42] = data32 >> 16; h[43] = data32 >> 24;
        out_bytes(h, 44);
        g_header_written = 1;
    }
}
static int32_t convert_sample(int64_t v, int src_bits) {
    int shift = g_out_bits - src_bits;
    int64_t o;
    if (shift >= 0) o = v << shift;
    else o = floor_shr(v + (1LL << (-shift - 1)), -shift);   /* round to nearest */
    int64_t hi = (1LL << (g_out_bits - 1)) - 1, lo = -(1LL << (g_out_bits - 1));
    if (o > hi) o = hi; else if (o < lo) o = lo;
    return (int32_t)o;
}
#define EMIT_CHUNK 8192
static void emit_planar(int32_t *const *chan, size_t frames, int src_bits) {
    static uint8_t buf[EMIT_CHUNK * 8 * 3];
    int bytes = g_out_bits / 8;
    size_t done = 0;
    while (done < frames) {
        size_t n = frames - done;
        size_t maxn = sizeof(buf) / (g_channels * bytes);
        if (n > maxn) n = maxn;
        uint8_t *p = buf;
        for (size_t i = 0; i < n; i++)
            for (int c = 0; c < g_channels; c++) {
                int32_t o = convert_sample(chan[c][done + i], src_bits);
                *p++ = o; *p++ = o >> 8; if (bytes == 3) *p++ = o >> 16;
            }
        out_bytes(buf, p - buf);
        done += n;
    }
    g_frames_out += frames;
}
static void emit_interleaved(const int32_t *s, size_t frames, int src_bits) {
    static uint8_t buf[EMIT_CHUNK * 8 * 3];
    int bytes = g_out_bits / 8;
    size_t total = frames * g_channels, done = 0;
    while (done < total) {
        size_t n = total - done, maxn = sizeof(buf) / bytes;
        if (n > maxn) n = maxn;
        uint8_t *p = buf;
        for (size_t i = 0; i < n; i++) {
            int32_t o = convert_sample(s[done + i], src_bits);
            *p++ = o; *p++ = o >> 8; if (bytes == 3) *p++ = o >> 16;
        }
        out_bytes(buf, p - buf);
        done += n;
    }
    g_frames_out += frames;
}
static void emit_float_planar(float *const *chan, size_t frames) {
    /* float samples are full-scale +-1.0 */
    static uint8_t buf[EMIT_CHUNK * 8 * 3];
    int bytes = g_out_bits / 8;
    double scale = (double)(1 << (g_out_bits - 1));
    size_t done = 0;
    while (done < frames) {
        size_t n = frames - done, maxn = sizeof(buf) / (g_channels * bytes);
        if (n > maxn) n = maxn;
        uint8_t *p = buf;
        for (size_t i = 0; i < n; i++)
            for (int c = 0; c < g_channels; c++) {
                double v = chan[c][done + i] * scale;
                int64_t o = llrint(v);
                int64_t hi = (1LL << (g_out_bits - 1)) - 1, lo = -(1LL << (g_out_bits - 1));
                if (o > hi) o = hi; else if (o < lo) o = lo;
                *p++ = o; *p++ = o >> 8; if (bytes == 3) *p++ = o >> 16;
            }
        out_bytes(buf, p - buf);
        done += n;
    }
    g_frames_out += frames;
}

/* ---------------- MSB-first bit reader ---------------- */
typedef struct {
    const uint8_t *data; size_t len; size_t pos;
    uint64_t cache; int cachebits; int eof;
} BR;
static void br_init(BR *b, const uint8_t *d, size_t n) {
    b->data = d; b->len = n; b->pos = 0; b->cache = 0; b->cachebits = 0; b->eof = 0;
}
static void br_fill(BR *b) {
    while (b->cachebits <= 56 && b->pos < b->len) {
        b->cache = (b->cache << 8) | b->data[b->pos++];
        b->cachebits += 8;
    }
}
static uint32_t br_peek(BR *b, int n) {
    if (n <= 0) return 0;
    br_fill(b);
    if (b->cachebits >= n)
        return (uint32_t)(b->cache >> (b->cachebits - n)) & (n == 32 ? 0xffffffffu : ((1u << n) - 1));
    return (uint32_t)(b->cache << (n - b->cachebits)) & ((1u << n) - 1);
}
static uint32_t br_bits(BR *b, int n) {
    if (n <= 0) return 0;
    br_fill(b);
    if (b->cachebits < n) {
        b->eof = 1;
        uint32_t v = (uint32_t)(b->cache << (n - b->cachebits)) & (n == 32 ? 0xffffffffu : ((1u << n) - 1));
        b->cache = 0; b->cachebits = 0;
        return v;
    }
    uint32_t v = (uint32_t)(b->cache >> (b->cachebits - n)) & (n == 32 ? 0xffffffffu : ((1u << n) - 1));
    b->cachebits -= n;
    if (b->cachebits < 64) b->cache &= b->cachebits ? ((1ULL << b->cachebits) - 1) : 0;
    return v;
}
static int32_t br_sbits(BR *b, int n) { return sext(br_bits(b, n), n); }
/* count of zero bits before a one bit (the one is consumed) */
static uint32_t br_unary_zero(BR *b) {
    uint32_t count = 0;
    for (;;) {
        br_fill(b);
        if (b->cachebits == 0) { b->eof = 1; return count; }
        uint64_t x = b->cache << (64 - b->cachebits);
        if (x == 0) { count += b->cachebits; b->cache = 0; b->cachebits = 0; continue; }
        int lz = __builtin_clzll(x);
        count += lz;
        br_bits(b, lz + 1);
        return count;
    }
}
/* count of one bits before a zero bit; stops after maxones ones
 * (zero not consumed in that case).  Returns count, sets *hit_zero. */
static uint32_t br_unary_one(BR *b, uint32_t maxones, int *hit_zero) {
    uint32_t count = 0;
    *hit_zero = 0;
    while (count < maxones) {
        if (br_bits(b, 1)) count++;
        else { *hit_zero = 1; break; }
    }
    return count;
}
static void br_align(BR *b) {
    int rem = b->cachebits & 7;
    if (rem) br_bits(b, rem);
    /* cache now holds whole bytes already read from data; rewind them */
    b->pos -= b->cachebits / 8;
    b->cache = 0; b->cachebits = 0;
}

/* ================= WAV / AIFF ================= */
static int32_t alaw_decode(uint8_t a) {
    a ^= 0x55;
    int sign = a & 0x80, exp = (a >> 4) & 7, man = a & 15;
    int v = exp ? ((man << 4) + 0x108) << (exp - 1) : (man << 4) + 8;
    return sign ? v : -v;
}
static int32_t ulaw_decode(uint8_t u) {
    u = ~u;
    int sign = u & 0x80, exp = (u >> 4) & 7, man = u & 15;
    int v = (((man << 3) + 0x84) << exp) - 0x84;
    return sign ? -v : v;
}
static int decode_wav(const uint8_t *d, size_t len) {
    int rf64 = !memcmp(d, "RF64", 4);
    size_t pos = 12;
    int fmt = 0, channels = 0, bits = 0;
    uint32_t rate = 0;
    const uint8_t *data = NULL; uint64_t datalen = 0;
    uint64_t ds64_data = 0;
    while (pos + 8 <= len) {
        const uint8_t *ck = d + pos;
        uint32_t sz = rd32le(ck + 4);
        size_t avail = len - (pos + 8);
        if (!memcmp(ck, "fmt ", 4) && sz >= 16 && avail >= 16) {
            fmt = rd16le(ck + 8); channels = rd16le(ck + 10);
            rate = rd32le(ck + 12); bits = rd16le(ck + 22);
            if (fmt == 0xfffe && sz >= 40 && avail >= 40) fmt = rd16le(ck + 32);
        } else if (!memcmp(ck, "ds64", 4) && sz >= 28 && avail >= 28) {
            ds64_data = rd64le(ck + 16);
        } else if (!memcmp(ck, "data", 4)) {
            data = ck + 8;
            datalen = (rf64 && sz == 0xffffffffu && ds64_data) ? ds64_data : sz;
            if (datalen > avail) datalen = avail;
            if (fmt) break;
        }
        if (sz == 0xffffffffu) break;
        pos += 8 + sz + (sz & 1);
    }
    if (!fmt || !data || channels < 1 || channels > 8 || !rate) {
        fprintf(stderr, "clouddecode: bad WAV file\n"); return -1;
    }
    int bytes;
    if (fmt == 6 || fmt == 7) { bits = 16; bytes = 1; }
    else if (fmt == 1 || fmt == 3) {
        if (bits != 8 && bits != 16 && bits != 24 && bits != 32 && bits != 64) {
            fprintf(stderr, "clouddecode: unsupported WAV bit depth %d\n", bits); return -1;
        }
        bytes = bits / 8;
    } else {
        fprintf(stderr, "clouddecode: unsupported WAV format tag %d (only PCM/float/a-law/mu-law)\n", fmt);
        return -1;
    }
    size_t frames = (size_t)(datalen / (bytes * channels));
    begin_stream("wav", rate, channels, fmt == 3 ? 24 : bits, frames, NULL);
    int32_t *buf = xmalloc(EMIT_CHUNK * channels * sizeof(int32_t));
    size_t done = 0;
    while (done < frames) {
        size_t n = frames - done; if (n > EMIT_CHUNK) n = EMIT_CHUNK;
        for (size_t i = 0; i < n * channels; i++) {
            const uint8_t *p = data + (done * channels + i) * bytes;
            int32_t v;
            if (fmt == 6) v = alaw_decode(*p);
            else if (fmt == 7) v = ulaw_decode(*p);
            else if (fmt == 3) {
                double f;
                if (bits == 32) { uint32_t u = rd32le(p); float ff; memcpy(&ff, &u, 4); f = ff; }
                else { uint64_t u = rd64le(p); memcpy(&f, &u, 8); }
                double s = f * 8388608.0;
                v = s > 8388607.0 ? 8388607 : s < -8388608.0 ? -8388608 : (int32_t)llrint(s);
            } else if (bits == 8) v = ((int)*p - 128) << 8;
            else if (bits == 16) v = (int16_t)rd16le(p);
            else if (bits == 24) v = sext(p[0] | (p[1] << 8) | (p[2] << 16), 24);
            else if (bits == 32) v = (int32_t)rd32le(p);
            else v = (int32_t)(rd64le(p) >> 32);
            buf[i] = v;
        }
        emit_interleaved(buf, n, fmt == 3 ? 24 : (fmt == 6 || fmt == 7 || bits == 8) ? 16 : bits);
        done += n;
    }
    free(buf);
    return 0;
}
static double aiff_rate(const uint8_t *p) {   /* 80-bit extended */
    int exp = ((p[0] & 0x7f) << 8) | p[1];
    uint64_t man = rd64be(p + 2);
    if (!exp && !man) return 0;
    return ldexp((double)man, exp - 16383 - 63);
}
static int decode_aiff(const uint8_t *d, size_t len) {
    int aifc = !memcmp(d + 8, "AIFC", 4);
    size_t pos = 12;
    int channels = 0, bits = 0; uint32_t rate = 0, nframes = 0;
    char comp[5] = "NONE";
    const uint8_t *data = NULL; size_t datalen = 0; uint32_t offset = 0;
    while (pos + 8 <= len) {
        const uint8_t *ck = d + pos;
        uint32_t sz = rd32be(ck + 4);
        size_t avail = len - (pos + 8);
        if (!memcmp(ck, "COMM", 4) && avail >= 18) {
            channels = rd16be(ck + 8); nframes = rd32be(ck + 10);
            bits = rd16be(ck + 14); rate = (uint32_t)(aiff_rate(ck + 16) + 0.5);
            if (aifc && avail >= 22) { memcpy(comp, ck + 26, 4); comp[4] = 0; }
        } else if (!memcmp(ck, "SSND", 4) && avail >= 8) {
            offset = rd32be(ck + 8);
            data = ck + 16 + offset;
            datalen = sz > 8 + offset ? sz - 8 - offset : 0;
            if (data > d + len) { data = NULL; datalen = 0; }
            else if (datalen > (size_t)(d + len - data)) datalen = d + len - data;
        }
        pos += 8 + sz + (sz & 1);
    }
    int little = !strcmp(comp, "sowt");
    if (!data || channels < 1 || channels > 8 || !rate ||
        (strcmp(comp, "NONE") && strcmp(comp, "twos") && !little) ||
        (bits != 8 && bits != 16 && bits != 24 && bits != 32)) {
        fprintf(stderr, "clouddecode: unsupported AIFF (compression %s, %d bits)\n", comp, bits);
        return -1;
    }
    int bytes = bits / 8;
    size_t frames = datalen / (bytes * channels);
    if (nframes && nframes < frames) frames = nframes;
    begin_stream("aiff", rate, channels, bits == 8 ? 16 : bits, frames, NULL);
    int32_t *buf = xmalloc(EMIT_CHUNK * channels * sizeof(int32_t));
    size_t done = 0;
    while (done < frames) {
        size_t n = frames - done; if (n > EMIT_CHUNK) n = EMIT_CHUNK;
        for (size_t i = 0; i < n * channels; i++) {
            const uint8_t *p = data + (done * channels + i) * bytes;
            int32_t v;
            if (bits == 8) v = (int8_t)*p << 8;
            else if (little) v = bits == 16 ? (int16_t)rd16le(p)
                                : bits == 24 ? sext(p[0] | (p[1] << 8) | (p[2] << 16), 24)
                                : (int32_t)rd32le(p);
            else v = bits == 16 ? (int16_t)rd16be(p)
                   : bits == 24 ? sext((p[0] << 16) | (p[1] << 8) | p[2], 24)
                   : (int32_t)rd32be(p);
            buf[i] = v;
        }
        emit_interleaved(buf, n, bits == 8 ? 16 : bits);
        done += n;
    }
    free(buf);
    return 0;
}

/* ================= FLAC (RFC 9639) ================= */
static int flac_residual(BR *br, int32_t *out, int blocksize, int pred_order) {
    int method = br_bits(br, 2);
    if (method > 1) return -1;
    int porder = br_bits(br, 4);
    int partitions = 1 << porder;
    if (blocksize % partitions) return -1;
    int idx = 0;
    for (int part = 0; part < partitions; part++) {
        int count = blocksize / partitions - (part == 0 ? pred_order : 0);
        if (count < 0) return -1;
        int param = br_bits(br, method ? 5 : 4);
        int escape = method ? 31 : 15;
        if (param == escape) {
            int rawbits = br_bits(br, 5);
            for (int i = 0; i < count; i++)
                out[idx++] = rawbits ? br_sbits(br, rawbits) : 0;
        } else {
            for (int i = 0; i < count; i++) {
                uint32_t q = br_unary_zero(br);
                if (q > (1u << 24)) return -1;
                uint32_t v = (q << param) | (param ? br_bits(br, param) : 0);
                out[idx++] = (int32_t)((v >> 1) ^ (uint32_t)(-(int32_t)(v & 1)));
            }
        }
        if (br->eof) return -1;
    }
    return 0;
}
static int flac_subframe(BR *br, int32_t *out, int blocksize, int bps) {
    if (br_bits(br, 1)) return -1;                    /* padding bit */
    int type = br_bits(br, 6);
    int wasted = 0;
    if (br_bits(br, 1)) wasted = 1 + br_unary_zero(br);
    int eff = bps - wasted;
    if (eff < 1 || eff > 32) return -1;
    if (type == 0) {                                  /* constant */
        int32_t v = br_sbits(br, eff);
        for (int i = 0; i < blocksize; i++) out[i] = v;
    } else if (type == 1) {                           /* verbatim */
        for (int i = 0; i < blocksize; i++) out[i] = br_sbits(br, eff);
    } else if (type >= 8 && type <= 15) {             /* fixed predictor */
        int order = type - 8;
        if (order > 4 || order > blocksize) return -1;
        for (int i = 0; i < order; i++) out[i] = br_sbits(br, eff);
        if (flac_residual(br, out + order, blocksize, order)) return -1;
        for (int i = order; i < blocksize; i++) {
            int64_t pred = 0;
            switch (order) {
            case 0: pred = 0; break;
            case 1: pred = out[i-1]; break;
            case 2: pred = 2LL*out[i-1] - out[i-2]; break;
            case 3: pred = 3LL*out[i-1] - 3LL*out[i-2] + out[i-3]; break;
            case 4: pred = 4LL*out[i-1] - 6LL*out[i-2] + 4LL*out[i-3] - out[i-4]; break;
            }
            out[i] = wrap32(out[i] + pred);
        }
    } else if (type >= 32) {                          /* LPC */
        int order = type - 31;
        if (order > blocksize) return -1;
        for (int i = 0; i < order; i++) out[i] = br_sbits(br, eff);
        int precision = br_bits(br, 4) + 1;
        if (precision == 16) return -1;
        int shift = br_sbits(br, 5);
        int32_t coef[32];
        for (int i = 0; i < order; i++) coef[i] = br_sbits(br, precision);
        if (flac_residual(br, out + order, blocksize, order)) return -1;
        for (int i = order; i < blocksize; i++) {
            int64_t sum = 0;
            for (int k = 0; k < order; k++) sum += (int64_t)coef[k] * out[i-1-k];
            int64_t pred = shift > 0 ? floor_shr(sum, shift)
                         : shift < 0 ? sum << (-shift) : sum;
            out[i] = wrap32(out[i] + pred);
        }
    } else return -1;
    if (br->eof) return -1;
    if (wasted) for (int i = 0; i < blocksize; i++) out[i] = wrap32((int64_t)out[i] << wasted);
    return 0;
}
static int decode_flac(const uint8_t *d, size_t len) {
    size_t pos = 4;
    uint32_t si_rate = 0; int si_ch = 0, si_bps = 0;
    uint64_t total = 0;
    int last = 0;
    while (!last) {
        if (pos + 4 > len) { fprintf(stderr, "clouddecode: truncated FLAC metadata\n"); return -1; }
        last = d[pos] & 0x80;
        int type = d[pos] & 0x7f;
        uint32_t sz = (d[pos+1] << 16) | (d[pos+2] << 8) | d[pos+3];
        if (pos + 4 + sz > len) { fprintf(stderr, "clouddecode: truncated FLAC metadata\n"); return -1; }
        if (type == 0 && sz >= 34) {
            const uint8_t *s = d + pos + 4;
            si_rate = (s[10] << 12) | (s[11] << 4) | (s[12] >> 4);
            si_ch = ((s[12] >> 1) & 7) + 1;
            si_bps = (((s[12] & 1) << 4) | (s[13] >> 4)) + 1;
            total = ((uint64_t)(s[13] & 0x0f) << 32) | rd32be(s + 14);
        }
        pos += 4 + sz;
    }
    if (!si_rate || !si_ch) { fprintf(stderr, "clouddecode: FLAC without STREAMINFO\n"); return -1; }
    begin_stream("flac", si_rate, si_ch, si_bps, total ? (int64_t)total : -1, NULL);
    int32_t *chanbuf[8] = {0};
    size_t cap = 0;
    int rc = 0;
    uint64_t decoded = 0;
    while (pos < len) {
        if (total && decoded >= total) break;
        /* frame header */
        BR br; br_init(&br, d + pos, len - pos);
        if (br_bits(&br, 14) != 0x3ffe) {
            /* tolerate trailing tag junk after at least one frame */
            if (decoded) { fprintf(stderr, "clouddecode: ignoring %zu trailing bytes after FLAC frames\n", len - pos); break; }
            fprintf(stderr, "clouddecode: FLAC frame sync not found\n"); rc = -1; break;
        }
        br_bits(&br, 1);                              /* reserved */
        br_bits(&br, 1);                              /* blocking strategy */
        int bscode = br_bits(&br, 4), ratecode = br_bits(&br, 4);
        int chassign = br_bits(&br, 4), bpscode = br_bits(&br, 3);
        br_bits(&br, 1);
        /* UTF-8 coded frame/sample number */
        uint32_t first = br_bits(&br, 8);
        int extra = 0;
        if ((first & 0x80) == 0) extra = 0;
        else if ((first & 0xe0) == 0xc0) extra = 1;
        else if ((first & 0xf0) == 0xe0) extra = 2;
        else if ((first & 0xf8) == 0xf0) extra = 3;
        else if ((first & 0xfc) == 0xf8) extra = 4;
        else if ((first & 0xfe) == 0xfc) extra = 5;
        else if (first == 0xfe) extra = 6;
        else { fprintf(stderr, "clouddecode: bad FLAC coded number\n"); rc = -1; break; }
        for (int i = 0; i < extra; i++) br_bits(&br, 8);
        int blocksize;
        if (bscode == 0) blocksize = 0;               /* reserved; use streaminfo max below */
        else if (bscode == 1) blocksize = 192;
        else if (bscode <= 5) blocksize = 576 << (bscode - 2);
        else if (bscode == 6) blocksize = br_bits(&br, 8) + 1;
        else if (bscode == 7) blocksize = br_bits(&br, 16) + 1;
        else blocksize = 256 << (bscode - 8);
        if (ratecode == 12) br_bits(&br, 8);
        else if (ratecode == 13 || ratecode == 14) br_bits(&br, 16);
        br_bits(&br, 8);                              /* header CRC-8 */
        if (!blocksize || blocksize > (1 << 20)) {
            fprintf(stderr, "clouddecode: bad FLAC block size %d\n", blocksize); rc = -1; break;
        }
        int channels, mode = 0;                       /* 0 indep, 8 L/S, 9 R/S, 10 M/S */
        if (chassign < 8) channels = chassign + 1;
        else if (chassign <= 10) { channels = 2; mode = chassign; }
        else { fprintf(stderr, "clouddecode: bad FLAC channel assignment\n"); rc = -1; break; }
        static const int bps_table[] = {0,8,12,0,16,20,24,32};
        int bps = bps_table[bpscode] ? bps_table[bpscode] : si_bps;
        if (channels != si_ch) {
            fprintf(stderr, "clouddecode: FLAC channel count changes mid-stream\n"); rc = -1; break;
        }
        if ((size_t)blocksize > cap) {
            cap = blocksize;
            for (int c = 0; c < 8; c++) chanbuf[c] = xrealloc(chanbuf[c], cap * sizeof(int32_t));
        }
        int bad = 0;
        for (int c = 0; c < channels && !bad; c++) {
            int cbps = bps + ((mode && c == 1 && mode != 9) || (mode == 9 && c == 0) ? 1 : 0);
            /* side channel carries one extra bit: L/S and M/S -> ch1, R/S -> ch0 */
            if (flac_subframe(&br, chanbuf[c], blocksize, cbps)) bad = 1;
        }
        if (bad || br.eof) {
            fprintf(stderr, "clouddecode: FLAC frame decode error at frame %llu (truncated?)\n",
                    (unsigned long long)decoded);
            if (!decoded) rc = -1;
            break;
        }
        br_align(&br);
        pos += br.pos + 2;                            /* frame CRC-16 */
        if (mode == 8) {                              /* left / side */
            for (int i = 0; i < blocksize; i++) chanbuf[1][i] = wrap32((int64_t)chanbuf[0][i] - chanbuf[1][i]);
        } else if (mode == 9) {                       /* side / right */
            for (int i = 0; i < blocksize; i++) chanbuf[0][i] = wrap32((int64_t)chanbuf[0][i] + chanbuf[1][i]);
        } else if (mode == 10) {                      /* mid / side */
            for (int i = 0; i < blocksize; i++) {
                int64_t mid = ((int64_t)chanbuf[0][i] << 1) | (chanbuf[1][i] & 1);
                int64_t side = chanbuf[1][i];
                chanbuf[0][i] = wrap32((mid + side) >> 1);
                chanbuf[1][i] = wrap32((mid - side) >> 1);
            }
        }
        size_t emit = blocksize;
        if (total && decoded + emit > total) emit = (size_t)(total - decoded);
        emit_planar(chanbuf, emit, bps);
        decoded += blocksize;
    }
    for (int c = 0; c < 8; c++) free(chanbuf[c]);
    return rc;
}

/* ================= ALAC ================= */
typedef struct {
    uint32_t frame_length;
    int bit_depth, pb, mb, kb, channels;
    uint32_t sample_rate;
} AlacConfig;
/* Adaptive Golomb residual decoding for one channel.
 * out[] receives num_samples residuals.  Returns 0 or -1. */
static int alac_entropy(BR *br, const AlacConfig *cfg, int pb_factor,
                        int pred_bits, int32_t *out, int num_samples) {
    uint32_t mb = cfg->mb;
    int rate = (cfg->pb * pb_factor) / 4;
    int zmode = 0;
    int i = 0;
    while (i < num_samples) {
        uint32_t m0 = mb >> 9;
        int k = 0;
        while ((1u << (k + 1)) <= m0 + 3) k++;        /* floor(log2(m0+3)) */
        if (k > cfg->kb) k = cfg->kb;
        if (k < 1) k = 1;
        uint32_t m = (1u << k) - 1;
        int hit_zero;
        uint32_t prefix = br_unary_one(br, 9, &hit_zero);
        uint32_t n;
        if (prefix >= 9) {
            n = br_bits(br, pred_bits);               /* escape: raw field */
        } else if (k == 1) {
            n = prefix;
        } else {
            uint32_t v = br_peek(br, k);
            if (v < 2) { br_bits(br, k - 1); n = prefix * m; }
            else { br_bits(br, k); n = prefix * m + v - 1; }
        }
        if (br->eof) return -1;
        uint32_t ntot = n + zmode;
        out[i++] = (ntot & 1) ? -(int32_t)((ntot + 1) / 2) : (int32_t)(ntot / 2);
        if (n > 0xffff) mb = 0xffff;
        else mb = (uint32_t)rate * ntot + mb - (((uint32_t)rate * mb) >> 9);
        zmode = 0;
        if (mb * 4 < 512 && i < num_samples) {
            /* zero run */
            zmode = 1;
            int lead = mb ? __builtin_clz(mb) : 32;
            int zk = lead - 24 + (int)((mb + 16) >> 6);
            if (zk < 1) zk = 1;
            uint32_t zm = (zk >= 32 ? 0xffffffffu : ((1u << zk) - 1)) & ((1u << cfg->kb) - 1);
            uint32_t zp = br_unary_one(br, 9, &hit_zero);
            uint32_t run;
            if (zp >= 9) run = br_bits(br, 16);
            else {
                uint32_t v = br_peek(br, zk);
                if (v < 2) { br_bits(br, zk - 1); run = zp * zm; }
                else { br_bits(br, zk); run = zp * zm + v - 1; }
            }
            if (br->eof || run > (uint32_t)(num_samples - i)) return -1;
            for (uint32_t j = 0; j < run; j++) out[i++] = 0;
            mb = 0;
            if (run >= 65535) zmode = 0;
        }
    }
    return 0;
}
/* Adaptive predictor, in place over residuals. */
static void alac_predict(int32_t *buf, int num_samples, int mode, int den_shift,
                         int num_coef, int16_t *coef, int pred_bits) {
    if (num_samples <= 0) return;
    if (mode != 0) {                                  /* extra first-order pass */
        for (int j = 1; j < num_samples; j++)
            buf[j] = wrap_bits((int64_t)buf[j-1] + buf[j], pred_bits);
    }
    if (num_coef == 0) return;
    if (num_coef == 31) {                             /* plain integrator */
        for (int j = 1; j < num_samples; j++)
            buf[j] = wrap_bits((int64_t)buf[j-1] + buf[j], pred_bits);
        return;
    }
    int warm = num_coef < num_samples - 1 ? num_coef : num_samples - 1;
    for (int j = 1; j <= warm; j++)
        buf[j] = wrap_bits((int64_t)buf[j-1] + buf[j], pred_bits);
    int64_t half = den_shift > 0 ? (1LL << (den_shift - 1)) : 0;
    for (int j = num_coef + 1; j < num_samples; j++) {
        int32_t top = buf[j - num_coef - 1];
        int64_t sum = 0;
        for (int k = 0; k < num_coef; k++)
            sum += (int64_t)coef[k] * (buf[j-1-k] - top);
        int64_t pred = top + floor_shr(sum + half, den_shift);
        int32_t r = buf[j];
        buf[j] = wrap_bits(r + pred, pred_bits);
        if (r != 0) {
            int64_t budget = r;
            for (int k = num_coef - 1; k >= 0; k--) {
                int64_t dk = (int64_t)top - buf[j-1-k];
                int sk = (dk > 0) - (dk < 0);
                coef[k] = (int16_t)(coef[k] + (r > 0 ? -sk : sk));
                /* reference arithmetic: delta is floor(|dk|/2^den) for a
                 * positive residual but ceil() for a negative one, an
                 * asymmetry of shifting a negative number */
                int64_t adk = dk < 0 ? -dk : dk;
                int64_t delta = (int64_t)(num_coef - k) *
                    (r > 0 ? (adk >> den_shift)
                           : ((adk + (1LL << den_shift) - 1) >> den_shift));
                if (r > 0) { budget -= delta; if (budget <= 0) break; }
                else       { budget += delta; if (budget >= 0) break; }
            }
        }
    }
}
/* Decode one ALAC packet into planar chan[] buffers (frame_length each).
 * Returns samples per channel, or -1. */
static int alac_packet(const AlacConfig *cfg, const uint8_t *pkt, size_t pktlen,
                       int32_t **chan, uint32_t *lowbits) {
    BR br; br_init(&br, pkt, pktlen);
    int done_ch = 0;
    int num_samples = cfg->frame_length;
    while (done_ch < cfg->channels) {
        int type = br_bits(&br, 3);
        if (type == 7) break;                         /* END */
        if (type == 4) {                              /* DSE */
            br_bits(&br, 4);
            int align = br_bits(&br, 1);
            int count = br_bits(&br, 8);
            if (count == 255) count += br_bits(&br, 8);
            if (align) br_align(&br);
            for (int i = 0; i < count; i++) br_bits(&br, 8);
            continue;
        }
        if (type == 6) {                              /* FIL */
            int count = br_bits(&br, 4);
            if (count == 15) count = 15 + br_bits(&br, 8) - 1;
            for (int i = 0; i < count; i++) br_bits(&br, 8);
            continue;
        }
        if (type != 0 && type != 1 && type != 3) return -1;   /* CCE/PCE */
        int pair = (type == 1);
        int nch = pair ? 2 : 1;
        if (done_ch + nch > cfg->channels) return -1;
        br_bits(&br, 4);                              /* instance tag */
        br_bits(&br, 12);                             /* unused */
        int partial = br_bits(&br, 1);
        int bytes_shifted = br_bits(&br, 2);
        int escape = br_bits(&br, 1);
        if (bytes_shifted == 3) return -1;
        if (partial) {
            num_samples = (br_bits(&br, 16) << 16) | br_bits(&br, 16);
            if (num_samples < 0 || num_samples > (int)cfg->frame_length) return -1;
        }
        int pred_bits = cfg->bit_depth - bytes_shifted * 8 + (pair ? 1 : 0);
        if (pred_bits < 1 || pred_bits > 32) return -1;
        if (escape) {
            int width = pair ? cfg->bit_depth : cfg->bit_depth - bytes_shifted * 8;
            for (int i = 0; i < num_samples; i++)
                for (int c = 0; c < nch; c++)
                    chan[done_ch + c][i] = br_sbits(&br, width);
            if (br.eof) return -1;
        } else {
            int mix_bits = br_bits(&br, 8);
            int mix_res = (int8_t)br_bits(&br, 8);
            struct { int mode, den_shift, pb_factor, num; int16_t coef[31]; } pc[2];
            for (int c = 0; c < nch; c++) {
                pc[c].mode = br_bits(&br, 4);
                pc[c].den_shift = br_bits(&br, 4);
                pc[c].pb_factor = br_bits(&br, 3);
                pc[c].num = br_bits(&br, 5);
                for (int k = 0; k < pc[c].num; k++)
                    pc[c].coef[k] = (int16_t)br_bits(&br, 16);
            }
            if (bytes_shifted) {
                int lb = bytes_shifted * 8;
                for (int i = 0; i < num_samples; i++)
                    for (int c = 0; c < nch; c++)
                        lowbits[(done_ch + c) * cfg->frame_length + i] = br_bits(&br, lb);
            }
            for (int c = 0; c < nch; c++) {
                if (alac_entropy(&br, cfg, pc[c].pb_factor, pred_bits,
                                 chan[done_ch + c], num_samples)) return -1;
                alac_predict(chan[done_ch + c], num_samples, pc[c].mode,
                             pc[c].den_shift, pc[c].num, pc[c].coef, pred_bits);
            }
            if (pair && mix_res != 0) {
                for (int i = 0; i < num_samples; i++) {
                    int64_t u = chan[done_ch][i], v = chan[done_ch+1][i];
                    int64_t l = u + v - floor_shr((int64_t)mix_res * v, mix_bits);
                    chan[done_ch][i] = wrap_bits(l, cfg->bit_depth - bytes_shifted * 8);
                    chan[done_ch+1][i] = wrap_bits(l - v, cfg->bit_depth - bytes_shifted * 8);
                }
            }
            if (bytes_shifted) {
                int lb = bytes_shifted * 8;
                for (int c = 0; c < nch; c++)
                    for (int i = 0; i < num_samples; i++) {
                        int32_t *s = &chan[done_ch + c][i];
                        *s = wrap32(((int64_t)*s << lb) |
                                    lowbits[(done_ch + c) * cfg->frame_length + i]);
                    }
            }
        }
        done_ch += nch;
    }
    if (done_ch < cfg->channels) return -1;
    return num_samples;
}
static int alac_parse_cookie(const uint8_t *p, size_t n, AlacConfig *cfg) {
    if (n < 24) return -1;
    cfg->frame_length = rd32be(p);
    if (p[4] != 0) return -1;                         /* compatibleVersion */
    cfg->bit_depth = p[5]; cfg->pb = p[6]; cfg->mb = p[7]; cfg->kb = p[8];
    cfg->channels = p[9];
    cfg->sample_rate = rd32be(p + 20);
    if (!cfg->frame_length || cfg->frame_length > (1u << 20)) return -1;
    if (cfg->bit_depth != 16 && cfg->bit_depth != 20 &&
        cfg->bit_depth != 24 && cfg->bit_depth != 32) return -1;
    if (cfg->channels < 1 || cfg->channels > 8 || !cfg->sample_rate) return -1;
    if (!cfg->pb) cfg->pb = 40;
    if (!cfg->kb) cfg->kb = 14;
    return 0;
}
static int alac_run(const AlacConfig *cfg, const uint8_t **pkts, const size_t *pktlens,
                    size_t npkts, int64_t total_frames) {
    begin_stream("alac", cfg->sample_rate, cfg->channels, cfg->bit_depth,
                 total_frames, NULL);
    int32_t *chan[8];
    for (int c = 0; c < 8; c++) chan[c] = xmalloc(cfg->frame_length * sizeof(int32_t));
    uint32_t *lowbits = xmalloc((size_t)cfg->channels * cfg->frame_length * sizeof(uint32_t));
    int rc = 0;
    for (size_t i = 0; i < npkts; i++) {
        int n = alac_packet(cfg, pkts[i], pktlens[i], chan, lowbits);
        if (n < 0) {
            fprintf(stderr, "clouddecode: ALAC packet %zu decode error\n", i);
            if (!g_frames_out) rc = -1;
            break;
        }
        emit_planar(chan, n, cfg->bit_depth);
    }
    for (int c = 0; c < 8; c++) free(chan[c]);
    free(lowbits);
    return rc;
}

/* ---- MP4 box walking (for ALAC in .m4a) ---- */
typedef struct {
    AlacConfig cfg; int have_cfg;
    uint32_t *sample_sizes; size_t nsamples;
    uint64_t *chunk_offsets; size_t nchunks;
    struct { uint32_t first_chunk, per_chunk; } *stsc; size_t nstsc;
    int64_t duration_samples;
} Mp4Track;
static void mp4_walk(const uint8_t *d, size_t len, Mp4Track *tr, int depth);
static void mp4_parse_stsd(const uint8_t *d, size_t len, Mp4Track *tr) {
    if (len < 8) return;
    uint32_t count = rd32be(d + 4);
    size_t pos = 8;
    for (uint32_t e = 0; e < count && pos + 8 <= len; e++) {
        uint32_t esz = rd32be(d + pos);
        if (esz < 8 || pos + esz > len) break;
        if (!memcmp(d + pos + 4, "alac", 4) && esz >= 36) {
            /* child boxes after the 36-byte audio sample entry */
            size_t cpos = pos + 36, cend = pos + esz;
            while (cpos + 8 <= cend) {
                uint32_t csz = rd32be(d + cpos);
                if (csz < 8 || cpos + csz > cend) break;
                if (!memcmp(d + cpos + 4, "alac", 4)) {
                    /* payload: version/flags then cookie (some writers
                     * omit version/flags; try both) */
                    if (!alac_parse_cookie(d + cpos + 12, csz - 12, &tr->cfg) ||
                        !alac_parse_cookie(d + cpos + 8, csz - 8, &tr->cfg))
                        tr->have_cfg = 1;
                } else if (!memcmp(d + cpos + 4, "frma", 4)) {
                    /* QuickTime wrapper: frma, then alac box, then terminator */
                    size_t q = cpos + csz;
                    if (q + 8 <= cend && !memcmp(d + q + 4, "alac", 4)) {
                        uint32_t qsz = rd32be(d + q);
                        if (qsz >= 20 && q + qsz <= cend &&
                            !alac_parse_cookie(d + q + 12, qsz - 12, &tr->cfg))
                            tr->have_cfg = 1;
                    }
                }
                cpos += csz;
            }
        }
        pos += esz;
    }
}
static void mp4_walk(const uint8_t *d, size_t len, Mp4Track *tr, int depth) {
    if (depth > 8) return;
    size_t pos = 0;
    while (pos + 8 <= len) {
        uint64_t sz = rd32be(d + pos);
        const uint8_t *type = d + pos + 4;
        size_t hdr = 8;
        if (sz == 1) { if (pos + 16 > len) break; sz = rd64be(d + pos + 8); hdr = 16; }
        else if (sz == 0) sz = len - pos;
        if (sz < hdr || pos + sz > len) break;
        const uint8_t *body = d + pos + hdr;
        size_t blen = (size_t)sz - hdr;
        if (!memcmp(type, "moov", 4) || !memcmp(type, "trak", 4) ||
            !memcmp(type, "mdia", 4) || !memcmp(type, "minf", 4) ||
            !memcmp(type, "stbl", 4) || !memcmp(type, "edts", 4)) {
            mp4_walk(body, blen, tr, depth + 1);
        } else if (!memcmp(type, "stsd", 4)) {
            mp4_parse_stsd(body, blen, tr);
        } else if (!memcmp(type, "stsz", 4) && blen >= 12) {
            uint32_t fixed = rd32be(body + 4);
            uint32_t count = rd32be(body + 8);
            if (count <= (1u << 24) && (fixed || blen >= 12 + (size_t)count * 4)) {
                tr->nsamples = count;
                tr->sample_sizes = xmalloc(count * sizeof(uint32_t));
                for (uint32_t i = 0; i < count; i++)
                    tr->sample_sizes[i] = fixed ? fixed : rd32be(body + 12 + i * 4);
            }
        } else if (!memcmp(type, "stco", 4) && blen >= 8) {
            uint32_t count = rd32be(body + 4);
            if (count <= (1u << 24) && blen >= 8 + (size_t)count * 4) {
                tr->nchunks = count;
                tr->chunk_offsets = xmalloc(count * sizeof(uint64_t));
                for (uint32_t i = 0; i < count; i++)
                    tr->chunk_offsets[i] = rd32be(body + 8 + i * 4);
            }
        } else if (!memcmp(type, "co64", 4) && blen >= 8) {
            uint32_t count = rd32be(body + 4);
            if (count <= (1u << 24) && blen >= 8 + (size_t)count * 8) {
                tr->nchunks = count;
                tr->chunk_offsets = xmalloc(count * sizeof(uint64_t));
                for (uint32_t i = 0; i < count; i++)
                    tr->chunk_offsets[i] = rd64be(body + 8 + i * 8);
            }
        } else if (!memcmp(type, "stsc", 4) && blen >= 8) {
            uint32_t count = rd32be(body + 4);
            if (count <= (1u << 20) && blen >= 8 + (size_t)count * 12) {
                tr->nstsc = count;
                tr->stsc = xmalloc(count * sizeof(*tr->stsc));
                for (uint32_t i = 0; i < count; i++) {
                    tr->stsc[i].first_chunk = rd32be(body + 8 + i * 12);
                    tr->stsc[i].per_chunk = rd32be(body + 12 + i * 12);
                }
            }
        } else if (!memcmp(type, "stts", 4) && blen >= 8) {
            uint32_t count = rd32be(body + 4);
            int64_t total = 0;
            for (uint32_t i = 0; i < count && blen >= 8 + (size_t)(i + 1) * 8; i++)
                total += (int64_t)rd32be(body + 8 + i * 8) * rd32be(body + 12 + i * 8);
            tr->duration_samples = total;
        }
        pos += (size_t)sz;
    }
}
static int decode_mp4(const uint8_t *d, size_t len) {
    Mp4Track tr; memset(&tr, 0, sizeof(tr));
    mp4_walk(d, len, &tr, 0);
    if (!tr.have_cfg) {
        fprintf(stderr, "clouddecode: no ALAC track in MP4 (AAC .m4a is not supported)\n");
        return -1;
    }
    if (!tr.nsamples || !tr.nchunks || !tr.nstsc) {
        fprintf(stderr, "clouddecode: MP4 sample table incomplete\n");
        return -1;
    }
    const uint8_t **pkts = xmalloc(tr.nsamples * sizeof(void *));
    size_t *pktlens = xmalloc(tr.nsamples * sizeof(size_t));
    size_t sample = 0;
    for (size_t chunk = 1; chunk <= tr.nchunks && sample < tr.nsamples; chunk++) {
        uint32_t per = 0;
        for (size_t i = 0; i < tr.nstsc; i++)
            if (tr.stsc[i].first_chunk <= chunk) per = tr.stsc[i].per_chunk;
        uint64_t off = tr.chunk_offsets[chunk - 1];
        for (uint32_t s = 0; s < per && sample < tr.nsamples; s++) {
            if (off + tr.sample_sizes[sample] > len) {
                fprintf(stderr, "clouddecode: MP4 sample %zu out of file bounds\n", sample);
                return -1;
            }
            pkts[sample] = d + off;
            pktlens[sample] = tr.sample_sizes[sample];
            off += tr.sample_sizes[sample];
            sample++;
        }
    }
    int64_t total = tr.duration_samples > 0 ? tr.duration_samples : -1;
    int rc = alac_run(&tr.cfg, pkts, pktlens, sample, total);
    free(pkts); free(pktlens);
    free(tr.sample_sizes); free(tr.chunk_offsets); free(tr.stsc);
    return rc;
}
/* ---- CAF with ALAC ---- */
static int decode_caf(const uint8_t *d, size_t len) {
    size_t pos = 8;
    AlacConfig cfg; int have_cfg = 0;
    const uint8_t *data = NULL; size_t datalen = 0;
    uint32_t *sizes = NULL; size_t nsizes = 0;
    int64_t valid_frames = -1;
    while (pos + 12 <= len) {
        const uint8_t *type = d + pos;
        int64_t sz = (int64_t)rd64be(d + pos + 4);
        size_t body = pos + 12;
        if (sz < 0) sz = len - body;
        if (body + (size_t)sz > len) sz = len - body;
        if (!memcmp(type, "kuki", 4)) {
            if (!alac_parse_cookie(d + body, sz, &cfg)) have_cfg = 1;
        } else if (!memcmp(type, "pakt", 4) && sz >= 24) {
            int64_t npkt = (int64_t)rd64be(d + body);
            valid_frames = (int64_t)rd64be(d + body + 8);
            if (npkt >= 0 && npkt <= (1 << 24)) {
                sizes = xmalloc(npkt * sizeof(uint32_t));
                size_t p = body + 24, end = body + sz;
                while (nsizes < (size_t)npkt && p < end) {
                    uint32_t v = 0; int cont;
                    do {
                        if (p >= end) break;
                        cont = d[p] & 0x80;
                        v = (v << 7) | (d[p++] & 0x7f);
                    } while (cont);
                    sizes[nsizes++] = v;
                }
            }
        } else if (!memcmp(type, "data", 4) && sz >= 4) {
            data = d + body + 4; datalen = sz - 4;
        }
        pos = body + sz;
    }
    if (!have_cfg || !data) {
        fprintf(stderr, "clouddecode: CAF without ALAC cookie/data (only ALAC CAF supported)\n");
        return -1;
    }
    const uint8_t **pkts; size_t *pktlens; size_t npkts;
    if (sizes) {
        npkts = nsizes;
        pkts = xmalloc(npkts * sizeof(void *));
        pktlens = xmalloc(npkts * sizeof(size_t));
        size_t off = 0;
        for (size_t i = 0; i < npkts; i++) {
            if (off + sizes[i] > datalen) { npkts = i; break; }
            pkts[i] = data + off; pktlens[i] = sizes[i]; off += sizes[i];
        }
    } else {
        /* no packet table: cannot split packets reliably */
        fprintf(stderr, "clouddecode: CAF without packet table not supported\n");
        return -1;
    }
    int rc = alac_run(&cfg, pkts, pktlens, npkts, valid_frames);
    free(pkts); free(pktlens); free(sizes);
    return rc;
}

/* ================= Monkey's Audio (.ape) =================
 * Versions 3.93-3.99 (4110 treated as 3990), all compression levels,
 * 1-2 channels fully; >2 channels for 3990 mono-per-channel layout.
 * Older files (<3.93, bit-oriented Rice / old predictors) are refused
 * with a clear message instead of decoding wrongly. */
static const uint16_t ape_counts_3970[] = {
    0,14824,28224,39348,47855,53994,58171,60926,62682,63786,64463,
    64878,65126,65276,65365,65419,65450,65469,65480,65487,65491,65493};
static const uint16_t ape_diff_3970[] = {
    14824,13400,11124,8507,6139,4177,2755,1756,1104,677,415,
    248,150,89,54,31,19,11,7,4,2};
static const uint16_t ape_counts_3980[] = {
    0,19578,36160,48417,56323,60899,63265,64435,64971,65232,65351,
    65416,65447,65466,65476,65482,65485,65488,65490,65491,65492,65493};
static const uint16_t ape_diff_3980[] = {
    19578,16582,12257,7906,4576,2366,1170,536,261,119,65,
    31,19,10,6,3,3,2,1,1,1};

typedef struct {
    const uint8_t *data; size_t len; size_t pos;
    uint32_t low, range, help;
    int eof;
    uint8_t prev;
} RangeCoder;
/* The range coder is bit-oriented at the frame start: after the CRC,
 * optional flags and one pad byte, it takes the top seven bits of the
 * next stream byte as its initial low (range 128), and every following
 * byte it reads is an 8-bit group offset by seven bits from the stream
 * byte boundary -- the low bit of one stream byte followed by the top
 * seven bits of the next.  Verified against the FATE luckynight sample
 * (first residuals 46, 27) and 24bit-interim-mono-fast (first non-zero
 * residual 5000000 at sample 32). */
static int rc_byte(RangeCoder *rc) {
    uint8_t cur = 0;
    if (rc->pos >= rc->len) rc->eof = 1;
    else cur = rc->data[rc->pos++];
    int v = ((rc->prev & 1) << 7) | (cur >> 1);
    rc->prev = cur;
    return v;
}
static void rc_init(RangeCoder *rc, const uint8_t *d, size_t len, size_t pos) {
    rc->data = d; rc->len = len; rc->eof = 0;
    rc->prev = pos < len ? d[pos] : 0;
    rc->pos = pos + 1;
    rc->low = rc->prev >> 1;
    rc->range = 128;
    rc->help = 0;
}
static void rc_normalize(RangeCoder *rc) {
    while (rc->range <= (1u << 23)) {
        rc->low = (rc->low << 8) | rc_byte(rc);
        rc->range <<= 8;
    }
}
/* cumulative frequency in [0,tot); call rc_update afterwards */
static uint32_t rc_culfreq(RangeCoder *rc, uint32_t tot) {
    rc_normalize(rc);
    if ((tot & (tot - 1)) == 0) {
        int shift = __builtin_ctz(tot);
        rc->help = rc->range >> shift;
    } else rc->help = rc->range / tot;
    if (!rc->help) rc->help = 1;
    uint32_t cum = rc->low / rc->help;
    if (cum >= tot) cum = tot - 1;
    return cum;
}
static void rc_update(RangeCoder *rc, uint32_t lt, uint32_t sy) {
    rc->low -= rc->help * lt;
    rc->range = rc->help * sy;
}
static uint32_t rc_decode(RangeCoder *rc, uint32_t tot) {
    uint32_t v = rc_culfreq(rc, tot);
    rc_update(rc, v, 1);
    return v;
}
static uint32_t rc_bits(RangeCoder *rc, int bits) {
    if (bits <= 0) return 0;
    return rc_decode(rc, 1u << bits);
}
typedef struct { int k; int32_t ksum; } ApeRice;
static int32_t ape_sign_map(uint32_t x) {
    return (int32_t)(((x >> 1) ^ (uint32_t)((int32_t)(x & 1) - 1)) + 1);
}
static void ape_rice_update(ApeRice *r, uint32_t x) {
    int32_t lim = r->k ? (1 << (r->k + 4)) : 0;
    r->ksum += (int32_t)((x + 1) / 2) - ((r->ksum + 16) >> 5);
    if (r->ksum < lim) { if (r->k > 0) r->k--; }
    else if (r->k < 24 && r->ksum >= (1 << (r->k + 5))) r->k++;
}
static int32_t ape_decode_value(RangeCoder *rc, ApeRice *rice, int version) {
    uint32_t x;
    if (version >= 3990) {
        int32_t pivot = rice->ksum >> 5;
        if (pivot < 1) pivot = 1;
        uint32_t cum = rc_culfreq(rc, 65536);
        uint32_t overflow;
        if (cum > 65492) { overflow = cum - 65472; rc_update(rc, cum, 1); }
        else {
            int s = 0;
            while (s < 20 && cum >= ape_counts_3980[s + 1]) s++;
            overflow = s;
            rc_update(rc, ape_counts_3980[s], ape_diff_3980[s]);
        }
        if (overflow == 63) {
            uint32_t hi = rc_bits(rc, 16);
            uint32_t lo = rc_bits(rc, 16);
            overflow = (hi << 16) | lo;
        }
        /* base is a uniform value in [0,pivot) read directly from the
         * range coder, also for pivot >= 65536 (verified on the FATE
         * sine-24bit-mono sample, where pivot reaches 75182 at the
         * third value and only the direct read gives the exact PCM) */
        uint32_t base = rc_decode(rc, (uint32_t)pivot);
        x = base + overflow * (uint32_t)pivot;
    } else {                                          /* 3930-3989 */
        uint32_t cum = rc_culfreq(rc, 65536);
        uint32_t overflow;
        if (cum > 65492) { overflow = cum - 65472; rc_update(rc, cum, 1); }
        else {
            int s = 0;
            while (s < 20 && cum >= ape_counts_3970[s + 1]) s++;
            overflow = s;
            rc_update(rc, ape_counts_3970[s], ape_diff_3970[s]);
        }
        int tmpk;
        if (overflow == 63) { tmpk = rc_bits(rc, 5); overflow = 0; }
        else tmpk = rice->k > 0 ? rice->k - 1 : 0;
        uint32_t low;
        if (tmpk <= 16) low = rc_bits(rc, tmpk);
        else {
            uint32_t lo = rc_bits(rc, 16);
            uint32_t hi = rc_bits(rc, tmpk - 16);
            low = lo | (hi << 16);
        }
        x = low + (overflow << tmpk);
    }
    ape_rice_update(rice, x);
    return ape_sign_map(x);
}
/* NN adaptive filter, in place. */
static void ape_nn_filter(int32_t *buf, size_t n, int order, int fraction, int version) {
    if (!order) return;
    int16_t *coef = xcalloc(order, sizeof(int16_t));
    int16_t *hist = xcalloc(order, sizeof(int16_t));
    int16_t *adapt = xcalloc(order, sizeof(int16_t));
    int pos = 0;                                      /* next write slot */
    int64_t avg = 0;
    for (size_t i = 0; i < n; i++) {
        int32_t v = buf[i];
        uint32_t dot = 0;
        int idx = pos;
        for (int age = 0; age < order; age++) {
            idx = idx ? idx - 1 : order - 1;
            dot += (uint32_t)((int32_t)coef[order - 1 - age] * hist[idx]);
        }
        int64_t out = (int64_t)v + floor_shr((int32_t)dot + (1 << (fraction - 1)), fraction);
        if (v != 0) {
            idx = pos;
            for (int age = 0; age < order; age++) {
                idx = idx ? idx - 1 : order - 1;
                int c = order - 1 - age;
                coef[c] = (int16_t)(coef[c] + (v > 0 ? -adapt[idx] : adapt[idx]));
            }
        }
        hist[pos] = out > 32767 ? 32767 : out < -32768 ? -32768 : (int16_t)out;
        int16_t new_adapt;
        if (version >= 3980) {
            if (!out) new_adapt = 0;
            else {
                int64_t a = out < 0 ? -out : out;
                int mag = a > 3 * avg ? 32 : a > avg + avg / 3 ? 16 : 8;
                new_adapt = out < 0 ? mag : -mag;
            }
            avg += ((out < 0 ? -out : out) - avg) / 16;
            adapt[pos] = new_adapt;
            adapt[(pos - 1 + order) % order] >>= 1;
            adapt[(pos - 2 + order) % order] >>= 1;
            adapt[(pos - 8 + order) % order] >>= 1;
        } else {
            new_adapt = !out ? 0 : out < 0 ? 4 : -4;
            adapt[pos] = new_adapt;
            adapt[(pos - 4 + order) % order] >>= 1;
            adapt[(pos - 8 + order) % order] >>= 1;
        }
        buf[i] = wrap32(out);
        pos = pos + 1 == order ? 0 : pos + 1;
    }
    free(coef); free(hist); free(adapt);
}
/* 3.95+ second-stage predictor state for one channel */
typedef struct {
    int64_t coef_a[4], coef_b[5];
    int64_t last;                 /* previous result before 1st-order filter */
    int64_t prev_a0, prev_a1, prev_a2;
    int64_t prev_b_raw, prev_b0, prev_b1, prev_b2, prev_b3;
    int64_t prev_out;
} ApePred;
static void ape_pred_init(ApePred *p) {
    memset(p, 0, sizeof(*p));
    p->coef_a[0] = 360; p->coef_a[1] = 317; p->coef_a[2] = -109; p->coef_a[3] = 98;
}
static int64_t ape_pred_step(ApePred *p, int32_t a, int64_t b, int wide) {
    int64_t A[4], B[5];
    A[0] = p->last;
    A[1] = A[0] - p->prev_a0;
    A[2] = p->prev_a1;
    A[3] = p->prev_a2;
    int64_t b0 = b - floor_shr(p->prev_b_raw * 31, 5);
    B[0] = b0;
    B[1] = B[0] - p->prev_b0;
    B[2] = p->prev_b1;
    B[3] = p->prev_b2;
    B[4] = p->prev_b3;
    if (!wide) {
        for (int k = 0; k < 4; k++) A[k] = wrap32(A[k]);
        for (int k = 0; k < 5; k++) B[k] = wrap32(B[k]);
        b0 = wrap32(b0);
    }
    int64_t sum_a = 0, sum_b = 0;
    for (int k = 0; k < 4; k++) sum_a += A[k] * p->coef_a[k];
    for (int k = 0; k < 5; k++) sum_b += B[k] * p->coef_b[k];
    int64_t result;
    if (wide) result = a + floor_shr(sum_a + floor_shr(sum_b, 1), 10);
    else result = wrap32(a + floor_shr(wrap32(sum_a) +
                                        floor_shr(wrap32(sum_b), 1), 10));
    int s = a > 0 ? -1 : a < 0 ? 1 : 0;
    if (s) {
        for (int k = 0; k < 4; k++)
            p->coef_a[k] += ((A[k] < 0) - (A[k] > 0)) * s;
        for (int k = 0; k < 5; k++)
            p->coef_b[k] += ((B[k] < 0) - (B[k] > 0)) * s;
    }
    p->prev_a2 = A[2]; p->prev_a1 = A[1]; p->prev_a0 = A[0];
    p->prev_b3 = B[3]; p->prev_b2 = B[2]; p->prev_b1 = B[1]; p->prev_b0 = B[0];
    p->prev_b_raw = b;
    p->last = result;
    int64_t out = result + floor_shr(p->prev_out * 31, 5);
    if (!wide) out = wrap32(out);
    p->prev_out = out;
    return out;
}
/* 3.93/3.94 single-stage predictor, in place */
static void ape_pred_3930(int32_t *buf, size_t n) {
    int64_t coef[4] = {360, 317, -109, 98};
    int64_t h[4] = {0, 0, 0, 0};   /* previous results, h[0] newest */
    int64_t prev_out = 0;
    for (size_t i = 0; i < n; i++) {
        int32_t a = buf[i];
        int64_t d[4] = {h[0], h[0] - h[1], h[1] - h[2], h[2] - h[3]};
        int64_t sum = 0;
        for (int k = 0; k < 4; k++) sum += (int64_t)wrap32(d[k]) * coef[k];
        int64_t result = wrap32(a + floor_shr(wrap32(sum), 9));
        int s = a > 0 ? -1 : a < 0 ? 1 : 0;   /* flipped sign of a */
        if (s) for (int k = 0; k < 4; k++)
            coef[k] += (d[k] < 0 ? 1 : -1) * s;
        h[3] = h[2]; h[2] = h[1]; h[1] = h[0]; h[0] = result;
        int64_t out = wrap32(result + floor_shr(prev_out * 31, 5));
        prev_out = out;
        buf[i] = wrap32(out);
    }
}
static uint32_t ape_crc_table[256];
static int ape_crc_ready;
static uint32_t ape_frame_crc(int32_t *const *chan, int channels, size_t blocks, int bits) {
    if (!ape_crc_ready) {
        for (int i = 0; i < 256; i++) {
            uint32_t c = i;
            for (int k = 0; k < 8; k++) c = (c & 1) ? 0xedb88320u ^ (c >> 1) : c >> 1;
            ape_crc_table[i] = c;
        }
        ape_crc_ready = 1;
    }
    uint32_t crc = 0xffffffffu;
    int bytes = bits / 8;
    for (size_t i = 0; i < blocks; i++)
        for (int c = 0; c < channels; c++) {
            uint32_t v = bits == 8 ? (uint32_t)(chan[c][i] + 128) : (uint32_t)chan[c][i];
            for (int b = 0; b < bytes; b++)
                crc = ape_crc_table[(crc ^ (v >> (8 * b))) & 0xff] ^ (crc >> 8);
        }
    return (~crc) >> 1;
}
static int decode_ape(const uint8_t *d, size_t len) {
    /* find MAC marker (tolerate junk / ID3 before it) */
    size_t junk = 0;
    int found = 0;
    for (size_t i = 0; i + 6 <= len && i < 65536; i++) {
        if (!memcmp(d + i, "MAC ", 4) || !memcmp(d + i, "MACF", 4)) {
            int v = rd16le(d + i + 4);
            if ((v >= 3800 && v <= 3990) || v == 4110) { junk = i; found = 1; break; }
        }
    }
    if (!found) { fprintf(stderr, "clouddecode: APE marker not found\n"); return -1; }
    const uint8_t *h = d + junk;
    size_t hlen = len - junk;
    int version = rd16le(h + 4);
    if (version == 4110) version = 3990;
    if (version < 3930) {
        fprintf(stderr, "clouddecode: APE version %d.%02d not supported (need >= 3.93; "
                        "modern Monkey's Audio writes 3.99)\n", version / 1000, (version % 1000) / 10);
        return -1;
    }
    int level, flags, channels, bits;
    uint32_t rate, blocks_per_frame, final_blocks, total_frames;
    size_t first_frame;                 /* offset from marker */
    const uint32_t *seek = NULL;
    size_t nseek = 0;
    uint64_t frame_data_bytes = 0;
    if (version >= 3980) {
        if (hlen < 52) goto truncated;
        uint32_t desc_bytes = rd32le(h + 8), hdr_bytes = rd32le(h + 12);
        uint32_t seek_bytes = rd32le(h + 16), hdr_data = rd32le(h + 20);
        frame_data_bytes = rd32le(h + 24) | ((uint64_t)rd32le(h + 28) << 32);
        if (desc_bytes < 52 || hdr_bytes < 24 || desc_bytes + hdr_bytes > hlen) goto truncated;
        const uint8_t *hd = h + desc_bytes;
        level = rd16le(hd); flags = rd16le(hd + 2);
        blocks_per_frame = rd32le(hd + 4); final_blocks = rd32le(hd + 8);
        total_frames = rd32le(hd + 12); bits = rd16le(hd + 16);
        channels = rd16le(hd + 18); rate = rd32le(hd + 20);
        first_frame = desc_bytes + hdr_bytes + seek_bytes + hdr_data;
        nseek = seek_bytes / 4;
        if (desc_bytes + hdr_bytes + seek_bytes <= hlen)
            seek = (const uint32_t *)(h + desc_bytes + hdr_bytes);
    } else {
        if (hlen < 32) goto truncated;
        level = rd16le(h + 6); flags = rd16le(h + 8); channels = rd16le(h + 10);
        rate = rd32le(h + 12);
        uint32_t hdr_data = rd32le(h + 16);
        total_frames = rd32le(h + 24); final_blocks = rd32le(h + 28);
        bits = (flags & 1) ? 8 : (flags & 8) ? 24 : 16;
        blocks_per_frame = version >= 3950 ? 294912 : 73728;
        size_t off = 32;
        uint32_t seek_elems = total_frames;
        if (flags & 4) off += 4;
        if (flags & 16) { if (off + 4 <= hlen) seek_elems = rd32le(h + off); off += 4; }
        size_t wav = (flags & 32) ? 0 : hdr_data;
        size_t seek_off = off + wav;
        nseek = seek_elems;
        if (seek_off + nseek * 4 <= hlen) seek = (const uint32_t *)(h + seek_off);
        first_frame = seek_off + (size_t)total_frames * 4;
        /* seek table may hold fewer entries than frames in old files;
         * first frame still follows the full table the encoder wrote.
         * If the first seek entry disagrees, trust it. */
        if (seek && nseek) first_frame = rd32le((const uint8_t *)seek);
    }
    if (level < 1000 || level > 5000 || level % 1000) {
        fprintf(stderr, "clouddecode: unsupported APE compression level %d\n", level);
        return -1;
    }
    if (channels < 1 || channels > 32 || (channels > 2 && version < 3990) ||
        (bits != 8 && bits != 16 && bits != 24 && bits != 32) || !rate ||
        !blocks_per_frame || blocks_per_frame > 10000000 || !total_frames) {
        fprintf(stderr, "clouddecode: bad APE header (ch=%d bits=%d rate=%u)\n",
                channels, bits, rate);
        return -1;
    }
    if (flags & 4096) {
        fprintf(stderr, "clouddecode: APE floating-point files not supported\n");
        return -1;
    }
    if (junk + first_frame > len) goto truncated;
    {
        static const int nn_order[5][3] = {{0,0,0},{16,0,0},{64,0,0},{32,256,0},{16,256,1280}};
        static const int nn_frac[5][3] = {{0,0,0},{11,0,0},{11,0,0},{10,13,0},{11,13,15}};
        int row = level / 1000 - 1;
        int64_t total_blocks = total_frames == 1 ? final_blocks
            : (int64_t)blocks_per_frame * (total_frames - 1) + final_blocks;
        char extra[96];
        snprintf(extra, sizeof(extra), "ape_version=%d level=%d", version, level);
        begin_stream("ape", rate, channels, bits == 8 ? 16 : bits, total_blocks, extra);
        /* word-swapped frame stream */
        size_t stream_len = len - junk - first_frame;
        uint8_t *stream = xmalloc(stream_len + 8);
        const uint8_t *src = d + junk + first_frame;
        size_t i = 0;
        for (; i + 4 <= stream_len; i += 4) {
            stream[i] = src[i+3]; stream[i+1] = src[i+2];
            stream[i+2] = src[i+1]; stream[i+3] = src[i];
        }
        for (; i < stream_len; i++) stream[i] = 0;
        memset(stream + stream_len, 0, 8);
        int32_t **chan = xmalloc(channels * sizeof(void *));
        int32_t **work = xmalloc(channels * sizeof(void *));
        for (int c = 0; c < channels; c++) {
            chan[c] = xmalloc(blocks_per_frame * sizeof(int32_t));
            work[c] = xmalloc(blocks_per_frame * sizeof(int32_t));
        }
        int rc = 0, crc_warnings = 0;
        for (uint32_t frame = 0; frame < total_frames; frame++) {
            size_t blocks = frame + 1 == total_frames ? final_blocks : blocks_per_frame;
            if (!blocks) blocks = blocks_per_frame;
            if (blocks > blocks_per_frame) blocks = blocks_per_frame;
            size_t foff;
            if (frame == 0) foff = 0;
            else {
                if (!seek || frame >= nseek) {
                    fprintf(stderr, "clouddecode: APE seek table too short at frame %u\n", frame);
                    break;
                }
                uint32_t entry = rd32le((const uint8_t *)seek + frame * 4);
                if (entry < first_frame) break;
                foff = entry - first_frame;
            }
            if (foff + 5 > stream_len) {
                fprintf(stderr, "clouddecode: APE file truncated at frame %u/%u, "
                                "stopping (decoded %llu frames)\n",
                        frame, total_frames, (unsigned long long)g_frames_out);
                break;
            }
            /* is this frame's data complete in the file? */
            int frame_complete = 1;
            if (frame + 1 < total_frames && seek && frame + 1 < nseek) {
                uint32_t next = rd32le((const uint8_t *)seek + (frame + 1) * 4);
                if (next > first_frame && next - first_frame > stream_len)
                    frame_complete = 0;
            } else if (frame_data_bytes && frame_data_bytes > stream_len &&
                       frame + 1 == total_frames) frame_complete = 0;
            uint32_t stored_crc = rd32be(stream + foff);
            size_t pos = foff + 4;
            uint32_t frame_flags = 0;
            if (stored_crc & 0x80000000u) {
                frame_flags = rd32be(stream + pos); pos += 4;
                stored_crc &= 0x7fffffffu;
            }
            pos++;                                    /* skipped byte (>=3.90) */
            int silent = (channels == 1 && (frame_flags & 3)) ||
                         (channels == 2 && (frame_flags & 3) == 3);
            int pseudo = channels == 2 && (frame_flags & 4);
            int one_silent = channels == 2 && !silent && !pseudo &&
                             ((frame_flags & 3) == 1 || (frame_flags & 3) == 2);
            int coded = silent ? 0 : (pseudo || one_silent) ? 1 : channels;
            RangeCoder rcd;
            rc_init(&rcd, stream, stream_len + 4, pos);
            ApeRice rice[32];
            for (int c = 0; c < coded; c++) {
                rice[c].k = 10;
                rice[c].ksum = version >= 3990 ? 16384 : 16 * 210;
            }
            for (size_t b = 0; b < blocks; b++)
                for (int c = 0; c < coded; c++)
                    work[c][b] = ape_decode_value(&rcd, &rice[c], version);
            for (int c = 0; c < coded; c++)
                for (int f = 0; f < 3 && nn_order[row][f]; f++)
                    ape_nn_filter(work[c], blocks, nn_order[row][f],
                                  nn_frac[row][f], version);
            /* predictor; may run twice for 24-bit interim retry */
            int32_t **saved = NULL;
            for (int attempt = 0; attempt < 2; attempt++) {
                if (attempt && version < 3950) break;
                int wide = attempt == 1;
                if (silent) {
                    for (int c = 0; c < channels; c++)
                        memset(chan[c], 0, blocks * sizeof(int32_t));
                } else if (coded == 1) {
                    ApePred p; ape_pred_init(&p);
                    for (size_t b = 0; b < blocks; b++)
                        chan[0][b] = wrap32(ape_pred_step(&p, work[0][b], 0, wide));
                    if (pseudo) memcpy(chan[1], chan[0], blocks * sizeof(int32_t));
                    else if (one_silent) {
                        int silent_ch = (frame_flags & 1) ? 0 : 1;
                        memcpy(chan[1 - silent_ch], chan[0], blocks * sizeof(int32_t));
                        memset(chan[silent_ch], 0, blocks * sizeof(int32_t));
                    }
                } else if (channels == 2 && version >= 3950) {
                    ApePred p0, p1; ape_pred_init(&p0); ape_pred_init(&p1);
                    int64_t prev1 = 0;
                    for (size_t b = 0; b < blocks; b++) {
                        int64_t o0 = ape_pred_step(&p0, work[0][b], prev1, wide);
                        int64_t o1 = ape_pred_step(&p1, work[1][b], o0, wide);
                        chan[0][b] = wrap32(o0);
                        chan[1][b] = wrap32(o1);
                        prev1 = o1;
                    }
                    for (size_t b = 0; b < blocks; b++) {
                        int32_t side = chan[0][b], mid = chan[1][b];
                        int32_t left = wrap32((int64_t)mid - side / 2);
                        chan[0][b] = left;
                        chan[1][b] = wrap32((int64_t)left + side);
                    }
                } else if (channels == 2) {           /* 3.93/3.94 */
                    int32_t *tmp = xmalloc(blocks * sizeof(int32_t));
                    memcpy(tmp, work[0], blocks * sizeof(int32_t));
                    memcpy(chan[0], work[1], blocks * sizeof(int32_t));
                    memcpy(chan[1], tmp, blocks * sizeof(int32_t));
                    free(tmp);
                    ape_pred_3930(chan[0], blocks);
                    ape_pred_3930(chan[1], blocks);
                    for (size_t b = 0; b < blocks; b++) {
                        int32_t side = chan[0][b], mid = chan[1][b];
                        int32_t left = wrap32((int64_t)mid - side / 2);
                        chan[0][b] = left;
                        chan[1][b] = wrap32((int64_t)left + side);
                    }
                } else {                              /* >2 channels, 3990 */
                    for (int c = 0; c < channels; c++) {
                        ApePred p; ape_pred_init(&p);
                        for (size_t b = 0; b < blocks; b++)
                            chan[c][b] = wrap32(ape_pred_step(&p, work[c][b], 0, wide));
                    }
                    static const int pairs[][2] = {{0,1},{2,3},{4,5},{6,7}};
                    if (bits == 16 || bits == 24)
                        for (size_t pi = 0; pi < 4; pi++) {
                            int a = pairs[pi][0], bb = pairs[pi][1];
                            if (bb >= channels) continue;
                            /* pairs: 4ch (0,1)(2,3); 6/7ch (0,1)(4,5);
                             * 8+ch (0,1)(4,5)(6,7); 3/5ch none */
                            if (channels == 3 || channels == 5) continue;
                            if (a == 2 && channels != 4) continue;
                            if (a == 6 && channels < 8) continue;
                            for (size_t b = 0; b < blocks; b++) {
                                int32_t mid = chan[a][b], side = chan[bb][b];
                                int32_t first = wrap32((int64_t)mid - side / 2);
                                chan[a][b] = first;
                                chan[bb][b] = wrap32((int64_t)first + side);
                            }
                        }
                }
                uint32_t crc = ape_frame_crc(chan, channels, blocks, bits);
                if (crc == stored_crc) {
                    if (saved) {
                        for (int c = 0; c < channels; c++) free(saved[c]);
                        free(saved);
                    }
                    break;
                }
                if (attempt == 0 && bits == 24 && version >= 3950 && coded > 0) {
                    /* retry in 64-bit interim arithmetic; work[] is
                     * still the post-NN values, predictor is pure.
                     * Keep the normal result in case neither passes. */
                    saved = xmalloc(channels * sizeof(int32_t *));
                    for (int c = 0; c < channels; c++) {
                        saved[c] = xmalloc(blocks * sizeof(int32_t));
                        memcpy(saved[c], chan[c], blocks * sizeof(int32_t));
                    }
                    continue;
                }
                if (saved) {
                    for (int c = 0; c < channels; c++) {
                        memcpy(chan[c], saved[c], blocks * sizeof(int32_t));
                        free(saved[c]);
                    }
                    free(saved);
                }
                if (!frame_complete) {
                    fprintf(stderr, "clouddecode: APE frame %u truncated, discarding it\n", frame);
                    goto ape_done;
                }
                crc_warnings++;
                fprintf(stderr, "clouddecode: APE frame %u CRC mismatch "
                                "(stored %08x computed %08x), outputting anyway\n",
                        frame, stored_crc, crc);
                break;
            }
            emit_planar(chan, blocks, bits);
        }
ape_done:
        if (crc_warnings)
            fprintf(stderr, "clouddecode: %d APE frame(s) had CRC mismatches\n", crc_warnings);
        if (!g_frames_out) rc = -1;
        for (int c = 0; c < channels; c++) { free(chan[c]); free(work[c]); }
        free(chan); free(work); free(stream);
        return rc;
    }
truncated:
    fprintf(stderr, "clouddecode: truncated APE header\n");
    return -1;
}

/* ================= DSD (DSF / DFF) =================
 * 1-bit stream decimated with a Kaiser-windowed sinc FIR.
 * DSD64 -> 88.2k, DSD128/256/512 -> 176.4k (48k-base rates -> 96k).
 * Gain +6.02 dB: SACD 0 dB is 50% modulation, so filtered +-1.0
 * bitstream amplitude is scaled by 2 and clamped. */
static double bessel_i0(double x) {
    double sum = 1.0, term = 1.0;
    for (int k = 1; k < 40; k++) {
        term *= (x / 2) * (x / 2) / ((double)k * k);
        sum += term;
        if (term < 1e-15 * sum) break;
    }
    return sum;
}
/* chan_bytes[c]: MSB-first packed bits, nbytes each (same for all).
 * total_bits: valid bits per channel. */
static int dsd_decimate(uint8_t **chan_bytes, int channels, uint64_t total_bits,
                        uint32_t dsd_rate, const char *fmt) {
    int factor = 32;
    int cap = g_dsd_max_rate ? g_dsd_max_rate : 176400;
    while (dsd_rate / factor > (uint32_t)cap && factor < 512) factor *= 2;
    while (factor > 8 && dsd_rate / factor < 88200) factor /= 2;
    uint32_t out_rate = dsd_rate / factor;
    int L = 32 * factor;                              /* FIR length */
    int groups = L / 8;
    double fc = 0.40 * out_rate;
    if (fc > 60000) fc = 60000;
    double *coef = xmalloc(L * sizeof(double));
    double beta = 9.0, i0beta = bessel_i0(beta), sum = 0;
    for (int i = 0; i < L; i++) {
        double t = i - (L - 1) / 2.0;
        double x = 2 * fc * t / dsd_rate;
        double sinc = x == 0 ? 1.0 : sin(M_PI * x) / (M_PI * x);
        double r = t / ((L - 1) / 2.0);
        double win = bessel_i0(beta * sqrt(1 - r * r)) / i0beta;
        coef[i] = 2 * fc / dsd_rate * sinc * win;
        sum += coef[i];
    }
    for (int i = 0; i < L; i++) coef[i] /= sum;
    /* byte lookup table: table[g][byte] = sum of coef for bits in byte */
    float *table = xmalloc((size_t)groups * 256 * sizeof(float));
    for (int g = 0; g < groups; g++)
        for (int byte = 0; byte < 256; byte++) {
            double s = 0;
            for (int b = 0; b < 8; b++)
                s += coef[g * 8 + b] * ((byte >> (7 - b)) & 1 ? 1.0 : -1.0);
            table[g * 256 + byte] = (float)s;
        }
    free(coef);
    uint64_t out_frames = total_bits / factor;
    char extra[128];
    snprintf(extra, sizeof(extra),
             "dsd_rate=%u decimation=/%d fir_taps=%d cutoff_hz=%d gain=+6.02dB",
             dsd_rate, factor, L, (int)fc);
    begin_stream(fmt, out_rate, channels, 24, (int64_t)out_frames, extra);
    /* pad each channel with silence pattern 0xAA on both sides */
    size_t nbytes = (size_t)((total_bits + 7) / 8);
    uint8_t **padded = xmalloc(channels * sizeof(void *));
    for (int c = 0; c < channels; c++) {
        padded[c] = xmalloc(nbytes + 2 * groups + 16);
        memset(padded[c], 0xaa, nbytes + 2 * groups + 16);
        memcpy(padded[c] + groups, chan_bytes[c], nbytes);
    }
    float *outbuf[8];
    for (int c = 0; c < channels; c++) outbuf[c] = xmalloc(EMIT_CHUNK * sizeof(float));
    int step_bytes = factor / 8;
    uint64_t done = 0;
    while (done < out_frames) {
        size_t n = out_frames - done;
        if (n > EMIT_CHUNK) n = EMIT_CHUNK;
        for (int c = 0; c < channels; c++) {
            const uint8_t *data = padded[c] + groups - L / 16;
            for (size_t i = 0; i < n; i++) {
                const uint8_t *p = data + (done + i) * step_bytes;
                float acc = 0;
                for (int g = 0; g < groups; g++)
                    acc += table[g * 256 + p[g]];
                outbuf[c][i] = acc * 2.0f;           /* +6.02 dB */
            }
        }
        emit_float_planar(outbuf, n);
        done += n;
    }
    for (int c = 0; c < channels; c++) { free(outbuf[c]); free(padded[c]); }
    free(padded); free(table);
    return 0;
}
static const uint8_t bit_reverse[256] = {
    0x00,0x80,0x40,0xc0,0x20,0xa0,0x60,0xe0,0x10,0x90,0x50,0xd0,0x30,0xb0,0x70,0xf0,
    0x08,0x88,0x48,0xc8,0x28,0xa8,0x68,0xe8,0x18,0x98,0x58,0xd8,0x38,0xb8,0x78,0xf8,
    0x04,0x84,0x44,0xc4,0x24,0xa4,0x64,0xe4,0x14,0x94,0x54,0xd4,0x34,0xb4,0x74,0xf4,
    0x0c,0x8c,0x4c,0xcc,0x2c,0xac,0x6c,0xec,0x1c,0x9c,0x5c,0xdc,0x3c,0xbc,0x7c,0xfc,
    0x02,0x82,0x42,0xc2,0x22,0xa2,0x62,0xe2,0x12,0x92,0x52,0xd2,0x32,0xb2,0x72,0xf2,
    0x0a,0x8a,0x4a,0xca,0x2a,0xaa,0x6a,0xea,0x1a,0x9a,0x5a,0xda,0x3a,0xba,0x7a,0xfa,
    0x06,0x86,0x46,0xc6,0x26,0xa6,0x66,0xe6,0x16,0x96,0x56,0xd6,0x36,0xb6,0x76,0xf6,
    0x0e,0x8e,0x4e,0xce,0x2e,0xae,0x6e,0xee,0x1e,0x9e,0x5e,0xde,0x3e,0xbe,0x7e,0xfe,
    0x01,0x81,0x41,0xc1,0x21,0xa1,0x61,0xe1,0x11,0x91,0x51,0xd1,0x31,0xb1,0x71,0xf1,
    0x09,0x89,0x49,0xc9,0x29,0xa9,0x69,0xe9,0x19,0x99,0x59,0xd9,0x39,0xb9,0x79,0xf9,
    0x05,0x85,0x45,0xc5,0x25,0xa5,0x65,0xe5,0x15,0x95,0x55,0xd5,0x35,0xb5,0x75,0xf5,
    0x0d,0x8d,0x4d,0xcd,0x2d,0xad,0x6d,0xed,0x1d,0x9d,0x5d,0xdd,0x3d,0xbd,0x7d,0xfd,
    0x03,0x83,0x43,0xc3,0x23,0xa3,0x63,0xe3,0x13,0x93,0x53,0xd3,0x33,0xb3,0x73,0xf3,
    0x0b,0x8b,0x4b,0xcb,0x2b,0xab,0x6b,0xeb,0x1b,0x9b,0x5b,0xdb,0x3b,0xbb,0x7b,0xfb,
    0x07,0x87,0x47,0xc7,0x27,0xa7,0x67,0xe7,0x17,0x97,0x57,0xd7,0x37,0xb7,0x77,0xf7,
    0x0f,0x8f,0x4f,0xcf,0x2f,0xaf,0x6f,0xef,0x1f,0x9f,0x5f,0xdf,0x3f,0xbf,0x7f,0xff};
static int decode_dsf(const uint8_t *d, size_t len) {
    size_t pos = 0;
    int channels = 0, bits_per_sample = 1;
    uint32_t rate = 0, block_size = 4096;
    uint64_t sample_count = 0;
    const uint8_t *data = NULL; uint64_t datalen = 0;
    while (pos + 12 <= len) {
        const uint8_t *ck = d + pos;
        uint64_t sz = rd64le(ck + 4);
        if (sz < 12) break;
        if (!memcmp(ck, "fmt ", 4) && sz >= 52 && pos + 52 <= len) {
            channels = rd32le(ck + 24);
            rate = rd32le(ck + 28);
            bits_per_sample = rd32le(ck + 32);
            sample_count = rd64le(ck + 36);
            block_size = rd32le(ck + 44);
        } else if (!memcmp(ck, "data", 4)) {
            data = ck + 12;
            datalen = sz - 12;
            if (datalen > len - (pos + 12)) datalen = len - (pos + 12);
            break;
        }
        pos += (size_t)sz;
    }
    if (!data || channels < 1 || channels > 8 || !rate || !block_size) {
        fprintf(stderr, "clouddecode: bad DSF file\n"); return -1;
    }
    if (!sample_count) sample_count = datalen / channels * 8;
    uint64_t bytes_per_chan = (sample_count + 7) / 8;
    uint8_t **chan = xmalloc(channels * sizeof(void *));
    for (int c = 0; c < channels; c++) {
        chan[c] = xmalloc(bytes_per_chan + 8);
        memset(chan[c], 0xaa, bytes_per_chan + 8);
    }
    /* deinterleave block_size-byte blocks per channel */
    uint64_t written[8] = {0};
    uint64_t off = 0;
    while (off < datalen) {
        for (int c = 0; c < channels && off < datalen; c++) {
            uint64_t chunk = block_size;
            if (chunk > datalen - off) chunk = datalen - off;
            uint64_t room = bytes_per_chan > written[c] ? bytes_per_chan - written[c] : 0;
            uint64_t take = chunk < room ? chunk : room;
            memcpy(chan[c] + written[c], data + off, take);
            written[c] += take;
            off += chunk;
        }
    }
    if (bits_per_sample == 1) {                       /* LSB first -> MSB first */
        for (int c = 0; c < channels; c++)
            for (uint64_t i = 0; i < bytes_per_chan; i++)
                chan[c][i] = bit_reverse[chan[c][i]];
    }
    int rc = dsd_decimate(chan, channels, sample_count, rate, "dsf");
    for (int c = 0; c < channels; c++) free(chan[c]);
    free(chan);
    return rc;
}
static int decode_dff(const uint8_t *d, size_t len) {
    /* FRM8, size u64be, form type, then chunks (type, size u64be, data,
     * padded to even size) */
    if (len < 16 || memcmp(d + 12, "DSD ", 4)) {
        fprintf(stderr, "clouddecode: bad DFF file\n"); return -1;
    }
    uint32_t rate = 0;
    int channels = 0, is_dst = 0;
    const uint8_t *data = NULL; uint64_t datalen = 0;
    size_t pos = 16;
    while (pos + 12 <= len) {
        const uint8_t *ck = d + pos;
        uint64_t sz = rd64be(ck + 4);
        size_t body = pos + 12;
        if (body + sz > len) sz = len - body;
        if (!memcmp(ck, "PROP", 4) && sz >= 4) {
            size_t p = body + 4, end = body + sz;     /* skip 'SND ' */
            while (p + 12 <= end) {
                uint64_t ssz = rd64be(d + p + 4);
                size_t sb = p + 12;
                if (sb + ssz > end) ssz = end - sb;
                if (!memcmp(d + p, "FS  ", 4) && ssz >= 4) rate = rd32be(d + sb);
                else if (!memcmp(d + p, "CHNL", 4) && ssz >= 2) channels = rd16be(d + sb);
                else if (!memcmp(d + p, "CMPR", 4) && ssz >= 4)
                    is_dst = !memcmp(d + sb, "DST ", 4);
                p = sb + ssz + (ssz & 1);
            }
        } else if (!memcmp(ck, "DSD ", 4)) {
            data = d + body; datalen = sz;
        } else if (!memcmp(ck, "DST ", 4)) {
            is_dst = 1;
        }
        pos = body + sz + (sz & 1);
    }
    if (is_dst) {
        fprintf(stderr, "clouddecode: DST-compressed DFF not supported (raw DSD only)\n");
        return -1;
    }
    if (!data || channels < 1 || channels > 8 || !rate) {
        fprintf(stderr, "clouddecode: bad DFF file (ch=%d rate=%u)\n", channels, rate);
        return -1;
    }
    uint64_t bytes_per_chan = datalen / channels;
    uint8_t **chan = xmalloc(channels * sizeof(void *));
    for (int c = 0; c < channels; c++) {
        chan[c] = xmalloc(bytes_per_chan + 8);
        for (uint64_t i = 0; i < bytes_per_chan; i++)
            chan[c][i] = data[i * channels + c];      /* MSB first, byte interleaved */
    }
    int rc = dsd_decimate(chan, channels, bytes_per_chan * 8, rate, "dff");
    for (int c = 0; c < channels; c++) free(chan[c]);
    free(chan);
    return rc;
}

/* ================= main ================= */
static void usage(void) {
    fprintf(stderr,
        "usage: clouddecode [--s16|--s24] [--raw] [--dsd-max-rate HZ] < input > output.wav\n"
        "  input : ALAC .m4a/CAF, APE >=3.93, DSF/DFF (DSD->PCM), FLAC, WAV/AIFF\n"
        "  output: WAV PCM s16le/s24le (default: preserve depth, DSD->s24)\n"
        "          --raw writes headerless PCM; format report goes to stderr\n");
}
int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--s16")) g_force_bits = 16;
        else if (!strcmp(argv[i], "--s24")) g_force_bits = 24;
        else if (!strcmp(argv[i], "--raw")) g_raw = 1;
        else if (!strcmp(argv[i], "--dsd-max-rate") && i + 1 < argc)
            g_dsd_max_rate = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--help") || !strcmp(argv[i], "-h")) { usage(); return 0; }
        else { usage(); return 2; }
    }
    /* slurp stdin */
    size_t cap = 1 << 20, len = 0;
    uint8_t *buf = xmalloc(cap);
    for (;;) {
        if (len == cap) { cap *= 2; buf = xrealloc(buf, cap); }
        size_t n = fread(buf + len, 1, cap - len, stdin);
        if (!n) break;
        len += n;
    }
    if (ferror(stdin)) { fprintf(stderr, "clouddecode: reading stdin failed\n"); return 1; }
    g_in = buf; g_inlen = len;
    if (len < 12) { fprintf(stderr, "clouddecode: input too short (%zu bytes)\n", len); return 1; }
    const uint8_t *d = buf;
    size_t dlen = len;
    if (!memcmp(d, "ID3", 3) && len > 10) {           /* skip ID3v2 tag */
        size_t tag = 10 + ((d[6] & 0x7f) << 21 | (d[7] & 0x7f) << 14 |
                           (d[8] & 0x7f) << 7 | (d[9] & 0x7f));
        if (d[5] & 0x10) tag += 10;
        if (tag < len) { d += tag; dlen -= tag; }
    }
    int rc;
    if (!memcmp(d, "fLaC", 4)) rc = decode_flac(d, dlen);
    else if ((!memcmp(d, "RIFF", 4) || !memcmp(d, "RF64", 4)) && !memcmp(d + 8, "WAVE", 4))
        rc = decode_wav(d, dlen);
    else if (!memcmp(d, "FORM", 4) && (!memcmp(d + 8, "AIFF", 4) || !memcmp(d + 8, "AIFC", 4)))
        rc = decode_aiff(d, dlen);
    else if (!memcmp(d, "DSD ", 4)) rc = decode_dsf(d, dlen);
    else if (!memcmp(d, "FRM8", 4)) rc = decode_dff(d, dlen);
    else if (!memcmp(d, "caff", 4)) rc = decode_caf(d, dlen);
    else if (!memcmp(d + 4, "ftyp", 4) || !memcmp(d + 4, "moov", 4) ||
             !memcmp(d + 4, "mdat", 4) || !memcmp(d + 4, "free", 4) ||
             !memcmp(d + 4, "skip", 4) || !memcmp(d + 4, "wide", 4))
        rc = decode_mp4(d, dlen);
    else {
        /* last resort: APE with junk before the marker */
        rc = decode_ape(d, dlen);
        if (rc && !g_frames_out && !g_format[0])
            fprintf(stderr, "clouddecode: unrecognized input format "
                            "(first bytes %02x %02x %02x %02x)\n", d[0], d[1], d[2], d[3]);
    }
    if (fflush(stdout)) { fprintf(stderr, "clouddecode: flushing stdout failed\n"); return 1; }
    if (rc == 0)
        fprintf(stderr, "clouddecode: done format=%s frames=%llu duration=%.3fs\n",
                g_format, (unsigned long long)g_frames_out,
                g_rate ? (double)g_frames_out / g_rate : 0);
    free(buf);
    return rc ? 1 : 0;
}
