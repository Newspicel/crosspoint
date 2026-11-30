// CrosspointDriver.c
//
// Crosspoint virtual microphone driver: a user-space HAL audio driver
// (AudioServerPlugIn) written against <CoreAudio/AudioServerPlugIn.h>.
//
// The driver publishes kBusCount independent loopback buses. Each bus is a pair
// of devices that share one clock and one ring buffer:
//
//   "Crosspoint Mic"       visible, one input stream   <- what Discord/OBS record
//   "Crosspoint Mic Feed"  hidden,  one output stream  <- what the Crosspoint app plays into
//
// Whatever is written to the Feed's output stream at sample time T is what the
// Mic's input stream delivers for sample time T. Both devices report the same
// timeline, so the ring is indexed directly by sample time and needs no
// read/write cursors.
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
    kBusCount            = 2,
    kChannelCount        = 2,
    kBytesPerFrame       = kChannelCount * (int)sizeof(Float32),
    // Frames between two zero time stamps. The header requires at least 10923.
    kZeroTimeStampPeriod = 16384,
    // 65536 frames, about 1.37 s at 48 kHz.
    kRingFrames          = 4 * kZeroTimeStampPeriod
};

#define kSampleRate          48000.0
#define kManufacturerName    "Crosspoint"
#define kPlugInBundleID      "app.crosspoint.driver"
#define kMicModelUID         "CrosspointMic"
#define kFeedModelUID        "CrosspointFeed"

// Sample times beyond +-2^53 lose integer precision in a Float64; rejecting them also keeps all
// SInt64 frame arithmetic below far away from overflow.
#define kSampleTimeLimit     9007199254740992.0

_Static_assert(kRingFrames >= 48000, "the ring must hold at least one second");
_Static_assert(kRingFrames % kZeroTimeStampPeriod == 0, "the ring must be a whole number of clock periods");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2, "IO state must be lock-free");

#define UNUSED(x) ((void)(x))

//==================================================================================================
// Object model
//
// Object IDs are fixed. ID 1 is the plug-in (required by the HAL); every bus then owns four
// consecutive IDs: Mic device, Mic input stream, Feed device, Feed output stream.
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
    UInt32      bus;    // valid for devices and streams
    DeviceRole  role;   // valid for devices and streams
} ObjectRef;

enum {
    kRoleCount        = 2,
    kObjectsPerRole   = 2,  // device, stream
    kObjectsPerBus    = kRoleCount * kObjectsPerRole,
    kDeviceCount      = kBusCount * kRoleCount,
    kFirstBusObjectID = kAudioObjectPlugInObject + 1
};

static AudioObjectID DeviceObjectID(UInt32 bus, DeviceRole role)
{
    return kFirstBusObjectID + bus * kObjectsPerBus + (UInt32)role * kObjectsPerRole;
}

static AudioObjectID StreamObjectID(UInt32 bus, DeviceRole role)
{
    return DeviceObjectID(bus, role) + 1;
}

static Boolean ResolveObject(AudioObjectID objectID, ObjectRef* outObject)
{
    if (objectID == kAudioObjectPlugInObject) {
        *outObject = (ObjectRef){ kObjectKindPlugIn, 0, kRoleMic };
        return true;
    }
    if (objectID < kFirstBusObjectID || objectID >= kFirstBusObjectID + kBusCount * kObjectsPerBus) {
        return false;
    }
    const UInt32 index = objectID - kFirstBusObjectID;
    const UInt32 slot = index % kObjectsPerBus;
    outObject->kind = (slot % kObjectsPerRole == 0) ? kObjectKindDevice : kObjectKindStream;
    outObject->bus = index / kObjectsPerBus;
    outObject->role = (slot / kObjectsPerRole == 0) ? kRoleMic : kRoleFeed;
    return true;
}

static Boolean ResolveDevice(AudioObjectID objectID, ObjectRef* outDevice)
{
    return ResolveObject(objectID, outDevice) && outDevice->kind == kObjectKindDevice;
}

//==================================================================================================
// Bus state
//==================================================================================================

