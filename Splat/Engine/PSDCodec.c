// PSDCodec.c
//
// See PSDCodec.h. Follows Adobe's "Photoshop File Formats Specification":
// header, colour mode data, image resources, layer and mask information
// (layer records, then each layer's channel data), image data (the merged
// picture). Every length is checked against the end of what holds it, so
// a damaged file is refused instead of read past.

#include "PSDCodec.h"

#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// zlib is in every Apple SDK (the app links it with -lz) and on Linux,
// so the harness tests the same code the app runs.
#include <zlib.h>

// MARK: - Reading bytes

typedef struct {
    const uint8_t *p;
    size_t n;
    size_t at;
    int ok;
    int big;   // a .psb: some lengths are 8 bytes
} Reader;

static int need(Reader *r, size_t k) {
    if (!r->ok || k > r->n || r->at > r->n - k) { r->ok = 0; return 0; }
    return 1;
}

static uint8_t u8(Reader *r) { if (!need(r, 1)) return 0; return r->p[r->at++]; }

static uint16_t u16(Reader *r) {
    if (!need(r, 2)) return 0;
    uint16_t v = (uint16_t)((r->p[r->at] << 8) | r->p[r->at + 1]);
    r->at += 2;
    return v;
}

static uint32_t u32(Reader *r) {
    if (!need(r, 4)) return 0;
    const uint8_t *q = r->p + r->at;
    r->at += 4;
    return ((uint32_t)q[0] << 24) | ((uint32_t)q[1] << 16) | ((uint32_t)q[2] << 8) | q[3];
}

static uint64_t u64(Reader *r) {
    uint64_t hi = u32(r);
    return (hi << 32) | u32(r);
}

/// A length that is 8 bytes in a .psb, 4 in a .psd.
static uint64_t len(Reader *r) { return r->big ? u64(r) : u32(r); }

static void skip(Reader *r, uint64_t k) {
    if (k > (uint64_t)(r->n - (r->ok ? r->at : r->n))) { r->ok = 0; return; }
    r->at += (size_t)k;
}

/// Moves to an absolute place no further than the data's end.
static void seek(Reader *r, uint64_t to) {
    if (to > r->n) { r->ok = 0; return; }
    r->at = (size_t)to;
}

static uint32_t fourcc(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) | ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8) | (uint32_t)(uint8_t)s[3];
}

static void fail(char *error, size_t size, const char *fmt, ...) {
    if (!error || size == 0) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(error, size, fmt, ap);
    va_end(ap);
}

// MARK: - Decompression

/// PackBits: `src` (n bytes) into exactly `want` bytes of `dst`.
static int unpack_bits(const uint8_t *src, size_t n, uint8_t *dst, size_t want) {
    size_t i = 0, o = 0;
    while (o < want && i < n) {
        int c = (int8_t)src[i++];
        if (c >= 0) {
            size_t k = (size_t)c + 1;
            if (i + k > n || o + k > want) return 0;
            memcpy(dst + o, src + i, k);
            i += k;
            o += k;
        } else if (c != -128) {
            size_t k = (size_t)(1 - c);
            if (i >= n || o + k > want) return 0;
            memset(dst + o, src[i++], k);
            o += k;
        }
    }
    return o == want;
}

/// A zlib stream (two header bytes, deflate, checksum) into exactly
/// `want` bytes.
static int inflate_all(const uint8_t *src, size_t n, uint8_t *dst, size_t want) {
    if (want == 0) return 1;
    z_stream z;
    memset(&z, 0, sizeof z);
    if (inflateInit(&z) != Z_OK) return 0;
    z.next_in = (Bytef *)src;
    z.avail_in = (uInt)n;
    z.next_out = dst;
    z.avail_out = (uInt)want;
    int rc = inflate(&z, Z_FINISH);
    size_t got = want - z.avail_out;
    inflateEnd(&z);
    return (rc == Z_STREAM_END || rc == Z_OK || rc == Z_BUF_ERROR) && got == want;
}

/// Undoes ZIP-with-prediction for one row of `w` samples of `depth` bits.
static void unpredict_row(uint8_t *row, int w, int depth) {
    if (depth == 8) {
        for (int x = 1; x < w; ++x) row[x] = (uint8_t)(row[x] + row[x - 1]);
    } else if (depth == 16) {
        uint16_t prev = (uint16_t)((row[0] << 8) | row[1]);
        for (int x = 1; x < w; ++x) {
            uint16_t v = (uint16_t)(((row[2 * x] << 8) | row[2 * x + 1]) + prev);
            row[2 * x] = (uint8_t)(v >> 8);
            row[2 * x + 1] = (uint8_t)v;
            prev = v;
        }
    } else if (depth == 32) {
        // Bytes delta-coded across the row, then stored byte plane by byte
        // plane (all first bytes, all second bytes...).
        size_t n = (size_t)w * 4;
        for (size_t i = 1; i < n; ++i) row[i] = (uint8_t)(row[i] + row[i - 1]);
        uint8_t *tmp = (uint8_t *)malloc(n);
        if (!tmp) return;
        for (int x = 0; x < w; ++x)
            for (int k = 0; k < 4; ++k) tmp[(size_t)x * 4 + k] = row[(size_t)k * w + x];
        memcpy(row, tmp, n);
        free(tmp);
    }
}

