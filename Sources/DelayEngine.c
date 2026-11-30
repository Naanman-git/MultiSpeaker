//  DelayEngine.c
#include "DelayEngine.h"
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#define DS_HIST_FRAMES (1 << 17)                 // 131072 frames of history per channel
#define DS_MASK        (DS_HIST_FRAMES - 1)
#define DS_MAX_DELAY   (DS_HIST_FRAMES / 2 - 8192) // ~1.19 s at 48 kHz
#define DS_MAX_CH      16
#define DS_PULSE_LEAD  0.5                        // seconds of silence before the first chirp
#define DS_PULSE_MAX   4096

#define DS_RING_FRAMES (1 << 16)                  // ~1.36 s of captured audio for the sender
#define DS_RING_MASK   (DS_RING_FRAMES - 1)
#define DS_CHUNKS      256

struct DSEngine {
    double sampleRate;
    int speakers;

    float *hist[2];          // stereo history ring buffer (L, R)
    uint64_t writePos;

    atomic_int targetDelay[8];
    int curDelay[8];
    int fadeTarget[8], fadePosition[8], fadeLength;
    _Atomic float targetGain;
    float curGain;

    atomic_int pulseArmed;
    atomic_int pulseActive;
    int pulsePairs;
    int64_t pulseGapFrames;
    int64_t pulseFrame;
    float *pulse;
    int pulseLen;

    atomic_int diagIn, diagOut, diagBufs;
    atomic_ullong diagCalls;
    _Atomic float inputPeak;

    // ---- Wi-Fi hand-off (single producer = IOProc, single consumer = sender thread) ----
    float *ring;                          // interleaved L,R
    atomic_ullong ringW, ringR;           // frames written / read
    uint64_t chunkNs[DS_CHUNKS];
    uint32_t chunkFrames[DS_CHUNKS];
    atomic_ullong chunkW, chunkR;
    atomic_int ringEnabled;
    atomic_ullong ringDrops;
    uint32_t tbNumer, tbDenom;
};

int ds_pulse_template(float *out, int maxFrames, double sr) {
    int n = (int)(sr * 0.010);
    if (n > maxFrames) n = maxFrames;
    if (n < 8) return 0;
    const double f0 = 800.0, f1 = 8000.0, T = (double)n / sr;
    for (int i = 0; i < n; i++) {
        double t = (double)i / sr;
        double phase = 2.0 * M_PI * (f0 * t + 0.5 * (f1 - f0) / T * t * t);
        double w = 0.5 * (1.0 - cos(2.0 * M_PI * (double)i / (double)(n - 1)));
        out[i] = (float)(0.8 * w * sin(phase));
    }
    return n;
}

void ds_destroy(DSEngine *e) {
    if (!e) return;
    free(e->hist[0]);
    free(e->hist[1]);
    free(e->pulse);
    free(e->ring);
    free(e);
}

DSEngine *ds_create(double sampleRate, int speakers) {
    if (speakers < 1 || speakers > 8) return NULL;
    DSEngine *e = (DSEngine *)calloc(1, sizeof(DSEngine));
    if (!e) return NULL;
    e->sampleRate = sampleRate;
    e->speakers = speakers;
    e->fadeLength = (int)fmax(1, sampleRate * 0.025);
    e->hist[0] = (float *)calloc(DS_HIST_FRAMES, sizeof(float));
    e->hist[1] = (float *)calloc(DS_HIST_FRAMES, sizeof(float));
    e->pulse   = (float *)calloc(DS_PULSE_MAX, sizeof(float));
    e->ring    = (float *)calloc((size_t)DS_RING_FRAMES * 2, sizeof(float));
    if (!e->hist[0] || !e->hist[1] || !e->pulse || !e->ring) { ds_destroy(e); return NULL; }
    e->pulseLen = ds_pulse_template(e->pulse, DS_PULSE_MAX, sampleRate);
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    e->tbNumer = tb.numer ? tb.numer : 1;
    e->tbDenom = tb.denom ? tb.denom : 1;
    atomic_store(&e->targetGain, 1.0f);
    e->curGain = 0.0f;
    return e;
}

void ds_set_delay_frames(DSEngine *e, int speaker, int frames) {
    if (!e || speaker < 0 || speaker >= e->speakers) return;
    if (frames < 0) frames = 0;
    if (frames > DS_MAX_DELAY) frames = DS_MAX_DELAY;
    atomic_store(&e->targetDelay[speaker], frames);
}

void ds_set_gain(DSEngine *e, float gain) {
    if (!e) return;
    if (gain < 0.0f) gain = 0.0f;
    if (gain > 1.0f) gain = 1.0f;
    atomic_store(&e->targetGain, gain);
}

