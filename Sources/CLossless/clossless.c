#include "clossless.h"
#include "x265.h"
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static pthread_mutex_t openLock = PTHREAD_MUTEX_INITIALIZER;

static int chromaW(const fx_picture *p) { return p->chroma == 444 ? p->width : (p->width + 1) / 2; }
static int chromaH(const fx_picture *p) { return p->chroma == 420 ? (p->height + 1) / 2 : p->height; }

void fx_split_biplanar(const void *luma, int ls, const void *chroma, int cs, int shift, fx_picture *o) {
    int cw = chromaW(o), ch = chromaH(o);
    if (o->depth == 8) {
        for (int y = 0; y < o->height; y++)
            memcpy((uint8_t *)o->planes[0] + (size_t)y * o->strides[0], (const uint8_t *)luma + (size_t)y * ls, o->width);
        for (int y = 0; y < ch; y++) {
            const uint8_t *s = (const uint8_t *)chroma + (size_t)y * cs;
            uint8_t *u = (uint8_t *)o->planes[1] + (size_t)y * o->strides[1];
            uint8_t *v = (uint8_t *)o->planes[2] + (size_t)y * o->strides[2];
            for (int x = 0; x < cw; x++) { u[x] = s[2 * x]; v[x] = s[2 * x + 1]; }
        }
    } else {
        for (int y = 0; y < o->height; y++) {
            const uint16_t *s = (const uint16_t *)((const uint8_t *)luma + (size_t)y * ls);
            uint16_t *d = (uint16_t *)((uint8_t *)o->planes[0] + (size_t)y * o->strides[0]);
            for (int x = 0; x < o->width; x++) d[x] = s[x] >> shift;
        }
        for (int y = 0; y < ch; y++) {
            const uint16_t *s = (const uint16_t *)((const uint8_t *)chroma + (size_t)y * cs);
            uint16_t *u = (uint16_t *)((uint8_t *)o->planes[1] + (size_t)y * o->strides[1]);
            uint16_t *v = (uint16_t *)((uint8_t *)o->planes[2] + (size_t)y * o->strides[2]);
            for (int x = 0; x < cw; x++) { u[x] = s[2 * x] >> shift; v[x] = s[2 * x + 1] >> shift; }
        }
    }
}

static int appendNals(uint8_t **buf, size_t *size, const x265_nal *nal, uint32_t n, int wantHeaders) {
    for (uint32_t i = 0; i < n; i++) {
        int isHeader = nal[i].type >= NAL_UNIT_VPS && nal[i].type <= NAL_UNIT_PPS;
        int isSlice = nal[i].type < NAL_UNIT_VPS;
        if (wantHeaders ? !isHeader : !isSlice) continue;
        uint8_t *g = realloc(*buf, *size + nal[i].sizeBytes);
        if (!g) return -1;
        memcpy(g + *size, nal[i].payload, nal[i].sizeBytes);
        *buf = g; *size += nal[i].sizeBytes;
    }
    return 0;
}