/// One sample of `depth` bits (big-endian) as 0...255.
static inline uint8_t sample8(const uint8_t *row, int x, int depth) {
    if (depth == 8) return row[x];
    if (depth == 16) {
        unsigned v = ((unsigned)row[2 * x] << 8) | row[2 * x + 1];
        return (uint8_t)((v + 128) / 257);
    }
    if (depth == 32) {
        const uint8_t *q = row + 4 * x;
        uint32_t bits = ((uint32_t)q[0] << 24) | ((uint32_t)q[1] << 16) | ((uint32_t)q[2] << 8) | q[3];
        float f;
        memcpy(&f, &bits, 4);
        // 32-bit documents hold linear light.
        if (!(f > 0.0f)) return 0;
        if (f >= 1.0f) return 255;
        float s = f <= 0.0031308f ? f * 12.92f : 1.055f * powf(f, 1.0f / 2.4f) - 0.055f;
        return (uint8_t)(s * 255.0f + 0.5f);
    }
    return 0;
}

/// Planes of `count` channels, each w x h samples, compressed as
/// `compression` in src[0, n) (after the compression field), into 8-bit
/// planes `out[c]` (w * h each; NULL skips a channel). Rows' byte counts
/// for RLE come first, for every channel (`counts4`: 4 bytes each, .psb).
static int decode_planes(const uint8_t *src, size_t n, int compression, int w, int h, int depth, int count,
                         int counts4, uint8_t **out) {
    if (w <= 0 || h <= 0) return 1;
    size_t rowBytes = (size_t)w * (size_t)depth / 8;
    if (depth == 1) return 0;
    uint8_t *row = (uint8_t *)malloc(rowBytes ? rowBytes : 1);
    if (!row) return 0;
    int ok = 1;
    if (compression == 0) {
        if ((uint64_t)rowBytes * h * count > n) { ok = 0; goto done; }
        for (int c = 0; c < count; ++c)
            for (int y = 0; y < h; ++y) {
                const uint8_t *s = src + ((size_t)c * h + y) * rowBytes;
                if (out[c]) for (int x = 0; x < w; ++x) out[c][(size_t)y * w + x] = sample8(s, x, depth);
            }
    } else if (compression == 1) {
        size_t rows = (size_t)h * count, cw = counts4 ? 4 : 2;
        if (rows * cw > n) { ok = 0; goto done; }
        size_t at = rows * cw;
        for (int c = 0; c < count && ok; ++c)
            for (int y = 0; y < h; ++y) {
                size_t i = (size_t)c * h + y;
                const uint8_t *q = src + i * cw;
                size_t k = counts4 ? (((size_t)q[0] << 24) | ((size_t)q[1] << 16) | ((size_t)q[2] << 8) | q[3])
                                   : (((size_t)q[0] << 8) | q[1]);
                if (k > n - at || !unpack_bits(src + at, k, row, rowBytes)) { ok = 0; break; }
                at += k;
                if (out[c]) for (int x = 0; x < w; ++x) out[c][(size_t)y * w + x] = sample8(row, x, depth);
            }
    } else if (compression == 2 || compression == 3) {
        size_t total = rowBytes * (size_t)h * count;
        uint8_t *all = (uint8_t *)malloc(total ? total : 1);
        if (!all || !inflate_all(src, n, all, total)) { free(all); ok = 0; goto done; }
        for (int c = 0; c < count; ++c)
            for (int y = 0; y < h; ++y) {
                uint8_t *s = all + ((size_t)c * h + y) * rowBytes;
                if (compression == 3) unpredict_row(s, w, depth);
                if (out[c]) for (int x = 0; x < w; ++x) out[c][(size_t)y * w + x] = sample8(s, x, depth);
            }
        free(all);
    } else {
        ok = 0;
    }
done:
    free(row);
    return ok;
}

// MARK: - Layers

typedef struct {
    int16_t id;
    uint64_t length;
} ChannelInfo;

typedef struct {
    PSDLayer out;
    int32_t top, left, bottom, right;
    int channelCount;
    ChannelInfo channels[64];
    uint8_t clipping;
    // The pixel mask (channel -2), and the "real" one (-3) Photoshop keeps
    // beside a vector mask.
    int32_t mTop, mLeft, mBottom, mRight;
    uint8_t mDefault, mDisabled;
    int32_t rTop, rLeft, rBottom, rRight;
    uint8_t rDefault, rDisabled;
    uint8_t fill;
} Record;

static int is_long_key(uint32_t key) {
    static const char *keys[] = {"LMsk", "Lr16", "Lr32", "Layr", "Mt16", "Mt32", "Mtrn", "Alph",
                                 "FMsk", "lnk2", "FEid", "FXid", "PxSD"};
    for (size_t i = 0; i < sizeof keys / sizeof keys[0]; ++i)
        if (key == fourcc(keys[i])) return 1;
    return 0;
}

/// Steps over a few bytes of padding before a tagged block's signature.
static int at_signature(Reader *r, size_t end) {
    for (int k = 0; k < 4; ++k) {
        if (r->at + 4 > end) return 0;
        uint32_t sig = ((uint32_t)r->p[r->at] << 24) | ((uint32_t)r->p[r->at + 1] << 16) |
                       ((uint32_t)r->p[r->at + 2] << 8) | r->p[r->at + 3];
        if (sig == fourcc("8BIM") || sig == fourcc("8B64")) return 1;
        r->at += 1;
    }
    return 0;
}

