// CrosspointDriver.c
//
// Crosspoint virtual microphone driver: a user-space HAL audio driver
// (AudioServerPlugIn) written against <CoreAudio/AudioServerPlugIn.h>.
//
// The driver publishes a pair of devices that share one clock and one ring buffer:
//
//   "Crosspoint Mic"       visible, one stereo input stream    <- what Discord/OBS record
//   "Crosspoint Mic Feed"  hidden,  one 16-channel output stream <- what the Crosspoint app plays into
//
// The Feed's 16 channels are kSlotCount stereo "slots": slot s is channels 2s and 2s+1. Every
// process that records from the Mic hears exactly one slot, chosen by the slot map, a custom
// property on the Feed that the app sets (process ID -> slot). That is how one microphone gives
// each recording app its own mix. A process without a slot hears silence.
//
// Whatever is written to a slot at sample time T is what the Mic delivers to that slot's clients
// for sample time T. Both devices report the same timeline, so the ring is indexed directly by
// sample time and needs no read/write cursors.
//
// SPDX-License-Identifier: MIT

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

//==================================================================================================
// Configuration
//==================================================================================================

enum {
    kSlotCount           = 8,
    kMicChannelCount     = 2,
    kFeedChannelCount    = kSlotCount * kMicChannelCount,
    kMicBytesPerFrame    = kMicChannelCount * (int)sizeof(Float32),
    kFeedBytesPerFrame   = kFeedChannelCount * (int)sizeof(Float32),
    // Frames between two zero time stamps. The header requires at least 10923.
    kZeroTimeStampPeriod = 16384,
    // 65536 frames, about 1.37 s at 48 kHz.
    kRingFrames          = 4 * kZeroTimeStampPeriod,
    // Mic clients (recording processes) the driver can tell apart; further ones hear silence.
    kMaxClients          = 64,
    // Entries the slot map can hold.
    kMaxSlotMapEntries   = 64,
    // How often a realtime slot lookup is retried when the map is replaced underneath it.
    kSlotLookupAttempts  = 4
};

// The slot map: a custom property of the Feed device (global scope, main element, no qualifier).
// Its value is a CFData holding up to kMaxSlotMapEntries pairs of native-endian SInt32:
// { process ID, slot }. Setting it replaces the whole map; an empty CFData clears it.
enum {
    kCrosspointDevicePropertySlotMap = 'cpsl'
};

#define kSampleRate          48000.0
#define kManufacturerName    "Crosspoint"
#define kPlugInBundleID      "app.crosspoint.driver"
#define kMicDeviceName       "Crosspoint Mic"
#define kFeedDeviceName      "Crosspoint Mic Feed"
#define kMicDeviceUID        "CrosspointMic:0"
#define kFeedDeviceUID       "CrosspointFeed:0"
#define kMicModelUID         "CrosspointMic"
#define kFeedModelUID        "CrosspointFeed"

// Sample times beyond +-2^53 lose integer precision in a Float64; rejecting them also keeps all
// SInt64 frame arithmetic below far away from overflow.
#define kSampleTimeLimit     9007199254740992.0

_Static_assert(kRingFrames >= 48000, "the ring must hold at least one second");
_Static_assert(kRingFrames % kZeroTimeStampPeriod == 0, "the ring must be a whole number of clock periods");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_POINTER_LOCK_FREE == 2,
               "IO state must be lock-free");

#define UNUSED(x) ((void)(x))

//==================================================================================================
// Object model
//
// Object IDs are fixed. ID 1 is the plug-in (required by the HAL).
//==================================================================================================

typedef enum {
    kRoleMic  = 0,  // visible device with the input stream
    kRoleFeed = 1   // hidden device with the output stream
} DeviceRole;

typedef enum {
    kObjectKindPlugIn,
    kObjectKindDevice,
    kObjectKindStream
} ObjectKind;

typedef struct {
    ObjectKind  kind;
    DeviceRole  role;   // valid for devices and streams
} ObjectRef;

enum {
    kRoleCount          = 2,
    kDeviceCount        = kRoleCount,
    kObjectIDMicDevice  = 2,
    kObjectIDMicStream  = 3,
    kObjectIDFeedDevice = 4,
    kObjectIDFeedStream = 5
};

static AudioObjectID DeviceObjectID(DeviceRole role)
{
    return (role == kRoleMic) ? kObjectIDMicDevice : kObjectIDFeedDevice;
}

static AudioObjectID StreamObjectID(DeviceRole role)
{
    return (role == kRoleMic) ? kObjectIDMicStream : kObjectIDFeedStream;
}

static Boolean ResolveObject(AudioObjectID objectID, ObjectRef* outObject)
{
    switch (objectID) {
    case kAudioObjectPlugInObject:
        *outObject = (ObjectRef){ kObjectKindPlugIn, kRoleMic };
        return true;
    case kObjectIDMicDevice:
        *outObject = (ObjectRef){ kObjectKindDevice, kRoleMic };
        return true;
    case kObjectIDMicStream:
        *outObject = (ObjectRef){ kObjectKindStream, kRoleMic };
        return true;
    case kObjectIDFeedDevice:
        *outObject = (ObjectRef){ kObjectKindDevice, kRoleFeed };
        return true;
    case kObjectIDFeedStream:
        *outObject = (ObjectRef){ kObjectKindStream, kRoleFeed };
        return true;
    default:
        return false;
    }
}

static Boolean ResolveDevice(AudioObjectID objectID, ObjectRef* outDevice)
{
    return ResolveObject(objectID, outDevice) && outDevice->kind == kObjectKindDevice;
}

static UInt32 ChannelCount(DeviceRole role)
{
    return (role == kRoleMic) ? kMicChannelCount : kFeedChannelCount;
}

//==================================================================================================
// State
//==================================================================================================

// Serializes everything that changes state from a non-realtime thread: StartIO/StopIO, the client
// table and the slot map. Never taken on the IO thread.
static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;

// The host, for change notifications. Set by Initialize.
static _Atomic(AudioServerPlugInHostRef) gHost = NULL;

// Host clock ticks per zero-time-stamp period. Written once by Initialize, before the host can
// start any IO; zero means "not initialized".
static Float64 gHostTicksPerPeriod = 0.0;

// The loopback that connects the Feed to the Mic.
typedef struct {
    // Number of StartIO calls outstanding per device (indexed by DeviceRole) and in total.
    // Written under gStateMutex, read lock-free by the property and IO paths.
    _Atomic UInt32  deviceIOCount[kRoleCount];
    _Atomic UInt32  ioCount;

    // The shared clock. Sample time 0 is at anchorHostTime; the anchor is taken when the first of
    // the two devices starts IO and stays put until both have stopped, so both devices always
    // report the identical timeline. The seed changes with every new timeline.
    _Atomic UInt64  anchorHostTime;
    _Atomic UInt64  clockSeed;

    // The ring holds valid audio for exactly the sample times in [writeStart, writeEnd): the part
    // of the most recent gap-free run written by the Feed that has not been overwritten yet.
    // Everything else reads as silence, which is what keeps a stopped or stalled Feed from looping
    // stale audio into the Mic.
    //
    // Only the Feed's IO thread (and StartIO while nothing runs) writes these. Within a run both
    // values only ever grow. runCounter is incremented when a new run begins, once before and
    // once after the range is moved, so it is odd exactly while the range is in flux. LoopWrite
    // and LoopRead explain how readers use this to never return anything but audio written for
    // the requested sample time, or silence.
    _Atomic UInt64  runCounter;
    _Atomic SInt64  writeStart;
    _Atomic SInt64  writeEnd;

    // Interleaved frames of kFeedChannelCount samples; frame T lives at index (T % kRingFrames).
    Float32         ring[kRingFrames * kFeedChannelCount];
} Loopback;