typedef struct {
    // Number of StartIO calls outstanding per device (indexed by DeviceRole) and for the bus as a
    // whole. Written under gIOStateMutex, read lock-free by the property and IO paths.
    _Atomic UInt32  deviceIOCount[kRoleCount];
    _Atomic UInt32  busIOCount;

    // The bus clock. Sample time 0 is at anchorHostTime; the anchor is taken when the first of the
    // two devices starts IO and stays put until both have stopped, so both devices always report
    // the identical timeline. The seed changes with every new timeline.
    _Atomic UInt64  anchorHostTime;
    _Atomic UInt64  clockSeed;

    // The ring holds valid audio for exactly the sample times in [writeStart, writeEnd): the part
    // of the most recent gap-free run written by the Feed that has not been overwritten yet.
    // Everything else reads as silence, which is what keeps a stopped or stalled Feed from looping
    // stale audio into the Mic.
    //
    // Only the Feed's IO thread (and StartIO on an idle bus) writes these. Within a run both
    // values only ever grow. runCounter is incremented when a new run begins, once before and
    // once after the range is moved, so it is odd exactly while the range is in flux. BusWrite
    // and BusRead explain how readers use this to never return anything but audio written for
    // the requested sample time, or silence.
    _Atomic UInt64  runCounter;
    _Atomic SInt64  writeStart;
    _Atomic SInt64  writeEnd;

    // Interleaved samples; frame T lives at index (T % kRingFrames).
    Float32         ring[kRingFrames * kChannelCount];
} Bus;

static Bus gBuses[kBusCount];

// Serializes StartIO/StopIO. Never taken on the IO thread.
static pthread_mutex_t gIOStateMutex = PTHREAD_MUTEX_INITIALIZER;

// Host clock ticks per zero-time-stamp period. Written once by Initialize, before the host can
// start any IO; zero means "not initialized".
static Float64 gHostTicksPerPeriod = 0.0;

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

// Copies frames [first, first + count) between a linear buffer and the ring, splitting the copy
// where the ring wraps. Requires 0 <= first and 0 <= count <= kRingFrames.
static void CopyIntoRing(Float32* ring, SInt64 first, const Float32* source, SInt64 count)
{
    const SInt64 offset = first % kRingFrames;
    const SInt64 head = (count < kRingFrames - offset) ? count : kRingFrames - offset;
    memcpy(ring + offset * kChannelCount, source, (size_t)head * kBytesPerFrame);
    memcpy(ring, source + head * kChannelCount, (size_t)(count - head) * kBytesPerFrame);
}

static void CopyFromRing(const Float32* ring, SInt64 first, Float32* destination, SInt64 count)
{
    const SInt64 offset = first % kRingFrames;
    const SInt64 head = (count < kRingFrames - offset) ? count : kRingFrames - offset;
    memcpy(destination, ring + offset * kChannelCount, (size_t)head * kBytesPerFrame);
    memcpy(destination + head * kChannelCount, ring, (size_t)(count - head) * kBytesPerFrame);
}

// Begins a new run of valid audio: empties the valid range and moves it to `frame`.
static void BusBeginRun(Bus* bus, SInt64 frame)
{
    atomic_fetch_add(&bus->runCounter, 1);
    atomic_store(&bus->writeStart, frame);
    atomic_store(&bus->writeEnd, frame);
    atomic_fetch_add(&bus->runCounter, 1);
}

// Feed side: stores `frameCount` frames for sample times starting at `sampleTime`.
static void BusWrite(Bus* bus, Float64 sampleTime, const Float32* source, UInt32 frameCount)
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
    if (first != atomic_load(&bus->writeEnd)) {
        BusBeginRun(bus, first);
    }

    // Publication order: writeStart is raised past the frames this write is about to overwrite
    // before the first sample is touched, and writeEnd is advanced only after the last sample is
    // in place. At every instant the frames in [writeStart, writeEnd) are therefore intact in the
    // ring, and a reader can tell afterwards whether frames it copied were being overwritten:
    // writeStart will have moved past them.
    if (atomic_load(&bus->writeStart) < end - kRingFrames) {
        atomic_store(&bus->writeStart, end - kRingFrames);
    }
    CopyIntoRing(bus->ring, first, source + (first - start) * kChannelCount, end - first);
    atomic_store(&bus->writeEnd, end);
}