static char *utf8_from_utf16(const uint16_t *s, size_t n) {
    char *out = (char *)malloc(n * 3 + 1);
    if (!out) return NULL;
    size_t o = 0;
    for (size_t i = 0; i < n; ++i) {
        uint32_t c = s[i];
        if (c >= 0xD800 && c < 0xDC00 && i + 1 < n && s[i + 1] >= 0xDC00 && s[i + 1] < 0xE000) {
            c = 0x10000 + ((c - 0xD800) << 10) + (s[i + 1] - 0xDC00);
            ++i;
        }
        if (c == 0) break;
        if (c < 0x80) out[o++] = (char)c;
        else if (c < 0x800) { out[o++] = (char)(0xC0 | (c >> 6)); out[o++] = (char)(0x80 | (c & 0x3F)); }
        else if (c < 0x10000) {
            out[o++] = (char)(0xE0 | (c >> 12)); out[o++] = (char)(0x80 | ((c >> 6) & 0x3F));
            out[o++] = (char)(0x80 | (c & 0x3F));
        } else {
            out[o++] = (char)(0xF0 | (c >> 18)); out[o++] = (char)(0x80 | ((c >> 12) & 0x3F));
            out[o++] = (char)(0x80 | ((c >> 6) & 0x3F)); out[o++] = (char)(0x80 | (c & 0x3F));
        }
    }
    out[o] = 0;
    return out;
}

/// A Pascal name (Mac Roman; bytes over 127 kept only if they read as UTF-8).
static char *name_from_pascal(const uint8_t *s, size_t n) {
    char *out = (char *)malloc(n * 2 + 1);
    if (!out) return NULL;
    size_t o = 0;
    for (size_t i = 0; i < n; ++i) {
        uint8_t c = s[i];
        if (c < 0x80) out[o++] = (char)c;
        else { out[o++] = (char)(0xC0 | (c >> 6)); out[o++] = (char)(0x80 | (c & 0x3F)); }
    }
    out[o] = 0;
    return out;
}

static void read_mask_block(Reader *r, Record *rec) {
    uint32_t n = u32(r);
    size_t end = r->at + n;
    if (n >= 18) {
        rec->mTop = (int32_t)u32(r); rec->mLeft = (int32_t)u32(r);
        rec->mBottom = (int32_t)u32(r); rec->mRight = (int32_t)u32(r);
        rec->mDefault = u8(r);
        uint8_t flags = u8(r);
        rec->mDisabled = (flags & 0x02) ? 1 : 0;
        rec->rTop = rec->mTop; rec->rLeft = rec->mLeft; rec->rBottom = rec->mBottom; rec->rRight = rec->mRight;
        rec->rDefault = rec->mDefault; rec->rDisabled = rec->mDisabled;
        if (n == 20) {
            // Two bytes of padding.
        } else {
            if (flags & 0x10) {
                uint8_t params = u8(r);
                if (params & 1) skip(r, 1);
                if (params & 2) skip(r, 8);
                if (params & 4) skip(r, 1);
                if (params & 8) skip(r, 8);
            }
            if (r->at + 18 <= end) {
                uint8_t realFlags = u8(r);
                rec->rDefault = u8(r);
                rec->rDisabled = (realFlags & 0x02) ? 1 : 0;
                rec->rTop = (int32_t)u32(r); rec->rLeft = (int32_t)u32(r);
                rec->rBottom = (int32_t)u32(r); rec->rRight = (int32_t)u32(r);
            }
        }
    }
    if (r->ok) seek(r, end);
}

static int read_record(Reader *r, Record *rec) {
    memset(rec, 0, sizeof *rec);
    rec->fill = 255;
    rec->top = (int32_t)u32(r); rec->left = (int32_t)u32(r);
    rec->bottom = (int32_t)u32(r); rec->right = (int32_t)u32(r);
    rec->channelCount = u16(r);
    if (rec->channelCount > 64) return 0;
    for (int c = 0; c < rec->channelCount; ++c) {
        rec->channels[c].id = (int16_t)u16(r);
        rec->channels[c].length = len(r);
    }
    if (u32(r) != fourcc("8BIM")) return 0;
    rec->out.blend = u32(r);
    rec->out.opacity = u8(r);
    rec->clipping = u8(r);
    uint8_t flags = u8(r);
    rec->out.hidden = (flags & 0x02) ? 1 : 0;
    u8(r);
    uint32_t extra = u32(r);
    if (!r->ok || extra > r->n - r->at) return 0;
    size_t end = r->at + extra;
    read_mask_block(r, rec);
    uint32_t ranges = u32(r);
    skip(r, ranges);
    uint8_t nameLength = u8(r);
    if (!need(r, nameLength)) return 0;
    rec->out.name = name_from_pascal(r->p + r->at, nameLength);
    // Padded so the name and its length byte take a multiple of 4.
    skip(r, nameLength + ((4 - (nameLength + 1) % 4) % 4));
    while (r->ok && at_signature(r, end)) {
        u32(r);
        uint32_t key = u32(r);
        uint64_t n = (r->big && is_long_key(key)) ? u64(r) : u32(r);
        if (!r->ok || n > end - r->at) break;
        size_t start = r->at;
        if (key == fourcc("luni") && n >= 4) {
            uint32_t chars = u32(r);
            if ((uint64_t)chars * 2 <= n - 4) {
                uint16_t *s = (uint16_t *)malloc((size_t)chars * 2 + 2);
                if (s) {
                    for (uint32_t i = 0; i < chars; ++i) s[i] = u16(r);
                    char *name = utf8_from_utf16(s, chars);
                    free(s);
                    if (name) { free(rec->out.name); rec->out.name = name; }
                }
            }
        } else if ((key == fourcc("lsct") || key == fourcc("lsdk")) && n >= 4) {
            uint32_t type = u32(r);
            if (type >= 1 && type <= 3) rec->out.kind = (uint8_t)type;
            if (n >= 12 && type != 3) {
                if (u32(r) == fourcc("8BIM")) rec->out.blend = u32(r);
            }
        } else if (key == fourcc("iOpa") && n >= 1) {
            rec->fill = u8(r);
        }
        seek(r, start + n);
    }
    if (!r->ok) return 0;
    seek(r, end);
    rec->out.opacity = (uint8_t)((rec->out.opacity * (unsigned)rec->fill + 127) / 255);
    if (!rec->out.name) rec->out.name = name_from_pascal((const uint8_t *)"", 0);
    return r->ok;
}