void ds_start_pulse_test(DSEngine *e, int pairs, double gapSeconds) {
    if (!e) return;
    if (pairs < 1) pairs = 1;
    int64_t gap = (int64_t)(gapSeconds * e->sampleRate);
    if (gap < (int64_t)e->pulseLen * 2) gap = (int64_t)e->pulseLen * 2;
    e->pulsePairs = pairs;
    e->pulseGapFrames = gap;
    atomic_store(&e->pulseArmed, 1);
}

bool ds_pulse_test_running(DSEngine *e) {
    if (!e) return false;
    return atomic_load(&e->pulseArmed) != 0 || atomic_load(&e->pulseActive) != 0;
}

void ds_get_diagnostics(DSEngine *e, int *inCh, int *outCh, int *outBufs, uint64_t *calls) {
    if (!e) return;
    if (inCh)    *inCh    = atomic_load(&e->diagIn);
    if (outCh)   *outCh   = atomic_load(&e->diagOut);
    if (outBufs) *outBufs = atomic_load(&e->diagBufs);
    if (calls)   *calls   = (uint64_t)atomic_load(&e->diagCalls);
}

// ---------------------------------------------------------------- Wi-Fi ring
void ds_ring_enable(DSEngine *e, bool enabled) {
    if (e) atomic_store(&e->ringEnabled, enabled ? 1 : 0);
}

uint64_t ds_ring_drops(DSEngine *e) { return e ? (uint64_t)atomic_load(&e->ringDrops) : 0; }

static uint64_t ds_host_ns(const DSEngine *e, const AudioTimeStamp *t) {
    uint64_t ticks = (t && (t->mFlags & kAudioTimeStampHostTimeValid)) ? t->mHostTime : mach_absolute_time();
    return (uint64_t)((__uint128_t)ticks * e->tbNumer / e->tbDenom);
}

static void ds_ring_push(DSEngine *e, const float *l, const float *r, int sL, int sR, UInt32 frames, uint64_t ns) {
    uint64_t w  = atomic_load_explicit(&e->ringW, memory_order_relaxed);
    uint64_t rd = atomic_load_explicit(&e->ringR, memory_order_acquire);
    uint64_t cw = atomic_load_explicit(&e->chunkW, memory_order_relaxed);
    uint64_t cr = atomic_load_explicit(&e->chunkR, memory_order_acquire);
    if (w - rd + frames > DS_RING_FRAMES || cw - cr >= DS_CHUNKS) {
        atomic_fetch_add_explicit(&e->ringDrops, 1, memory_order_relaxed);
        return;
    }
    for (UInt32 i = 0; i < frames; i++) {
        size_t idx = (size_t)((w + i) & DS_RING_MASK) * 2;
        e->ring[idx]     = l[(size_t)i * sL];
        e->ring[idx + 1] = r[(size_t)i * sR];
    }
    e->chunkNs[cw % DS_CHUNKS] = ns;
    e->chunkFrames[cw % DS_CHUNKS] = frames;
    atomic_store_explicit(&e->ringW, w + frames, memory_order_release);
    atomic_store_explicit(&e->chunkW, cw + 1, memory_order_release);
}

int ds_ring_pop(DSEngine *e, float *out, int maxFrames, uint64_t *hostNs) {
    if (!e) return 0;
    uint64_t cr = atomic_load_explicit(&e->chunkR, memory_order_relaxed);
    uint64_t cw = atomic_load_explicit(&e->chunkW, memory_order_acquire);
    if (cr == cw) return 0;
    uint32_t frames = e->chunkFrames[cr % DS_CHUNKS];
    uint64_t ns = e->chunkNs[cr % DS_CHUNKS];
    uint64_t rd = atomic_load_explicit(&e->ringR, memory_order_relaxed);
    if ((int)frames > maxFrames) {                       // caller buffer too small: discard chunk
        atomic_store_explicit(&e->ringR, rd + frames, memory_order_release);
        atomic_store_explicit(&e->chunkR, cr + 1, memory_order_release);
        return 0;
    }
    for (uint32_t i = 0; i < frames; i++) {
        size_t idx = (size_t)((rd + i) & DS_RING_MASK) * 2;
        out[(size_t)i * 2]     = e->ring[idx];
        out[(size_t)i * 2 + 1] = e->ring[idx + 1];
    }
    if (hostNs) *hostNs = ns;
    atomic_store_explicit(&e->ringR, rd + frames, memory_order_release);
    atomic_store_explicit(&e->chunkR, cr + 1, memory_order_release);
    return (int)frames;
}

OSStatus ds_silent_ioproc(AudioObjectID d, const AudioTimeStamp *a, const AudioBufferList *b,
                          const AudioTimeStamp *c, AudioBufferList *out, const AudioTimeStamp *f, void *g) {
    (void)d; (void)a; (void)b; (void)c; (void)f; (void)g;
    if (out) {
        for (UInt32 i = 0; i < out->mNumberBuffers; i++) {
            if (out->mBuffers[i].mData) memset(out->mBuffers[i].mData, 0, out->mBuffers[i].mDataByteSize);
        }
    }
    return noErr;
}

