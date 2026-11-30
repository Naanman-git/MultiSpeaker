//  DelayEngine.h
//  Real-time core: copies tapped system audio to two speakers, with an
//  independent sample-accurate delay per speaker, plus a calibration pulse generator.
//  Runs inside a Core Audio IOProc: no allocation, no locks, no Swift/ObjC calls.

#ifndef DelayEngine_h
#define DelayEngine_h

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct DSEngine DSEngine;

DSEngine *ds_create(double sampleRate, int speakers);
void      ds_destroy(DSEngine *e);

// speaker: 0 = first sub-device (A), 1 = second (B). Delay in frames (>= 0).
void ds_set_delay_frames(DSEngine *e, int speaker, int frames);
void ds_set_gain(DSEngine *e, float gain);

// Calibration: plays `pairs` * 2 chirps, alternating A, B, A, B ... spaced `gapSeconds` apart.
void ds_start_pulse_test(DSEngine *e, int pairs, double gapSeconds);
bool ds_pulse_test_running(DSEngine *e);
// Writes the chirp template (10 ms) into out; returns its length in frames.
int  ds_pulse_template(float *out, int maxFrames, double sampleRate);

void ds_get_diagnostics(DSEngine *e, int *inChannels, int *outChannels, int *outBuffers, uint64_t *callbacks);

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
float ds_input_peak(DSEngine *e);
#endif
