#include "RTAudio.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// Frames handled per inner pass. Larger IO buffers are processed in chunks.
#define CP_BLOCK 1024

// ---------------------------------------------------------------------------
// Resampling filter: a Kaiser-windowed sinc, stored for many positions
// between two samples.
//
// The cubic interpolation this replaces was fine for a 1 kHz tone and
// useless near the top of the band: converting 44.1 to 48 kHz it left a
// 19 kHz tone 3 dB too quiet with distortion only 6 dB below it. This filter
// is flat to about 0.47 of the lower sample rate and keeps everything it adds
// more than 100 dB down.
// ---------------------------------------------------------------------------

// Zero crossings on each side of the centre at unity. More when the filter
// has to cut lower, to keep the same steepness.
#define CP_FILTER_HALF 64
#define CP_FILTER_MAX_HALF 320
// Positions between two samples at unity. The filter for anything in
// between is interpolated from its two neighbours.
#define CP_FILTER_PHASES 1024
// Shape of the window: about 118 dB of stopband attenuation.
#define CP_FILTER_BETA 12.0

typedef struct {
    double cutoff;   // relative to the source's Nyquist frequency
    uint32_t half;
    uint32_t taps;   // 2 * half, a multiple of 4
    uint32_t phases;
    float *rows;     // (phases + 1) rows of `taps` coefficients
} cp_filter;

static double bessel_i0(double x) {
    double sum = 1, term = 1;
    for (int k = 1; k < 64; k++) {
        term *= (x / (2.0 * k)) * (x / (2.0 * k));
        sum += term;
        if (term < sum * 1e-17) break;
    }
    return sum;
}

static cp_filter *filter_create(double cutoff) {
    cp_filter *filter = calloc(1, sizeof(cp_filter));
    if (!filter) return NULL;
    uint32_t half = (uint32_t)ceil(CP_FILTER_HALF / cutoff);
    half += half & 1;
    if (half > CP_FILTER_MAX_HALF) half = CP_FILTER_MAX_HALF;
    uint32_t phases = (uint32_t)lrint(CP_FILTER_PHASES * cutoff);
    if (phases < 128) phases = 128;
    filter->cutoff = cutoff;
    filter->half = half;
    filter->taps = half * 2;
    filter->phases = phases;
    filter->rows = malloc((size_t)(phases + 1) * filter->taps * sizeof(float));
    if (!filter->rows) {
        free(filter);
        return NULL;
    }

    const double pi = 3.14159265358979323846;
    const double i0_beta = bessel_i0(CP_FILTER_BETA);
    double *row = malloc(filter->taps * sizeof(double));
    if (!row) {
        free(filter->rows);
        free(filter);
        return NULL;
    }
    for (uint32_t phase = 0; phase <= phases; phase++) {
        const double frac = (double)phase / phases;
        double sum = 0;
        for (uint32_t tap = 0; tap < filter->taps; tap++) {
            // Distance of this input sample from the output instant.
            const double t = ((double)tap - (double)(half - 1)) - frac;
            const double x = t / half;
            double window = 0;
            if (x > -1 && x < 1) window = bessel_i0(CP_FILTER_BETA * sqrt(1 - x * x)) / i0_beta;
            const double angle = pi * cutoff * t;
            const double sinc = fabs(angle) < 1e-9 ? 1.0 : sin(angle) / angle;
            row[tap] = cutoff * sinc * window;
            sum += row[tap];
        }
        // Every position passes a constant level unchanged.
        for (uint32_t tap = 0; tap < filter->taps; tap++) {
            filter->rows[(size_t)phase * filter->taps + tap] = (float)(row[tap] / sum);
        }
    }
    free(row);
    return filter;
}

// Filters are shared between routes and kept for the life of the process:
// there are only a handful of distinct rate ratios, and each table is about
// half a megabyte.
#define CP_FILTER_CACHE 12
static cp_filter *filter_cache[CP_FILTER_CACHE];
static atomic_flag filter_cache_lock = ATOMIC_FLAG_INIT;

// Control thread only. `step` is source frames per sink frame.
static const cp_filter *filter_for(double step, int *owned) {
    // Going up, or staying, the whole source band fits. Going down, cut so
    // that the filter is fully closed at the new Nyquist frequency and
    // nothing folds back into the band.
    double cutoff = step > 1.0 ? 0.94 / step : 1.0;
    if (cutoff < 0.05) cutoff = 0.05;
    *owned = 0;

    while (atomic_flag_test_and_set_explicit(&filter_cache_lock, memory_order_acquire)) { }
    const cp_filter *found = NULL;
    int free_slot = -1;
    for (int i = 0; i < CP_FILTER_CACHE; i++) {
        if (!filter_cache[i]) {
            if (free_slot < 0) free_slot = i;
        } else if (fabs(filter_cache[i]->cutoff - cutoff) < 1e-9) {
            found = filter_cache[i];
            break;
        }
    }
    if (!found) {
        cp_filter *created = filter_create(cutoff);
        if (created && free_slot >= 0) {
            filter_cache[free_slot] = created;
        } else if (created) {
            *owned = 1;   // the cache is full: this route keeps its own
        }
        found = created;
    }
    atomic_flag_clear_explicit(&filter_cache_lock, memory_order_release);
    return found;
}