/// Colour planes as RGB: `mode` 1 grayscale, 3 RGB, 4 CMYK (stored as
/// 255 - ink).
static void to_rgb(int mode, uint8_t **planes, size_t i, uint8_t *rgb) {
    if (mode == 1) {
        uint8_t g = planes[0] ? planes[0][i] : 0;
        rgb[0] = rgb[1] = rgb[2] = g;
    } else if (mode == 4) {
        unsigned k = planes[3] ? planes[3][i] : 255;
        for (int c = 0; c < 3; ++c) {
            unsigned v = planes[c] ? planes[c][i] : 255;
            rgb[c] = (uint8_t)((v * k + 127) / 255);
        }
    } else {
        for (int c = 0; c < 3; ++c) rgb[c] = planes[c] ? planes[c][i] : 0;
    }
}

static int colour_channels(int mode) { return mode == 1 ? 1 : mode == 4 ? 4 : 3; }

/// Reads one layer's channel data (the reader at its first channel) into
/// rec->out.rgba, applying its pixel mask.
static int read_layer_pixels(Reader *r, Record *rec, int depth, int mode) {
    int w = rec->right - rec->left, h = rec->bottom - rec->top;
    if (w < 0 || h < 0 || (int64_t)w * h > (int64_t)1 << 30) return 0;
    rec->out.left = rec->left;
    rec->out.top = rec->top;
    rec->out.width = w;
    rec->out.height = h;
    size_t px = (size_t)w * h;
    uint8_t *planes[4] = {0, 0, 0, 0};
    uint8_t *alpha = NULL, *mask = NULL;
    int maskW = 0, maskH = 0, maskL = 0, maskT = 0, maskDefault = 255, haveMask = 0;
    int ok = 1;
    for (int c = 0; c < rec->channelCount && ok; ++c) {
        ChannelInfo ch = rec->channels[c];
        if (ch.length < 2 || ch.length > r->n - r->at) { ok = 0; break; }
        size_t start = r->at;
        int compression = u16(r);
        int cw = w, chh = h;
        uint8_t **target = NULL;
        uint8_t *plane = NULL;
        int maskKind = 0;
        if (ch.id >= 0 && ch.id < colour_channels(mode) && px > 0) {
            target = &planes[ch.id];
        } else if (ch.id == -1 && px > 0) {
            target = &alpha;
        } else if ((ch.id == -2 && !rec->mDisabled) || (ch.id == -3 && !rec->rDisabled)) {
            int real = ch.id == -3;
            cw = (real ? rec->rRight - rec->rLeft : rec->mRight - rec->mLeft);
            chh = (real ? rec->rBottom - rec->rTop : rec->mBottom - rec->mTop);
            if (cw > 0 && chh > 0 && (int64_t)cw * chh <= (int64_t)1 << 30 && (!haveMask || real)) {
                target = &mask;
                maskKind = real ? 2 : 1;
            }
        }
        if (target) {
            plane = (uint8_t *)calloc((size_t)cw * chh, 1);
            if (!plane) { ok = 0; break; }
            uint8_t *outs[1] = {plane};
            if (!decode_planes(r->p + r->at, (size_t)(start + ch.length - r->at), compression, cw, chh, depth, 1,
                               r->big, outs)) {
                free(plane);
                ok = 0;
                break;
            }
            if (maskKind) {
                free(mask);
                haveMask = 1;
                maskW = cw; maskH = chh;
                maskL = maskKind == 2 ? rec->rLeft : rec->mLeft;
                maskT = maskKind == 2 ? rec->rTop : rec->mTop;
                maskDefault = maskKind == 2 ? rec->rDefault : rec->mDefault;
                mask = plane;
            } else {
                free(*target);
                *target = plane;
            }
        }
        seek(r, start + ch.length);
        if (!r->ok) ok = 0;
    }
    if (ok && px > 0) {
        uint8_t *rgba = (uint8_t *)malloc(px * 4);
        if (!rgba) ok = 0;
        else {
            for (int y = 0; y < h; ++y)
                for (int x = 0; x < w; ++x) {
                    size_t i = (size_t)y * w + x;
                    to_rgb(mode, planes, i, rgba + i * 4);
                    unsigned a = alpha ? alpha[i] : 255;
                    if (haveMask) {
                        int mx = rec->left + x - maskL, my = rec->top + y - maskT;
                        unsigned m = (mx >= 0 && my >= 0 && mx < maskW && my < maskH)
                                         ? mask[(size_t)my * maskW + mx] : (unsigned)maskDefault;
                        a = (a * m + 127) / 255;
                    }
                    rgba[i * 4 + 3] = (uint8_t)a;
                }
            rec->out.rgba = rgba;
        }
    }
    for (int c = 0; c < 4; ++c) free(planes[c]);
    free(alpha);
    free(mask);
    return ok;
}

