//  ReceiverCore.h
//  Real-time receiver core: jitter buffer + adaptive resampler that keeps playback on the host's timeline.
//  Network thread calls rc_push / rc_set_clock; the audio thread calls rc_render. No locks, no allocation.

#ifndef ReceiverCore_h
#define ReceiverCore_h

#include <stdbool.h>
#include <stdint.h>

typedef struct RCore RCore;

typedef struct {
    int32_t  bufferMs;      // audio queued ahead of the playback position
    int32_t  lateMicros;    // smoothed lateness of playback vs. schedule (+ = behind)
    int32_t  ratioPpm;      // current resampling correction
    int32_t  playing;       // 1 = producing audio, 0 = waiting for clock/data
    uint32_t underruns;     // callbacks that ran out of data
    uint32_t resyncs;       // hard jumps back onto the timeline
    uint32_t lostPackets;   // gaps filled with silence
    uint32_t droppedLate;   // out-of-order packets discarded
} RCStats;

RCore *rc_create(double outputRate);
void   rc_destroy(RCore *c);

// seq: packet counter. playTimeNs: HOST time at which the first frame must be heard.
void rc_push(RCore *c, uint32_t seq, uint64_t playTimeNs, uint32_t streamRate,
             const int16_t *interleavedLR, int frames);

// host = local + offsetNs + drift * (local - localRefNs)        (all in nanoseconds)
void rc_set_clock(RCore *c, double localRefNs, double offsetNs, double drift);

// bufferLocalNs: local monotonic time at which the first frame of this buffer will be heard.
void rc_render(RCore *c, float *left, float *right, int frames, uint64_t bufferLocalNs);

void rc_get_stats(RCore *c, RCStats *out);

#endif
