#include "RTAudio.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// Frames handled per inner pass. Larger IO buffers are processed in chunks.
#define CP_BLOCK 1024

// ---------------------------------------------------------------------------
// Route: SPSC ring of interleaved stereo frames plus the reader's resampler.
// ---------------------------------------------------------------------------

struct cp_route {
    float *data;
    uint32_t capacity; // frames, power of two
    uint32_t mask;
    uint32_t target_fill;
    double base_step; // source frames consumed per sink frame

    _Atomic uint64_t write_pos;
    _Atomic uint64_t read_pos;
    _Atomic float target_gain;
    _Atomic uint32_t underruns;

    // Reader-only state.
    float gain;
    double frac;
    double average_fill;
    int primed;
};

static uint32_t next_power_of_two(uint32_t value) {
    uint32_t result = 1;
    while (result < value) result <<= 1;
    return result;
}

cp_route *cp_route_create(double source_rate, double sink_rate, uint32_t target_fill_frames) {
    if (source_rate <= 0 || sink_rate <= 0) return NULL;
    cp_route *route = calloc(1, sizeof(cp_route));
    if (!route) return NULL;
    if (target_fill_frames < 64) target_fill_frames = 64;
    route->target_fill = target_fill_frames;
    // Room for the hard limit (3x target) and a full writer block on top.
    route->capacity = next_power_of_two(target_fill_frames * 4 + 4 * CP_BLOCK);
    route->mask = route->capacity - 1;
    route->base_step = source_rate / sink_rate;
    route->data = calloc((size_t)route->capacity * 2, sizeof(float));
    if (!route->data) {
        free(route);
        return NULL;
    }
    atomic_init(&route->target_gain, 1.0f);
    route->gain = 0.0f; // every new connection fades in over its first block
    return route;
}

void cp_route_destroy(cp_route *route) {
    if (!route) return;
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

// Writer side. Drops what does not fit: a full ring means the reader is
// gone or stalled, and it will resynchronise when it comes back.
static void route_write(cp_route *route, const float *frames, uint32_t count) {
    uint64_t write = atomic_load_explicit(&route->write_pos, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&route->read_pos, memory_order_acquire);
    uint32_t space = route->capacity - (uint32_t)(write - read);
    if (count > space) count = space;
    if (count == 0) return;

    uint32_t index = (uint32_t)write & route->mask;
    uint32_t first = route->capacity - index;
    if (first > count) first = count;
    memcpy(route->data + (size_t)index * 2, frames, (size_t)first * 2 * sizeof(float));
    memcpy(route->data, frames + (size_t)first * 2, (size_t)(count - first) * 2 * sizeof(float));
    atomic_store_explicit(&route->write_pos, write + count, memory_order_release);
}

// 4-point, 3rd-order Hermite between x0 and x1.
static inline float hermite(float xm1, float x0, float x1, float x2, float t) {
    float c = (x1 - xm1) * 0.5f;
    float v = x0 - x1;
    float w = c + v;
    float a = w + v + (x2 - x0) * 0.5f;
    float b = w + a;
    return (((a * t) - b) * t + c) * t + x0;
}

// Reader side. Fills `out` with `frames` interleaved stereo frames at the
// sink rate; silence when there is nothing to play.
static void route_read(cp_route *route, float *out, uint32_t frames) {
    uint64_t write = atomic_load_explicit(&route->write_pos, memory_order_acquire);
    uint64_t read = atomic_load_explicit(&route->read_pos, memory_order_relaxed);
    int64_t available = (int64_t)(write - read);
    const int64_t target = route->target_fill;

    if (!route->primed) {
        // Wait until a full cushion has built up, then start right at it.
        if (available < target) {
            memset(out, 0, (size_t)frames * 2 * sizeof(float));
            return;
        }
        read = write - (uint64_t)target;
        available = target;
        route->primed = 1;
        route->frac = 0;
        route->average_fill = (double)target;
    } else if (available > target * 3) {
        // Far too much latency (the reader was stalled): jump ahead.
        read = write - (uint64_t)target;
        available = target;
        route->average_fill = (double)target;
    }

    // Hold the fill near the target by bending the ratio a little. This is
    // what absorbs clock drift between two devices.
    route->average_fill += 0.02 * ((double)available - route->average_fill);
    double error = (route->average_fill - (double)target) / (double)target;
    double correction = 0.02 * error;
    if (correction > 0.003) correction = 0.003;
    if (correction < -0.003) correction = -0.003;
    const double step = route->base_step * (1.0 + correction);

    const float *data = route->data;
    const uint32_t mask = route->mask;
    double frac = route->frac;
    uint32_t produced = 0;

    for (; produced < frames; produced++) {
        if (available < 4) break;
        uint32_t i0 = (uint32_t)read & mask;
        uint32_t i1 = (uint32_t)(read + 1) & mask;
        uint32_t i2 = (uint32_t)(read + 2) & mask;
        uint32_t i3 = (uint32_t)(read + 3) & mask;
        float t = (float)frac;
        out[produced * 2] = hermite(data[i0 * 2], data[i1 * 2], data[i2 * 2], data[i3 * 2], t);
        out[produced * 2 + 1] = hermite(data[i0 * 2 + 1], data[i1 * 2 + 1], data[i2 * 2 + 1], data[i3 * 2 + 1], t);
        frac += step;
        uint32_t advance = (uint32_t)frac;
        frac -= advance;
        read += advance;
        available -= advance;
    }

    if (produced < frames) {
        memset(out + (size_t)produced * 2, 0, (size_t)(frames - produced) * 2 * sizeof(float));
        route->primed = 0;
        atomic_fetch_add_explicit(&route->underruns, 1, memory_order_relaxed);
        // Whatever is left is less than one interpolation window.
        if (available > 0) read += (uint64_t)available;
    }
    route->frac = frac;
    atomic_store_explicit(&route->read_pos, read, memory_order_release);
}

// ---------------------------------------------------------------------------
// Slots shared by sources and sinks.
// ---------------------------------------------------------------------------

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
            atomic_store_explicit(&slots[i], NULL, memory_order_release);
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

struct cp_source {
    route_slot routes[CP_MAX_ROUTES];
    _Atomic int channel_mode;
    _Atomic float peak;
    float scratch[CP_BLOCK * 2];
};

cp_source *cp_source_create(void) {
    return calloc(1, sizeof(cp_source));
}

void cp_source_destroy(cp_source *source) {
    free(source);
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

        for (int slot = 0; slot < CP_MAX_ROUTES; slot++) {
            cp_route *route = atomic_load_explicit(&source->routes[slot], memory_order_acquire);
            if (route) route_write(route, scratch, count);
        }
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
            cp_route *route = atomic_load_explicit(&sink->routes[slot], memory_order_acquire);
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