int fx_encode_lossless(const fx_picture *p, const char *preset, fx_encoded *out) {
    memset(out, 0, sizeof *out);
    const x265_api *api = x265_api_get(p->depth);
    if (!api) return -1;
    x265_param *par = api->param_alloc();
    x265_picture *in = api->picture_alloc(), *rec = api->picture_alloc();
    x265_encoder *enc = NULL;
    int result = -1;
    if (!par || !in || !rec || api->param_default_preset(par, preset, NULL) < 0) goto done;

    par->logLevel = X265_LOG_NONE;
    par->sourceWidth = p->width;
    par->sourceHeight = p->height;
    par->internalCsp = p->chroma == 420 ? X265_CSP_I420 : p->chroma == 422 ? X265_CSP_I422 : X265_CSP_I444;
    par->fpsNum = 1; par->fpsDenom = 1;
    par->totalFrames = 1;
    par->keyframeMax = 1;
    par->bframes = 0;
    par->lookaheadDepth = 0;
    par->rc.cuTree = 0;
    par->rc.aqMode = 0;
    par->bLossless = 1;
    par->maxCUSize = 32;               // about 60% faster than searching all block sizes, for 4% larger files
    par->minCUSize = 32;
    par->bAnnexB = 0;
    par->bRepeatHeaders = 0;
    par->bEmitInfoSEI = 0;
    par->bEmitHRDSEI = 0;
    par->bEnableAccessUnitDelimiters = 0;
    // One thread per picture: the app runs many pictures side by side instead.
    par->frameNumThreads = 1;
    par->bEnableWavefront = 0;
    strcpy(par->numaPools, "none");
    par->vui.bEnableVideoSignalTypePresentFlag = 1;
    par->vui.videoFormat = 5;
    par->vui.bEnableVideoFullRangeFlag = p->fullRange;
    par->vui.bEnableColorDescriptionPresentFlag = 1;
    par->vui.colorPrimaries = p->primaries;
    par->vui.transferCharacteristics = p->transfer;
    par->vui.matrixCoeffs = p->matrix;

    pthread_mutex_lock(&openLock);     // x265 initialises global tables on open
    enc = api->encoder_open(par);
    pthread_mutex_unlock(&openLock);
    if (!enc) goto done;

    x265_nal *nal; uint32_t n;
    if (api->encoder_headers(enc, &nal, &n) < 0 || appendNals(&out->headers, &out->headersSize, nal, n, 1)) goto done;

    api->picture_init(par, in);
    for (int i = 0; i < 3; i++) { in->planes[i] = p->planes[i]; in->stride[i] = p->strides[i]; }
    in->bitDepth = p->depth;
    in->colorSpace = par->internalCsp;
    in->pts = 0;

    int got = api->encoder_encode(enc, &nal, &n, in, rec);
    if (got == 0) got = api->encoder_encode(enc, &nal, &n, NULL, rec);
    if (got != 1 || appendNals(&out->frame, &out->frameSize, nal, n, 0) || !out->frameSize) goto done;

    result = 0;
    int bytes = p->depth == 8 ? 1 : 2;
    for (int i = 0; i < 3 && !result; i++) {
        int w = (i ? chromaW(p) : p->width) * bytes, h = i ? chromaH(p) : p->height;
        for (int y = 0; y < h; y++)
            if (memcmp((uint8_t *)rec->planes[i] + (size_t)y * rec->stride[i],
                       (uint8_t *)p->planes[i] + (size_t)y * p->strides[i], w)) { result = -2; break; }
    }
done:
    if (enc) {
        pthread_mutex_lock(&openLock);
        api->encoder_close(enc);
        pthread_mutex_unlock(&openLock);
    }
    if (in) api->picture_free(in);
    if (rec) api->picture_free(rec);
    if (par) api->param_free(par);
    if (result) fx_encoded_free(out);
    return result;
}

void fx_encoded_free(fx_encoded *e) {
    free(e->headers); free(e->frame);
    memset(e, 0, sizeof *e);
}

static inline float sampleAt(const fx_picture *p, int plane, int x, int y) {
    const uint8_t *row = (const uint8_t *)p->planes[plane] + (size_t)y * p->strides[plane];
    return p->depth == 8 ? row[x] : ((const uint16_t *)row)[x];
}

