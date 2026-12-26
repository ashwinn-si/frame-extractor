#ifndef CLOSSLESS_H
#define CLOSSLESS_H
#include <stddef.h>
#include <stdint.h>

/// Planar YCbCr picture. Samples are 1 byte when depth == 8, otherwise 2 bytes (value in the low bits).
typedef struct {
    int width, height;
    int depth;        // 8 or 10
    int chroma;       // 420, 422 or 444
    int fullRange;    // 0 = video range, 1 = full range
    int primaries, transfer, matrix;  // ITU-T H.273 code points
    void *planes[3];
    int strides[3];   // bytes
} fx_picture;

typedef struct {
    uint8_t *headers; size_t headersSize;   // VPS, SPS, PPS: each a 4-byte big-endian length + NAL
    uint8_t *frame;   size_t frameSize;     // slice NALs, same framing
} fx_encoded;

/// Splits a bi-planar CoreVideo image into planar samples. `shift` is 0 for 8-bit, 6 for 10-bit-in-16.
void fx_split_biplanar(const void *luma, int lumaStride, const void *chroma, int chromaStride, int shift, fx_picture *out);

/// Encodes one picture as a mathematically lossless HEVC intra frame, and checks the reconstruction
/// against the input. Returns 0 on success, -1 on encoder failure, -2 if any sample differs.
int fx_encode_lossless(const fx_picture *pic, const char *preset, fx_encoded *out);
void fx_encoded_free(fx_encoded *e);

/// Converts to interleaved RGB (16 bits per channel, or 8 if eightBit), then applies the orientation:
/// optional left-right mirror first, then `quarterTurnsCW` clockwise turns.
/// `chromaTop`: chroma is co-sited with the top luma row (BT.2020 style) rather than midway.
void fx_to_rgb(const fx_picture *pic, int chromaTop, int eightBit, int mirror, int quarterTurnsCW,
               void *out, size_t outStride);
#endif