OSStatus ds_ioproc(AudioObjectID inDevice, const AudioTimeStamp *inNow, const AudioBufferList *inInputData,
                   const AudioTimeStamp *inInputTime, AudioBufferList *outOutputData,
                   const AudioTimeStamp *inOutputTime, void *inClientData) {
    (void)inDevice; (void)inNow; (void)inInputTime;
    DSEngine *e = (DSEngine *)inClientData;
    if (!e || !outOutputData) return noErr;

    // ---- Flatten output buffers into a channel list (A_L, A_R, B_L, B_R, ...) ----
    float *outP[DS_MAX_CH]; int outS[DS_MAX_CH]; int nOut = 0;
    UInt32 frames = 0; int haveFrames = 0;
    for (UInt32 b = 0; b < outOutputData->mNumberBuffers; b++) {
        AudioBuffer *buf = &outOutputData->mBuffers[b];
        if (!buf->mData || buf->mNumberChannels == 0) continue;
        memset(buf->mData, 0, buf->mDataByteSize);
        UInt32 ch = buf->mNumberChannels;
        UInt32 fr = buf->mDataByteSize / (UInt32)(sizeof(float) * ch);
        if (!haveFrames || fr < frames) { frames = fr; haveFrames = 1; }
        for (UInt32 c = 0; c < ch && nOut < DS_MAX_CH; c++) {
            outP[nOut] = (float *)buf->mData + c;
            outS[nOut] = (int)ch;
            nOut++;
        }
    }

    // ---- Flatten input (the system-audio tap): first two channels = L, R ----
    const float *inP[DS_MAX_CH]; int inS[DS_MAX_CH]; int nIn = 0;
    UInt32 inFrames = 0; int haveIn = 0;
    if (inInputData) {
        for (UInt32 b = 0; b < inInputData->mNumberBuffers; b++) {
            const AudioBuffer *buf = &inInputData->mBuffers[b];
            if (!buf->mData || buf->mNumberChannels == 0) continue;
            UInt32 ch = buf->mNumberChannels;
            UInt32 fr = buf->mDataByteSize / (UInt32)(sizeof(float) * ch);
            if (!haveIn || fr < inFrames) { inFrames = fr; haveIn = 1; }
            for (UInt32 c = 0; c < ch && nIn < DS_MAX_CH; c++) {
                inP[nIn] = (const float *)buf->mData + c;
                inS[nIn] = (int)ch;
                nIn++;
            }
        }
    }

    atomic_store(&e->diagIn, nIn);
    atomic_store(&e->diagOut, nOut);
    atomic_store(&e->diagBufs, (int)outOutputData->mNumberBuffers);
    atomic_fetch_add(&e->diagCalls, 1);

    if (nOut != 2 * e->speakers || frames == 0) return noErr;

    // ---- Write input into the history ring ----
    const float *inL = nIn == 2 ? inP[0] : NULL;
    const float *inR = nIn > 1 ? inP[1] : inL;
    int sL = nIn > 0 ? inS[0] : 0;
    int sR = nIn > 1 ? inS[1] : sL;
    float peak = 0;
    uint64_t wp = e->writePos;
    for (UInt32 i = 0; i < frames; i++) {
        float l = 0.0f, r = 0.0f;
        if (inL && i < inFrames) { l = inL[(size_t)i * sL]; r = inR[(size_t)i * sR]; }
        peak = fmaxf(peak, fmaxf(fabsf(l), fabsf(r)));
        e->hist[0][(size_t)((wp + i) & DS_MASK)] = l;
        e->hist[1][(size_t)((wp + i) & DS_MASK)] = r;
    }

    if (peak > atomic_load(&e->inputPeak)) atomic_store(&e->inputPeak, peak);

    // ---- Hand the captured audio to the Wi-Fi sender ----
    if (inL && atomic_load_explicit(&e->ringEnabled, memory_order_relaxed)) {
        UInt32 n = frames < inFrames ? frames : inFrames;
        if (n > 0) ds_ring_push(e, inL, inR, sL, sR, n, ds_host_ns(e, inOutputTime));
    }

    // ---- Calibration pulse mode ----
    if (atomic_load(&e->pulseArmed)) {
        atomic_store(&e->pulseActive, 1);
        e->pulseFrame = 0;
        atomic_store(&e->pulseArmed, 0);
    }

    if (atomic_load(&e->pulseActive)) {
        int64_t lead = (int64_t)(DS_PULSE_LEAD * e->sampleRate);
        int64_t gap = e->pulseGapFrames > 0 ? e->pulseGapFrames : 1;
        int64_t total = lead + (int64_t)e->pulsePairs * e->speakers * gap;
        for (UInt32 i = 0; i < frames; i++) {
            int64_t idx = e->pulseFrame + (int64_t)i;
            if (idx < lead || idx >= total) continue;
            int64_t rel = idx - lead;
            int64_t k = rel / gap, r = rel % gap;
            if (r >= e->pulseLen) continue;
            float s = e->pulse[r] * atomic_load(&e->targetGain);
            int spk = (int)(k % e->speakers);
            for (int c = 2 * spk; c <= 2 * spk + 1 && c < nOut; c++) outP[c][(size_t)i * outS[c]] = s;
        }
        e->pulseFrame += frames;
        if (e->pulseFrame >= total + e->pulseLen) atomic_store(&e->pulseActive, 0);
        e->writePos = wp + frames;
        return noErr;
    }

    // ---- Normal mode: per-speaker delayed read from the history ----
    float g0 = e->curGain;
    float g1 = atomic_load(&e->targetGain);
    for (int s = 0; s < e->speakers; s++) {
        int chL = 2 * s, chR = 2 * s + 1;
        if (chL >= nOut) break;
        int requested = atomic_load(&e->targetDelay[s]);
        int tgt = e->fadeTarget[s];
        int position = e->fadePosition[s];
        int cur = e->curDelay[s];
        for (UInt32 i = 0; i < frames; i++) {
            if (cur == tgt && tgt != requested) {
                tgt = requested;
                position = 0;
            }
            float l, r;
            size_t i0 = (size_t)((wp + i - (uint64_t)cur) & DS_MASK);
            if (tgt == cur) {
                l = e->hist[0][i0]; r = e->hist[1][i0];
            } else {
                float phase = (float)++position / e->fadeLength;
                float a = phase * phase * (3.0f - 2.0f * phase);
                size_t i1 = (size_t)((wp + i - (uint64_t)tgt) & DS_MASK);
                l = (1.0f - a) * e->hist[0][i0] + a * e->hist[0][i1];
                r = (1.0f - a) * e->hist[1][i0] + a * e->hist[1][i1];
            }
            if (position == e->fadeLength) cur = tgt;
            float g = g0 + (g1 - g0) * ((float)(i + 1) / (float)frames);
            outP[chL][(size_t)i * outS[chL]] = l * g;
            if (chR < nOut) outP[chR][(size_t)i * outS[chR]] = r * g;
        }
        e->curDelay[s] = cur;
        e->fadePosition[s] = position;
        e->fadeTarget[s] = tgt;
    }
    e->curGain = g1;
    e->writePos = wp + frames;
    return noErr;
}

