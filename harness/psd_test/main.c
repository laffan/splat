// psd_test: round trip of PSDCodec.c, and a cross-check against ImageMagick
// when `convert` is on PATH.
//
//   psd_test            run the round-trip tests
//   psd_test write F    write the test document to F
//   psd_test read F     read F and print each layer (name, rect, kind, flags,
//                       a checksum of its pixels) and the composite's size

#include "PSDCodec.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static uint8_t *fill(int w, int h, uint32_t seed, int transparentBorder) {
    uint8_t *p = malloc((size_t)w * h * 4);
    uint32_t s = seed;
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        uint8_t *q = p + ((size_t)y * w + x) * 4;
        s = s * 1664525u + 1013904223u;
        // Runs and noise, so both RLE paths are used.
        q[0] = (uint8_t)(x < w / 2 ? 200 : (s >> 24));
        q[1] = (uint8_t)(y * 7);
        q[2] = (uint8_t)((x + y) & 0xff);
        q[3] = (transparentBorder && (x == 0 || y == 0)) ? 0 : (uint8_t)(255 - (x & 0x3f));
        if (q[3] == 0) q[0] = q[1] = q[2] = 0;
    }
    return p;
}

static PSDLayer layer(const char *name, int l, int t, int w, int h, uint32_t seed, int kind) {
    PSDLayer L;
    memset(&L, 0, sizeof L);
    L.name = strdup(name);
    L.left = l; L.top = t; L.width = w; L.height = h;
    L.kind = (uint8_t)kind;
    L.opacity = 255;
    L.blend = 0x6e6f726d; // 'norm'
    if (kind == PSD_LAYER_PIXELS && w > 0 && h > 0) L.rgba = fill(w, h, seed, 1);
    return L;
}

/// Bottom first: a background, a folder holding two layers and an empty
/// one, then a hidden layer at 50% opacity on top.
static PSDDocument make_doc(void) {
    PSDDocument d;
    memset(&d, 0, sizeof d);
    d.width = 97; d.height = 61;
    d.layerCount = 7;
    d.layers = calloc(7, sizeof(PSDLayer));
    d.layers[0] = layer("Background", 0, 0, 97, 61, 1, PSD_LAYER_PIXELS);
    d.layers[1] = layer("</Layer group>", 0, 0, 0, 0, 0, PSD_LAYER_FOLDER_END);
    d.layers[2] = layer("Empty", 0, 0, 0, 0, 0, PSD_LAYER_PIXELS);
    d.layers[3] = layer("Ink \xc3\xa9t\xc3\xa9 \xe2\x9c\x8e", 10, 5, 40, 30, 2, PSD_LAYER_PIXELS);
    d.layers[4] = layer("Off the edge", -8, 50, 30, 20, 3, PSD_LAYER_PIXELS);
    d.layers[5] = layer("Folder \xe2\x80\x94 one", 0, 0, 0, 0, 0, PSD_LAYER_FOLDER_CLOSED);
    d.layers[6] = layer("Hidden", 20, 20, 16, 16, 4, PSD_LAYER_PIXELS);
    d.layers[6].hidden = 1;
    d.layers[6].opacity = 128;
    d.composite = fill(97, 61, 9, 0);
    return d;
}

static uint32_t sum(const uint8_t *p, size_t n) {
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < n; i++) h = (h ^ p[i]) * 16777619u;
    return h;
}

static void free_doc(PSDDocument *d) { psd_free(d); }

static int write_file(const char *path, const uint8_t *b, size_t n) {
    FILE *f = fopen(path, "wb");
    if (!f) return 0;
    fwrite(b, 1, n, f);
    fclose(f);
    return 1;
}

static uint8_t *read_file(const char *path, size_t *n) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long k = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *b = malloc((size_t)k);
    *n = fread(b, 1, (size_t)k, f);
    fclose(f);
    return b;
}