static Loopback gLoop;

// The clients of the Mic device: which client ID belongs to which process. Each entry is one
// atomic word, (client ID << 32) | process ID, or 0 if unused (stored process IDs are positive).
// Written under gStateMutex, read lock-free by the IO path.
static _Atomic UInt64 gClients[kMaxClients];

// The slot map: which process hears which slot. Each entry is (process ID << 32) | slot; entries
// are packed from index 0 and the first 0 ends the map. There are two tables, of which the one
// selected by the low bit of gSlotMapGeneration is live. A new map is written into the other
// table and then published by incrementing the generation, all under gStateMutex. The IO path
// reads the live table without locking and checks the generation afterwards: a table is only ever
// written after the generation has moved on from it, so an unchanged generation proves that the
// table was not being modified while it was read.
static _Atomic UInt64 gSlotTables[2][kMaxSlotMapEntries];
static _Atomic UInt64 gSlotMapGeneration = 0;

// mach_absolute_time() is safe on a realtime thread (it does not block), but its declaration does
// not carry the realtime attribute. This wrapper vouches for it, so that -Wfunction-effects can
// verify everything else the IO entry points call.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wfunction-effects"
static UInt64 HostTimeNow(void) CA_REALTIME_API
{
    return mach_absolute_time();
}
#pragma clang diagnostic pop

//==================================================================================================
// Clients and slots
//==================================================================================================

// Records that `clientID` belongs to process `pid`, or forgets the client if `pid` is not a valid
// process ID. If the table is full the client is not recorded and will hear silence.
static void SetClientProcess(UInt32 clientID, pid_t pid)
{
    const UInt64 entry = (pid > 0) ? (((UInt64)clientID << 32) | (UInt64)(UInt32)pid) : 0;

    pthread_mutex_lock(&gStateMutex);
    int index = -1;
    for (int i = 0; i < kMaxClients; ++i) {
        const UInt64 existing = atomic_load(&gClients[i]);
        if (existing != 0 && (UInt32)(existing >> 32) == clientID) {
            index = i;      // the client is known: update it in place
            break;
        }
        if (existing == 0 && index < 0) {
            index = i;      // the first free entry, in case the client is new
        }
    }
    if (index >= 0) {
        atomic_store(&gClients[index], entry);
    }
    pthread_mutex_unlock(&gStateMutex);
}

// Realtime: finds the slot the given Mic client hears. False if the client is unknown or its
// process has no entry in the slot map.
static Boolean SlotForClient(UInt32 clientID, UInt32* outSlot)
{
    UInt32 pid = 0;
    for (int i = 0; i < kMaxClients; ++i) {
        const UInt64 entry = atomic_load(&gClients[i]);
        if (entry != 0 && (UInt32)(entry >> 32) == clientID) {
            pid = (UInt32)entry;
            break;
        }
    }
    if (pid == 0) {
        return false;
    }

    for (int attempt = 0; attempt < kSlotLookupAttempts; ++attempt) {
        const UInt64 generation = atomic_load(&gSlotMapGeneration);
        const _Atomic UInt64* const table = gSlotTables[generation & 1];
        Boolean found = false;
        UInt32 slot = 0;
        for (int i = 0; i < kMaxSlotMapEntries; ++i) {
            const UInt64 entry = atomic_load(&table[i]);
            if (entry == 0) {
                break;
            }
            if ((UInt32)(entry >> 32) == pid) {
                // If a process is listed more than once, its first entry counts.
                slot = (UInt32)entry;
                found = true;
                break;
            }
        }
        if (atomic_load(&gSlotMapGeneration) == generation) {
            *outSlot = slot;
            return found && slot < kSlotCount;
        }
        // The map was replaced during the lookup; look again in the new one.
    }
    return false;
}