// Read the stream formats before starting I/O. Reject layouts the callback
// cannot address unambiguously, including additional microphone inputs.
int ds_channels(AudioObjectID device, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress address = {kAudioDevicePropertyStreams, scope, kAudioObjectPropertyElementMain};
    AudioStreamID streams[16];
    UInt32 size = sizeof(streams);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, streams) != noErr ||
        size > sizeof(streams)) return -1;
    int channels = 0;
    for (UInt32 i = 0; i < size / sizeof(*streams); i++) {
        AudioStreamBasicDescription format = {0};
        UInt32 bytes = sizeof(format);
        AudioObjectPropertyAddress property = {kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        if (AudioObjectGetPropertyData(streams[i], &property, 0, NULL, &bytes, &format) != noErr ||
            format.mFormatID != kAudioFormatLinearPCM || !(format.mFormatFlags & kAudioFormatFlagIsFloat) ||
            format.mBitsPerChannel != 32 || (format.mFormatFlags & kAudioFormatFlagIsBigEndian) ||
            format.mBytesPerFrame != sizeof(float) * ((format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : format.mChannelsPerFrame)) return -1;
        channels += format.mChannelsPerFrame;
    }
    return channels;
}

bool ds_order_matches(AudioObjectID aggregate, CFArrayRef expected) {
    AudioObjectPropertyAddress property = {kAudioAggregateDevicePropertyFullSubDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFArrayRef devices = NULL;
    UInt32 bytes = sizeof(devices);
    if (AudioObjectGetPropertyData(aggregate, &property, 0, NULL, &bytes, &devices) != noErr || !devices) return false;
    bool matches = CFEqual(devices, expected);
    CFRelease(devices);
    return matches;
}

OSStatus ds_register_io(AudioDeviceID device, DSEngine *engine, AudioDeviceIOProcID *proc) {
    return AudioDeviceCreateIOProcID(device, engine ? ds_ioproc : ds_silent_ioproc, engine, proc);
}

float ds_input_peak(DSEngine *e) { return atomic_exchange(&e->inputPeak, 0.0f); }