// Mic side: fills `destination` with the frames for sample times starting at `sampleTime`, using
// silence for every frame the Feed has not (or no longer) provided.
static void BusRead(Bus* bus, Float64 sampleTime, Float32* destination, UInt32 frameCount)
{
    memset(destination, 0, (size_t)frameCount * kBytesPerFrame);

    SInt64 start;
    if (!FrameFromSampleTime(sampleTime, &start)) {
        return;
    }
    const SInt64 end = start + (SInt64)frameCount;

    const UInt64 run = atomic_load(&bus->runCounter);
    if ((run & 1) != 0) {
        return;     // a new run is just beginning; it has no audio yet
    }
    // writeEnd is loaded before writeStart. Within a run both only grow, so this pairing can only
    // shrink the range, never extend it over frames that were not written.
    const SInt64 writeEnd = atomic_load(&bus->writeEnd);
    const SInt64 writeStart = atomic_load(&bus->writeStart);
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
    Float32* const target = destination + (lo - start) * kChannelCount;
    CopyFromRing(bus->ring, lo, target, hi - lo);

    // Now check what happened in the meantime. Frames below the current writeStart have expired:
    // the Feed was overwriting them during the copy, so they may be torn. And if a new run began
    // at any point since runCounter was loaded, neither the range nor the copy can be trusted.
    // Either way the affected frames are no longer valid audio, and what is not valid is silence.
    SInt64 expired = atomic_load(&bus->writeStart);
    if (atomic_load(&bus->runCounter) != run || expired > hi) {
        expired = hi;
    }
    if (expired > lo) {
        memset(target, 0, (size_t)(expired - lo) * kBytesPerFrame);
    }
}

//==================================================================================================
// Property values
//==================================================================================================

static CFStringRef CopyConstantString(CFStringRef string)
{
    return (CFStringRef)CFRetain(string);
}

// "Crosspoint Mic", "Crosspoint Mic 2", ...; the hidden device adds the suffix " Feed".
static CFStringRef CopyDeviceName(const ObjectRef* device)
{
    const char* suffix = (device->role == kRoleFeed) ? " Feed" : "";
    if (device->bus == 0) {
        return CFStringCreateWithFormat(NULL, NULL, CFSTR("Crosspoint Mic%s"), suffix);
    }
    return CFStringCreateWithFormat(NULL, NULL, CFSTR("Crosspoint Mic %u%s"), (unsigned)(device->bus + 1), suffix);
}

static CFStringRef CopyModelUID(const ObjectRef* device)
{
    return CopyConstantString((device->role == kRoleFeed) ? CFSTR(kFeedModelUID) : CFSTR(kMicModelUID));
}

// "<model UID>:<bus index>", e.g. "CrosspointMic:0".
static CFStringRef CopyDeviceUID(const ObjectRef* device)
{
    return CFStringCreateWithFormat(NULL, NULL, CFSTR("%s:%u"),
                                    (device->role == kRoleFeed) ? kFeedModelUID : kMicModelUID,
                                    (unsigned)device->bus);
}

static void ListDevices(AudioObjectID outDevices[kDeviceCount])
{
    for (UInt32 bus = 0; bus < kBusCount; ++bus) {
        outDevices[bus * kRoleCount + kRoleMic] = DeviceObjectID(bus, kRoleMic);
        outDevices[bus * kRoleCount + kRoleFeed] = DeviceObjectID(bus, kRoleFeed);
    }
}

static AudioObjectID FindDeviceWithUID(CFStringRef uid)
{
    AudioObjectID devices[kDeviceCount];
    ListDevices(devices);
    for (UInt32 i = 0; i < kDeviceCount; ++i) {
        ObjectRef device;
        if (!ResolveDevice(devices[i], &device)) {
            continue;
        }
        CFStringRef candidate = CopyDeviceUID(&device);
        if (candidate == NULL) {
            continue;
        }
        const Boolean matches = CFEqual(candidate, uid);
        CFRelease(candidate);
        if (matches) {
            return devices[i];
        }
    }
    return kAudioObjectUnknown;
}

static AudioStreamBasicDescription StreamFormat(void)
{
    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = kSampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;   // interleaved
    format.mBytesPerPacket = kBytesPerFrame;
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = kBytesPerFrame;
    format.mChannelsPerFrame = kChannelCount;
    format.mBitsPerChannel = 8 * sizeof(Float32);
    return format;
}