#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

// One output frame: `taps` interleaved stereo frames against the filter for
// a position `blend` of the way from row `a` to row `b`.
static inline void filter_apply(const float *frames, const float *a, const float *b, float blend,
                                uint32_t taps, float *out) {
#if defined(__ARM_NEON)
    const float32x4_t weight = vdupq_n_f32(blend);
    float32x4_t left = vdupq_n_f32(0), right = vdupq_n_f32(0);
    for (uint32_t tap = 0; tap < taps; tap += 4) {
        const float32x4_t ca = vld1q_f32(a + tap);
        const float32x4_t coefficient = vfmaq_f32(ca, vsubq_f32(vld1q_f32(b + tap), ca), weight);
        const float32x4x2_t pair = vld2q_f32(frames + (size_t)tap * 2);
        left = vfmaq_f32(left, pair.val[0], coefficient);
        right = vfmaq_f32(right, pair.val[1], coefficient);
    }
    out[0] = vaddvq_f32(left);
    out[1] = vaddvq_f32(right);
#else
    float left = 0, right = 0;
    for (uint32_t tap = 0; tap < taps; tap++) {
        const float coefficient = a[tap] + (b[tap] - a[tap]) * blend;
        left += frames[tap * 2] * coefficient;
        right += frames[tap * 2 + 1] * coefficient;
    }
    out[0] = left;
    out[1] = right;
#endif
}

// ---------------------------------------------------------------------------
// Route: SPSC ring of interleaved stereo frames plus the reader.
//
// The reader has two ways to work. While source and sink run at the same
// rate and stay in step it *copies*: every sample goes out exactly as it
// came in. When their clocks drift apart, or the rates differ, it
// *resamples* with the filter above, bending the ratio a little to hold the
// fill. A route that had to give up copying goes back to it once things
// are calm again, and the change between the two is inaudible either way:
// copying is what the filter does at position zero.
// ---------------------------------------------------------------------------

// Frames of headroom a copying route keeps beyond what the next block needs.
#define CP_LOCK_GUARD 32
// Largest bend of the ratio while holding the fill: 0.2 %, three and a half
// cents, and only while catching up. Settled, the bend is the drift itself.
#define CP_MAX_CORRECTION 0.002
#define CP_MAX_DRIFT 0.0015
// Quieter than this is silence that a replaying route may skip: -100 dBFS.
#define CP_SILENT 1.0e-5f
// A replayed start whose delay no silence has given back after this long,
// in seconds, belongs to a sound that goes on, as a video's does: the route
// then crossfades to where it would be without the delay, over
// CP_CATCH_UP_FADE seconds, so the sound keeps up with the picture. A
// notification is over sooner and keeps all of its sound.
#define CP_REPLAY_GRACE 1.0
#define CP_CATCH_UP_FADE 0.02
// A resampling route moves its position this much per frame towards the
// next whole sample when it wants to copy again.
#define CP_GLIDE 2e-5

struct cp_route {
    float *data;
    uint32_t capacity; // frames, power of two
    uint32_t mask;
    uint32_t target;   // frames between the oldest one the filter needs and the newest
    double base_step;  // source frames consumed per sink frame
    double sink_rate;
    const cp_filter *filter;
    int owns_filter;
    int lockable;      // same rate on both sides

    _Atomic uint64_t write_pos;
    _Atomic uint64_t read_pos; // the oldest frame the reader still needs
    _Atomic float target_gain;
    _Atomic uint32_t underruns;
    _Atomic int exact;
    _Atomic uint32_t lock_losses;
    // Replaying: frames of room kept for what the source played before the
    // route was attached; set until the writer has put them in, and how many
    // it put in, which the reader takes when it starts.
    uint32_t replay_room;
    _Atomic int replay_pending;
    _Atomic uint32_t replayed;

