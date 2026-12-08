#ifdef __APPLE__

#include "RTAudio.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct cp_io {
    _Atomic(cp_source *) source;
    _Atomic(cp_sink *) sink;
    _Atomic uint32_t in_left, in_right;
    _Atomic uint32_t out_left, out_right;
    // Sources fed from one stereo pair of channels each: pair n is channels
    // 2n and 2n + 1.
    _Atomic(cp_source *) pair_sources[CP_IO_MAX_PAIRS];
    // Odd while a cycle is running.
    _Atomic uint64_t cycle;
};

cp_io *cp_io_create(void) {
    cp_io *io = calloc(1, sizeof(cp_io));
    if (io) {
        atomic_init(&io->in_right, 1);
        atomic_init(&io->out_right, 1);
    }
    return io;
}

void cp_io_destroy(cp_io *io) {
    free(io);
}

// The stores here, the cycle counter and the loads in the proc are
// sequentially consistent for the reason given at `route_slot` in engine.c.
void cp_io_set_source(cp_io *io, cp_source *source) {
    atomic_store_explicit(&io->source, source, memory_order_seq_cst);
}

void cp_io_set_pair_source(cp_io *io, uint32_t pair, cp_source *source) {
    if (pair >= CP_IO_MAX_PAIRS) return;
    atomic_store_explicit(&io->pair_sources[pair], source, memory_order_seq_cst);
}

void cp_io_set_sink(cp_io *io, cp_sink *sink) {
    atomic_store_explicit(&io->sink, sink, memory_order_seq_cst);
}

void cp_io_set_input_channels(cp_io *io, uint32_t left, uint32_t right) {
    atomic_store_explicit(&io->in_left, left, memory_order_relaxed);
    atomic_store_explicit(&io->in_right, right, memory_order_relaxed);
}

void cp_io_set_output_channels(cp_io *io, uint32_t left, uint32_t right) {
    atomic_store_explicit(&io->out_left, left, memory_order_relaxed);
    atomic_store_explicit(&io->out_right, right, memory_order_relaxed);
}

uint64_t cp_io_cycles(const cp_io *io) {
    return atomic_load_explicit(&io->cycle, memory_order_relaxed) / 2;
}

void cp_io_wait_cycle(const cp_io *io) {
    uint64_t seen = atomic_load_explicit(&io->cycle, memory_order_seq_cst);
    if ((seen & 1) == 0) return;
    for (int i = 0; i < 1000; i++) {
        if (atomic_load_explicit(&io->cycle, memory_order_seq_cst) != seen) return;
        usleep(1000);
    }
}

// Finds channel `index` (counted across all buffers) in a buffer list.
// Returns the pointer to its first sample, its stride and the frame count.
static float *locate(const AudioBufferList *list, uint32_t index, size_t *stride, uint32_t *frames) {
    uint32_t base = 0;
    for (uint32_t i = 0; i < list->mNumberBuffers; i++) {
        const AudioBuffer *buffer = &list->mBuffers[i];
        uint32_t channels = buffer->mNumberChannels;
        if (channels == 0 || buffer->mData == NULL) {
            base += channels;
            continue;
        }
        if (index < base + channels) {
            *stride = channels;
            *frames = buffer->mDataByteSize / (uint32_t)(sizeof(float) * channels);
            return (float *)buffer->mData + (index - base);
        }
        base += channels;
    }
    return NULL;
}

OSStatus cp_io_proc(AudioObjectID device, const AudioTimeStamp *_Nonnull now,
                    const AudioBufferList *_Nonnull input, const AudioTimeStamp *_Nonnull input_time,
                    AudioBufferList *_Nonnull output, const AudioTimeStamp *_Nonnull output_time,
                    void *_Nullable client) {
    (void)device; (void)now; (void)input_time; (void)output_time;
    cp_io *io = client;
    if (!io) return 0;
    atomic_fetch_add_explicit(&io->cycle, 1, memory_order_seq_cst);

    if (output) {
        for (uint32_t i = 0; i < output->mNumberBuffers; i++) {
            if (output->mBuffers[i].mData) {
                memset(output->mBuffers[i].mData, 0, output->mBuffers[i].mDataByteSize);
            }
        }
    }

    cp_source *source = atomic_load_explicit(&io->source, memory_order_seq_cst);
    if (source && input && input->mNumberBuffers > 0) {
        size_t left_stride = 0, right_stride = 0;
        uint32_t left_frames = 0, right_frames = 0;
        float *left = locate(input, atomic_load_explicit(&io->in_left, memory_order_relaxed), &left_stride, &left_frames);
        float *right = locate(input, atomic_load_explicit(&io->in_right, memory_order_relaxed), &right_stride, &right_frames);
        if (left) {
            if (!right) {
                right = left;
                right_stride = left_stride;
                right_frames = left_frames;
            }
            cp_source_write(source, left, left_stride, right, right_stride,
                            left_frames < right_frames ? left_frames : right_frames);
        }
    }

    if (input && input->mNumberBuffers > 0) {
        for (uint32_t pair = 0; pair < CP_IO_MAX_PAIRS; pair++) {
            cp_source *paired = atomic_load_explicit(&io->pair_sources[pair], memory_order_seq_cst);
            if (!paired) continue;
            size_t left_stride = 0, right_stride = 0;
            uint32_t left_frames = 0, right_frames = 0;
            const float *left = locate(input, pair * 2, &left_stride, &left_frames);
            const float *right = locate(input, pair * 2 + 1, &right_stride, &right_frames);
            if (!left || !right) continue;
            cp_source_write(paired, left, left_stride, right, right_stride,
                            left_frames < right_frames ? left_frames : right_frames);
        }
    }

    cp_sink *sink = atomic_load_explicit(&io->sink, memory_order_seq_cst);
    if (sink && output && output->mNumberBuffers > 0) {
        size_t left_stride = 0, right_stride = 0;
        uint32_t left_frames = 0, right_frames = 0;
        float *left = locate(output, atomic_load_explicit(&io->out_left, memory_order_relaxed), &left_stride, &left_frames);
        float *right = locate(output, atomic_load_explicit(&io->out_right, memory_order_relaxed), &right_stride, &right_frames);
        if (left) {
            uint32_t frames = right && right_frames < left_frames ? right_frames : left_frames;
            cp_sink_render(sink, left, left_stride, right == left ? NULL : right, right_stride, frames);
        }
    }

    atomic_fetch_add_explicit(&io->cycle, 1, memory_order_seq_cst);
    return 0;
}

#endif
