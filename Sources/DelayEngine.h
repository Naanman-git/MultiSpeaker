//  DelayEngine.h
//  Real-time core: copies tapped system audio to 1-8 local stereo outputs, each with an
//  independent sample-accurate delay, generates calibration chirps, and (optionally)
//  hands the captured audio to a lock-free ring for the Wi-Fi sender thread.
//  Runs inside a Core Audio IOProc: no allocation, no locks, no Swift/ObjC calls.

#ifndef DelayEngine_h
#define DelayEngine_h

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct DSEngine DSEngine;

DSEngine *ds_create(double sampleRate, int speakers);
void      ds_destroy(DSEngine *e);

// speaker: index into the aggregate's sub-device list (0 = first). Delay in frames (>= 0).
void ds_set_delay_frames(DSEngine *e, int speaker, int frames);
void ds_set_gain(DSEngine *e, float gain);

// Calibration: plays `pairs` rounds of one chirp per speaker (speaker 0, 1, 2, ...),
// spaced `gapSeconds` apart. Delays are bypassed while the test runs.
void ds_start_pulse_test(DSEngine *e, int pairs, double gapSeconds);
bool ds_pulse_test_running(DSEngine *e);
// Writes the chirp template (10 ms) into out; returns its length in frames.
int  ds_pulse_template(float *out, int maxFrames, double sampleRate);

void ds_get_diagnostics(DSEngine *e, int *inChannels, int *outChannels, int *outBuffers, uint64_t *callbacks);

// Wi-Fi hand-off: when enabled, every callback's stereo input is queued with the local output callback time (ns).
// ds_ring_pop copies one callback's worth of interleaved L,R floats and returns the frame count
// (0 = nothing queued). Call it from ONE non-real-time thread only.
void     ds_ring_enable(DSEngine *e, bool enabled);
int      ds_ring_pop(DSEngine *e, float *out, int maxFrames, uint64_t *hostNs);
uint64_t ds_ring_drops(DSEngine *e);

// Pass as the AudioDeviceIOProc, with the DSEngine* as client data.
OSStatus ds_ioproc(AudioObjectID inDevice,
                   const AudioTimeStamp *inNow,
                   const AudioBufferList *inInputData,
                   const AudioTimeStamp *inInputTime,
                   AudioBufferList *outOutputData,
                   const AudioTimeStamp *inOutputTime,
                   void *inClientData);

// Writes silence. Used once to make this process visible to Core Audio.
OSStatus ds_silent_ioproc(AudioObjectID inDevice,
                          const AudioTimeStamp *inNow,
                          const AudioBufferList *inInputData,
                          const AudioTimeStamp *inInputTime,
                          AudioBufferList *outOutputData,
                          const AudioTimeStamp *inOutputTime,
                          void *inClientData);

int ds_channels(AudioObjectID device, AudioObjectPropertyScope scope);
bool ds_order_matches(AudioObjectID aggregate, CFArrayRef expected);
OSStatus ds_register_io(AudioDeviceID device, DSEngine *engine, AudioDeviceIOProcID *proc);
// Largest captured sample since the previous call (so it shows whether audio is arriving NOW).
float ds_input_peak(DSEngine *e);
#endif