// Replaces the slot map with the pairs in `data`. Validates everything before changing anything.
static OSStatus SetSlotMap(CFDataRef data, Boolean* outChanged)
{
    enum { kPairSize = 2 * (int)sizeof(SInt32) };
    UInt64 entries[kMaxSlotMapEntries];
    memset(entries, 0, sizeof(entries));
    *outChanged = false;

    const CFIndex length = CFDataGetLength(data);
    if (length % kPairSize != 0 || length > kMaxSlotMapEntries * kPairSize) {
        return kAudioHardwareBadPropertySizeError;
    }
    const UInt8* const bytes = CFDataGetBytePtr(data);
    for (CFIndex i = 0; i < length / kPairSize; ++i) {
        SInt32 pair[2];
        memcpy(pair, bytes + i * kPairSize, sizeof(pair));
        if (pair[0] <= 0 || pair[1] < 0 || pair[1] >= kSlotCount) {
            return kAudioHardwareIllegalOperationError;
        }
        entries[i] = ((UInt64)(UInt32)pair[0] << 32) | (UInt64)(UInt32)pair[1];
    }

    pthread_mutex_lock(&gStateMutex);
    const UInt64 generation = atomic_load(&gSlotMapGeneration);
    const _Atomic UInt64* const live = gSlotTables[generation & 1];
    _Atomic UInt64* const spare = gSlotTables[(generation + 1) & 1];
    for (int i = 0; i < kMaxSlotMapEntries; ++i) {
        if (atomic_load(&live[i]) != entries[i]) {
            *outChanged = true;
        }
    }
    if (*outChanged) {
        for (int i = 0; i < kMaxSlotMapEntries; ++i) {
            atomic_store(&spare[i], entries[i]);
        }
        atomic_store(&gSlotMapGeneration, generation + 1);
    }
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

// Returns the current slot map in the format SetSlotMap takes (+1 reference).
static CFDataRef CopySlotMap(void)
{
    SInt32 pairs[kMaxSlotMapEntries][2];
    CFIndex count = 0;

    pthread_mutex_lock(&gStateMutex);
    const _Atomic UInt64* const live = gSlotTables[atomic_load(&gSlotMapGeneration) & 1];
    for (int i = 0; i < kMaxSlotMapEntries; ++i) {
        const UInt64 entry = atomic_load(&live[i]);
        if (entry == 0) {
            break;
        }
        pairs[count][0] = (SInt32)(UInt32)(entry >> 32);
        pairs[count][1] = (SInt32)(UInt32)entry;
        ++count;
    }
    pthread_mutex_unlock(&gStateMutex);
    return CFDataCreate(NULL, (const UInt8*)pairs, count * (CFIndex)sizeof(pairs[0]));
}

//==================================================================================================
// Ring buffer (real-time safe: no locks, no allocation, no system calls)
//==================================================================================================

static Boolean FrameFromSampleTime(Float64 sampleTime, SInt64* outFrame)
{
    // Written so that NaN fails the test.
    if (!(sampleTime > -kSampleTimeLimit && sampleTime < kSampleTimeLimit)) {
        return false;
    }
    *outFrame = (SInt64)sampleTime;
    return true;
}

// Copies the Feed's frames [first, first + count) into the ring, splitting the copy where the ring
// wraps. Requires 0 <= first and 0 <= count <= kRingFrames.
static void CopyIntoRing(Float32* ring, SInt64 first, const Float32* source, SInt64 count)
{
    const SInt64 offset = first % kRingFrames;
    const SInt64 head = (count < kRingFrames - offset) ? count : kRingFrames - offset;
    memcpy(ring + offset * kFeedChannelCount, source, (size_t)head * kFeedBytesPerFrame);
    memcpy(ring, source + head * kFeedChannelCount, (size_t)(count - head) * kFeedBytesPerFrame);
}

// Copies the two channels of `slot` for frames [first, first + count) out of the ring. Requires
// 0 <= first, 0 <= count <= kRingFrames and slot < kSlotCount.
static void CopySlotFromRing(const Float32* ring, SInt64 first, UInt32 slot, Float32* destination, SInt64 count)
{
    SInt64 index = first % kRingFrames;
    for (SInt64 i = 0; i < count; ++i) {
        const Float32* const frame = ring + index * kFeedChannelCount + slot * kMicChannelCount;
        destination[i * kMicChannelCount] = frame[0];
        destination[i * kMicChannelCount + 1] = frame[1];
        if (++index == kRingFrames) {
            index = 0;
        }
    }
}

// Begins a new run of valid audio: empties the valid range and moves it to `frame`.
static void LoopBeginRun(SInt64 frame)
{
    atomic_fetch_add(&gLoop.runCounter, 1);
    atomic_store(&gLoop.writeStart, frame);
    atomic_store(&gLoop.writeEnd, frame);
    atomic_fetch_add(&gLoop.runCounter, 1);
}

// Feed side: stores `frameCount` frames (all slots) for sample times starting at `sampleTime`.
static void LoopWrite(Float64 sampleTime, const Float32* source, UInt32 frameCount)
{
    SInt64 start;
    if (!FrameFromSampleTime(sampleTime, &start)) {
        return;
    }
    const SInt64 end = start + (SInt64)frameCount;

    // Frames before the timeline origin can never be read, and of an oversized buffer only the
    // newest ring's worth survives anyway.
    SInt64 first = (start < 0) ? 0 : start;
    if (end - first > kRingFrames) {
        first = end - kRingFrames;
    }
    if (first >= end) {
        return;
    }

    // A write that does not continue the previous one (the Feed skipped a cycle or restarted)
    // invalidates everything written before and begins a new run.
    if (first != atomic_load(&gLoop.writeEnd)) {
        LoopBeginRun(first);
    }

    // Publication order: writeStart is raised past the frames this write is about to overwrite
    // before the first sample is touched, and writeEnd is advanced only after the last sample is
    // in place. At every instant the frames in [writeStart, writeEnd) are therefore intact in the
    // ring, and a reader can tell afterwards whether frames it copied were being overwritten:
    // writeStart will have moved past them.
    if (atomic_load(&gLoop.writeStart) < end - kRingFrames) {
        atomic_store(&gLoop.writeStart, end - kRingFrames);
    }
    // The samples are plain memory, and on ARM plain stores are not ordered against the atomic
    // stores before them. The barrier makes "announce, then overwrite" hold for other cores too.
    // (The opposite end needs none: the atomic store of writeEnd is ordered after all earlier
    // stores by itself.)
    atomic_thread_fence(memory_order_seq_cst);
    CopyIntoRing(gLoop.ring, first, source + (first - start) * kFeedChannelCount, end - first);
    atomic_store(&gLoop.writeEnd, end);
}

// Mic side: fills `destination` with the two channels of `slot` for the sample times starting at
// `sampleTime`, using silence for every frame the Feed has not (or no longer) provided. Without a
// slot the whole buffer is silence.
static void LoopRead(Float64 sampleTime, Boolean hasSlot, UInt32 slot, Float32* destination, UInt32 frameCount)
{
    memset(destination, 0, (size_t)frameCount * kMicBytesPerFrame);

    SInt64 start;
    if (!hasSlot || slot >= kSlotCount || !FrameFromSampleTime(sampleTime, &start)) {
        return;
    }
    const SInt64 end = start + (SInt64)frameCount;

    const UInt64 run = atomic_load(&gLoop.runCounter);
    if ((run & 1) != 0) {
        return;     // a new run is just beginning; it has no audio yet
    }
    // writeEnd is loaded before writeStart. Within a run both only grow, so this pairing can only
    // shrink the range, never extend it over frames that were not written.
    const SInt64 writeEnd = atomic_load(&gLoop.writeEnd);
    const SInt64 writeStart = atomic_load(&gLoop.writeStart);
    SInt64 lo = (start > writeStart) ? start : writeStart;
    const SInt64 hi = (end < writeEnd) ? end : writeEnd;
    if (lo >= hi) {
        return;
    }
    // A valid range never spans more than the ring. Should the two loads above ever straddle the
    // beginning of a new run, they can describe more; the check after the copy then discards the
    // result, but the copy itself has to stay inside the ring regardless.
    if (hi - lo > kRingFrames) {
        lo = hi - kRingFrames;
    }
    Float32* const target = destination + (lo - start) * kMicChannelCount;
    CopySlotFromRing(gLoop.ring, lo, slot, target, hi - lo);

    // The counterpart of the barrier in LoopWrite: without it the CPU may perform the loads of
    // the check below before it has finished the loads of the copy above, and the check would
    // vouch for samples that were read after it.
    atomic_thread_fence(memory_order_seq_cst);

    // Now check what happened in the meantime. Frames below the current writeStart have expired:
    // the Feed was overwriting them during the copy, so they may be torn. And if a new run began
    // at any point since runCounter was loaded, neither the range nor the copy can be trusted.
    // Either way the affected frames are no longer valid audio, and what is not valid is silence.
    SInt64 expired = atomic_load(&gLoop.writeStart);
    if (atomic_load(&gLoop.runCounter) != run || expired > hi) {
        expired = hi;
    }
    if (expired > lo) {
        memset(target, 0, (size_t)(expired - lo) * kMicBytesPerFrame);
    }
}

//==================================================================================================
// Property values
//==================================================================================================

static CFStringRef CopyConstantString(CFStringRef string)
{
    return (CFStringRef)CFRetain(string);
}

static CFStringRef CopyDeviceName(DeviceRole role)
{
    return CopyConstantString((role == kRoleFeed) ? CFSTR(kFeedDeviceName) : CFSTR(kMicDeviceName));
}

static CFStringRef CopyDeviceUID(DeviceRole role)
{
    return CopyConstantString((role == kRoleFeed) ? CFSTR(kFeedDeviceUID) : CFSTR(kMicDeviceUID));
}

static CFStringRef CopyModelUID(DeviceRole role)
{
    return CopyConstantString((role == kRoleFeed) ? CFSTR(kFeedModelUID) : CFSTR(kMicModelUID));
}

static AudioObjectID FindDeviceWithUID(CFStringRef uid)
{
    if (CFEqual(uid, CFSTR(kMicDeviceUID))) {
        return kObjectIDMicDevice;
    }
    if (CFEqual(uid, CFSTR(kFeedDeviceUID))) {
        return kObjectIDFeedDevice;
    }
    return kAudioObjectUnknown;
}

static AudioStreamBasicDescription StreamFormat(DeviceRole role)
{
    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = kSampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;   // interleaved
    format.mBytesPerPacket = ChannelCount(role) * (UInt32)sizeof(Float32);
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = ChannelCount(role) * (UInt32)sizeof(Float32);
    format.mChannelsPerFrame = ChannelCount(role);
    format.mBitsPerChannel = 8 * sizeof(Float32);
    return format;
}

static Boolean IsStreamFormat(DeviceRole role, const AudioStreamBasicDescription* candidate)
{
    const AudioStreamBasicDescription format = StreamFormat(role);
    return candidate->mSampleRate == format.mSampleRate
        && candidate->mFormatID == format.mFormatID
        && candidate->mFormatFlags == format.mFormatFlags
        && candidate->mBytesPerPacket == format.mBytesPerPacket
        && candidate->mFramesPerPacket == format.mFramesPerPacket
        && candidate->mBytesPerFrame == format.mBytesPerFrame
        && candidate->mChannelsPerFrame == format.mChannelsPerFrame
        && candidate->mBitsPerChannel == format.mBitsPerChannel;
}

// True if an owned object of class `classID` (a direct subclass of AudioObject) passes the class
// filter that kAudioObjectPropertyOwnedObjects takes as its qualifier. An empty filter passes
// everything.
static Boolean PassesClassFilter(AudioClassID classID, UInt32 qualifierSize, const void* qualifier)
{
    const UInt32 count = (qualifier != NULL) ? qualifierSize / (UInt32)sizeof(AudioClassID) : 0;
    if (count == 0) {
        return true;
    }
    for (UInt32 i = 0; i < count; ++i) {
        AudioClassID wanted;
        memcpy(&wanted, (const UInt8*)qualifier + i * sizeof(AudioClassID), sizeof(wanted));
        if (wanted == classID || wanted == kAudioObjectClassID) {
            return true;
        }
    }
    return false;
}

//==================================================================================================
// Property output
//
// GetPropertyDataSize and GetPropertyData run through the same code: every property is produced by
// one of the Put functions below, which either only measures (sizeOnly) or bounds-checks and
// writes. That makes it impossible for the reported size and the written data to disagree, and
// HasProperty is simply "a size query succeeds".
//==================================================================================================

typedef struct {
    Boolean sizeOnly;
    void*   data;       // may be NULL when capacity is 0
    UInt32  capacity;   // bytes available at `data`
    UInt32  size;       // result: bytes written, or bytes required for a size query
} PropertyOut;

// A fixed-size value: all or nothing.
static OSStatus PutBytes(PropertyOut* out, const void* value, UInt32 size)
{
    if (!out->sizeOnly) {
        if (out->capacity < size) {
            return kAudioHardwareBadPropertySizeError;
        }
        memcpy(out->data, value, size);
    }
    out->size = size;
    return kAudioHardwareNoError;
}

static OSStatus PutUInt32(PropertyOut* out, UInt32 value)
{
    return PutBytes(out, &value, sizeof(value));
}

// A list: as is the HAL convention, a buffer smaller than the list receives as many whole items
// as fit.
static OSStatus PutList(PropertyOut* out, const void* items, UInt32 itemSize, UInt32 itemCount)
{
    if (!out->sizeOnly) {
        const UInt32 fits = out->capacity / itemSize;
        if (itemCount > fits) {
            itemCount = fits;
        }
        if (itemCount > 0) {
            memcpy(out->data, items, (size_t)itemCount * itemSize);
        }
    }
    out->size = itemCount * itemSize;
    return kAudioHardwareNoError;
}

// CoreFoundation-typed properties (strings, the slot map) are returned as one object reference
// that the caller owns, per the HAL convention. WantsObject says whether the object is needed at
// all, so that size queries and undersized requests do not create one:
//
//     return PutObject(out, WantsObject(out) ? CopySomething() : NULL);
static Boolean WantsObject(const PropertyOut* out)
{
    return !out->sizeOnly && out->capacity >= sizeof(CFTypeRef);
}

// Consumes the +1 reference on `object`, handing it to the caller of the property.
static OSStatus PutObject(PropertyOut* out, CFTypeRef object)
{
    if (!WantsObject(out)) {
        return PutBytes(out, NULL, sizeof(CFTypeRef));  // measures, or reports the size error
    }
    if (object == NULL) {
        return kAudioHardwareUnspecifiedError;
    }
    return PutBytes(out, &object, sizeof(object));
}

static OSStatus PutFormatList(PropertyOut* out, DeviceRole role)
{
    AudioStreamRangedDescription description;
    memset(&description, 0, sizeof(description));
    description.mFormat = StreamFormat(role);
    description.mSampleRateRange.mMinimum = kSampleRate;
    description.mSampleRateRange.mMaximum = kSampleRate;
    return PutList(out, &description, sizeof(description), 1);
}

// The Mic is plain stereo. The Feed's channels are carriers for kSlotCount independent stereo
// mixes, so they are labelled as discrete channels rather than as a surround layout.
static OSStatus PutChannelLayout(PropertyOut* out, DeviceRole role)
{
    enum {
        kDescriptionsOffset = offsetof(AudioChannelLayout, mChannelDescriptions),
        kMaxLayoutSize = kDescriptionsOffset + kFeedChannelCount * sizeof(AudioChannelDescription)
    };
    const UInt32 channelCount = ChannelCount(role);
    AudioChannelLayout header;
    AudioChannelDescription descriptions[kFeedChannelCount];
    UInt8 layout[kMaxLayoutSize];

    memset(&header, 0, sizeof(header));
    header.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
    header.mNumberChannelDescriptions = channelCount;
    memset(descriptions, 0, sizeof(descriptions));
    if (role == kRoleMic) {
        descriptions[0].mChannelLabel = kAudioChannelLabel_Left;
        descriptions[1].mChannelLabel = kAudioChannelLabel_Right;
    } else {
        for (UInt32 channel = 0; channel < channelCount; ++channel) {
            descriptions[channel].mChannelLabel = kAudioChannelLabel_Discrete_0 + channel;
        }
    }

    // AudioChannelLayout is a variable-length struct, so it is assembled as bytes.
    memcpy(layout, &header, kDescriptionsOffset);
    memcpy(layout + kDescriptionsOffset, descriptions, channelCount * sizeof(AudioChannelDescription));
    return PutBytes(out, layout, kDescriptionsOffset + channelCount * (UInt32)sizeof(AudioChannelDescription));
}

//==================================================================================================
// Property tables
//==================================================================================================

static OSStatus QueryPlugInProperty(const AudioObjectPropertyAddress* address, UInt32 qualifierSize,
                                    const void* qualifier, PropertyOut* out)
{
    if (address->mScope != kAudioObjectPropertyScopeGlobal || address->mElement != kAudioObjectPropertyElementMain) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        return PutUInt32(out, kAudioObjectClassID);
    case kAudioObjectPropertyClass:
        return PutUInt32(out, kAudioPlugInClassID);
    case kAudioObjectPropertyOwner:
        return PutUInt32(out, kAudioObjectUnknown);
    case kAudioObjectPropertyName:
    case kAudioObjectPropertyManufacturer:
        return PutObject(out, WantsObject(out) ? CopyConstantString(CFSTR(kManufacturerName)) : NULL);
    case kAudioPlugInPropertyBundleID:
        return PutObject(out, WantsObject(out) ? CopyConstantString(CFSTR(kPlugInBundleID)) : NULL);
    case kAudioPlugInPropertyResourceBundle:
        // An empty path: resources, if there ever are any, live in the plug-in bundle itself.
        return PutObject(out, WantsObject(out) ? CopyConstantString(CFSTR("")) : NULL);

    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: {
        // The hidden Feed device is listed too; the HAL hides it based on IsHidden.
        const AudioObjectID devices[kDeviceCount] = { kObjectIDMicDevice, kObjectIDFeedDevice };
        const Boolean listed = address->mSelector == kAudioPlugInPropertyDeviceList
                            || PassesClassFilter(kAudioDeviceClassID, qualifierSize, qualifier);
        return PutList(out, devices, sizeof(AudioObjectID), listed ? kDeviceCount : 0);
    }

    case kAudioPlugInPropertyTranslateUIDToDevice: {
        AudioObjectID device = kAudioObjectUnknown;
        if (!out->sizeOnly) {
            CFStringRef uid = NULL;
            if (qualifier == NULL || qualifierSize != sizeof(CFStringRef)) {
                return kAudioHardwareIllegalOperationError;
            }
            memcpy(&uid, qualifier, sizeof(uid));
            if (uid == NULL || CFGetTypeID(uid) != CFStringGetTypeID()) {
                return kAudioHardwareIllegalOperationError;
            }
            device = FindDeviceWithUID(uid);
        }
        return PutUInt32(out, device);
    }

    // The plug-in has neither boxes nor clock devices.
    case kAudioPlugInPropertyBoxList:
    case kAudioPlugInPropertyClockDeviceList:
        return PutList(out, NULL, sizeof(AudioObjectID), 0);
    case kAudioPlugInPropertyTranslateUIDToBox:
    case kAudioPlugInPropertyTranslateUIDToClockDevice:
        return PutUInt32(out, kAudioObjectUnknown);

    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus QueryDeviceProperty(const ObjectRef* device, const AudioObjectPropertyAddress* address,
                                    UInt32 qualifierSize, const void* qualifier, PropertyOut* out)
{
    const DeviceRole role = device->role;
    const AudioObjectPropertyScope scope = address->mScope;
    const AudioObjectPropertyScope streamScope =
        (role == kRoleMic) ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;

    if (address->mElement != kAudioObjectPropertyElementMain) {
        return kAudioHardwareUnknownPropertyError;
    }
    if (scope != kAudioObjectPropertyScopeGlobal && scope != kAudioObjectPropertyScopeInput
        && scope != kAudioObjectPropertyScopeOutput) {
        return kAudioHardwareUnknownPropertyError;
    }
    // Whether the queried scope includes the side of the device that has the stream.
    const Boolean coversStream = (scope == kAudioObjectPropertyScopeGlobal || scope == streamScope);

    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        return PutUInt32(out, kAudioObjectClassID);
    case kAudioObjectPropertyClass:
        return PutUInt32(out, kAudioDeviceClassID);
    case kAudioObjectPropertyOwner:
        return PutUInt32(out, kAudioObjectPlugInObject);
    case kAudioObjectPropertyName:
        return PutObject(out, WantsObject(out) ? CopyDeviceName(role) : NULL);
    case kAudioObjectPropertyManufacturer:
        return PutObject(out, WantsObject(out) ? CopyConstantString(CFSTR(kManufacturerName)) : NULL);
    case kAudioDevicePropertyDeviceUID:
        return PutObject(out, WantsObject(out) ? CopyDeviceUID(role) : NULL);
    case kAudioDevicePropertyModelUID:
        return PutObject(out, WantsObject(out) ? CopyModelUID(role) : NULL);
    case kAudioDevicePropertyTransportType:
        return PutUInt32(out, kAudioDeviceTransportTypeVirtual);

    case kAudioObjectPropertyOwnedObjects:
    case kAudioDevicePropertyStreams: {
        const AudioObjectID stream = StreamObjectID(role);
        const Boolean listed = coversStream
            && (address->mSelector == kAudioDevicePropertyStreams
                || PassesClassFilter(kAudioStreamClassID, qualifierSize, qualifier));
        return PutList(out, &stream, sizeof(stream), listed ? 1 : 0);
    }
    case kAudioObjectPropertyControlList:
        return PutList(out, NULL, sizeof(AudioObjectID), 0);
    case kAudioDevicePropertyRelatedDevices: {
        // Each device stands alone here; the pairing with its sibling is private to the driver.
        const AudioObjectID self = DeviceObjectID(role);
        return PutList(out, &self, sizeof(self), 1);
    }

    case kAudioDevicePropertyClockDomain:
        return PutUInt32(out, 0);
    case kAudioDevicePropertyClockAlgorithm:
        // The zero time stamps are computed, not measured, so they need no smoothing.
        return PutUInt32(out, kAudioDeviceClockAlgorithmRaw);
    case kAudioDevicePropertyClockIsStable:
        return PutUInt32(out, 1);
    case kAudioDevicePropertyDeviceIsAlive:
        return PutUInt32(out, 1);
    case kAudioDevicePropertyDeviceIsRunning:
        return PutUInt32(out, atomic_load(&gLoop.deviceIOCount[role]) > 0 ? 1 : 0);
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        // Only the Mic, and only as an input.
        return PutUInt32(out, (role == kRoleMic && coversStream) ? 1 : 0);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        return PutUInt32(out, 0);
    case kAudioDevicePropertyIsHidden:
        return PutUInt32(out, (role == kRoleFeed) ? 1 : 0);

    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset:
        return PutUInt32(out, 0);
    case kAudioDevicePropertyZeroTimeStampPeriod:
        return PutUInt32(out, kZeroTimeStampPeriod);
    case kAudioDevicePropertyNominalSampleRate: {
        const Float64 rate = kSampleRate;
        return PutBytes(out, &rate, sizeof(rate));
    }
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        const AudioValueRange range = { kSampleRate, kSampleRate };
        return PutList(out, &range, sizeof(range), 1);
    }

    // The channel properties exist only on the side of the device that has channels.
    case kAudioDevicePropertyPreferredChannelsForStereo: {
        const UInt32 channels[2] = { 1, 2 };
        if (scope != streamScope) {
            return kAudioHardwareUnknownPropertyError;
        }
        return PutBytes(out, channels, sizeof(channels));
    }
    case kAudioDevicePropertyPreferredChannelLayout:
        if (scope != streamScope) {
            return kAudioHardwareUnknownPropertyError;
        }
        return PutChannelLayout(out, role);

    // The slot map and its announcement to the host exist only on the Feed, in the global scope.
    case kAudioObjectPropertyCustomPropertyInfoList: {
        const AudioServerPlugInCustomPropertyInfo info = {
            .mSelector = kCrosspointDevicePropertySlotMap,
            .mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
            .mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone
        };
        if (role != kRoleFeed || scope != kAudioObjectPropertyScopeGlobal) {
            return kAudioHardwareUnknownPropertyError;
        }
        return PutList(out, &info, sizeof(info), 1);
    }
    case kCrosspointDevicePropertySlotMap:
        if (role != kRoleFeed || scope != kAudioObjectPropertyScopeGlobal) {
            return kAudioHardwareUnknownPropertyError;
        }
        return PutObject(out, WantsObject(out) ? CopySlotMap() : NULL);

    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus QueryStreamProperty(const ObjectRef* stream, const AudioObjectPropertyAddress* address,
                                    PropertyOut* out)
{
    if (address->mScope != kAudioObjectPropertyScopeGlobal || address->mElement != kAudioObjectPropertyElementMain) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        return PutUInt32(out, kAudioObjectClassID);
    case kAudioObjectPropertyClass:
        return PutUInt32(out, kAudioStreamClassID);
    case kAudioObjectPropertyOwner:
        return PutUInt32(out, DeviceObjectID(stream->role));
    case kAudioObjectPropertyOwnedObjects:
        return PutList(out, NULL, sizeof(AudioObjectID), 0);

    case kAudioStreamPropertyIsActive:
        return PutUInt32(out, 1);
    case kAudioStreamPropertyDirection:
        return PutUInt32(out, (stream->role == kRoleMic) ? 1 : 0);
    case kAudioStreamPropertyTerminalType:
        return PutUInt32(out, (stream->role == kRoleMic) ? kAudioStreamTerminalTypeMicrophone
                                                         : kAudioStreamTerminalTypeLine);
    case kAudioStreamPropertyStartingChannel:
        return PutUInt32(out, 1);
    case kAudioStreamPropertyLatency:
        return PutUInt32(out, 0);

    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: {
        const AudioStreamBasicDescription format = StreamFormat(stream->role);
        return PutBytes(out, &format, sizeof(format));
    }
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
        return PutFormatList(out, stream->role);

    default:
        return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus QueryProperty(const ObjectRef* object, const AudioObjectPropertyAddress* address,
                              UInt32 qualifierSize, const void* qualifier, PropertyOut* out)
{
    switch (object->kind) {
    case kObjectKindPlugIn:
        return QueryPlugInProperty(address, qualifierSize, qualifier, out);
    case kObjectKindDevice:
        return QueryDeviceProperty(object, address, qualifierSize, qualifier, out);
    case kObjectKindStream:
        return QueryStreamProperty(object, address, out);
    }
    return kAudioHardwareBadObjectError;
}

// Only asked about properties that QueryProperty has confirmed to exist on `object`.
//
// The sample rate and the stream formats are settable so that clients which insist on "setting"
// the format they want succeed as long as they ask for the one format there is. Nothing ever
// changes, so no configuration change is requested from the host. The slot map is the one
// property that really changes.
static Boolean IsSettableProperty(const ObjectRef* object, AudioObjectPropertySelector selector)
{
    switch (object->kind) {
    case kObjectKindPlugIn:
        return false;
    case kObjectKindDevice:
        return selector == kAudioDevicePropertyNominalSampleRate || selector == kCrosspointDevicePropertySlotMap;
    case kObjectKindStream:
        return selector == kAudioStreamPropertyVirtualFormat || selector == kAudioStreamPropertyPhysicalFormat;
    }
    return false;
}

//==================================================================================================
// Driver interface
//==================================================================================================

static AudioServerPlugInDriverInterface gDriverInterface;
static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;
// The one and only driver instance. It is static and lives as long as the host process.
static const AudioServerPlugInDriverRef gDriverRef = &gDriverInterfacePtr;
static _Atomic UInt32 gDriverRefCount = 0;

#pragma mark IUnknown

static ULONG Crosspoint_AddRef(void* inDriver)
{
    if (inDriver != gDriverRef) {
        return 0;
    }
    return atomic_fetch_add(&gDriverRefCount, 1) + 1;
}

static ULONG Crosspoint_Release(void* inDriver)
{
    if (inDriver != gDriverRef) {
        return 0;
    }
    // Never below zero, whatever the caller does. There is nothing to free at zero.
    UInt32 count = atomic_load(&gDriverRefCount);
    while (count > 0 && !atomic_compare_exchange_weak(&gDriverRefCount, &count, count - 1)) {
    }
    return (count > 0) ? count - 1 : 0;
}

static HRESULT Crosspoint_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface)
{
    if (outInterface == NULL) {
        return E_POINTER;
    }
    *outInterface = NULL;
    if (inDriver != gDriverRef) {
        return E_INVALIDARG;
    }
    const CFUUIDBytes unknownInterface = CFUUIDGetUUIDBytes(IUnknownUUID);
    const CFUUIDBytes driverInterface = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    if (memcmp(&inUUID, &unknownInterface, sizeof(CFUUIDBytes)) != 0
        && memcmp(&inUUID, &driverInterface, sizeof(CFUUIDBytes)) != 0) {
        return E_NOINTERFACE;
    }
    Crosspoint_AddRef(inDriver);
    *outInterface = gDriverRef;
    return S_OK;
}

#pragma mark Basic operations

static OSStatus Crosspoint_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost)
{
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    if (inHost == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.numer == 0 || timebase.denom == 0) {
        return kAudioHardwareUnspecifiedError;
    }
    const Float64 hostTicksPerSecond = 1.0e9 * (Float64)timebase.denom / (Float64)timebase.numer;
    gHostTicksPerPeriod = hostTicksPerSecond * (Float64)kZeroTimeStampPeriod / kSampleRate;
    atomic_store(&gHost, inHost);
    return kAudioHardwareNoError;
}

static OSStatus Crosspoint_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                        const AudioServerPlugInClientInfo* inClientInfo,
                                        AudioObjectID* outDeviceObjectID)
{
    UNUSED(inDescription);
    UNUSED(inClientInfo);
    UNUSED(outDeviceObjectID);
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Crosspoint_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID)
{
    UNUSED(inDeviceObjectID);
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareUnsupportedOperationError;
}

