//  ReceiverCore.c
#include "ReceiverCore.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define RC_FRAMES   (1 << 17)         // ~2.7 s of audio at 48 kHz
#define RC_MASK     (RC_FRAMES - 1)
#define RC_MAX_PKT  4096
#define RC_GAP_MAX  400               // larger sequence jumps are treated as a new stream
#define RC_KP       0.5               // fractional rate change per second of lateness
#define RC_MAX_ADJ  1.0e-3            // +/- 1000 ppm
#define RC_HARD_SEC 0.050             // beyond this, jump instead of slewing

struct RCore {
    double outRate;
    _Atomic float *ring[2];
    atomic_ullong writeIdx;                       // frames ever written (network thread)

    int haveSeq; uint32_t expectedSeq;            // network-thread private

    atomic_uint anchorVer;                        // seqlock: newest packet's index/time
    atomic_ullong anchorIdx, anchorNs;
    atomic_uint anchorRate;
    atomic_int anchorValid;

    atomic_uint clockVer;                         // seqlock: local -> host clock mapping
    _Atomic double clockX0, clockOffset, clockDrift;
    atomic_int clockValid;

    // audio-thread private
    uint64_t aIdx, aNs; uint32_t aRate; int haveAnchor;
    double cX0, cOffset, cDrift; int haveClock;
    double readPos, lateSmooth; float gain; int playing;

    atomic_uint underruns, resyncs, lost, droppedLate;
    atomic_int statLate, statRatio, statBuffer, statPlaying;
};

RCore *rc_create(double outputRate) {
    if (!(outputRate > 8000.0 && outputRate < 400000.0)) return NULL;
    RCore *c = (RCore *)calloc(1, sizeof(RCore));
    if (!c) return NULL;
    c->outRate = outputRate;
    c->ring[0] = calloc(RC_FRAMES, sizeof(*c->ring[0]));
    c->ring[1] = calloc(RC_FRAMES, sizeof(*c->ring[0]));
    if (!c->ring[0] || !c->ring[1]) { rc_destroy(c); return NULL; }
    for (int i = 0; i < RC_FRAMES; ++i) {
        atomic_init(&c->ring[0][i], 0);
        atomic_init(&c->ring[1][i], 0);
    }
    return c;
}

void rc_destroy(RCore *c) {
    if (!c) return;
    free(c->ring[0]); free(c->ring[1]); free(c);
}

// ------------------------------------------------------------------ network thread
void rc_set_clock(RCore *c, double x0, double offset, double drift) {
    unsigned v = atomic_load_explicit(&c->clockVer, memory_order_relaxed);
    atomic_store_explicit(&c->clockVer, v + 1, memory_order_release);          // odd = writing
    atomic_store_explicit(&c->clockX0, x0, memory_order_relaxed);
    atomic_store_explicit(&c->clockOffset, offset, memory_order_relaxed);
    atomic_store_explicit(&c->clockDrift, drift, memory_order_relaxed);
    atomic_store_explicit(&c->clockValid, 1, memory_order_relaxed);
    atomic_store_explicit(&c->clockVer, v + 2, memory_order_release);          // even = stable
}

static void anchor_write(RCore *c, uint64_t idx, uint64_t ns, uint32_t rate) {
    unsigned v = atomic_load_explicit(&c->anchorVer, memory_order_relaxed);
    atomic_store_explicit(&c->anchorVer, v + 1, memory_order_release);
    atomic_store_explicit(&c->anchorIdx, idx, memory_order_relaxed);
    atomic_store_explicit(&c->anchorNs, ns, memory_order_relaxed);
    atomic_store_explicit(&c->anchorRate, rate, memory_order_relaxed);
    atomic_store_explicit(&c->anchorValid, 1, memory_order_relaxed);
    atomic_store_explicit(&c->anchorVer, v + 2, memory_order_release);
}

void rc_push(RCore *c, uint32_t seq, uint64_t playNs, uint32_t rate, const int16_t *pcm, int frames) {
    if (!c || !pcm || frames <= 0 || frames > RC_MAX_PKT || rate == 0) return;
    uint64_t w = atomic_load_explicit(&c->writeIdx, memory_order_relaxed);
    if (c->haveSeq) {
        int32_t d = (int32_t)(seq - c->expectedSeq);
        if (d < 0 && d > -RC_GAP_MAX) { atomic_fetch_add(&c->droppedLate, 1); return; }
        if (d > 0 && d < RC_GAP_MAX) {                       // conceal lost packets with silence
            for (int g = 0; g < d; g++) {
                for (int i = 0; i < frames; i++) {
                    c->ring[0][(size_t)((w + i) & RC_MASK)] = 0.0f;
                    c->ring[1][(size_t)((w + i) & RC_MASK)] = 0.0f;
                }
                w += (uint64_t)frames;
            }
            atomic_fetch_add(&c->lost, (unsigned)d);
        }
    }
    c->haveSeq = 1;
    uint64_t start = w;
    for (int i = 0; i < frames; i++) {
        c->ring[0][(size_t)((w + i) & RC_MASK)] = (float)pcm[2 * i]     * (1.0f / 32768.0f);
        c->ring[1][(size_t)((w + i) & RC_MASK)] = (float)pcm[2 * i + 1] * (1.0f / 32768.0f);
    }
    w += (uint64_t)frames;
    atomic_store_explicit(&c->writeIdx, w, memory_order_release);
    anchor_write(c, start, playNs, rate);
    c->expectedSeq = seq + 1;
}

