// RTAudio: the part of Crosspoint that runs on audio threads.
//
// Nothing here allocates, locks or calls into a runtime after creation.
// A *source* writes stereo audio into every *route* attached to it, a
// *sink* reads every route attached to it, resamples and mixes. A route is
// a single-writer single-reader ring, so sources and sinks may live on
// different devices with different clocks and sample rates.
//
// Threading contract:
//   - create/destroy/attach/detach/set_* are called from one control thread.
//   - cp_source_write and cp_sink_render are each called from one audio
//     thread at a time.
//   - After detaching a route, wait for the audio threads to leave the
//     cycle that may still hold it (cp_io_wait_cycle) before destroying it.

#ifndef RTAUDIO_H
#define RTAUDIO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Only the IOProc carries nullability, to match Core Audio's own prototype.
#if defined(__clang__)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#endif

#define CP_MAX_ROUTES 32

typedef struct cp_route cp_route;
typedef struct cp_source cp_source;
typedef struct cp_sink cp_sink;

typedef enum {
    CP_CHANNELS_STEREO = 0,
    CP_CHANNELS_MONO = 1,
    CP_CHANNELS_LEFT = 2,
    CP_CHANNELS_RIGHT = 3,
} cp_channel_mode;

// ---- Route ---------------------------------------------------------------

// `target_fill_frames` is the latency the route tries to hold, in frames at
// the source rate. It has to cover one IO buffer of each side plus slack.
cp_route *cp_route_create(double source_rate, double sink_rate, uint32_t target_fill_frames);
// A route that starts with what its source played before it was attached:
// the current run of sound, if it began less than 'replay_frames' ago (and
// within the source's history). It plays all of it, later by the time it
// took to attach, and gives that delay back in the silence that follows.
// For an output that takes a moment to start, such as Bluetooth headphones.
cp_route *cp_route_create_replaying(double source_rate, double sink_rate, uint32_t target_fill_frames,
                                    uint32_t replay_frames);
void cp_route_destroy(cp_route *route);
// Linear gain. Applied with a ramp on the next rendered block.
void cp_route_set_gain(cp_route *route, float gain);
// Frames currently buffered (source rate). For diagnostics and tests.
uint32_t cp_route_fill(const cp_route *route);
// Number of times the reader ran dry since creation.
uint32_t cp_route_underruns(const cp_route *route);
// 1 while the route hands every sample on unchanged, which it does as long
// as source and sink run at the same rate and stay in step. 0 while it
// resamples: for a rate conversion, or to follow two clocks drifting apart.
int cp_route_is_exact(const cp_route *route);
// How often the route had to stop copying because the clocks drifted.
uint32_t cp_route_lock_losses(const cp_route *route);

// ---- Source --------------------------------------------------------------

cp_source *cp_source_create(void);
// A source that keeps its last 'frames' (rounded up to a power of two) for
// routes that replay (cp_route_create_replaying).
cp_source *cp_source_create_with_history(uint32_t frames);
void cp_source_destroy(cp_source *source);
// Returns 0, or -1 when all CP_MAX_ROUTES slots are taken.
int cp_source_attach(cp_source *source, cp_route *route);
void cp_source_detach(cp_source *source, cp_route *route);
void cp_source_set_channel_mode(cp_source *source, cp_channel_mode mode);
// Highest absolute sample seen since the last call.
float cp_source_take_peak(cp_source *source);
// Counts the blocks that were not silence. Changes whenever the source has
// carried sound since it was last read; it is not reset by reading.
uint64_t cp_source_heard(cp_source *source);

// Audio thread. `left`/`right` point at the first sample of each channel and
// advance by their stride (1 for planar, channel count for interleaved).
// Pass the same pointer twice for a mono input.
void cp_source_write(cp_source *source, const float *left, size_t left_stride,
                     const float *right, size_t right_stride, uint32_t frames);

// ---- Sink ----------------------------------------------------------------

cp_sink *cp_sink_create(void);
void cp_sink_destroy(cp_sink *sink);
int cp_sink_attach(cp_sink *sink, cp_route *route);
void cp_sink_detach(cp_sink *sink, cp_route *route);
float cp_sink_take_peak(cp_sink *sink);

// Audio thread. Adds the mix of all attached routes to the output. `right`
// may be NULL for a mono output, which then receives (L+R)/2.
void cp_sink_render(cp_sink *sink, float *left, size_t left_stride,
                    float *right, size_t right_stride, uint32_t frames);

// ---- Core Audio glue (macOS) ----------------------------------------------

#ifdef __APPLE__
#include <CoreAudio/CoreAudio.h>

// One per device IOProc. Either side may be absent.
typedef struct cp_io cp_io;

cp_io *cp_io_create(void);
void cp_io_destroy(cp_io *io);
// NULL removes the side. The previous object must outlive cp_io_wait_cycle.
void cp_io_set_source(cp_io *io, cp_source *source);
void cp_io_set_sink(cp_io *io, cp_sink *sink);
// Feeds 'source' from the input channels 2 * pair and 2 * pair + 1, beside
// the main source. NULL removes it; the same rule applies as above.
#define CP_IO_MAX_PAIRS 32
void cp_io_set_pair_source(cp_io *io, uint32_t pair, cp_source *source);
// Zero-based channel indexes across all streams of the device.
void cp_io_set_input_channels(cp_io *io, uint32_t left, uint32_t right);
void cp_io_set_output_channels(cp_io *io, uint32_t left, uint32_t right);
// Number of IO cycles run so far. Lets the control thread see a stalled device.
uint64_t cp_io_cycles(const cp_io *io);
// Blocks (bounded, ~1 s) until any IO cycle in flight when called has ended.
void cp_io_wait_cycle(const cp_io *io);

// The AudioDeviceIOProc. Register with `io` as the client data.
OSStatus cp_io_proc(AudioObjectID device, const AudioTimeStamp *_Nonnull now,
                    const AudioBufferList *_Nonnull input, const AudioTimeStamp *_Nonnull input_time,
                    AudioBufferList *_Nonnull output, const AudioTimeStamp *_Nonnull output_time,
                    void *_Nullable client);
#endif

#if defined(__clang__)
#pragma clang diagnostic pop
#endif

#ifdef __cplusplus
}
#endif

#endif