// One full-resolution chroma row, bilinearly interpolated from its true sample positions.
static void chromaRow(const fx_picture *p, int plane, int y, int top, float *out, float *tmp) {
    int cw = chromaW(p), ch = chromaH(p);
    int r0 = y, r1 = y; float w1 = 0;
    if (p->chroma == 420) {
        r0 = y / 2; r1 = r0;
        if (top) { if (y & 1) { r1 = r0 + 1; w1 = 0.5f; } }
        else { r1 = (y & 1) ? r0 + 1 : r0 - 1; w1 = 0.25f; }
        if (r1 < 0) r1 = 0;
        if (r1 >= ch) r1 = ch - 1;
    }
    for (int x = 0; x < cw; x++) tmp[x] = sampleAt(p, plane, x, r0) * (1 - w1) + sampleAt(p, plane, x, r1) * w1;
    if (p->chroma == 444) { memcpy(out, tmp, sizeof(float) * p->width); return; }
    for (int x = 0; x < p->width; x++) {
        int c = x / 2, d = c + 1 < cw ? c + 1 : cw - 1;
        out[x] = (x & 1) ? 0.5f * (tmp[c] + tmp[d]) : tmp[c];
    }
}

void fx_to_rgb(const fx_picture *p, int chromaTop, int eightBit, int mirror, int turns, void *out, size_t outStride) {
    float kr = 0.2126f, kb = 0.0722f;                                   // BT.709
    if (p->matrix == 5 || p->matrix == 6) { kr = 0.299f; kb = 0.114f; }  // BT.601
    else if (p->matrix == 7) { kr = 0.212f; kb = 0.087f; }               // SMPTE 240M
    else if (p->matrix == 9) { kr = 0.2627f; kb = 0.0593f; }             // BT.2020
    float kg = 1 - kr - kb;
    float unit = (float)(1 << (p->depth - 8)), maxCode = (float)((1 << p->depth) - 1);
    float yOff = p->fullRange ? 0 : 16 * unit;
    float yScale = 1 / (p->fullRange ? maxCode : 219 * unit);
    float cOff = 128 * unit, cScale = 1 / (p->fullRange ? maxCode : 224 * unit);
    float peak = eightBit ? 255.0f : 65535.0f;
    float rv = 2 * (1 - kr) * cScale * peak, bu = 2 * (1 - kb) * cScale * peak;
    float gu = -2 * kb * (1 - kb) / kg * cScale * peak, gv = -2 * kr * (1 - kr) / kg * cScale * peak;

    int W = p->width, H = p->height;
    float *buf = malloc(sizeof(float) * (size_t)(W + 2) * 6);
    if (!buf) return;
    float *u = buf, *v = u + W + 2, *tmp = v + W + 2, *r = tmp + W + 2, *g = r + W + 2, *b = g + W + 2;
    turns &= 3;
    for (int y = 0; y < H; y++) {
        chromaRow(p, 1, y, chromaTop, u, tmp);
        chromaRow(p, 2, y, chromaTop, v, tmp);
        for (int x = 0; x < W; x++) {
            float l = (sampleAt(p, 0, x, y) - yOff) * yScale * peak, cb = u[x] - cOff, cr = v[x] - cOff;
            r[x] = fminf(fmaxf(l + rv * cr, 0), peak) + 0.5f;
            g[x] = fminf(fmaxf(l + gu * cb + gv * cr, 0), peak) + 0.5f;
            b[x] = fminf(fmaxf(l + bu * cb, 0), peak) + 0.5f;
        }
        for (int x = 0; x < W; x++) {
            int sx = mirror ? W - 1 - x : x, dx, dy;
            switch (turns) {
                case 1: dx = H - 1 - y; dy = x; break;
                case 2: dx = W - 1 - x; dy = H - 1 - y; break;
                case 3: dx = y; dy = W - 1 - x; break;
                default: dx = x; dy = y;
            }
            uint8_t *row = (uint8_t *)out + (size_t)dy * outStride;
            if (eightBit) {
                uint8_t *d = row + 3 * (size_t)dx;
                d[0] = (uint8_t)r[sx]; d[1] = (uint8_t)g[sx]; d[2] = (uint8_t)b[sx];
            } else {
                uint16_t *d = (uint16_t *)row + 3 * (size_t)dx;
                d[0] = (uint16_t)r[sx]; d[1] = (uint16_t)g[sx]; d[2] = (uint16_t)b[sx];
            }
        }
    }
    free(buf);
}