// Shared by the device operations: checks the driver reference and the device ID.
static OSStatus ValidateDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                               ObjectRef* outDevice)
{
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    if (!ResolveDevice(inDeviceObjectID, outDevice)) {
        return kAudioHardwareBadDeviceError;
    }
    return kAudioHardwareNoError;
}

// Only the Mic's clients are tracked: their process decides which slot they hear. Whoever plays
// into the Feed needs no identity.
static OSStatus Crosspoint_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                           const AudioServerPlugInClientInfo* inClientInfo)
{
    ObjectRef device;
    const OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (inClientInfo == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (device.role == kRoleMic) {
        SetClientProcess(inClientInfo->mClientID, inClientInfo->mProcessID);
    }
    return kAudioHardwareNoError;
}

static OSStatus Crosspoint_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                              const AudioServerPlugInClientInfo* inClientInfo)
{
    ObjectRef device;
    const OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (inClientInfo == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (device.role == kRoleMic) {
        SetClientProcess(inClientInfo->mClientID, 0);
    }
    return kAudioHardwareNoError;
}

// The devices have a fixed configuration and never request a change, so there is nothing to
// perform or abort.
static OSStatus Crosspoint_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                            AudioObjectID inDeviceObjectID,
                                                            UInt64 inChangeAction, void* inChangeInfo)
{
    ObjectRef device;
    UNUSED(inChangeAction);
    UNUSED(inChangeInfo);
    return ValidateDevice(inDriver, inDeviceObjectID, &device);
}

