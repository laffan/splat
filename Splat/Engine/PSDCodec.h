// PSDCodec.h
//
// Reads and writes Photoshop documents (.psd, and .psb for reading) in
// plain C, so the app (through the bridging header) and the Linux checks
// in harness/ share one implementation.
//
// Reading gives every layer as straight-alpha RGBA, 8 bits a channel, in
// document pixels, with its name, opacity, visibility, blend mode and
// folder structure, and the merged image when the file has one. RGB,
// grayscale and CMYK documents of 8, 16 or 32 bits are read; raw, RLE
// (PackBits) and ZIP channel data. A layer's pixel mask, and a clipping
// mask's base, are applied to its alpha (the result looks the same with
// normal blending; the masks are not kept apart).
//
// Writing makes an 8-bit RGB .psd: the layers (RLE), their folders, and a
// merged image with transparency, which programs that don't read layers
// show.

#ifndef SPLAT_PSD_CODEC_H
#define SPLAT_PSD_CODEC_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// What a layer record is. A folder is two records: its end marker comes
/// first (below its contents), its start after them (above).
enum {
    PSD_LAYER_PIXELS = 0,
    PSD_LAYER_FOLDER_OPEN = 1,
    PSD_LAYER_FOLDER_CLOSED = 2,
    PSD_LAYER_FOLDER_END = 3,
};

typedef struct PSDLayer {
    /// UTF-8, NUL-terminated (malloc'd), never NULL once read.
    char *name;
    /// Its pixels' place in the document (may reach outside it).
    int32_t left, top, width, height;
    /// Straight-alpha RGBA8 (sRGB), width * height * 4 bytes, rows top to
    /// bottom (malloc'd); NULL for an empty layer or a folder record.
    uint8_t *rgba;
    uint8_t opacity;    // 0...255 (fill opacity folded in)
    uint8_t hidden;     // 1: the eye is off
    uint8_t kind;       // PSD_LAYER_*
    uint8_t pad0;
    /// Blend mode key as four bytes, big-endian ('norm' = 0x6E6F726D).
    uint32_t blend;
} PSDLayer;

typedef struct PSDDocument {
    int32_t width, height;
    /// Layers in file order: bottom first.
    int32_t layerCount;
    PSDLayer *layers;
    /// The merged image as straight-alpha RGBA8, width * height * 4
    /// (malloc'd), or NULL. Opaque unless the file kept its transparency.
    uint8_t *composite;
} PSDDocument;

/// Reads a document. Returns 1 and fills `out` (free it with psd_free),
/// or returns 0 and writes a short reason (English) into `error`.
int psd_read(const uint8_t *data, size_t length, PSDDocument *out, char *error, size_t errorLength);

/// Frees what psd_read (or a caller, with malloc) put in a document.
void psd_free(PSDDocument *doc);

/// Writes `doc` as an 8-bit RGB .psd. Layers as psd_read gives them (the
/// folder records included; `rgba` may be NULL for empty layers); the
/// composite is required (straight alpha, width * height * 4). Returns
/// the file's bytes (free with psd_free_bytes) and its length in
/// *outLength, or NULL.
uint8_t *psd_write(const PSDDocument *doc, size_t *outLength);

void psd_free_bytes(uint8_t *bytes);

#ifdef __cplusplus
}
#endif

#endif