/// Clipped layers (clipping 1) show only where their base (the nearest
/// unclipped pixel layer below, in the same folder) has alpha.
static void apply_clipping(Record *recs, int count) {
    int base = -1;
    for (int i = 0; i < count; ++i) {
        PSDLayer *L = &recs[i].out;
        if (L->kind != PSD_LAYER_PIXELS) { base = -1; continue; }
        if (!recs[i].clipping) { base = i; continue; }
        if (base < 0 || !L->rgba) continue;
        PSDLayer *B = &recs[base].out;
        for (int y = 0; y < L->height; ++y)
            for (int x = 0; x < L->width; ++x) {
                int bx = L->left + x - B->left, by = L->top + y - B->top;
                unsigned ba = (B->rgba && bx >= 0 && by >= 0 && bx < B->width && by < B->height)
                                  ? B->rgba[((size_t)by * B->width + bx) * 4 + 3] : 0;
                uint8_t *a = &L->rgba[((size_t)y * L->width + x) * 4 + 3];
                *a = (uint8_t)((*a * ba + 127) / 255);
            }
    }
}

/// Layer info from its layer count to `end`. 1 on success.
static int read_layer_info(Reader *r, size_t end, int depth, int mode, PSDDocument *doc, int *negative) {
    int16_t count = (int16_t)u16(r);
    if (!r->ok) return 0;
    *negative = count < 0;
    int n = count < 0 ? -count : count;
    if (n == 0) return 1;
    Record *recs = (Record *)calloc((size_t)n, sizeof(Record));
    if (!recs) return 0;
    int ok = 1;
    for (int i = 0; i < n && ok; ++i) ok = read_record(r, &recs[i]);
    for (int i = 0; i < n && ok; ++i) ok = read_layer_pixels(r, &recs[i], depth, mode);
    if (ok && r->at > end) ok = 0;
    if (ok) {
        apply_clipping(recs, n);
        doc->layers = (PSDLayer *)calloc((size_t)n, sizeof(PSDLayer));
        if (!doc->layers) ok = 0;
        else {
            for (int i = 0; i < n; ++i) doc->layers[i] = recs[i].out;
            doc->layerCount = n;
        }
    }
    if (!ok) {
        for (int i = 0; i < n; ++i) { free(recs[i].out.name); free(recs[i].out.rgba); }
    }
    free(recs);
    return ok;
}

// MARK: - Reading