    // Reader-only state.
    float gain;
    double frac;
    double average_fill;
    double drift;      // learned difference between the two clocks, as a ratio
    double low_water;
    int primed;
    int locked;
    uint32_t losses_in_a_row;
    double frames_locked;
    double frames_resampling;
    // Frames the route plays behind its cushion because it replayed the
    // start of a sound. Given back in silence, or by a crossfade once the
    // sound has gone on for CP_REPLAY_GRACE.
    int64_t extra;
    double extra_played;   // sink frames played since the route started with extra
    // The crossfade from the delayed position to the one ahead of it: its
    // length, the frames of it still to play, and how far ahead it jumped.
    // While it runs the reader still needs the frames behind the jump, so
    // read_pos stays that far back.
    uint32_t fade_frames;
    uint32_t fade_left;
    uint32_t fade_jump;
    float fade_out[CP_BLOCK * 2]; // the side that fades out
    float window[CP_FILTER_MAX_HALF * 4]; // a filter's worth of frames, for where the ring wraps
};

static uint32_t next_power_of_two(uint32_t value) {
    uint32_t result = 1;
    while (result < value) result <<= 1;
    return result;
}

cp_route *cp_route_create(double source_rate, double sink_rate, uint32_t target_fill_frames) {
    return cp_route_create_replaying(source_rate, sink_rate, target_fill_frames, 0);
}

cp_route *cp_route_create_replaying(double source_rate, double sink_rate, uint32_t target_fill_frames,
                                    uint32_t replay_frames) {
    if (source_rate <= 0 || sink_rate <= 0) return NULL;
    cp_route *route = calloc(1, sizeof(cp_route));
    if (!route) return NULL;
    route->base_step = source_rate / sink_rate;
    route->sink_rate = sink_rate;
    route->lockable = source_rate == sink_rate;
    route->filter = filter_for(route->base_step, &route->owns_filter);
    if (!route->filter) {
        free(route);
        return NULL;
    }
    if (target_fill_frames < 64) target_fill_frames = 64;
    // The filter looks half its length back and half ahead, so that much is
    // held on top of the latency asked for.
    route->target = target_fill_frames + route->filter->half;
    // Room for the hard limit (3x target) and a full writer block on top.
    route->capacity = next_power_of_two(route->target * 4 + 4 * CP_BLOCK + replay_frames);
    route->replay_room = replay_frames;
    atomic_init(&route->replay_pending, replay_frames > 0);
    route->fade_frames = (uint32_t)(sink_rate * CP_CATCH_UP_FADE);
    if (route->fade_frames < 1) route->fade_frames = 1;
    route->mask = route->capacity - 1;
    route->data = calloc((size_t)route->capacity * 2, sizeof(float));
    if (!route->data) {
        cp_route_destroy(route);
        return NULL;
    }
    atomic_init(&route->target_gain, 1.0f);
    route->gain = 0.0f; // every new connection fades in over its first block
    return route;
}

void cp_route_destroy(cp_route *route) {
    if (!route) return;
    if (route->owns_filter && route->filter) {
        free(route->filter->rows);
        free((void *)route->filter);
    }
    free(route->data);
    free(route);
}

void cp_route_set_gain(cp_route *route, float gain) {
    if (!route) return;
    if (!(gain >= 0)) gain = 0; // also catches NaN
    atomic_store_explicit(&route->target_gain, gain, memory_order_relaxed);
}

uint32_t cp_route_fill(const cp_route *route) {
    uint64_t write = atomic_load_explicit(&route->write_pos, memory_order_acquire);
    uint64_t read = atomic_load_explicit(&route->read_pos, memory_order_acquire);
    return (uint32_t)(write - read);
}

uint32_t cp_route_underruns(const cp_route *route) {
    return atomic_load_explicit(&route->underruns, memory_order_relaxed);
}

int cp_route_is_exact(const cp_route *route) {
    return atomic_load_explicit(&route->exact, memory_order_relaxed);
}

uint32_t cp_route_lock_losses(const cp_route *route) {
    return atomic_load_explicit(&route->lock_losses, memory_order_relaxed);
}

// Writer side. Drops what does not fit: a full ring means the reader is
// gone or stalled, and it will resynchronise when it comes back.
// Copies frames in at 'write' without publishing them. Returns how many fit.
static uint32_t route_put(cp_route *route, uint64_t write, const float *frames, uint32_t count) {
    uint64_t read = atomic_load_explicit(&route->read_pos, memory_order_acquire);
    uint32_t space = route->capacity - (uint32_t)(write - read);
    if (count > space) count = space;
    if (count == 0) return 0;

    uint32_t index = (uint32_t)write & route->mask;
    uint32_t first = route->capacity - index;
    if (first > count) first = count;
    memcpy(route->data + (size_t)index * 2, frames, (size_t)first * 2 * sizeof(float));
    memcpy(route->data, frames + (size_t)first * 2, (size_t)(count - first) * 2 * sizeof(float));
    return count;
}

static void route_write(cp_route *route, const float *frames, uint32_t count) {
    uint64_t write = atomic_load_explicit(&route->write_pos, memory_order_relaxed);
    count = route_put(route, write, frames, count);
    if (count > 0) atomic_store_explicit(&route->write_pos, write + count, memory_order_release);
}