static Boolean IsStreamFormat(const AudioStreamBasicDescription* candidate)
{
    const AudioStreamBasicDescription format = StreamFormat();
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

// A CFString. Consumes the +1 reference on `string`: it is handed to the caller when the value is
// stored (who then owns it, per the HAL convention) and released otherwise.
static OSStatus PutString(PropertyOut* out, CFStringRef string)
{
    if (string == NULL) {
        return kAudioHardwareUnspecifiedError;
    }
    const OSStatus status = PutBytes(out, &string, sizeof(string));
    if (status != kAudioHardwareNoError || out->sizeOnly) {
        CFRelease(string);
    }
    return status;
}

static OSStatus PutFormatList(PropertyOut* out)
{
    AudioStreamRangedDescription description;
    memset(&description, 0, sizeof(description));
    description.mFormat = StreamFormat();
    description.mSampleRateRange.mMinimum = kSampleRate;
    description.mSampleRateRange.mMaximum = kSampleRate;
    return PutList(out, &description, sizeof(description), 1);
}

static OSStatus PutStereoChannelLayout(PropertyOut* out)
{
    enum {
        kDescriptionsOffset = offsetof(AudioChannelLayout, mChannelDescriptions),
        kLayoutSize = kDescriptionsOffset + kChannelCount * sizeof(AudioChannelDescription)
    };
    AudioChannelLayout header;
    AudioChannelDescription descriptions[kChannelCount];
    UInt8 layout[kLayoutSize];

    memset(&header, 0, sizeof(header));
    header.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
    header.mNumberChannelDescriptions = kChannelCount;
    memset(descriptions, 0, sizeof(descriptions));
    descriptions[0].mChannelLabel = kAudioChannelLabel_Left;
    descriptions[1].mChannelLabel = kAudioChannelLabel_Right;

    // AudioChannelLayout is a variable-length struct, so it is assembled as bytes.
    memcpy(layout, &header, kDescriptionsOffset);
    memcpy(layout + kDescriptionsOffset, descriptions, sizeof(descriptions));
    return PutBytes(out, layout, sizeof(layout));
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
        return PutString(out, CopyConstantString(CFSTR(kManufacturerName)));
    case kAudioPlugInPropertyBundleID:
        return PutString(out, CopyConstantString(CFSTR(kPlugInBundleID)));
    case kAudioPlugInPropertyResourceBundle:
        // An empty path: resources, if there ever are any, live in the plug-in bundle itself.
        return PutString(out, CopyConstantString(CFSTR("")));

    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: {
        // The hidden Feed devices are listed too; the HAL hides them based on IsHidden.
        AudioObjectID devices[kDeviceCount];
        ListDevices(devices);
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
    const AudioObjectPropertyScope scope = address->mScope;
    const AudioObjectPropertyScope streamScope =
        (device->role == kRoleMic) ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;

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
        return PutString(out, CopyDeviceName(device));
    case kAudioObjectPropertyManufacturer:
        return PutString(out, CopyConstantString(CFSTR(kManufacturerName)));
    case kAudioDevicePropertyDeviceUID:
        return PutString(out, CopyDeviceUID(device));
    case kAudioDevicePropertyModelUID:
        return PutString(out, CopyModelUID(device));
    case kAudioDevicePropertyTransportType:
        return PutUInt32(out, kAudioDeviceTransportTypeVirtual);

    case kAudioObjectPropertyOwnedObjects:
    case kAudioDevicePropertyStreams: {
        const AudioObjectID stream = StreamObjectID(device->bus, device->role);
        const Boolean listed = coversStream
            && (address->mSelector == kAudioDevicePropertyStreams
                || PassesClassFilter(kAudioStreamClassID, qualifierSize, qualifier));
        return PutList(out, &stream, sizeof(stream), listed ? 1 : 0);
    }
    case kAudioObjectPropertyControlList:
        return PutList(out, NULL, sizeof(AudioObjectID), 0);
    case kAudioDevicePropertyRelatedDevices: {
        // Each device stands alone here; the pairing with its sibling is private to the driver.
        const AudioObjectID self = DeviceObjectID(device->bus, device->role);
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
        return PutUInt32(out, atomic_load(&gBuses[device->bus].deviceIOCount[device->role]) > 0 ? 1 : 0);
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        // Only the Mic, and only as an input.
        return PutUInt32(out, (device->role == kRoleMic && coversStream) ? 1 : 0);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        return PutUInt32(out, 0);
    case kAudioDevicePropertyIsHidden:
        return PutUInt32(out, (device->role == kRoleFeed) ? 1 : 0);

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
        return PutStereoChannelLayout(out);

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
        return PutUInt32(out, DeviceObjectID(stream->bus, stream->role));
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
        const AudioStreamBasicDescription format = StreamFormat();
        return PutBytes(out, &format, sizeof(format));
    }
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
        return PutFormatList(out);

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

// The sample rate and the stream formats are settable so that clients which insist on "setting"
// the format they want succeed as long as they ask for the one format there is. Nothing ever
// changes, so no configuration change is requested from the host.
static Boolean IsSettableProperty(const ObjectRef* object, AudioObjectPropertySelector selector)
{
    switch (object->kind) {
    case kObjectKindPlugIn:
        return false;
    case kObjectKindDevice:
        return selector == kAudioDevicePropertyNominalSampleRate;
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
    // The host interface itself is not kept: no property of these devices ever changes, so there
    // is nothing to notify the host about.
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.numer == 0 || timebase.denom == 0) {
        return kAudioHardwareUnspecifiedError;
    }
    const Float64 hostTicksPerSecond = 1.0e9 * (Float64)timebase.denom / (Float64)timebase.numer;
    gHostTicksPerPeriod = hostTicksPerSecond * (Float64)kZeroTimeStampPeriod / kSampleRate;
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

// Shared by the device operations that only need their arguments checked.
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

// Clients are not tracked: every client gets the same devices and the same audio.
static OSStatus Crosspoint_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                           const AudioServerPlugInClientInfo* inClientInfo)
{
    ObjectRef device;
    UNUSED(inClientInfo);
    return ValidateDevice(inDriver, inDeviceObjectID, &device);
}

static OSStatus Crosspoint_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                              const AudioServerPlugInClientInfo* inClientInfo)
{
    ObjectRef device;
    UNUSED(inClientInfo);
    return ValidateDevice(inDriver, inDeviceObjectID, &device);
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

    // Both settable kinds accept exactly the value they already have.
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
    return IsStreamFormat(&format) ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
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

    Bus* const bus = &gBuses[device.bus];
    pthread_mutex_lock(&gIOStateMutex);
    const UInt32 deviceCount = atomic_load(&bus->deviceIOCount[device.role]);
    const UInt32 busCount = atomic_load(&bus->busIOCount);
    if (busCount == UINT32_MAX) {
        status = kAudioHardwareIllegalOperationError;
    } else {
        if (busCount == 0) {
            // First IO on an idle bus: start a new timeline at "now" with an empty ring. No IO
            // thread of this bus is running at this point.
            BusBeginRun(bus, 0);
            atomic_fetch_add(&bus->clockSeed, 1);
            atomic_store(&bus->anchorHostTime, HostTimeNow());
        }
        atomic_store(&bus->deviceIOCount[device.role], deviceCount + 1);
        atomic_store(&bus->busIOCount, busCount + 1);
    }
    pthread_mutex_unlock(&gIOStateMutex);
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

    Bus* const bus = &gBuses[device.bus];
    pthread_mutex_lock(&gIOStateMutex);
    const UInt32 deviceCount = atomic_load(&bus->deviceIOCount[device.role]);
    if (deviceCount == 0) {
        status = kAudioHardwareNotRunningError;
    } else {
        // busIOCount is the sum of both device counts, so it is non-zero here. Nothing else needs
        // to happen: once the Feed stops writing, the Mic runs past writeEnd and reads silence.
        atomic_store(&bus->deviceIOCount[device.role], deviceCount - 1);
        atomic_fetch_sub(&bus->busIOCount, 1);
    }
    pthread_mutex_unlock(&gIOStateMutex);
    return status;
}

// Reports the most recent period boundary of the bus timeline. The result is a pure function of
// the bus anchor and the current host time, so both devices of a bus, and any number of callers,
// see the same timeline without sharing any mutable clock state.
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
    const Bus* const bus = &gBuses[device.bus];
    if (atomic_load(&bus->busIOCount) == 0) {
        return kAudioHardwareNotRunningError;
    }

    const UInt64 anchor = atomic_load(&bus->anchorHostTime);
    const UInt64 now = HostTimeNow();
    const UInt64 elapsed = (now > anchor) ? now - anchor : 0;
    // Each boundary is computed from the anchor rather than accumulated, so rounding never adds up.
    const UInt64 periods = (UInt64)((Float64)elapsed / gHostTicksPerPeriod);
    *outSampleTime = (Float64)periods * (Float64)kZeroTimeStampPeriod;
    *outHostTime = anchor + (UInt64)((Float64)periods * gHostTicksPerPeriod);
    *outSeed = atomic_load(&bus->clockSeed);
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
    UNUSED(inClientID);
    UNUSED(ioSecondaryBuffer);
    const OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (inStreamObjectID != StreamObjectID(device.bus, device.role)) {
        return kAudioHardwareBadStreamError;
    }
    if (inIOCycleInfo == NULL || ioMainBuffer == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    Bus* const bus = &gBuses[device.bus];
    if (device.role == kRoleFeed && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        BusWrite(bus, inIOCycleInfo->mOutputTime.mSampleTime, ioMainBuffer, inIOBufferFrameSize);
    } else if (device.role == kRoleMic && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        BusRead(bus, inIOCycleInfo->mInputTime.mSampleTime, ioMainBuffer, inIOBufferFrameSize);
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