int psd_read(const uint8_t *data, size_t length, PSDDocument *out, char *error, size_t errorLength) {
    memset(out, 0, sizeof *out);
    Reader r = {data, length, 0, 1, 0};
    if (u32(&r) != fourcc("8BPS")) { fail(error, errorLength, "This is not a Photoshop file."); return 0; }
    int version = u16(&r);
    if (version != 1 && version != 2) { fail(error, errorLength, "This Photoshop version (%d) can't be read.", version); return 0; }
    r.big = version == 2;
    skip(&r, 6);
    int channels = u16(&r);
    int64_t height = u32(&r), width = u32(&r);
    int depth = u16(&r), mode = u16(&r);
    if (!r.ok || width <= 0 || height <= 0 || width > 300000 || height > 300000) {
        fail(error, errorLength, "The file is damaged (its size can't be read).");
        return 0;
    }
    if (depth != 8 && depth != 16 && depth != 32) {
        fail(error, errorLength, "Documents of %d bits per channel can't be read.", depth);
        return 0;
    }
    if (mode != 1 && mode != 3 && mode != 4) {
        static const char *names[] = {"Bitmap", "Grayscale", "Indexed", "RGB", "CMYK", "?", "?", "Multichannel",
                                      "Duotone", "Lab"};
        fail(error, errorLength, "%s documents can't be read; save it as RGB.",
             mode >= 0 && mode < 10 ? names[mode] : "This colour mode's");
        return 0;
    }
    out->width = (int32_t)width;
    out->height = (int32_t)height;

    skip(&r, u32(&r));   // colour mode data
    skip(&r, u32(&r));   // image resources
    uint64_t layerSection = len(&r);
    if (!r.ok || layerSection > r.n - r.at) { fail(error, errorLength, "The file is damaged."); return 0; }
    size_t sectionEnd = r.at + (size_t)layerSection;
    int negative = 0;
    if (layerSection > 0) {
        uint64_t infoLength = len(&r);
        size_t infoStart = r.at;
        if (!r.ok || infoLength > sectionEnd - infoStart) { fail(error, errorLength, "The file is damaged."); return 0; }
        if (infoLength > 0) {
            if (!read_layer_info(&r, infoStart + infoLength, depth, mode, out, &negative)) {
                psd_free(out);
                fail(error, errorLength, "The layers are damaged and can't be read.");
                return 0;
            }
        }
        seek(&r, infoStart + infoLength);
        // The global layer mask, then tagged blocks: 16- and 32-bit
        // documents keep their layers in Lr16 / Lr32 here.
        uint32_t globalMask = u32(&r);
        skip(&r, globalMask);
        while (r.ok && out->layerCount == 0 && at_signature(&r, sectionEnd)) {
            u32(&r);
            uint32_t key = u32(&r);
            uint64_t n = (r.big && is_long_key(key)) ? u64(&r) : u32(&r);
            if (!r.ok || n > sectionEnd - r.at) break;
            size_t start = r.at;
            if ((key == fourcc("Lr16") || key == fourcc("Lr32") || key == fourcc("Layr")) && n > 2) {
                if (!read_layer_info(&r, start + (size_t)n, depth, mode, out, &negative)) {
                    psd_free(out);
                    fail(error, errorLength, "The layers are damaged and can't be read.");
                    return 0;
                }
            }
            r.ok = 1;
            seek(&r, start + (size_t)n);
        }
        r.ok = 1;
        seek(&r, sectionEnd);
    }

    // The merged image.
    if (r.ok && r.at + 2 <= r.n) {
        int compression = u16(&r);
        int colours = colour_channels(mode);
        int count = channels < colours ? channels : colours + (channels > colours ? 1 : 0);
        uint8_t *planes[5] = {0, 0, 0, 0, 0};
        size_t px = (size_t)width * (size_t)height;
        int ok = 1;
        for (int c = 0; c < count && ok; ++c) {
            planes[c] = (uint8_t *)calloc(px, 1);
            if (!planes[c]) ok = 0;
        }
        // RLE row counts cover every channel in the file, read or not.
        if (ok && count < channels) {
            uint8_t **all = (uint8_t **)calloc((size_t)channels, sizeof(uint8_t *));
            if (!all) ok = 0;
            else {
                for (int c = 0; c < count; ++c) all[c] = planes[c];
                ok = decode_planes(r.p + r.at, r.n - r.at, compression, (int)width, (int)height, depth, channels,
                                   r.big, all);
                free(all);
            }
        } else if (ok) {
            ok = decode_planes(r.p + r.at, r.n - r.at, compression, (int)width, (int)height, depth, count, r.big,
                               planes);
        }
        if (ok) {
            uint8_t *rgba = (uint8_t *)malloc(px * 4);
            if (rgba) {
                // The first channel past the colours is the merged
                // transparency when the layer count says so.
                uint8_t *alpha = (negative && count > colours) ? planes[colours] : NULL;
                for (size_t i = 0; i < px; ++i) {
                    uint8_t *q = rgba + i * 4;
                    to_rgb(mode, planes, i, q);
                    q[3] = alpha ? alpha[i] : 255;
                    // Undo the white matte Photoshop puts under the merged
                    // colours.
                    if (alpha && q[3] < 255) {
                        unsigned a = q[3];
                        for (int c = 0; c < 3; ++c) {
                            int v = a ? (int)(((int)q[c] - (int)(255 - a)) * 255 + (int)a / 2) / (int)a : 0;
                            q[c] = (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
                        }
                    }
                }
                out->composite = rgba;
            }
        }
        for (int c = 0; c < 5; ++c) free(planes[c]);
    }
    if (out->layerCount == 0 && !out->composite) {
        fail(error, errorLength, "The file holds no picture that can be read.");
        psd_free(out);
        return 0;
    }
    return 1;
}

void psd_free(PSDDocument *doc) {
    if (!doc) return;
    for (int i = 0; i < doc->layerCount; ++i) {
        free(doc->layers[i].name);
        free(doc->layers[i].rgba);
    }
    free(doc->layers);
    free(doc->composite);
    doc->layers = NULL;
    doc->composite = NULL;
    doc->layerCount = 0;
}

// MARK: - Writing

typedef struct {
    uint8_t *p;
    size_t n, cap;
    int ok;
} Writer;

static void grow(Writer *w, size_t k) {
    if (!w->ok) return;
    if (w->n + k <= w->cap) return;
    size_t cap = w->cap ? w->cap : 1 << 16;
    while (cap < w->n + k) cap *= 2;
    uint8_t *p = (uint8_t *)realloc(w->p, cap);
    if (!p) { w->ok = 0; return; }
    w->p = p;
    w->cap = cap;
}

static void put(Writer *w, const void *s, size_t k) {
    grow(w, k);
    if (!w->ok) return;
    memcpy(w->p + w->n, s, k);
    w->n += k;
}

static void w8(Writer *w, uint8_t v) { put(w, &v, 1); }
static void w16(Writer *w, uint16_t v) { uint8_t b[2] = {(uint8_t)(v >> 8), (uint8_t)v}; put(w, b, 2); }
static void w32(Writer *w, uint32_t v) {
    uint8_t b[4] = {(uint8_t)(v >> 24), (uint8_t)(v >> 16), (uint8_t)(v >> 8), (uint8_t)v};
    put(w, b, 4);
}
static void wkey(Writer *w, const char *s) { put(w, s, 4); }

/// Writes a 4-byte big-endian value at an earlier place.
static void patch32(Writer *w, size_t at, uint32_t v) {
    if (!w->ok) return;
    w->p[at] = (uint8_t)(v >> 24); w->p[at + 1] = (uint8_t)(v >> 16);
    w->p[at + 2] = (uint8_t)(v >> 8); w->p[at + 3] = (uint8_t)v;
}

static void pad_to(Writer *w, size_t from, size_t multiple) {
    while ((w->n - from) % multiple) w8(w, 0);
}

/// PackBits of `n` bytes into `out` (room for n + n / 128 + 1); returns the length.
static size_t pack_bits(const uint8_t *s, size_t n, uint8_t *out) {
    size_t i = 0, o = 0;
    while (i < n) {
        // A run of three or more of one byte packs; anything else is literal.
        size_t run = 1;
        while (i + run < n && run < 128 && s[i + run] == s[i]) ++run;
        if (run >= 3) {
            out[o++] = (uint8_t)(257 - run);
            out[o++] = s[i];
            i += run;
            continue;
        }
        size_t start = i, lit = 0;
        while (i < n && lit < 128) {
            if (i + 2 < n && s[i] == s[i + 1] && s[i] == s[i + 2]) break;
            ++i;
            ++lit;
        }
        out[o++] = (uint8_t)(lit - 1);
        memcpy(out + o, s + start, lit);
        o += lit;
    }
    return o;
}

/// One channel (`channel` of interleaved RGBA, or all 255 when `rgba` is
/// NULL) of a w x h image, RLE: its compression field, its rows' byte
/// counts, its rows. Returns the bytes written, or 0 for a failure.
static size_t write_rle_channel(Writer *w, const uint8_t *rgba, int width, int height, int channel) {
    size_t start = w->n;
    w16(w, 1);
    size_t counts = w->n;
    for (int y = 0; y < height; ++y) w16(w, 0);
    uint8_t *row = (uint8_t *)malloc((size_t)width + 1);
    uint8_t *packed = (uint8_t *)malloc((size_t)width + (size_t)width / 128 + 2);
    if (!row || !packed) { free(row); free(packed); w->ok = 0; return 0; }
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) row[x] = rgba ? rgba[((size_t)y * width + x) * 4 + channel] : 255;
        size_t k = pack_bits(row, (size_t)width, packed);
        put(w, packed, k);
        if (w->ok) { w->p[counts + 2 * y] = (uint8_t)(k >> 8); w->p[counts + 2 * y + 1] = (uint8_t)k; }
    }
    free(row);
    free(packed);
    return w->ok ? w->n - start : 0;
}