static OSStatus Crosspoint_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                          AudioObjectID inDeviceObjectID,
                                                          UInt64 inChangeAction, void* inChangeInfo)
{
    ObjectRef device;
    UNUSED(inChangeAction);
    UNUSED(inChangeInfo);
    return ValidateDevice(inDriver, inDeviceObjectID, &device);
}

#pragma mark Property operations

static Boolean Crosspoint_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                      pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress)
{
    ObjectRef object;
    PropertyOut out = { .sizeOnly = true };
    UNUSED(inClientProcessID);
    if (inDriver != gDriverRef || inAddress == NULL || !ResolveObject(inObjectID, &object)) {
        return false;
    }
    return QueryProperty(&object, inAddress, 0, NULL, &out) == kAudioHardwareNoError;
}

static OSStatus Crosspoint_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                              pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                              Boolean* outIsSettable)
{
    ObjectRef object;
    PropertyOut out = { .sizeOnly = true };
    UNUSED(inClientProcessID);
    if (inDriver != gDriverRef || !ResolveObject(inObjectID, &object)) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    const OSStatus status = QueryProperty(&object, inAddress, 0, NULL, &out);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    *outIsSettable = IsSettableProperty(&object, inAddress->mSelector);
    return kAudioHardwareNoError;
}

static OSStatus Crosspoint_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                               pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                               UInt32 inQualifierDataSize, const void* inQualifierData,
                                               UInt32* outDataSize)
{
    ObjectRef object;
    PropertyOut out = { .sizeOnly = true };
    UNUSED(inClientProcessID);
    if (inDriver != gDriverRef || !ResolveObject(inObjectID, &object)) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    const OSStatus status = QueryProperty(&object, inAddress, inQualifierDataSize, inQualifierData, &out);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    *outDataSize = out.size;
    return kAudioHardwareNoError;
}