// How long a route that lost its lock resamples before it tries to copy
// again: ten seconds, doubling each time the lock does not last, so two
// clocks that really drift do not go back and forth all the time.
static double relock_wait_frames(const cp_route *route) {
    uint32_t doublings = route->losses_in_a_row > 0 ? route->losses_in_a_row - 1 : 0;
    if (doublings > 6) doublings = 6;
    return route->sink_rate * 10.0 * (double)(1u << doublings);
}

// Where the reader is, for route_produce.
typedef struct {
    uint64_t read;
    int64_t available;
    double frac;
    int locked;
    int relocking;
} route_cursor;

// Produces up to 'frames' frames into 'out' from 'cursor', copying or
// resampling at 'step', and moves the cursor on. Returns how many it made:
// fewer when the ring runs dry.
static uint32_t route_produce(cp_route *route, route_cursor *cursor, double step, double reach,
                              float *out, uint32_t frames) {
    const cp_filter *filter = route->filter;
    const int64_t taps = filter->taps;
    const uint32_t centre = filter->half - 1;
    uint64_t read = cursor->read;
    int64_t available = cursor->available;
    int relocking = cursor->relocking;
    const float *data = route->data;
    const uint32_t mask = route->mask;
    const uint32_t capacity = route->capacity;
    double frac = cursor->frac;
    uint32_t produced = 0;

    while (produced < frames) {
        if (available < taps) break;

        if (cursor->locked) {
            // Every frame as it is: the one in the middle of the filter.
            int64_t count = available - taps + 1;
            if (count > (int64_t)(frames - produced)) count = frames - produced;
            for (int64_t i = 0; i < count; i++) {
                const uint32_t index = (uint32_t)(read + centre + (uint64_t)i) & mask;
                out[(produced + i) * 2] = data[(size_t)index * 2];
                out[(produced + i) * 2 + 1] = data[(size_t)index * 2 + 1];
            }
            read += (uint64_t)count;
            available -= count;
            produced += (uint32_t)count;
            continue;
        }

        const uint32_t start = (uint32_t)read & mask;
        const float *window = data + (size_t)start * 2;
        if (start + (uint32_t)taps > capacity) {
            // The filter's stretch of the ring wraps around its end.
            const uint32_t first = capacity - start;
            memcpy(route->window, window, (size_t)first * 2 * sizeof(float));
            memcpy(route->window + (size_t)first * 2, data, (size_t)((uint32_t)taps - first) * 2 * sizeof(float));
            window = route->window;
        }
        const double position = frac * filter->phases;
        uint32_t row = (uint32_t)position;
        if (row >= filter->phases) row = filter->phases - 1;
        const float *coefficients = filter->rows + (size_t)row * filter->taps;
        filter_apply(window, coefficients, coefficients + filter->taps, (float)(position - row),
                     filter->taps, out + (size_t)produced * 2);
        produced++;

        frac += step;
        uint32_t advance = (uint32_t)frac;
        frac -= advance;
        if (relocking && (frac < reach || frac > 1.0 - reach)) {
            // On a whole sample, near enough: copy from here.
            if (frac > 0.5) advance++;
            frac = 0;
            cursor->locked = 1;
            relocking = 0;
        }
        read += advance;
        available -= advance;
    }

    cursor->read = read;
    cursor->available = available;
    cursor->frac = frac;
    cursor->relocking = relocking;
    return produced;
}