// ------------------------------------------------------------------ audio thread
static void read_anchor(RCore *c) {
    for (int tries = 0; tries < 4; tries++) {
        unsigned v1 = atomic_load_explicit(&c->anchorVer, memory_order_acquire);
        if (v1 & 1) continue;
        uint64_t i = atomic_load_explicit(&c->anchorIdx, memory_order_relaxed);
        uint64_t n = atomic_load_explicit(&c->anchorNs, memory_order_relaxed);
        uint32_t r = atomic_load_explicit(&c->anchorRate, memory_order_relaxed);
        int ok = atomic_load_explicit(&c->anchorValid, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&c->anchorVer, memory_order_relaxed) == v1) {
            if (ok) { c->aIdx = i; c->aNs = n; c->aRate = r; c->haveAnchor = 1; }
            return;
        }
    }
}

static void read_clock(RCore *c) {
    for (int tries = 0; tries < 4; tries++) {
        unsigned v1 = atomic_load_explicit(&c->clockVer, memory_order_acquire);
        if (v1 & 1) continue;
        double x = atomic_load_explicit(&c->clockX0, memory_order_relaxed);
        double o = atomic_load_explicit(&c->clockOffset, memory_order_relaxed);
        double d = atomic_load_explicit(&c->clockDrift, memory_order_relaxed);
        int ok = atomic_load_explicit(&c->clockValid, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&c->clockVer, memory_order_relaxed) == v1) {
            if (ok) { c->cX0 = x; c->cOffset = o; c->cDrift = d; c->haveClock = 1; }
            return;
        }
    }
}

void rc_render(RCore *c, float *L, float *R, int frames, uint64_t localNs) {
    if (!c || !L || !R || frames <= 0) return;
    read_anchor(c);
    read_clock(c);
    if (!c->haveAnchor || !c->haveClock || c->aRate == 0) {
        memset(L, 0, (size_t)frames * sizeof(float));
        memset(R, 0, (size_t)frames * sizeof(float));
        c->playing = 0; atomic_store(&c->statPlaying, 0);
        return;
    }

    const double rate = (double)c->aRate;
    const double local = (double)localNs;
    const double host = local + c->cOffset + c->cDrift * (local - c->cX0);
    const double target = (double)c->aIdx + (host - (double)c->aNs) * rate / 1.0e9;   // stream index due NOW
    const uint64_t w = atomic_load_explicit(&c->writeIdx, memory_order_acquire);

    if (!c->playing || fabs(target - c->readPos) > RC_HARD_SEC * rate) {
        if (c->playing) atomic_fetch_add(&c->resyncs, 1);
        c->readPos = target; c->lateSmooth = 0.0; c->gain = 0.0f; c->playing = 1;
    } else {
        c->lateSmooth += 0.05 * ((target - c->readPos) - c->lateSmooth);
    }

    double adj = RC_KP * (c->lateSmooth / rate);                  // behind (+) -> consume faster
    if (adj >  RC_MAX_ADJ) adj =  RC_MAX_ADJ;
    if (adj < -RC_MAX_ADJ) adj = -RC_MAX_ADJ;
    const double ratio = (rate / c->outRate) * (1.0 + adj);
    const int64_t oldest = (w > (uint64_t)RC_FRAMES) ? (int64_t)(w - RC_FRAMES + 2048) : 0;

    int underrun = 0;
    for (int i = 0; i < frames; i++) {
        double pos = c->readPos + (double)i * ratio;
        double fl = floor(pos);
        int64_t i0 = (int64_t)fl;
        int ok = (i0 >= oldest && (uint64_t)(i0 + 1) < w);
        if (!ok && i0 >= 0 && (uint64_t)i0 >= w) underrun = 1;
        c->gain += ((ok ? 1.0f : 0.0f) - c->gain) * 0.004f;       // ~5 ms smoothing, no clicks
        float l = 0.0f, r = 0.0f;
        if (ok) {
            float f = (float)(pos - fl);
            size_t a = (size_t)(i0 & RC_MASK), b = (size_t)((i0 + 1) & RC_MASK);
            l = c->ring[0][a] * (1.0f - f) + c->ring[0][b] * f;
            r = c->ring[1][a] * (1.0f - f) + c->ring[1][b] * f;
        }
        L[i] = l * c->gain;
        R[i] = r * c->gain;
    }
    c->readPos += (double)frames * ratio;
    if (underrun) atomic_fetch_add(&c->underruns, 1);

    atomic_store(&c->statPlaying, 1);
    atomic_store(&c->statLate, (int)(c->lateSmooth / rate * 1.0e6));
    atomic_store(&c->statRatio, (int)(adj * 1.0e6));
    atomic_store(&c->statBuffer, (int)(((double)w - c->readPos) / rate * 1000.0));
}

void rc_get_stats(RCore *c, RCStats *s) {
    if (!c || !s) return;
    s->bufferMs    = atomic_load(&c->statBuffer);
    s->lateMicros  = atomic_load(&c->statLate);
    s->ratioPpm    = atomic_load(&c->statRatio);
    s->playing     = atomic_load(&c->statPlaying);
    s->underruns   = atomic_load(&c->underruns);
    s->resyncs     = atomic_load(&c->resyncs);
    s->lostPackets = atomic_load(&c->lost);
    s->droppedLate = atomic_load(&c->droppedLate);
}