static OSStatus Crosspoint_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                           pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                           UInt32 inQualifierDataSize, const void* inQualifierData,
                                           UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    ObjectRef object;
    PropertyOut out = { .sizeOnly = false, .data = outData, .capacity = inDataSize };
    UNUSED(inClientProcessID);
    if (inDriver != gDriverRef || !ResolveObject(inObjectID, &object)) {
        return kAudioHardwareBadObjectError;
    }
    // A NULL buffer is tolerated only together with a size of zero (an empty list).
    if (inAddress == NULL || outDataSize == NULL || (outData == NULL && inDataSize != 0)) {
        return kAudioHardwareIllegalOperationError;
    }
    const OSStatus status = QueryProperty(&object, inAddress, inQualifierDataSize, inQualifierData, &out);
    *outDataSize = (status == kAudioHardwareNoError) ? out.size : 0;
    return status;
}

// Sets the slot map from the property value, a reference to a CFData, and tells the host if the
// map changed.
static OSStatus SetSlotMapProperty(const AudioObjectPropertyAddress* address, UInt32 dataSize, const void* data)
{
    CFTypeRef value = NULL;
    Boolean changed = false;
    if (dataSize != sizeof(value)) {
        return kAudioHardwareBadPropertySizeError;
    }
    memcpy(&value, data, sizeof(value));
    if (value == NULL || CFGetTypeID(value) != CFDataGetTypeID()) {
        return kAudioHardwareIllegalOperationError;
    }
    const OSStatus status = SetSlotMap((CFDataRef)value, &changed);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    const AudioServerPlugInHostRef host = atomic_load(&gHost);
    if (changed && host != NULL) {
        // A change that touches neither IO nor the structure of the device, so the host is simply
        // notified. Called without holding the state mutex.
        host->PropertiesChanged(host, kObjectIDFeedDevice, 1, address);
    }
    return kAudioHardwareNoError;
}