// Reader side. Fills `out` with `frames` interleaved stereo frames at the
// sink rate; silence when there is nothing to play.
static void route_read(cp_route *route, float *out, uint32_t frames) {
    uint64_t write = atomic_load_explicit(&route->write_pos, memory_order_acquire);
    // During a crossfade read_pos is held back by the jump (see fade_jump).
    uint64_t read = atomic_load_explicit(&route->read_pos, memory_order_relaxed)
                  + (route->fade_left > 0 ? route->fade_jump : 0);
    int64_t available = (int64_t)(write - read);
    const int64_t target = route->target;
    const cp_filter *filter = route->filter;
    const int64_t taps = filter->taps;
    const uint32_t centre = filter->half - 1;

    if (!route->primed) {
        // Wait until a full cushion has built up, then start right at it.
        if (available < target) {
            memset(out, 0, (size_t)frames * 2 * sizeof(float));
            return;
        }
        // A route that replays the start of a sound plays all of it, from
        // the oldest frame, and gives the delay back in silence.
        const uint32_t replayed = atomic_exchange_explicit(&route->replayed, 0, memory_order_acquire);
        route->extra = 0;
        route->extra_played = 0;
        route->fade_left = 0;
        if (replayed > 0 && available > target) {
            route->extra = available - target;
        } else {
            read = write - (uint64_t)target;
            available = target;
        }
        route->primed = 1;
        route->frac = 0;
        route->average_fill = (double)available;
        route->low_water = (double)available;
        // A fresh start is on a whole sample, so it can copy.
        route->locked = route->lockable;
        route->frames_locked = 0;
    } else if (available > target * 3 + route->extra) {
        // Far too much latency (the reader was stalled): jump ahead.
        read = write - (uint64_t)target;
        available = target;
        route->extra = 0;
        route->fade_left = 0;
        route->average_fill = (double)target;
        route->low_water = (double)target;
        route->frac = 0;
        route->locked = route->lockable;
        route->frames_locked = 0;
    }

    // Give back the delay of a replayed start wherever it is silent: what is
    // skipped is silence, so nothing of the sound is lost. Copying routes
    // play the frame in the middle of the filter, so that is where it looks.
    if (route->extra > 0) {
        int64_t skip = 0;
        const int64_t keep = (int64_t)frames + taps + CP_LOCK_GUARD;
        while (skip < route->extra && available - skip > keep) {
            const uint32_t index = (uint32_t)(read + centre + (uint64_t)skip) & route->mask;
            const float l = route->data[(size_t)index * 2];
            const float r = route->data[(size_t)index * 2 + 1];
            if (fabsf(l) >= CP_SILENT || fabsf(r) >= CP_SILENT) break;
            skip++;
        }
        read += (uint64_t)skip;
        available -= skip;
        route->extra -= skip;
        route->average_fill -= (double)skip;
        route->low_water -= (double)skip;
    }
    // A sound that has gone on too long for its delay to wait for silence:
    // jump ahead to the cushion, and crossfade there (below), so that what
    // plays is as late as a route that never replayed anything.
    if (route->extra > 0 && route->fade_left == 0
        && route->extra_played >= route->sink_rate * CP_REPLAY_GRACE) {
        int64_t jump = available - target;
        if (jump > route->extra) jump = route->extra;
        if (jump > 0) {
            read += (uint64_t)jump;
            available -= jump;
            route->average_fill -= (double)jump;
            route->low_water -= (double)jump;
            route->fade_jump = (uint32_t)jump;
            route->fade_left = route->fade_frames;
        }
        // Whatever is left is a little fill above the cushion, which the
        // loop below drains.
        route->extra = 0;
    }
    if (route->extra > 0) route->extra_played += (double)frames;
    const int64_t held = target + route->extra;

    // The fill, smoothed over about a second. Block sizes make it jump up
    // and down from call to call; only its trend says anything.
    const double seconds = (double)frames / route->sink_rate;
    route->average_fill += (seconds < 1.0 ? seconds : 1.0) * ((double)available - route->average_fill);
    const double error = (route->average_fill - (double)held) / (double)target;
    // The lowest the fill gets, which is what decides whether it runs dry.
    // Falls at once, recovers over about a second.
    route->low_water += (double)frames;
    if ((double)available < route->low_water) route->low_water = (double)available;
    double excess = (double)target / 8;
    if (excess < 128) excess = 128;

    if (route->locked) {
        // Copying holds no fill: it only works while the two sides stay in
        // step. Give it up before the cushion runs out, or grows too long.
        if (available < (int64_t)frames + taps + CP_LOCK_GUARD
            || route->average_fill > (double)held + excess) {
            route->locked = 0;
            route->frames_resampling = 0;
            // A lock that held for ten minutes was not a failed attempt.
            if (route->frames_locked > route->sink_rate * 600.0) route->losses_in_a_row = 0;
            route->losses_in_a_row++;
            atomic_fetch_add_explicit(&route->lock_losses, 1, memory_order_relaxed);
        } else {
            route->frames_locked += frames;
        }
    }

    // Hold the fill near the target by bending the ratio a little. This is
    // what absorbs clock drift between two devices. The loop is slow on
    // purpose (it settles in tens of seconds): a quick one would turn every
    // wobble of the fill into a wobble of the pitch. One part answers the
    // error, the other learns the drift, so that once settled the bend is
    // the drift and nothing else. Its gains are scaled by how fast the fill
    // reacts, which makes it behave the same for every buffer size.
    double correction = 0;
    if (!route->locked) {
        const double reaction = route->base_step * route->sink_rate / (double)target;
        route->drift += (0.01 / reaction) * error * seconds;
        if (route->drift > CP_MAX_DRIFT) route->drift = CP_MAX_DRIFT;
        if (route->drift < -CP_MAX_DRIFT) route->drift = -CP_MAX_DRIFT;
        correction = (0.2 / reaction) * error + route->drift;
        if (correction > CP_MAX_CORRECTION) correction = CP_MAX_CORRECTION;
        if (correction < -CP_MAX_CORRECTION) correction = -CP_MAX_CORRECTION;
        // The slow loop is too slow when the cushion is nearly gone, which
        // happens with clocks far apart before their drift is learned. Then
        // slow down as far as allowed: a pitch a few cents low is better
        // than a gap.
        if (route->low_water < (double)((int64_t)frames + taps + CP_LOCK_GUARD)) correction = -CP_MAX_CORRECTION;
    }
    double step = route->base_step * (1.0 + correction);

    // Calm again after a lost lock: drift on to the next whole sample and
    // copy from there. The bend is small enough that landing on it moves the
    // audio by a ten-thousandth of a sample at most.
    int relocking = 0;
    if (!route->locked && route->lockable && fabs(correction) < 1e-4
        && route->frames_resampling >= relock_wait_frames(route)) {
        relocking = 1;
        step += correction < 0 ? -CP_GLIDE : CP_GLIDE;
    }
    const double reach = fabs(step - 1.0) * 1.01;

    route_cursor cursor = { read, available, route->frac, route->locked, relocking };
    // While a crossfade runs, the same block from where the route was
    // before the jump fades out under it. Both sides move in step, so the
    // side behind is the same reading, fade_jump frames further back.
    uint32_t fading = 0;
    if (route->fade_left > 0) {
        fading = frames < route->fade_left ? frames : route->fade_left;
        route_cursor behind = cursor;
        behind.read -= route->fade_jump;
        behind.available += route->fade_jump;
        const uint32_t behind_produced = route_produce(route, &behind, step, reach, route->fade_out, fading);
        if (behind_produced < fading) memset(route->fade_out + (size_t)behind_produced * 2, 0,
                                             (size_t)(fading - behind_produced) * 2 * sizeof(float));
    }
    const uint32_t produced = route_produce(route, &cursor, step, reach, out, frames);
    read = cursor.read;
    available = cursor.available;
    if (cursor.locked && !route->locked) route->frames_locked = 0;
    route->locked = cursor.locked;
    if (fading > 0) {
        // Equal power: the two sides are a fraction of a second apart and
        // have little to do with each other, so this keeps the loudness.
        const float total = (float)route->fade_frames;
        const uint32_t done = route->fade_frames - route->fade_left;
        for (uint32_t i = 0; i < fading && i < produced; i++) {
            const float t = ((float)(done + i) + 0.5f) / total * (float)M_PI_2;
            const float in = sinf(t), away = cosf(t);
            out[i * 2] = out[i * 2] * in + route->fade_out[i * 2] * away;
            out[i * 2 + 1] = out[i * 2 + 1] * in + route->fade_out[i * 2 + 1] * away;
        }
        route->fade_left -= fading;
    }

    if (!route->locked) route->frames_resampling += produced;

    if (produced < frames) {
        memset(out + (size_t)produced * 2, 0, (size_t)(frames - produced) * 2 * sizeof(float));
        route->primed = 0;
        route->fade_left = 0;
        atomic_fetch_add_explicit(&route->underruns, 1, memory_order_relaxed);
        // Whatever is left is less than the filter needs.
        if (available > 0) read += (uint64_t)available;
    }
    route->frac = cursor.frac;
    atomic_store_explicit(&route->exact, route->locked, memory_order_relaxed);
    atomic_store_explicit(&route->read_pos, read - (route->fade_left > 0 ? route->fade_jump : 0),
                          memory_order_release);
}