static void write_pascal_name(Writer *w, const char *name) {
    // Mac Roman: ASCII as is, anything else as '?' (the full name goes in luni).
    uint8_t b[256];
    size_t n = 0;
    for (const uint8_t *s = (const uint8_t *)name; *s && n < 255; ++s) {
        if (*s < 0x80) b[n++] = *s;
        else if ((*s & 0xC0) != 0x80) b[n++] = '?';
    }
    w8(w, (uint8_t)n);
    put(w, b, n);
    size_t used = n + 1;
    while (used % 4) { w8(w, 0); ++used; }
}

/// UTF-8 to UTF-16 code units (malloc'd), their count in *count.
static uint16_t *utf16_from_utf8(const char *s, size_t *count) {
    size_t n = strlen(s);
    uint16_t *out = (uint16_t *)malloc((n + 1) * 2 * sizeof(uint16_t));
    size_t o = 0;
    if (!out) { *count = 0; return NULL; }
    const uint8_t *p = (const uint8_t *)s;
    while (*p) {
        uint32_t c;
        if (*p < 0x80) c = *p++;
        else if ((*p & 0xE0) == 0xC0 && (p[1] & 0xC0) == 0x80) { c = ((uint32_t)(p[0] & 0x1F) << 6) | (p[1] & 0x3F); p += 2; }
        else if ((*p & 0xF0) == 0xE0 && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80) {
            c = ((uint32_t)(p[0] & 0x0F) << 12) | ((uint32_t)(p[1] & 0x3F) << 6) | (p[2] & 0x3F);
            p += 3;
        } else if ((*p & 0xF8) == 0xF0 && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80 && (p[3] & 0xC0) == 0x80) {
            c = ((uint32_t)(p[0] & 0x07) << 18) | ((uint32_t)(p[1] & 0x3F) << 12) | ((uint32_t)(p[2] & 0x3F) << 6) |
                (p[3] & 0x3F);
            p += 4;
        } else { c = '?'; ++p; }
        if (c >= 0x10000) {
            c -= 0x10000;
            out[o++] = (uint16_t)(0xD800 + (c >> 10));
            out[o++] = (uint16_t)(0xDC00 + (c & 0x3FF));
        } else {
            out[o++] = (uint16_t)c;
        }
    }
    *count = o;
    return out;
}