static OSStatus Crosspoint_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                           pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                           UInt32 inQualifierDataSize, const void* inQualifierData,
                                           UInt32 inDataSize, const void* inData)
{
    ObjectRef object;
    PropertyOut out = { .sizeOnly = true };
    UNUSED(inClientProcessID);
    UNUSED(inQualifierDataSize);
    UNUSED(inQualifierData);
    if (inDriver != gDriverRef || !ResolveObject(inObjectID, &object)) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    const OSStatus status = QueryProperty(&object, inAddress, 0, NULL, &out);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (!IsSettableProperty(&object, inAddress->mSelector) || inData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    if (object.kind == kObjectKindDevice && inAddress->mSelector == kCrosspointDevicePropertySlotMap) {
        return SetSlotMapProperty(inAddress, inDataSize, inData);
    }
    // The remaining settable properties accept exactly the value they already have.
    if (object.kind == kObjectKindDevice) {
        Float64 rate;
        if (inDataSize != sizeof(rate)) {
            return kAudioHardwareBadPropertySizeError;
        }
        memcpy(&rate, inData, sizeof(rate));
        return (rate == kSampleRate) ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
    }
    AudioStreamBasicDescription format;
    if (inDataSize != sizeof(format)) {
        return kAudioHardwareBadPropertySizeError;
    }
    memcpy(&format, inData, sizeof(format));
    return IsStreamFormat(object.role, &format) ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
}

#pragma mark IO operations

static OSStatus Crosspoint_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                   UInt32 inClientID)
{
    ObjectRef device;
    UNUSED(inClientID);
    OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (!(gHostTicksPerPeriod > 0.0)) {
        return kAudioHardwareNotReadyError;
    }

    pthread_mutex_lock(&gStateMutex);
    const UInt32 deviceCount = atomic_load(&gLoop.deviceIOCount[device.role]);
    const UInt32 totalCount = atomic_load(&gLoop.ioCount);
    if (totalCount == UINT32_MAX) {
        status = kAudioHardwareIllegalOperationError;
    } else {
        if (totalCount == 0) {
            // First IO while nothing runs: start a new timeline at "now" with an empty ring. No
            // IO thread is running at this point.
            LoopBeginRun(0);
            atomic_fetch_add(&gLoop.clockSeed, 1);
            atomic_store(&gLoop.anchorHostTime, HostTimeNow());
        }
        atomic_store(&gLoop.deviceIOCount[device.role], deviceCount + 1);
        atomic_store(&gLoop.ioCount, totalCount + 1);
    }
    pthread_mutex_unlock(&gStateMutex);
    return status;
}