// ---------------------------------------------------------------------------
// Slots shared by sources and sinks.
// ---------------------------------------------------------------------------

// Taking a route away is a store on the control thread followed by a load
// of the cycle counter (cp_io_wait_cycle); an audio cycle is a store to that
// counter followed by a load of the slot. Each side has to see the other's
// store, which only sequentially consistent accesses promise: with weaker
// ones both may read the old value, and a route could be destroyed under a
// cycle that still holds it.
typedef _Atomic(cp_route *) route_slot;

static int slots_attach(route_slot *slots, cp_route *route) {
    for (int i = 0; i < CP_MAX_ROUTES; i++) {
        if (atomic_load_explicit(&slots[i], memory_order_relaxed) == route) return 0;
    }
    for (int i = 0; i < CP_MAX_ROUTES; i++) {
        if (atomic_load_explicit(&slots[i], memory_order_relaxed) == NULL) {
            atomic_store_explicit(&slots[i], route, memory_order_release);
            return 0;
        }
    }
    return -1;
}

static void slots_detach(route_slot *slots, cp_route *route) {
    for (int i = 0; i < CP_MAX_ROUTES; i++) {
        if (atomic_load_explicit(&slots[i], memory_order_relaxed) == route) {
            atomic_store_explicit(&slots[i], NULL, memory_order_seq_cst);
        }
    }
}