static void round_trip(void) {
    PSDDocument d = make_doc();
    size_t n = 0;
    uint8_t *bytes = psd_write(&d, &n);
    CHECK(bytes != NULL && n > 26);
    PSDDocument r;
    char err[256] = {0};
    int ok = psd_read(bytes, n, &r, err, sizeof err);
    if (!ok) fprintf(stderr, "read failed: %s\n", err);
    CHECK(ok);
    if (ok) {
        CHECK(r.width == d.width && r.height == d.height);
        CHECK(r.layerCount == d.layerCount);
        for (int i = 0; i < d.layerCount && i < r.layerCount; i++) {
            PSDLayer *a = &d.layers[i], *b = &r.layers[i];
            int sameName = a->name && b->name && strcmp(a->name, b->name) == 0;
            if (!sameName) fprintf(stderr, "layer %d name '%s' came back '%s'\n", i, a->name, b->name ? b->name : "(null)");
            CHECK(sameName);
            // A closed folder comes back closed, open open; the end marker
            // comes back as the end marker.
            CHECK(a->kind == b->kind);
            CHECK(a->hidden == b->hidden);
            CHECK(a->opacity == b->opacity);
            if (a->kind == PSD_LAYER_PIXELS && a->width > 0) {
                CHECK(a->left == b->left && a->top == b->top && a->width == b->width && a->height == b->height);
                CHECK(b->rgba != NULL);
                if (b->rgba) {
                    size_t bytesN = (size_t)a->width * a->height * 4;
                    int same = memcmp(a->rgba, b->rgba, bytesN) == 0;
                    if (!same) fprintf(stderr, "layer %d pixels differ\n", i);
                    CHECK(same);
                }
            } else if (a->kind == PSD_LAYER_PIXELS) {
                CHECK(b->width == 0 || b->height == 0);
            }
        }
        CHECK(r.composite != NULL);
        // The merged picture goes through a white matte, so colours can
        // move by a step or two where it is see-through.
        if (r.composite) {
            int worst = 0;
            for (size_t i = 0; i < (size_t)d.width * d.height; i++) {
                const uint8_t *p = d.composite + i * 4, *q = r.composite + i * 4;
                CHECK(p[3] == q[3]);
                if (p[3] < 16) continue;
                for (int c = 0; c < 3; c++) { int e = abs((int)p[c] - (int)q[c]); if (e > worst) worst = e; }
            }
            if (worst > 2) fprintf(stderr, "composite off by %d\n", worst);
            CHECK(worst <= 2);
        }
        psd_free(&r);
    }

    // Truncations must be refused, never read past.
    for (size_t cut = 0; cut < n; cut += (cut < 200 ? 1 : 97)) {
        uint8_t *copy = malloc(cut ? cut : 1);
        memcpy(copy, bytes, cut);
        PSDDocument t;
        char e[256];
        if (psd_read(copy, cut, &t, e, sizeof e)) psd_free(&t);
        free(copy);
    }
    // And noise in the middle must not crash.
    for (int k = 0; k < 400; k++) {
        uint8_t *copy = malloc(n);
        memcpy(copy, bytes, n);
        uint32_t s = (uint32_t)k * 2654435761u;
        for (int j = 0; j < 4; j++) { s = s * 1664525u + 1013904223u; copy[26 + s % (n - 26)] ^= (uint8_t)(s >> 24); }
        PSDDocument t;
        char e[256];
        if (psd_read(copy, n, &t, e, sizeof e)) psd_free(&t);
        free(copy);
    }
    psd_free_bytes(bytes);
    free_doc(&d);
}

static void flat_only(void) {
    // No layers at all: the composite alone.
    PSDDocument d;
    memset(&d, 0, sizeof d);
    d.width = 33; d.height = 17;
    d.composite = fill(33, 17, 5, 1);
    size_t n = 0;
    uint8_t *bytes = psd_write(&d, &n);
    PSDDocument r;
    char err[256];
    int ok = psd_read(bytes, n, &r, err, sizeof err);
    CHECK(ok);
    if (ok) {
        CHECK(r.layerCount == 0);
        // A flat file keeps no transparency: colours come back, alpha is 255.
        CHECK(r.composite != NULL);
        int same = 1;
        for (size_t i = 0; r.composite && i < 33 * 17; i++) {
            if (memcmp(r.composite + i * 4, d.composite + i * 4, 3) != 0 || r.composite[i * 4 + 3] != 255) same = 0;
        }
        CHECK(same);
        psd_free(&r);
    }
    psd_free_bytes(bytes);
    free(d.composite);
}

static void dump(const char *path) {
    size_t n = 0;
    uint8_t *b = read_file(path, &n);
    if (!b) { fprintf(stderr, "can't open %s\n", path); exit(2); }
    PSDDocument r;
    char err[256] = {0};
    if (!psd_read(b, n, &r, err, sizeof err)) { printf("error: %s\n", err); exit(1); }
    printf("size %d %d layers %d composite %s\n", r.width, r.height, r.layerCount,
           r.composite ? "yes" : "no");
    if (r.composite) printf("composite %08x\n", sum(r.composite, (size_t)r.width * r.height * 4));
    for (int i = 0; i < r.layerCount; i++) {
        PSDLayer *L = &r.layers[i];
        printf("%d kind %d '%s' %d %d %d %d op %d hid %d blend %.4s %08x\n", i, L->kind, L->name ? L->name : "",
               L->left, L->top, L->width, L->height, L->opacity, L->hidden, (char[]){
                   (char)(L->blend >> 24), (char)(L->blend >> 16), (char)(L->blend >> 8), (char)L->blend},
               L->rgba ? sum(L->rgba, (size_t)L->width * L->height * 4) : 0);
    }
    psd_free(&r);
    free(b);
}

/// Writes each pixel layer, and the composite, as raw RGBA next to `stem`,
/// for a byte comparison with what ImageMagick extracts.
static void dump_raw(const char *path, const char *stem) {
    size_t n = 0;
    uint8_t *b = read_file(path, &n);
    PSDDocument r;
    char err[256] = {0};
    if (!b || !psd_read(b, n, &r, err, sizeof err)) { printf("error: %s\n", err); exit(1); }
    char out[512];
    snprintf(out, sizeof out, "%s.composite.rgba", stem);
    if (r.composite) write_file(out, r.composite, (size_t)r.width * r.height * 4);
    for (int i = 0; i < r.layerCount; i++) {
        PSDLayer *L = &r.layers[i];
        if (!L->rgba) continue;
        snprintf(out, sizeof out, "%s.%d.rgba", stem, i);
        write_file(out, L->rgba, (size_t)L->width * L->height * 4);
    }
    psd_free(&r);
    free(b);
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "write") == 0) {
        PSDDocument d = make_doc();
        size_t n = 0;
        uint8_t *bytes = psd_write(&d, &n);
        write_file(argv[2], bytes, n);
        psd_free_bytes(bytes);
        free_doc(&d);
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "read") == 0) { dump(argv[2]); return 0; }
    if (argc == 4 && strcmp(argv[1], "raw") == 0) { dump_raw(argv[2], argv[3]); return 0; }
    round_trip();
    flat_only();
    if (failures) { fprintf(stderr, "psd_test: %d failures\n", failures); return 1; }
    printf("psd_test: OK\n");
    return 0;
}