static OSStatus Crosspoint_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                  UInt32 inClientID)
{
    ObjectRef device;
    UNUSED(inClientID);
    OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }

    pthread_mutex_lock(&gStateMutex);
    const UInt32 deviceCount = atomic_load(&gLoop.deviceIOCount[device.role]);
    if (deviceCount == 0) {
        status = kAudioHardwareNotRunningError;
    } else {
        // ioCount is the sum of both device counts, so it is non-zero here. Nothing else needs to
        // happen: once the Feed stops writing, the Mic runs past writeEnd and reads silence.
        atomic_store(&gLoop.deviceIOCount[device.role], deviceCount - 1);
        atomic_fetch_sub(&gLoop.ioCount, 1);
    }
    pthread_mutex_unlock(&gStateMutex);
    return status;
}

// Reports the most recent period boundary of the shared timeline. The result is a pure function of
// the anchor and the current host time, so both devices, and any number of callers, see the same
// timeline without sharing any mutable clock state.
static OSStatus Crosspoint_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                            UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime,
                                            UInt64* outSeed) CA_REALTIME_API
{
    ObjectRef device;
    UNUSED(inClientID);
    const OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (atomic_load(&gLoop.ioCount) == 0) {
        return kAudioHardwareNotRunningError;
    }

    const UInt64 anchor = atomic_load(&gLoop.anchorHostTime);
    const UInt64 now = HostTimeNow();
    const UInt64 elapsed = (now > anchor) ? now - anchor : 0;
    // Each boundary is computed from the anchor rather than accumulated, so rounding never adds up.
    const UInt64 periods = (UInt64)((Float64)elapsed / gHostTicksPerPeriod);
    *outSampleTime = (Float64)periods * (Float64)kZeroTimeStampPeriod;
    *outHostTime = anchor + (UInt64)((Float64)periods * gHostTicksPerPeriod);
    *outSeed = atomic_load(&gLoop.clockSeed);
    return kAudioHardwareNoError;
}

static OSStatus Crosspoint_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                             UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo,
                                             Boolean* outWillDoInPlace)
{
    ObjectRef device;
    UNUSED(inClientID);
    const OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (outWillDo == NULL || outWillDoInPlace == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    // The Mic only fills input buffers, the Feed only consumes the finished mix.
    *outWillDo = (device.role == kRoleMic) ? (inOperationID == kAudioServerPlugInIOOperationReadInput)
                                           : (inOperationID == kAudioServerPlugInIOOperationWriteMix);
    *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus Crosspoint_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                            UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                            const AudioServerPlugInIOCycleInfo* inIOCycleInfo) CA_REALTIME_API
{
    ObjectRef device;
    UNUSED(inClientID);
    UNUSED(inOperationID);
    UNUSED(inIOBufferFrameSize);
    UNUSED(inIOCycleInfo);
    return ValidateDevice(inDriver, inDeviceObjectID, &device);
}

static OSStatus Crosspoint_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                         AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID,
                                         UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
                                         void* ioMainBuffer, void* ioSecondaryBuffer) CA_REALTIME_API
{
    ObjectRef device;
    UNUSED(ioSecondaryBuffer);
    const OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (inStreamObjectID != StreamObjectID(device.role)) {
        return kAudioHardwareBadStreamError;
    }
    if (inIOCycleInfo == NULL || ioMainBuffer == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    if (device.role == kRoleFeed && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        LoopWrite(inIOCycleInfo->mOutputTime.mSampleTime, ioMainBuffer, inIOBufferFrameSize);
    } else if (device.role == kRoleMic && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        // The slot is looked up once per buffer, so a buffer never mixes two slots when the map
        // changes; the change takes effect with the client's next buffer.
        UInt32 slot = 0;
        const Boolean hasSlot = SlotForClient(inClientID, &slot);
        LoopRead(inIOCycleInfo->mInputTime.mSampleTime, hasSlot, slot, ioMainBuffer, inIOBufferFrameSize);
    }
    // Any other operation was declined in WillDoIOOperation; should the host run one anyway, the
    // buffer is left untouched rather than failing the IO cycle.
    return kAudioHardwareNoError;
}

static OSStatus Crosspoint_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                          UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                          const AudioServerPlugInIOCycleInfo* inIOCycleInfo) CA_REALTIME_API
{
    ObjectRef device;
    UNUSED(inClientID);
    UNUSED(inOperationID);
    UNUSED(inIOBufferFrameSize);
    UNUSED(inIOCycleInfo);
    return ValidateDevice(inDriver, inDeviceObjectID, &device);
}

#pragma mark Interface table and factory

static AudioServerPlugInDriverInterface gDriverInterface = {
    ._reserved = NULL,
    .QueryInterface = Crosspoint_QueryInterface,
    .AddRef = Crosspoint_AddRef,
    .Release = Crosspoint_Release,
    .Initialize = Crosspoint_Initialize,
    .CreateDevice = Crosspoint_CreateDevice,
    .DestroyDevice = Crosspoint_DestroyDevice,
    .AddDeviceClient = Crosspoint_AddDeviceClient,
    .RemoveDeviceClient = Crosspoint_RemoveDeviceClient,
    .PerformDeviceConfigurationChange = Crosspoint_PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange = Crosspoint_AbortDeviceConfigurationChange,
    .HasProperty = Crosspoint_HasProperty,
    .IsPropertySettable = Crosspoint_IsPropertySettable,
    .GetPropertyDataSize = Crosspoint_GetPropertyDataSize,
    .GetPropertyData = Crosspoint_GetPropertyData,
    .SetPropertyData = Crosspoint_SetPropertyData,
    .StartIO = Crosspoint_StartIO,
    .StopIO = Crosspoint_StopIO,
    .GetZeroTimeStamp = Crosspoint_GetZeroTimeStamp,
    .WillDoIOOperation = Crosspoint_WillDoIOOperation,
    .BeginIOOperation = Crosspoint_BeginIOOperation,
    .DoIOOperation = Crosspoint_DoIOOperation,
    .EndIOOperation = Crosspoint_EndIOOperation
};

// The CFPlugIn factory named in Info.plist (CFPlugInFactories). Returns the driver with one
// reference owned by the caller, or NULL for any type other than the audio server plug-in type.
__attribute__((visibility("default")))
void* CrosspointDriver_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

void* CrosspointDriver_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID)
{
    UNUSED(inAllocator);
    if (inRequestedTypeUUID == NULL || !CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return NULL;
    }
    Crosspoint_AddRef(gDriverRef);
    return gDriverRef;
}