static inline void raise_peak(_Atomic float *peak, float value) {
    if (value > atomic_load_explicit(peak, memory_order_relaxed)) {
        atomic_store_explicit(peak, value, memory_order_relaxed);
    }
}

// ---------------------------------------------------------------------------
// Source
// ---------------------------------------------------------------------------

// Quieter than this is silence: about -80 dBFS, below any sound worth
// playing and above the dither some apps add to it.
#define CP_AUDIBLE 1.0e-4f

// A run of sound starts after this much silence (100 ms at 48 kHz), and a
// replay begins this far before its first audible block, for the part of
// the attack that is quieter than CP_AUDIBLE.
#define CP_RUN_GAP 4800
#define CP_RUN_LEAD 256

struct cp_source {
    route_slot routes[CP_MAX_ROUTES];
    _Atomic int channel_mode;
    _Atomic float peak;
    _Atomic uint64_t heard;
    float scratch[CP_BLOCK * 2];

    // Writer-only: the last frames written, so that a route attached late
    // can start with the sound that is playing (cp_route_create_replaying).
    float *history;        // interleaved stereo, NULL without a history
    uint32_t history_mask; // frames - 1, a power of two
    uint64_t position;     // frames written so far
    uint64_t run_start;    // where the latest run of sound began
    uint32_t quiet;        // frames of silence since the last sound
    int has_run;
};

cp_source *cp_source_create(void) {
    return calloc(1, sizeof(cp_source));
}

cp_source *cp_source_create_with_history(uint32_t frames) {
    cp_source *source = cp_source_create();
    if (!source || frames == 0) return source;
    const uint32_t size = next_power_of_two(frames);
    source->history = calloc((size_t)size * 2, sizeof(float));
    if (!source->history) {
        free(source);
        return NULL;
    }
    source->history_mask = size - 1;
    source->quiet = CP_RUN_GAP;
    return source;
}

void cp_source_destroy(cp_source *source) {
    if (!source) return;
    free(source->history);
    free(source);
}

// Audio thread. Puts the current run of sound into a route that was just
// attached, if it began recently enough for the history and the route to
// hold all of it, and publishes it with the block that follows.
static uint32_t source_replay(cp_source *source, cp_route *route, uint64_t write) {
    if (!source->history || !source->has_run || route->replay_room == 0) return 0;
    const uint64_t length = source->position - source->run_start;
    if (length == 0 || length > (uint64_t)source->history_mask + 1 || length > route->replay_room) return 0;
    const uint32_t size = source->history_mask + 1;
    const uint32_t from = (uint32_t)source->run_start & source->history_mask;
    uint32_t first = size - from;
    if (first > length) first = (uint32_t)length;
    uint32_t put = route_put(route, write, source->history + (size_t)from * 2, first);
    if (put == first && length > first) {
        put += route_put(route, write + put, source->history, (uint32_t)length - first);
    }
    return put;
}

int cp_source_attach(cp_source *source, cp_route *route) {
    return slots_attach(source->routes, route);
}

void cp_source_detach(cp_source *source, cp_route *route) {
    slots_detach(source->routes, route);
}

void cp_source_set_channel_mode(cp_source *source, cp_channel_mode mode) {
    atomic_store_explicit(&source->channel_mode, (int)mode, memory_order_relaxed);
}

float cp_source_take_peak(cp_source *source) {
    return atomic_exchange_explicit(&source->peak, 0.0f, memory_order_relaxed);
}

uint64_t cp_source_heard(cp_source *source) {
    return atomic_load_explicit(&source->heard, memory_order_relaxed);
}