uint8_t *psd_write(const PSDDocument *doc, size_t *outLength) {
    if (!doc || doc->width <= 0 || doc->height <= 0 || !doc->composite || doc->width > 30000 || doc->height > 30000)
        return NULL;
    Writer w = {NULL, 0, 0, 1};
    // Header: RGB, 8 bits, four channels when there are layers (the fourth
    // is the merged picture's transparency, as a negative layer count
    // says). A flat file has three: Photoshop would read a fourth as a
    // saved selection, not as transparency.
    int planesOut = doc->layerCount > 0 ? 4 : 3;
    wkey(&w, "8BPS");
    w16(&w, 1);
    for (int i = 0; i < 6; ++i) w8(&w, 0);
    w16(&w, (uint16_t)planesOut);
    w32(&w, (uint32_t)doc->height);
    w32(&w, (uint32_t)doc->width);
    w16(&w, 8);
    w16(&w, 3);
    w32(&w, 0);   // colour mode data
    w32(&w, 0);   // image resources

    // Layer and mask information.
    size_t sectionAt = w.n;
    w32(&w, 0);
    size_t infoAt = w.n;
    w32(&w, 0);
    int n = doc->layerCount;
    w16(&w, (uint16_t)(int16_t)(n > 0 ? -n : 0));
    // Each record's channel lengths are filled in once its data is written.
    size_t *lengthAt = (size_t *)calloc((size_t)(n > 0 ? n : 1) * 4, sizeof(size_t));
    if (!lengthAt) { free(w.p); return NULL; }
    static const int16_t ids[4] = {-1, 0, 1, 2};
    for (int i = 0; i < n; ++i) {
        const PSDLayer *L = &doc->layers[i];
        int pixels = L->kind == PSD_LAYER_PIXELS && L->rgba && L->width > 0 && L->height > 0;
        int32_t top = pixels ? L->top : 0, left = pixels ? L->left : 0;
        w32(&w, (uint32_t)top);
        w32(&w, (uint32_t)left);
        w32(&w, (uint32_t)(pixels ? L->top + L->height : 0));
        w32(&w, (uint32_t)(pixels ? L->left + L->width : 0));
        w16(&w, 4);
        for (int c = 0; c < 4; ++c) {
            w16(&w, (uint16_t)ids[c]);
            lengthAt[i * 4 + c] = w.n;
            w32(&w, 2);
        }
        wkey(&w, "8BIM");
        uint32_t blend = L->blend ? L->blend : fourcc("norm");
        if (L->kind == PSD_LAYER_FOLDER_END) blend = fourcc("norm");
        w32(&w, blend);
        w8(&w, L->opacity);
        w8(&w, 0);
        // Visible unless hidden; bit 3 says bit 4 means something; bit 4
        // marks a folder's end (its pixels don't count).
        uint8_t flags = (uint8_t)((L->hidden ? 0x02 : 0) | 0x08 | (L->kind == PSD_LAYER_FOLDER_END ? 0x10 : 0));
        w8(&w, flags);
        w8(&w, 0);
        size_t extraAt = w.n;
        w32(&w, 0);
        w32(&w, 0);   // no mask
        w32(&w, 0);   // no blending ranges
        const char *name = L->kind == PSD_LAYER_FOLDER_END ? "</Layer group>" : (L->name ? L->name : "");
        write_pascal_name(&w, name);
        // The full name.
        size_t units = 0;
        uint16_t *u = utf16_from_utf8(name, &units);
        wkey(&w, "8BIM");
        wkey(&w, "luni");
        uint32_t body = 4 + (uint32_t)units * 2;
        uint32_t padded = (body + 3) & ~3u;
        w32(&w, padded);
        w32(&w, (uint32_t)units);
        for (size_t k = 0; k < units; ++k) w16(&w, u ? u[k] : 0);
        for (uint32_t k = body; k < padded; ++k) w8(&w, 0);
        free(u);
        if (L->kind != PSD_LAYER_PIXELS) {
            wkey(&w, "8BIM");
            wkey(&w, "lsct");
            if (L->kind == PSD_LAYER_FOLDER_END) {
                w32(&w, 4);
                w32(&w, 3);
            } else {
                w32(&w, 12);
                w32(&w, L->kind);
                wkey(&w, "8BIM");
                w32(&w, L->blend ? L->blend : fourcc("pass"));
            }
        }
        if (w.ok) patch32(&w, extraAt, (uint32_t)(w.n - extraAt - 4));
    }
    for (int i = 0; i < n && w.ok; ++i) {
        const PSDLayer *L = &doc->layers[i];
        int pixels = L->kind == PSD_LAYER_PIXELS && L->rgba && L->width > 0 && L->height > 0;
        for (int c = 0; c < 4; ++c) {
            size_t k;
            if (pixels) {
                k = write_rle_channel(&w, L->rgba, L->width, L->height, c == 0 ? 3 : c - 1);
            } else {
                w16(&w, 0);
                k = 2;
            }
            if (w.ok) patch32(&w, lengthAt[i * 4 + c], (uint32_t)k);
        }
    }
    free(lengthAt);
    pad_to(&w, infoAt + 4, 4);
    if (w.ok) patch32(&w, infoAt, (uint32_t)(w.n - infoAt - 4));
    w32(&w, 0);   // global layer mask
    if (w.ok) patch32(&w, sectionAt, (uint32_t)(w.n - sectionAt - 4));

    // The merged picture: RGBA planes, RLE (every row count, then every row).
    w16(&w, 1);
    int W = doc->width, H = doc->height;
    size_t counts = w.n;
    for (int k = 0; k < planesOut * H; ++k) w16(&w, 0);
    uint8_t *row = (uint8_t *)malloc((size_t)W);
    uint8_t *packed = (uint8_t *)malloc((size_t)W + (size_t)W / 128 + 2);
    if (!row || !packed) w.ok = 0;
    for (int c = 0; c < planesOut && w.ok; ++c)
        for (int y = 0; y < H && w.ok; ++y) {
            // Photoshop keeps the merged colours matted with white where
            // the picture is see-through; its alpha stays as it is.
            for (int x = 0; x < W; ++x) {
                const uint8_t *q = doc->composite + ((size_t)y * W + x) * 4;
                if (c == 3 || planesOut == 3) { row[x] = q[c]; continue; }
                unsigned a = q[3];
                row[x] = (uint8_t)((q[c] * a + 255u * (255u - a) + 127u) / 255u);
            }
            size_t k = pack_bits(row, (size_t)W, packed);
            put(&w, packed, k);
            size_t at = counts + 2 * ((size_t)c * H + y);
            if (w.ok) { w.p[at] = (uint8_t)(k >> 8); w.p[at + 1] = (uint8_t)k; }
        }
    free(row);
    free(packed);
    if (!w.ok) { free(w.p); return NULL; }
    *outLength = w.n;
    return w.p;
}

void psd_free_bytes(uint8_t *bytes) { free(bytes); }