void cp_source_write(cp_source *source, const float *left, size_t left_stride,
                     const float *right, size_t right_stride, uint32_t frames) {
    if (!source || !left || !right) return;
    const int mode = atomic_load_explicit(&source->channel_mode, memory_order_relaxed);
    float *scratch = source->scratch;

    while (frames > 0) {
        uint32_t count = frames < CP_BLOCK ? frames : CP_BLOCK;
        float peak = 0;
        for (uint32_t i = 0; i < count; i++) {
            float l = left[i * left_stride];
            float r = right[i * right_stride];
            switch (mode) {
            case CP_CHANNELS_MONO: l = r = (l + r) * 0.5f; break;
            case CP_CHANNELS_LEFT: r = l; break;
            case CP_CHANNELS_RIGHT: l = r; break;
            default: break;
            }
            scratch[i * 2] = l;
            scratch[i * 2 + 1] = r;
            float magnitude = fmaxf(fabsf(l), fabsf(r));
            if (magnitude > peak) peak = magnitude;
        }
        raise_peak(&source->peak, peak);
        if (peak > CP_AUDIBLE) atomic_fetch_add_explicit(&source->heard, 1, memory_order_relaxed);

        if (source->history) {
            if (peak > CP_AUDIBLE) {
                if (source->quiet >= CP_RUN_GAP) {
                    const uint64_t lead = source->position < CP_RUN_LEAD ? source->position : CP_RUN_LEAD;
                    source->run_start = source->position - lead;
                    source->has_run = 1;
                }
                source->quiet = 0;
            } else if (source->quiet < CP_RUN_GAP) {
                source->quiet += count;
            }
        }

        for (int slot = 0; slot < CP_MAX_ROUTES; slot++) {
            cp_route *route = atomic_load_explicit(&source->routes[slot], memory_order_seq_cst);
            if (!route) continue;
            if (atomic_load_explicit(&route->replay_pending, memory_order_relaxed)) {
                atomic_store_explicit(&route->replay_pending, 0, memory_order_relaxed);
                const uint64_t write = atomic_load_explicit(&route->write_pos, memory_order_relaxed);
                const uint32_t replayed = source_replay(source, route, write);
                if (replayed > 0) {
                    atomic_store_explicit(&route->replayed, replayed, memory_order_relaxed);
                    // Published together with the block below.
                    const uint32_t put = route_put(route, write + replayed, scratch, count);
                    atomic_store_explicit(&route->write_pos, write + replayed + put, memory_order_release);
                    continue;
                }
            }
            route_write(route, scratch, count);
        }

        if (source->history) {
            const uint32_t size = source->history_mask + 1;
            const uint32_t at = (uint32_t)source->position & source->history_mask;
            uint32_t first = size - at;
            if (first > count) first = count;
            memcpy(source->history + (size_t)at * 2, scratch, (size_t)first * 2 * sizeof(float));
            memcpy(source->history, scratch + (size_t)first * 2, (size_t)(count - first) * 2 * sizeof(float));
        }
        source->position += count;
        left += (size_t)count * left_stride;
        right += (size_t)count * right_stride;
        frames -= count;
    }
}

// ---------------------------------------------------------------------------
// Sink
// ---------------------------------------------------------------------------

struct cp_sink {
    route_slot routes[CP_MAX_ROUTES];
    _Atomic float peak;
    float scratch[CP_BLOCK * 2];
    float mix[CP_BLOCK * 2];
};

cp_sink *cp_sink_create(void) {
    return calloc(1, sizeof(cp_sink));
}

void cp_sink_destroy(cp_sink *sink) {
    free(sink);
}

int cp_sink_attach(cp_sink *sink, cp_route *route) {
    return slots_attach(sink->routes, route);
}

void cp_sink_detach(cp_sink *sink, cp_route *route) {
    slots_detach(sink->routes, route);
}

float cp_sink_take_peak(cp_sink *sink) {
    return atomic_exchange_explicit(&sink->peak, 0.0f, memory_order_relaxed);
}

void cp_sink_render(cp_sink *sink, float *left, size_t left_stride,
                    float *right, size_t right_stride, uint32_t frames) {
    if (!sink || !left) return;
    float *scratch = sink->scratch;
    float *mix = sink->mix;

    while (frames > 0) {
        uint32_t count = frames < CP_BLOCK ? frames : CP_BLOCK;
        int active = 0;
        memset(mix, 0, (size_t)count * 2 * sizeof(float));

        for (int slot = 0; slot < CP_MAX_ROUTES; slot++) {
            cp_route *route = atomic_load_explicit(&sink->routes[slot], memory_order_seq_cst);
            if (!route) continue;
            route_read(route, scratch, count);

            // Ramp to the new gain across the block so changes do not click.
            float gain = route->gain;
            float target = atomic_load_explicit(&route->target_gain, memory_order_relaxed);
            float delta = (target - gain) / (float)count;
            for (uint32_t i = 0; i < count; i++) {
                gain += delta;
                mix[i * 2] += scratch[i * 2] * gain;
                mix[i * 2 + 1] += scratch[i * 2 + 1] * gain;
            }
            route->gain = target;
            active = 1;
        }

        if (active) {
            float peak = 0;
            for (uint32_t i = 0; i < count; i++) {
                float l = mix[i * 2];
                float r = mix[i * 2 + 1];
                float magnitude = fmaxf(fabsf(l), fabsf(r));
                if (magnitude > peak) peak = magnitude;
                if (right) {
                    left[i * left_stride] += l;
                    right[i * right_stride] += r;
                } else {
                    left[i * left_stride] += (l + r) * 0.5f;
                }
            }
            raise_peak(&sink->peak, peak);
        }
        left += (size_t)count * left_stride;
        if (right) right += (size_t)count * right_stride;
        frames -= count;
    }
}
