// CrosspointDriver.c
//
// Crosspoint's audio driver: a user-space HAL audio driver (AudioServerPlugIn) written against
// <CoreAudio/AudioServerPlugIn.h>.
//
// It publishes two pairs of devices. The devices of a pair share one clock and one ring buffer, a
// "loop": whatever the writing device stores for sample time T is what the reading device delivers
// for sample time T. Both devices of a pair report the same timeline, so the ring is indexed
// directly by sample time and needs no read/write cursors.
//
// The microphone pair carries sound from Crosspoint into other apps:
//
//   "Crosspoint Mic"       visible, one stereo input stream       <- what Discord/OBS record
//   "Crosspoint Mic Feed"  hidden,  one 16-channel output stream  <- what the Crosspoint app plays into
//
//   The Feed's 16 channels are kSlotCount stereo "slots": slot s is channels 2s and 2s+1. Every
//   process that records from the Mic hears exactly one slot, chosen by the slot map, a custom
//   property on the Feed that the app sets (process ID -> slot). That is how one microphone gives
//   each recording app its own mix. A process without a slot hears silence.
//
// The output pair carries sound from other apps into Crosspoint:
//
//   "Crosspoint"           visible, one stereo output stream      <- the system output apps play into
//   "Crosspoint Return"    hidden,  one 32-channel input stream   <- what the Crosspoint app records
//
//   The driver sees every client's sound before the mix (the ProcessOutput operation) and keeps
//   the processes apart: the moment a process starts playing it gets a stereo slot of the Return
//   of its own, and its sound goes there from its first buffer on. Slot 0 is shared by everything
//   that finds no slot of its own. Which process plays on which slot is a read-only custom property
//   of the output device, and a change of it is announced, so the app learns about a new player at
//   once. The app records the Return and sends each slot wherever its app should be heard.
//
//   The output device exists only while somebody (the Crosspoint app) is a client of the Return.
//   Without the app nobody would carry its sound anywhere, so then macOS should not offer it, and
//   if it was the system output macOS moves on to another one by itself.
//
//   The output device has a volume and a mute control for the volume keys. The driver does not
//   apply them: the app hands them on to the device the sound really plays on.
//
// SPDX-License-Identifier: MIT

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

//==================================================================================================
// Configuration
//==================================================================================================

enum {
    // The microphone pair.
    kSlotCount           = 8,
    kMicChannelCount     = 2,
    kFeedChannelCount    = kSlotCount * kMicChannelCount,
    // The output pair. Slot 0 is shared by every process without a slot of its own.
    kAppSlotCount        = 16,
    kOutputChannelCount  = 2,
    kReturnChannelCount  = kAppSlotCount * kOutputChannelCount,
    kMaxChannelCount     = kReturnChannelCount,
    kMicBytesPerFrame    = kMicChannelCount * (int)sizeof(Float32),
    // Frames between two zero time stamps. The header requires at least 10923.
    kZeroTimeStampPeriod = 16384,
    // 65536 frames, about 1.37 s at 48 kHz.
    kRingFrames          = 4 * kZeroTimeStampPeriod,
    // Mic clients (recording processes) the driver can tell apart; further ones hear silence.
    kMaxClients          = 64,
    // Clients of the output device the driver can tell apart; further ones play on slot 0.
    kMaxOutputClients    = 256,
    // Clients of the Return that are counted; the output device exists while there is one.
    kMaxReturnClients    = 32,
    // Entries the slot map can hold.
    kMaxSlotMapEntries   = 64,
    // How often a realtime slot lookup is retried when the map is replaced underneath it.
    kSlotLookupAttempts  = 4,
    // How far back the Return reads when it starts after the apps did, so that nothing they
    // played in the meantime is lost: half a second.
    kMaxPrerollFrames    = 24000,
    // The largest latency the app can report for the output device: two seconds.
    kMaxOutputLatency    = 96000
};

// Custom properties.
//
// The slot map of the Feed (global scope, main element, no qualifier), set by the app. Its value
// is a CFData holding up to kMaxSlotMapEntries pairs of native-endian SInt32: { process ID, slot }.
// Setting it replaces the whole map; an empty CFData clears it.
//
// The app slots of the output device, read-only: a CFData of native-endian SInt32 triples
// { process ID, slot, playing (0 or 1) }. A process keeps its slot after it stopped playing until
// the slot is needed for another one. Changes are announced with PropertiesChanged.
//
// The latency of the output device, set by the app: a CFNumber, in frames, of what it adds on
// the way to the real output. Reported as the device's latency, so that players keep picture and
// sound together.
enum {
    kCrosspointDevicePropertySlotMap  = 'cpsl',
    kCrosspointDevicePropertyAppSlots = 'cpam',
    kCrosspointDevicePropertyLatency  = 'cplt'
};

#define kSampleRate          48000.0
#define kManufacturerName    "Crosspoint"
#define kPlugInBundleID      "app.crosspoint.driver"
#define kMicDeviceName       "Crosspoint Mic"
#define kFeedDeviceName      "Crosspoint Mic Feed"
#define kOutputDeviceName    "Crosspoint"
#define kReturnDeviceName    "Crosspoint Return"
#define kMicDeviceUID        "CrosspointMic:0"
#define kFeedDeviceUID       "CrosspointFeed:0"
#define kOutputDeviceUID     "CrosspointOutput:0"
#define kReturnDeviceUID     "CrosspointReturn:0"
#define kMicModelUID         "CrosspointMic"
#define kFeedModelUID        "CrosspointFeed"
#define kOutputModelUID      "CrosspointOutput"
#define kReturnModelUID      "CrosspointReturn"

// The volume control: scalar 0...1, shown as decibels with an amplitude of scalar squared.
#define kVolumeMinDecibels   (-96.0f)
#define kVolumeMaxDecibels   0.0f

// Below this a sample counts as silence when the Return catches up after a late start: -100 dB.
#define kSilenceThreshold    1.0e-5f

// Sample times beyond +-2^53 lose integer precision in a Float64; rejecting them also keeps all
// SInt64 frame arithmetic below far away from overflow.
#define kSampleTimeLimit     9007199254740992.0

_Static_assert(kRingFrames >= 48000, "the ring must hold at least one second");
_Static_assert(kRingFrames % kZeroTimeStampPeriod == 0, "the ring must be a whole number of clock periods");
_Static_assert(kMaxPrerollFrames < kRingFrames / 2, "the preroll must leave the ring room for the writer");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_POINTER_LOCK_FREE == 2,
               "IO state must be lock-free");

#define UNUSED(x) ((void)(x))

//==================================================================================================
// Object model
//
// Object IDs are fixed. ID 1 is the plug-in (required by the HAL).
//==================================================================================================

typedef enum {
    kRoleMic    = 0,    // visible input device, reads the microphone loop
    kRoleFeed   = 1,    // hidden output device, writes the microphone loop
    kRoleOutput = 2,    // visible output device, writes the output loop
    kRoleReturn = 3     // hidden input device, reads the output loop
} DeviceRole;

enum {
    kRoleCount   = 4,
    kDeviceCount = kRoleCount
};

typedef enum {
    kLoopMic  = 0,      // Feed -> Mic
    kLoopApps = 1       // Output -> Return
} LoopID;

enum { kLoopCount = 2 };

typedef enum {
    kControlVolume = 0,
    kControlMute   = 1
} ControlKind;

typedef enum {
    kObjectKindPlugIn,
    kObjectKindDevice,
    kObjectKindStream,
    kObjectKindControl
} ObjectKind;

typedef struct {
    ObjectKind  kind;
    DeviceRole  role;       // valid for devices, streams and controls (whose device it is)
    ControlKind control;    // valid for controls
} ObjectRef;

enum {
    kObjectIDMicDevice     = 2,
    kObjectIDMicStream     = 3,
    kObjectIDFeedDevice    = 4,
    kObjectIDFeedStream    = 5,
    kObjectIDOutputDevice  = 6,
    kObjectIDOutputStream  = 7,
    kObjectIDReturnDevice  = 8,
    kObjectIDReturnStream  = 9,
    kObjectIDVolumeControl = 10,
    kObjectIDMuteControl   = 11
};

static AudioObjectID DeviceObjectID(DeviceRole role)
{
    return (AudioObjectID)kObjectIDMicDevice + 2 * (AudioObjectID)role;
}

static AudioObjectID StreamObjectID(DeviceRole role)
{
    return DeviceObjectID(role) + 1;
}

static LoopID LoopOf(DeviceRole role)
{
    return (role == kRoleMic || role == kRoleFeed) ? kLoopMic : kLoopApps;
}

// The devices with an input stream; the others have an output stream.
static Boolean IsInputDevice(DeviceRole role)
{
    return role == kRoleMic || role == kRoleReturn;
}

static Boolean ResolveObject(AudioObjectID objectID, ObjectRef* outObject)
{
    if (objectID == kAudioObjectPlugInObject) {
        *outObject = (ObjectRef){ kObjectKindPlugIn, kRoleMic, kControlVolume };
        return true;
    }
    if (objectID >= kObjectIDMicDevice && objectID <= kObjectIDReturnStream) {
        const AudioObjectID index = objectID - kObjectIDMicDevice;
        *outObject = (ObjectRef){ (index % 2 == 0) ? kObjectKindDevice : kObjectKindStream,
                                  (DeviceRole)(index / 2), kControlVolume };
        return true;
    }
    if (objectID == kObjectIDVolumeControl || objectID == kObjectIDMuteControl) {
        *outObject = (ObjectRef){ kObjectKindControl, kRoleOutput,
                                  (objectID == kObjectIDVolumeControl) ? kControlVolume : kControlMute };
        return true;
    }
    return false;
}

static Boolean ResolveDevice(AudioObjectID objectID, ObjectRef* outDevice)
{
    return ResolveObject(objectID, outDevice) && outDevice->kind == kObjectKindDevice;
}

static UInt32 ChannelCount(DeviceRole role)
{
    switch (role) {
    case kRoleMic:    return kMicChannelCount;
    case kRoleFeed:   return kFeedChannelCount;
    case kRoleOutput: return kOutputChannelCount;
    case kRoleReturn: return kReturnChannelCount;
    }
    return 0;
}

//==================================================================================================
// State
//==================================================================================================

// Serializes everything that changes state from a non-realtime thread: StartIO/StopIO, the client
// tables, the slots, the slot map and the controls. Never taken on an IO thread.
static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;

// The host, for change notifications. Set by Initialize.
static _Atomic(AudioServerPlugInHostRef) gHost = NULL;

// Host clock ticks per zero-time-stamp period. Written once by Initialize, before the host can
// start any IO; zero means "not initialized".
static Float64 gHostTicksPerPeriod = 0.0;

// A loop: what connects the two devices of a pair.
typedef struct {
    // Number of StartIO calls outstanding on the two devices of the pair together. Written under
    // gStateMutex, read lock-free by the property and IO paths.
    _Atomic UInt32  ioCount;

    // The shared clock. Sample time 0 is at anchorHostTime; the anchor is taken when the first of
    // the two devices starts IO and stays put until both have stopped, so both devices always
    // report the identical timeline. The seed changes with every new timeline.
    _Atomic UInt64  anchorHostTime;
    _Atomic UInt64  clockSeed;

    // The ring holds valid audio for exactly the sample times in [writeStart, writeEnd): the part
    // of the most recent gap-free run written by the writing device that has not been overwritten
    // yet. Everything else reads as silence, which is what keeps a stopped or stalled writer from
    // looping stale audio into the reader.
    //
    // Only the writing device's IO thread (and StartIO while nothing runs) writes these. Within a
    // run both values only ever grow. runCounter is incremented when a new run begins, once before
    // and once after the range is moved, so it is odd exactly while the range is in flux.
    // LoopWrite and LoopRead explain how readers use this to never return anything but audio
    // written for the requested sample time, or silence.
    _Atomic UInt64  runCounter;
    _Atomic SInt64  writeStart;
    _Atomic SInt64  writeEnd;

    // Interleaved frames of 'channels' samples; frame T lives at index (T % kRingFrames).
    UInt32          channels;
    Float32*        ring;
} Loopback;

static Float32 gMicRing[kRingFrames * kFeedChannelCount];
static Float32 gAppRing[kRingFrames * kReturnChannelCount];

static Loopback gLoops[kLoopCount] = {
    [kLoopMic]  = { .channels = kFeedChannelCount, .ring = gMicRing },
    [kLoopApps] = { .channels = kReturnChannelCount, .ring = gAppRing }
};

// Number of StartIO calls outstanding per device. Written under gStateMutex.
static _Atomic UInt32 gDeviceIOCount[kRoleCount];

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

// The clients of the output device. Under gStateMutex.
typedef struct {
    UInt32  clientID;
    pid_t   pid;
    UInt32  slot;       // the slot it plays on while 'playing'
    Boolean used;
    Boolean playing;    // between StartIO and StopIO
} OutputClient;

static OutputClient gOutputClients[kMaxOutputClients];

// The same clients as the IO path sees them: (client ID << 32) | (slot + 1) for every client that
// is playing, at the same index as in gOutputClients, and 0 for all others.
static _Atomic UInt64 gOutputClientSlots[kMaxOutputClients];

// The slots of the Return. Under gStateMutex. Slot 0 is shared and never belongs to a process.
typedef struct {
    pid_t   pid;        // the process the slot belongs to; 0 while it never had one
    UInt32  playing;    // clients of that process playing right now
    UInt64  quietSince; // gSlotClock when the last of them stopped
} AppSlot;

static AppSlot gAppSlots[kAppSlotCount];
static UInt64 gSlotClock = 0;

// The clients of the Return. Under gStateMutex; the count is also read lock-free.
typedef struct {
    UInt32  clientID;
    Boolean used;
} ReturnClient;

static ReturnClient gReturnClients[kMaxReturnClients];
static _Atomic UInt32 gReturnClientCount = 0;

// The writing side of the output loop, touched only by the output device's IO thread.
//
// The host runs the device in cycles of one size, but hands each client's sound over in buffers of
// the size that client asked for (a browser 480 frames, most apps 512), with the sample time of the
// buffer's own first frame. Those buffers do not line up with the device's cycles: one arrives in
// the first cycle that needs any of it and reaches into the next. So clients add their sound at its
// own sample times, ahead of what is published, into frames that were silenced beforehand; the
// device's WriteMix, which comes after every client's sound for its cycle, publishes the cycle.
//
// While a run is going on, the frames in [writeEnd, cleared) have been silenced for this run and
// hold whatever clients added there since.
typedef struct {
    Boolean running;
    SInt64  cleared;
} OutputWriter;

static OutputWriter gOutputWriter;

// How far ahead of what is published a client may play: far more than any buffer, and little
// enough that the published audio keeps the preroll's worth of history.
enum { kMaxOutputLead = kRingFrames / 2 };
_Static_assert(kMaxPrerollFrames + kMaxOutputLead <= kRingFrames, "a client playing ahead must leave the preroll intact");

// The reading side of the output loop. gReturnStarting is set when the Return starts IO and taken
// by its first read, which then decides how far behind the Return reads (gReturnDelay, only
// touched by the Return's IO thread).
static _Atomic UInt32 gReturnStarting = 0;
static SInt64 gReturnDelay = 0;

// The controls of the output device and its latency. Under gStateMutex.
static Float32 gVolume = 1.0f;
static UInt32 gMuted = 0;
static UInt32 gOutputLatency = 0;           // what the device reports
static UInt32 gRequestedOutputLatency = 0;  // what the app asked for; applied by a configuration change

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
// Notifications
//
// Changes that the host itself causes (a client starting IO, a client being added) are announced
// from a thread of their own rather than from inside the host's call.
//==================================================================================================

typedef struct {
    AudioObjectID               object;
    UInt32                      count;
    AudioObjectPropertyAddress  addresses[2];
} Notification;

static const Notification kAppSlotsChanged = {
    kObjectIDOutputDevice, 1,
    { { kCrosspointDevicePropertyAppSlots, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain } }
};

static const Notification kDeviceListChanged = {
    kAudioObjectPlugInObject, 2,
    { { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
      { kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain } }
};

static void SendNotification(void* context)
{
    const Notification* const notification = context;
    const AudioServerPlugInHostRef host = atomic_load(&gHost);
    if (host != NULL) {
        host->PropertiesChanged(host, notification->object, notification->count, notification->addresses);
    }
}

static void Notify(const Notification* notification)
{
    dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), (void*)(uintptr_t)notification,
                     SendNotification);
}

static void SendLatencyChangeRequest(void* context)
{
    UNUSED(context);
    const AudioServerPlugInHostRef host = atomic_load(&gHost);
    if (host != NULL) {
        host->RequestDeviceConfigurationChange(host, kObjectIDOutputDevice, 0, NULL);
    }
}

//==================================================================================================
// Clients and slots of the microphone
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
// Clients and slots of the output device
//==================================================================================================

// Under gStateMutex. Index of the client in gOutputClients, or -1.
static int FindOutputClient(UInt32 clientID)
{
    for (int i = 0; i < kMaxOutputClients; ++i) {
        if (gOutputClients[i].used && gOutputClients[i].clientID == clientID) {
            return i;
        }
    }
    return -1;
}

static void AddOutputClient(UInt32 clientID, pid_t pid)
{
    pthread_mutex_lock(&gStateMutex);
    int index = FindOutputClient(clientID);
    for (int i = 0; index < 0 && i < kMaxOutputClients; ++i) {
        if (!gOutputClients[i].used) {
            index = i;
        }
    }
    // A full table leaves the client unrecorded: it plays on the shared slot.
    if (index >= 0 && !gOutputClients[index].playing) {
        gOutputClients[index] = (OutputClient){ .clientID = clientID, .pid = pid, .used = true };
    }
    pthread_mutex_unlock(&gStateMutex);
}

// Under gStateMutex. The slot for a process that starts playing: the one it has, else one that
// never had a process, else the one that has been quiet the longest, else the shared slot 0.
static UInt32 TakeAppSlot(pid_t pid)
{
    if (pid <= 0) {
        return 0;
    }
    for (UInt32 slot = 1; slot < kAppSlotCount; ++slot) {
        if (gAppSlots[slot].pid == pid) {
            return slot;
        }
    }
    UInt32 quietest = 0;
    for (UInt32 slot = 1; slot < kAppSlotCount; ++slot) {
        if (gAppSlots[slot].pid == 0) {
            quietest = slot;
            break;
        }
        if (gAppSlots[slot].playing == 0
            && (quietest == 0 || gAppSlots[slot].quietSince < gAppSlots[quietest].quietSince)) {
            quietest = slot;
        }
    }
    if (quietest != 0) {
        gAppSlots[quietest] = (AppSlot){ .pid = pid };
    }
    return quietest;
}

// Under gStateMutex. True if what the app slots property reports changed.
static Boolean StartOutputClient(UInt32 clientID)
{
    const int index = FindOutputClient(clientID);
    if (index < 0 || gOutputClients[index].playing) {
        return false;
    }
    OutputClient* const client = &gOutputClients[index];
    client->slot = TakeAppSlot(client->pid);
    client->playing = true;
    gAppSlots[client->slot].playing += 1;
    atomic_store(&gOutputClientSlots[index], ((UInt64)clientID << 32) | (UInt64)(client->slot + 1));
    return true;
}

// Under gStateMutex. True if what the app slots property reports changed.
static Boolean StopOutputClient(UInt32 clientID)
{
    const int index = FindOutputClient(clientID);
    if (index < 0 || !gOutputClients[index].playing) {
        return false;
    }
    OutputClient* const client = &gOutputClients[index];
    atomic_store(&gOutputClientSlots[index], 0);
    client->playing = false;
    AppSlot* const slot = &gAppSlots[client->slot];
    if (slot->playing > 0 && --slot->playing == 0) {
        slot->quietSince = ++gSlotClock;
    }
    return true;
}

// True if what the app slots property reports changed.
static Boolean RemoveOutputClient(UInt32 clientID)
{
    pthread_mutex_lock(&gStateMutex);
    const Boolean changed = StopOutputClient(clientID);
    const int index = FindOutputClient(clientID);
    if (index >= 0) {
        gOutputClients[index] = (OutputClient){ .used = false };
    }
    pthread_mutex_unlock(&gStateMutex);
    return changed;
}

// Realtime: the slot a client of the output device plays on. Unknown clients play on slot 0.
static UInt32 SlotForOutputClient(UInt32 clientID)
{
    for (int i = 0; i < kMaxOutputClients; ++i) {
        const UInt64 entry = atomic_load_explicit(&gOutputClientSlots[i], memory_order_relaxed);
        if (entry != 0 && (UInt32)(entry >> 32) == clientID) {
            const UInt32 slot = (UInt32)entry - 1;
            return (slot < kAppSlotCount) ? slot : 0;
        }
    }
    return 0;
}

// The app slots property (+1 reference): { pid, slot, playing } for every slot that belongs to a
// process, then for every process that plays on the shared slot.
static CFDataRef CopyAppSlots(void)
{
    SInt32 triples[kAppSlotCount + kMaxOutputClients][3];
    CFIndex count = 0;

    pthread_mutex_lock(&gStateMutex);
    for (UInt32 slot = 1; slot < kAppSlotCount; ++slot) {
        if (gAppSlots[slot].pid > 0) {
            triples[count][0] = gAppSlots[slot].pid;
            triples[count][1] = (SInt32)slot;
            triples[count][2] = (gAppSlots[slot].playing > 0) ? 1 : 0;
            ++count;
        }
    }
    for (int i = 0; i < kMaxOutputClients; ++i) {
        const OutputClient* const client = &gOutputClients[i];
        if (!client->used || !client->playing || client->slot != 0 || client->pid <= 0) {
            continue;
        }
        Boolean listed = false;
        for (CFIndex j = 0; j < count && !listed; ++j) {
            listed = triples[j][0] == client->pid && triples[j][1] == 0;
        }
        if (!listed) {
            triples[count][0] = client->pid;
            triples[count][1] = 0;
            triples[count][2] = 1;
            ++count;
        }
    }
    pthread_mutex_unlock(&gStateMutex);
    return CFDataCreate(NULL, (const UInt8*)triples, count * (CFIndex)sizeof(triples[0]));
}

// The output device is offered only while the Return has a client: the app that carries the
// sound on. True if that changed.
static Boolean SetReturnClient(UInt32 clientID, Boolean present)
{
    pthread_mutex_lock(&gStateMutex);
    const UInt32 before = atomic_load(&gReturnClientCount);
    int index = -1;
    int freeIndex = -1;
    for (int i = 0; i < kMaxReturnClients; ++i) {
        if (gReturnClients[i].used && gReturnClients[i].clientID == clientID) {
            index = i;
        } else if (!gReturnClients[i].used && freeIndex < 0) {
            freeIndex = i;
        }
    }
    if (present && index < 0 && freeIndex >= 0) {
        gReturnClients[freeIndex] = (ReturnClient){ .clientID = clientID, .used = true };
        atomic_store(&gReturnClientCount, before + 1);
    } else if (!present && index >= 0) {
        gReturnClients[index] = (ReturnClient){ .used = false };
        atomic_store(&gReturnClientCount, before - 1);
    }
    const Boolean changed = (before > 0) != (atomic_load(&gReturnClientCount) > 0);
    pthread_mutex_unlock(&gStateMutex);
    return changed;
}

// Every process that talks to the audio server becomes a client of every device, so only the app
// itself counts on the Return: its bundle identifier says which one it is.
static Boolean IsCrosspointApp(const AudioServerPlugInClientInfo* info)
{
    return info->mBundleID != NULL && CFGetTypeID(info->mBundleID) == CFStringGetTypeID()
        && CFStringCompare(info->mBundleID, CFSTR("app.crosspoint.Crosspoint"), 0) == kCFCompareEqualTo;
}

static Boolean OutputIsPublished(void)
{
    return atomic_load(&gReturnClientCount) > 0;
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

// Copies all channels of frames [first, first + count) into the ring, splitting the copy where the
// ring wraps. Requires 0 <= first and 0 <= count <= kRingFrames.
static void CopyIntoRing(Loopback* loop, SInt64 first, const Float32* source, SInt64 count)
{
    const size_t frameBytes = loop->channels * sizeof(Float32);
    const SInt64 offset = first % kRingFrames;
    const SInt64 head = (count < kRingFrames - offset) ? count : kRingFrames - offset;
    memcpy(loop->ring + offset * loop->channels, source, (size_t)head * frameBytes);
    memcpy(loop->ring, source + head * loop->channels, (size_t)(count - head) * frameBytes);
}

// Silences all channels of frames [first, first + count). Same requirements.
static void ZeroRing(Loopback* loop, SInt64 first, SInt64 count)
{
    const size_t frameBytes = loop->channels * sizeof(Float32);
    const SInt64 offset = first % kRingFrames;
    const SInt64 head = (count < kRingFrames - offset) ? count : kRingFrames - offset;
    memset(loop->ring + offset * loop->channels, 0, (size_t)head * frameBytes);
    memset(loop->ring, 0, (size_t)(count - head) * frameBytes);
}

// Adds a stereo buffer to the two channels of 'slot' for frames [first, first + count). Same
// requirements, and slot < kAppSlotCount.
static void AddToRing(Loopback* loop, SInt64 first, UInt32 slot, const Float32* source, SInt64 count)
{
    SInt64 index = first % kRingFrames;
    for (SInt64 i = 0; i < count; ++i) {
        Float32* const frame = loop->ring + index * loop->channels + slot * kOutputChannelCount;
        frame[0] += source[i * kOutputChannelCount];
        frame[1] += source[i * kOutputChannelCount + 1];
        if (++index == kRingFrames) {
            index = 0;
        }
    }
}

// Copies channels [channel, channel + channelCount) of frames [first, first + count) out of the
// ring into an interleaved buffer of channelCount channels. Requires 0 <= first,
// 0 <= count <= kRingFrames and channel + channelCount <= loop->channels.
static void CopyFromRing(const Loopback* loop, SInt64 first, UInt32 channel, UInt32 channelCount,
                         Float32* destination, SInt64 count)
{
    SInt64 index = first % kRingFrames;
    SInt64 done = 0;
    while (done < count) {
        const SInt64 run = (count - done < kRingFrames - index) ? count - done : kRingFrames - index;
        if (channel == 0 && channelCount == loop->channels) {
            memcpy(destination + done * channelCount, loop->ring + index * loop->channels,
                   (size_t)run * channelCount * sizeof(Float32));
        } else {
            for (SInt64 i = 0; i < run; ++i) {
                const Float32* const frame = loop->ring + (index + i) * loop->channels + channel;
                Float32* const target = destination + (done + i) * channelCount;
                for (UInt32 c = 0; c < channelCount; ++c) {
                    target[c] = frame[c];
                }
            }
        }
        done += run;
        index = 0;
    }
}

// Begins a new run of valid audio: empties the valid range and moves it to 'frame'.
static void LoopBeginRun(Loopback* loop, SInt64 frame)
{
    atomic_fetch_add(&loop->runCounter, 1);
    atomic_store(&loop->writeStart, frame);
    atomic_store(&loop->writeEnd, frame);
    atomic_fetch_add(&loop->runCounter, 1);
}

// Writer side, before frames up to 'end' are written. Publication order: writeStart is raised
// past the frames the write is about to overwrite before the first sample is touched, and
// writeEnd is advanced only after the last sample is in place (by the caller). At every instant
// the frames in [writeStart, writeEnd) are therefore intact in the ring, and a reader can tell
// afterwards whether frames it copied were being overwritten: writeStart will have moved past
// them.
static void LoopReserve(Loopback* loop, SInt64 end)
{
    if (atomic_load(&loop->writeStart) < end - kRingFrames) {
        atomic_store(&loop->writeStart, end - kRingFrames);
    }
    // The samples are plain memory, and on ARM plain stores are not ordered against the atomic
    // stores before them. The barrier makes "announce, then overwrite" hold for other cores too.
    // (The opposite end needs none: the atomic store of writeEnd is ordered after all earlier
    // stores by itself.)
    atomic_thread_fence(memory_order_seq_cst);
}

// Writer side: a write that does not continue the previous one (the writer skipped a cycle or
// restarted) invalidates everything written before and begins a new run at 'first'.
static void LoopContinue(Loopback* loop, SInt64 first)
{
    if (first != atomic_load(&loop->writeEnd)) {
        LoopBeginRun(loop, first);
    }
}

// Feed side: stores 'frameCount' frames (all slots) for sample times starting at 'sampleTime'.
static void LoopWrite(Loopback* loop, Float64 sampleTime, const Float32* source, UInt32 frameCount)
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
    LoopContinue(loop, first);
    LoopReserve(loop, end);
    CopyIntoRing(loop, first, source + (first - start) * loop->channels, end - first);
    atomic_store(&loop->writeEnd, end);
}

// Reader side: fills 'destination' with channels [channel, channel + channelCount) of the frames
// starting at 'start', using silence for every frame the writer has not (or no longer) provided.
static void LoopRead(const Loopback* loop, SInt64 start, UInt32 channel, UInt32 channelCount,
                     Float32* destination, UInt32 frameCount)
{
    const size_t frameBytes = channelCount * sizeof(Float32);
    memset(destination, 0, (size_t)frameCount * frameBytes);
    const SInt64 end = start + (SInt64)frameCount;

    const UInt64 run = atomic_load(&loop->runCounter);
    if ((run & 1) != 0) {
        return;     // a new run is just beginning; it has no audio yet
    }
    // writeEnd is loaded before writeStart. Within a run both only grow, so this pairing can only
    // shrink the range, never extend it over frames that were not written.
    const SInt64 writeEnd = atomic_load(&loop->writeEnd);
    const SInt64 writeStart = atomic_load(&loop->writeStart);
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
    Float32* const target = destination + (lo - start) * channelCount;
    CopyFromRing(loop, lo, channel, channelCount, target, hi - lo);

    // The counterpart of the barrier in LoopReserve: without it the CPU may perform the loads of
    // the check below before it has finished the loads of the copy above, and the check would
    // vouch for samples that were read after it.
    atomic_thread_fence(memory_order_seq_cst);

    // Now check what happened in the meantime. Frames below the current writeStart have expired:
    // the writer was overwriting them during the copy, so they may be torn. And if a new run began
    // at any point since runCounter was loaded, neither the range nor the copy can be trusted.
    // Either way the affected frames are no longer valid audio, and what is not valid is silence.
    SInt64 expired = atomic_load(&loop->writeStart);
    if (atomic_load(&loop->runCounter) != run || expired > hi) {
        expired = hi;
    }
    if (expired > lo) {
        memset(target, 0, (size_t)(expired - lo) * frameBytes);
    }
}

// Mic side: the two channels of 'slot', or silence without a slot.
static void MicRead(Float64 sampleTime, Boolean hasSlot, UInt32 slot, Float32* destination, UInt32 frameCount)
{
    SInt64 start;
    if (!hasSlot || slot >= kSlotCount || !FrameFromSampleTime(sampleTime, &start)) {
        memset(destination, 0, (size_t)frameCount * kMicBytesPerFrame);
        return;
    }
    LoopRead(&gLoops[kLoopMic], start, slot * kMicChannelCount, kMicChannelCount, destination, frameCount);
}

// Output side: begins a new run of the output loop at 'frame'. Nothing before it can be heard.
static void OutputBeginRun(SInt64 frame)
{
    LoopBeginRun(&gLoops[kLoopApps], frame);
    gOutputWriter = (OutputWriter){ .running = true, .cleared = frame };
}

// Output side: silences the frames of the run up to 'end' that are not silenced yet. Requires
// end - writeEnd <= kMaxOutputLead.
static void OutputClearTo(SInt64 end)
{
    Loopback* const loop = &gLoops[kLoopApps];
    OutputWriter* const writer = &gOutputWriter;
    if (end > writer->cleared) {
        LoopReserve(loop, end);
        ZeroRing(loop, writer->cleared, end - writer->cleared);
        writer->cleared = end;
    }
}

// Output side, a client's ProcessOutput: its sound, into its slot, at its own sample times. Frames
// that are published already are final; a buffer that arrives too late for them loses that part.
static void OutputAdd(UInt32 clientID, Float64 sampleTime, const Float32* source, UInt32 frameCount)
{
    SInt64 start;
    if (!FrameFromSampleTime(sampleTime, &start) || start < 0 || frameCount > kMaxOutputLead) {
        return;
    }
    const SInt64 end = start + (SInt64)frameCount;
    SInt64 published = atomic_load(&gLoops[kLoopApps].writeEnd);
    if (!gOutputWriter.running || end - published > kMaxOutputLead || published - start > kMaxOutputLead) {
        // The first sound of a run, or one far away from it: the timeline jumped.
        OutputBeginRun(start);
        published = start;
    }
    const SInt64 first = (start > published) ? start : published;
    if (first >= end) {
        return;
    }
    OutputClearTo(end);
    AddToRing(&gLoops[kLoopApps], first, SlotForOutputClient(clientID), source + (first - start) * kOutputChannelCount,
              end - first);
}

// Output side, the device's WriteMix, after every client's sound for its cycle: makes the cycle
// visible to the Return. A cycle that does not continue the one before (the device skipped one, or
// the timeline jumped) begins a new run, and what came before it is gone. After a skip forward,
// what clients played ahead for this cycle and later stays; after a jump back it would be added to
// a second time, so it goes too.
static void OutputPublish(Float64 sampleTime, UInt32 frameCount)
{
    SInt64 start;
    if (!FrameFromSampleTime(sampleTime, &start) || start < 0 || frameCount > kMaxOutputLead) {
        return;
    }
    Loopback* const loop = &gLoops[kLoopApps];
    OutputWriter* const writer = &gOutputWriter;
    const SInt64 end = start + (SInt64)frameCount;
    if (!writer->running || start != atomic_load(&loop->writeEnd)) {
        const Boolean keepAhead = writer->running && start > atomic_load(&loop->writeEnd) && writer->cleared > start
                               && writer->cleared - start <= kMaxOutputLead;
        const SInt64 cleared = writer->cleared;
        OutputBeginRun(start);
        if (keepAhead) {
            writer->cleared = cleared;
        }
    }
    OutputClearTo(end);
    atomic_store(&loop->writeEnd, end);
}

// Return side: how many frames from 'first' on, at most 'limit', are silent on every channel.
// Frames without valid audio are silent too.
static SInt64 LeadingSilence(const Loopback* loop, SInt64 first, SInt64 limit)
{
    const SInt64 writeEnd = atomic_load(&loop->writeEnd);
    const SInt64 writeStart = atomic_load(&loop->writeStart);
    SInt64 frame = first;
    for (; frame < first + limit; ++frame) {
        if (frame < writeStart || frame >= writeEnd) {
            continue;
        }
        const Float32* const samples = loop->ring + (frame % kRingFrames) * loop->channels;
        Boolean silent = true;
        for (UInt32 c = 0; c < loop->channels && silent; ++c) {
            silent = samples[c] < kSilenceThreshold && samples[c] > -kSilenceThreshold;
        }
        if (!silent) {
            break;
        }
    }
    return frame - first;
}

// Return side: all slots for the sample times starting at 'sampleTime'.
//
// The app starts the Return when it learns that something plays, a moment after the sound began.
// So the first read after a start looks back to where the run of sound began, if that is less
// than kMaxPrerollFrames ago, and from then on reads that far behind: nothing is lost. The delay
// is given back wherever every slot is silent, which drops only silence.
static void ReturnRead(Float64 sampleTime, Float32* destination, UInt32 frameCount)
{
    const Loopback* const loop = &gLoops[kLoopApps];
    SInt64 start;
    if (!FrameFromSampleTime(sampleTime, &start)) {
        memset(destination, 0, (size_t)frameCount * kReturnChannelCount * sizeof(Float32));
        return;
    }
    if (atomic_exchange(&gReturnStarting, 0) != 0) {
        gReturnDelay = 0;
        const UInt64 run = atomic_load(&loop->runCounter);
        const SInt64 writeEnd = atomic_load(&loop->writeEnd);
        const SInt64 writeStart = atomic_load(&loop->writeStart);
        if ((run & 1) == 0 && writeEnd > writeStart && start > writeStart
            && start - writeStart <= kMaxPrerollFrames) {
            gReturnDelay = start - writeStart;
        }
    }
    if (gReturnDelay > 0) {
        gReturnDelay -= LeadingSilence(loop, start - gReturnDelay, gReturnDelay);
    }
    LoopRead(loop, start - gReturnDelay, 0, kReturnChannelCount, destination, frameCount);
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
    switch (role) {
    case kRoleMic:    return CopyConstantString(CFSTR(kMicDeviceName));
    case kRoleFeed:   return CopyConstantString(CFSTR(kFeedDeviceName));
    case kRoleOutput: return CopyConstantString(CFSTR(kOutputDeviceName));
    case kRoleReturn: return CopyConstantString(CFSTR(kReturnDeviceName));
    }
    return NULL;
}

static CFStringRef CopyDeviceUID(DeviceRole role)
{
    switch (role) {
    case kRoleMic:    return CopyConstantString(CFSTR(kMicDeviceUID));
    case kRoleFeed:   return CopyConstantString(CFSTR(kFeedDeviceUID));
    case kRoleOutput: return CopyConstantString(CFSTR(kOutputDeviceUID));
    case kRoleReturn: return CopyConstantString(CFSTR(kReturnDeviceUID));
    }
    return NULL;
}

static CFStringRef CopyModelUID(DeviceRole role)
{
    switch (role) {
    case kRoleMic:    return CopyConstantString(CFSTR(kMicModelUID));
    case kRoleFeed:   return CopyConstantString(CFSTR(kFeedModelUID));
    case kRoleOutput: return CopyConstantString(CFSTR(kOutputModelUID));
    case kRoleReturn: return CopyConstantString(CFSTR(kReturnModelUID));
    }
    return NULL;
}

// The devices the plug-in offers right now, in order.
static UInt32 PublishedDevices(AudioObjectID devices[kDeviceCount])
{
    UInt32 count = 0;
    devices[count++] = kObjectIDMicDevice;
    devices[count++] = kObjectIDFeedDevice;
    if (OutputIsPublished()) {
        devices[count++] = kObjectIDOutputDevice;
    }
    devices[count++] = kObjectIDReturnDevice;
    return count;
}

static AudioObjectID FindDeviceWithUID(CFStringRef uid)
{
    if (CFEqual(uid, CFSTR(kMicDeviceUID))) {
        return kObjectIDMicDevice;
    }
    if (CFEqual(uid, CFSTR(kFeedDeviceUID))) {
        return kObjectIDFeedDevice;
    }
    if (CFEqual(uid, CFSTR(kOutputDeviceUID))) {
        return OutputIsPublished() ? kObjectIDOutputDevice : kAudioObjectUnknown;
    }
    if (CFEqual(uid, CFSTR(kReturnDeviceUID))) {
        return kObjectIDReturnDevice;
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

// The classes of an owned object, most specific first.
typedef struct {
    UInt32      count;
    AudioClassID classes[3];
} ClassChain;

static const ClassChain kDeviceClasses = { 1, { kAudioDeviceClassID } };
static const ClassChain kStreamClasses = { 1, { kAudioStreamClassID } };
static const ClassChain kVolumeClasses = { 3, { kAudioVolumeControlClassID, kAudioLevelControlClassID, kAudioControlClassID } };
static const ClassChain kMuteClasses = { 3, { kAudioMuteControlClassID, kAudioBooleanControlClassID, kAudioControlClassID } };

// True if an owned object of the given classes passes the class filter that
// kAudioObjectPropertyOwnedObjects takes as its qualifier. An empty filter passes everything.
static Boolean PassesClassFilter(const ClassChain* chain, UInt32 qualifierSize, const void* qualifier)
{
    const UInt32 count = (qualifier != NULL) ? qualifierSize / (UInt32)sizeof(AudioClassID) : 0;
    if (count == 0) {
        return true;
    }
    for (UInt32 i = 0; i < count; ++i) {
        AudioClassID wanted;
        memcpy(&wanted, (const UInt8*)qualifier + i * sizeof(AudioClassID), sizeof(wanted));
        if (wanted == kAudioObjectClassID) {
            return true;
        }
        for (UInt32 c = 0; c < chain->count; ++c) {
            if (wanted == chain->classes[c]) {
                return true;
            }
        }
    }
    return false;
}

// Volume: the scalar is what the volume keys and sliders move; its square is the amplitude.
static Float32 ClampScalar(Float32 scalar)
{
    if (!(scalar > 0.0f)) {     // also catches NaN
        return 0.0f;
    }
    return (scalar > 1.0f) ? 1.0f : scalar;
}

static Float32 ScalarToDecibels(Float32 scalar)
{
    scalar = ClampScalar(scalar);
    if (scalar <= 0.0f) {
        return kVolumeMinDecibels;
    }
    const Float32 decibels = 40.0f * log10f(scalar);
    return (decibels < kVolumeMinDecibels) ? kVolumeMinDecibels : decibels;
}

static Float32 DecibelsToScalar(Float32 decibels)
{
    if (!(decibels > kVolumeMinDecibels)) {   // also catches NaN
        return 0.0f;
    }
    if (decibels > kVolumeMaxDecibels) {
        decibels = kVolumeMaxDecibels;
    }
    return ClampScalar(powf(10.0f, decibels / 40.0f));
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

// The Mic and the output device are plain stereo. The channels of the Feed and the Return are
// carriers for independent stereo mixes, so they are labelled as discrete channels rather than as a
// surround layout.
static OSStatus PutChannelLayout(PropertyOut* out, DeviceRole role)
{
    enum {
        kDescriptionsOffset = offsetof(AudioChannelLayout, mChannelDescriptions),
        kMaxLayoutSize = kDescriptionsOffset + kMaxChannelCount * sizeof(AudioChannelDescription)
    };
    const UInt32 channelCount = ChannelCount(role);
    AudioChannelLayout header;
    AudioChannelDescription descriptions[kMaxChannelCount];
    UInt8 layout[kMaxLayoutSize];

    memset(&header, 0, sizeof(header));
    header.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
    header.mNumberChannelDescriptions = channelCount;
    memset(descriptions, 0, sizeof(descriptions));
    if (role == kRoleMic || role == kRoleOutput) {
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

// A Float32 that the caller passes in the output buffer, for the conversion properties.
static OSStatus TakeInputFloat(const PropertyOut* out, Float32* outValue)
{
    *outValue = 0.0f;
    if (out->sizeOnly) {
        return kAudioHardwareNoError;
    }
    if (out->capacity < sizeof(Float32)) {
        return kAudioHardwareBadPropertySizeError;
    }
    memcpy(outValue, out->data, sizeof(Float32));
    return kAudioHardwareNoError;
}

static OSStatus PutFloat32(PropertyOut* out, Float32 value)
{
    return PutBytes(out, &value, sizeof(value));
}

static CFNumberRef CopyLatencyValue(void)
{
    pthread_mutex_lock(&gStateMutex);
    const SInt32 latency = (SInt32)gRequestedOutputLatency;
    pthread_mutex_unlock(&gStateMutex);
    return CFNumberCreate(NULL, kCFNumberSInt32Type, &latency);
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
        // The hidden devices are listed too; the HAL hides them based on IsHidden.
        AudioObjectID devices[kDeviceCount];
        const UInt32 count = PublishedDevices(devices);
        const Boolean listed = address->mSelector == kAudioPlugInPropertyDeviceList
                            || PassesClassFilter(&kDeviceClasses, qualifierSize, qualifier);
        return PutList(out, devices, sizeof(AudioObjectID), listed ? count : 0);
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
        IsInputDevice(role) ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;

    if (address->mElement != kAudioObjectPropertyElementMain) {
        return kAudioHardwareUnknownPropertyError;
    }
    if (scope != kAudioObjectPropertyScopeGlobal && scope != kAudioObjectPropertyScopeInput
        && scope != kAudioObjectPropertyScopeOutput) {
        return kAudioHardwareUnknownPropertyError;
    }
    // Whether the queried scope includes the side of the device that has the stream.
    const Boolean coversStream = (scope == kAudioObjectPropertyScopeGlobal || scope == streamScope);
    // Only the output device has controls, on its output side.
    const Boolean hasControls = role == kRoleOutput && coversStream;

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

    case kAudioObjectPropertyOwnedObjects: {
        AudioObjectID owned[3];
        UInt32 count = 0;
        if (coversStream && PassesClassFilter(&kStreamClasses, qualifierSize, qualifier)) {
            owned[count++] = StreamObjectID(role);
        }
        if (hasControls && PassesClassFilter(&kVolumeClasses, qualifierSize, qualifier)) {
            owned[count++] = kObjectIDVolumeControl;
        }
        if (hasControls && PassesClassFilter(&kMuteClasses, qualifierSize, qualifier)) {
            owned[count++] = kObjectIDMuteControl;
        }
        return PutList(out, owned, sizeof(AudioObjectID), count);
    }
    case kAudioDevicePropertyStreams: {
        const AudioObjectID stream = StreamObjectID(role);
        return PutList(out, &stream, sizeof(stream), coversStream ? 1 : 0);
    }
    case kAudioObjectPropertyControlList: {
        const AudioObjectID controls[2] = { kObjectIDVolumeControl, kObjectIDMuteControl };
        return PutList(out, controls, sizeof(AudioObjectID), hasControls ? 2 : 0);
    }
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
        return PutUInt32(out, (role != kRoleOutput || OutputIsPublished()) ? 1 : 0);
    case kAudioDevicePropertyDeviceIsRunning:
        return PutUInt32(out, atomic_load(&gDeviceIOCount[role]) > 0 ? 1 : 0);
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        // The Mic as an input, the output device as an output.
        return PutUInt32(out, ((role == kRoleMic || role == kRoleOutput) && coversStream) ? 1 : 0);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        // Alert sounds can play through the output device too.
        return PutUInt32(out, (role == kRoleOutput && coversStream) ? 1 : 0);
    case kAudioDevicePropertyIsHidden:
        return PutUInt32(out, (role == kRoleFeed || role == kRoleReturn) ? 1 : 0);

    case kAudioDevicePropertyLatency: {
        UInt32 latency = 0;
        if (role == kRoleOutput && coversStream) {
            pthread_mutex_lock(&gStateMutex);
            latency = gOutputLatency;
            pthread_mutex_unlock(&gStateMutex);
        }
        return PutUInt32(out, latency);
    }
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

    // The custom properties and their announcement to the host: the slot map on the Feed, the app
    // slots and the latency on the output device, all in the global scope.
    case kAudioObjectPropertyCustomPropertyInfoList: {
        const AudioServerPlugInCustomPropertyInfo slotMap = {
            .mSelector = kCrosspointDevicePropertySlotMap,
            .mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
            .mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone
        };
        const AudioServerPlugInCustomPropertyInfo output[2] = {
            { .mSelector = kCrosspointDevicePropertyAppSlots,
              .mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
              .mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone },
            { .mSelector = kCrosspointDevicePropertyLatency,
              .mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
              .mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone }
        };
        if (scope != kAudioObjectPropertyScopeGlobal) {
            return kAudioHardwareUnknownPropertyError;
        }
        if (role == kRoleFeed) {
            return PutList(out, &slotMap, sizeof(slotMap), 1);
        }
        if (role == kRoleOutput) {
            return PutList(out, output, sizeof(output[0]), 2);
        }
        return kAudioHardwareUnknownPropertyError;
    }
    case kCrosspointDevicePropertySlotMap:
        if (role != kRoleFeed || scope != kAudioObjectPropertyScopeGlobal) {
            return kAudioHardwareUnknownPropertyError;
        }
        return PutObject(out, WantsObject(out) ? CopySlotMap() : NULL);
    case kCrosspointDevicePropertyAppSlots:
        if (role != kRoleOutput || scope != kAudioObjectPropertyScopeGlobal) {
            return kAudioHardwareUnknownPropertyError;
        }
        return PutObject(out, WantsObject(out) ? CopyAppSlots() : NULL);
    case kCrosspointDevicePropertyLatency:
        if (role != kRoleOutput || scope != kAudioObjectPropertyScopeGlobal) {
            return kAudioHardwareUnknownPropertyError;
        }
        return PutObject(out, WantsObject(out) ? CopyLatencyValue() : NULL);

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
        return PutUInt32(out, IsInputDevice(stream->role) ? 1 : 0);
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

static OSStatus QueryControlProperty(const ObjectRef* control, const AudioObjectPropertyAddress* address,
                                     PropertyOut* out)
{
    const Boolean isVolume = control->control == kControlVolume;
    if (address->mScope != kAudioObjectPropertyScopeGlobal || address->mElement != kAudioObjectPropertyElementMain) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        return PutUInt32(out, isVolume ? kAudioLevelControlClassID : kAudioBooleanControlClassID);
    case kAudioObjectPropertyClass:
        return PutUInt32(out, isVolume ? kAudioVolumeControlClassID : kAudioMuteControlClassID);
    case kAudioObjectPropertyOwner:
        return PutUInt32(out, kObjectIDOutputDevice);
    case kAudioObjectPropertyOwnedObjects:
        return PutList(out, NULL, sizeof(AudioObjectID), 0);
    case kAudioControlPropertyScope:
        return PutUInt32(out, kAudioObjectPropertyScopeOutput);
    case kAudioControlPropertyElement:
        return PutUInt32(out, kAudioObjectPropertyElementMain);
    default:
        break;
    }

    if (!isVolume) {
        if (address->mSelector != kAudioBooleanControlPropertyValue) {
            return kAudioHardwareUnknownPropertyError;
        }
        pthread_mutex_lock(&gStateMutex);
        const UInt32 muted = gMuted;
        pthread_mutex_unlock(&gStateMutex);
        return PutUInt32(out, muted);
    }

    switch (address->mSelector) {
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue: {
        pthread_mutex_lock(&gStateMutex);
        const Float32 scalar = gVolume;
        pthread_mutex_unlock(&gStateMutex);
        return PutFloat32(out, (address->mSelector == kAudioLevelControlPropertyScalarValue)
                                   ? scalar : ScalarToDecibels(scalar));
    }
    case kAudioLevelControlPropertyDecibelRange: {
        const AudioValueRange range = { kVolumeMinDecibels, kVolumeMaxDecibels };
        return PutBytes(out, &range, sizeof(range));
    }
    case kAudioLevelControlPropertyConvertScalarToDecibels:
    case kAudioLevelControlPropertyConvertDecibelsToScalar: {
        Float32 value;
        const OSStatus status = TakeInputFloat(out, &value);
        if (status != kAudioHardwareNoError) {
            return status;
        }
        return PutFloat32(out, (address->mSelector == kAudioLevelControlPropertyConvertScalarToDecibels)
                                   ? ScalarToDecibels(value) : DecibelsToScalar(value));
    }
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
    case kObjectKindControl:
        return QueryControlProperty(object, address, out);
    }
    return kAudioHardwareBadObjectError;
}

// Only asked about properties that QueryProperty has confirmed to exist on 'object'.
//
// The sample rate and the stream formats are settable so that clients which insist on "setting"
// the format they want succeed as long as they ask for the one format there is. Nothing ever
// changes, so no configuration change is requested from the host. The slot map, the latency and
// the controls really change.
static Boolean IsSettableProperty(const ObjectRef* object, AudioObjectPropertySelector selector)
{
    switch (object->kind) {
    case kObjectKindPlugIn:
        return false;
    case kObjectKindDevice:
        return selector == kAudioDevicePropertyNominalSampleRate || selector == kCrosspointDevicePropertySlotMap
            || selector == kCrosspointDevicePropertyLatency;
    case kObjectKindStream:
        return selector == kAudioStreamPropertyVirtualFormat || selector == kAudioStreamPropertyPhysicalFormat;
    case kObjectKindControl:
        return selector == kAudioLevelControlPropertyScalarValue || selector == kAudioLevelControlPropertyDecibelValue
            || selector == kAudioBooleanControlPropertyValue;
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

// The Mic's clients: their process decides which slot they hear. The output device's clients: their
// process decides which slot they play on. The Return's clients: while the app is one of them, the
// output device is offered. Whoever plays into the Feed needs no identity.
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
    switch (device.role) {
    case kRoleMic:
        SetClientProcess(inClientInfo->mClientID, inClientInfo->mProcessID);
        break;
    case kRoleOutput:
        AddOutputClient(inClientInfo->mClientID, inClientInfo->mProcessID);
        break;
    case kRoleReturn:
        if (IsCrosspointApp(inClientInfo) && SetReturnClient(inClientInfo->mClientID, true)) {
            Notify(&kDeviceListChanged);
        }
        break;
    case kRoleFeed:
        break;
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
    switch (device.role) {
    case kRoleMic:
        SetClientProcess(inClientInfo->mClientID, 0);
        break;
    case kRoleOutput:
        if (RemoveOutputClient(inClientInfo->mClientID)) {
            Notify(&kAppSlotsChanged);
        }
        break;
    case kRoleReturn:
        if (SetReturnClient(inClientInfo->mClientID, false)) {
            Notify(&kDeviceListChanged);
        }
        break;
    case kRoleFeed:
        break;
    }
    return kAudioHardwareNoError;
}

// The only configuration change there is: the output device takes on the latency the app asked for.
static OSStatus Crosspoint_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                            AudioObjectID inDeviceObjectID,
                                                            UInt64 inChangeAction, void* inChangeInfo)
{
    ObjectRef device;
    UNUSED(inChangeAction);
    UNUSED(inChangeInfo);
    const OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status == kAudioHardwareNoError && device.role == kRoleOutput) {
        pthread_mutex_lock(&gStateMutex);
        gOutputLatency = gRequestedOutputLatency;
        pthread_mutex_unlock(&gStateMutex);
    }
    return status;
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

// Reads the CF object reference that a custom property is set with.
static OSStatus TakeObjectValue(UInt32 dataSize, const void* data, CFTypeID type, CFTypeRef* outValue)
{
    CFTypeRef value = NULL;
    *outValue = NULL;
    if (dataSize != sizeof(value)) {
        return kAudioHardwareBadPropertySizeError;
    }
    memcpy(&value, data, sizeof(value));
    if (value == NULL || CFGetTypeID(value) != type) {
        return kAudioHardwareIllegalOperationError;
    }
    *outValue = value;
    return kAudioHardwareNoError;
}

// Sets the slot map from the property value, a reference to a CFData, and tells the host if the
// map changed.
static OSStatus SetSlotMapProperty(const AudioObjectPropertyAddress* address, UInt32 dataSize, const void* data)
{
    CFTypeRef value = NULL;
    Boolean changed = false;
    OSStatus status = TakeObjectValue(dataSize, data, CFDataGetTypeID(), &value);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    status = SetSlotMap((CFDataRef)value, &changed);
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

// Sets the latency the app adds, a CFNumber of frames. It changes how the host times IO, so it is
// applied by a configuration change that the host performs when it is safe.
static OSStatus SetLatencyProperty(UInt32 dataSize, const void* data)
{
    CFTypeRef value = NULL;
    SInt64 frames = 0;
    const OSStatus status = TakeObjectValue(dataSize, data, CFNumberGetTypeID(), &value);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (!CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &frames) || frames < 0
        || frames > kMaxOutputLatency) {
        return kAudioHardwareIllegalOperationError;
    }
    pthread_mutex_lock(&gStateMutex);
    const Boolean changed = gRequestedOutputLatency != (UInt32)frames;
    gRequestedOutputLatency = (UInt32)frames;
    pthread_mutex_unlock(&gStateMutex);
    if (changed) {
        dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), NULL, SendLatencyChangeRequest);
    }
    return kAudioHardwareNoError;
}

// Sets the volume (as a scalar or in decibels) or the mute of the output device. The values are
// only kept: the app hands them on to the device the sound plays on.
static OSStatus SetControlProperty(const ObjectRef* control, const AudioObjectPropertyAddress* address,
                                   UInt32 dataSize, const void* data)
{
    Boolean changed = false;
    AudioObjectPropertyAddress changes[2];
    UInt32 changeCount = 0;

    if (control->control == kControlMute) {
        UInt32 muted;
        if (dataSize != sizeof(muted)) {
            return kAudioHardwareBadPropertySizeError;
        }
        memcpy(&muted, data, sizeof(muted));
        pthread_mutex_lock(&gStateMutex);
        changed = gMuted != (muted != 0 ? 1u : 0u);
        gMuted = (muted != 0) ? 1 : 0;
        pthread_mutex_unlock(&gStateMutex);
        changes[changeCount++] = *address;
    } else {
        Float32 value;
        if (dataSize != sizeof(value)) {
            return kAudioHardwareBadPropertySizeError;
        }
        memcpy(&value, data, sizeof(value));
        const Float32 scalar = (address->mSelector == kAudioLevelControlPropertyScalarValue)
                             ? ClampScalar(value) : DecibelsToScalar(value);
        pthread_mutex_lock(&gStateMutex);
        changed = gVolume != scalar;
        gVolume = scalar;
        pthread_mutex_unlock(&gStateMutex);
        changes[changeCount++] = (AudioObjectPropertyAddress){
            kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        changes[changeCount++] = (AudioObjectPropertyAddress){
            kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    }
    const AudioServerPlugInHostRef host = atomic_load(&gHost);
    if (changed && host != NULL) {
        host->PropertiesChanged(host, control->control == kControlMute ? kObjectIDMuteControl : kObjectIDVolumeControl,
                                changeCount, changes);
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

    if (object.kind == kObjectKindControl) {
        return SetControlProperty(&object, inAddress, inDataSize, inData);
    }
    if (object.kind == kObjectKindDevice && inAddress->mSelector == kCrosspointDevicePropertySlotMap) {
        return SetSlotMapProperty(inAddress, inDataSize, inData);
    }
    if (object.kind == kObjectKindDevice && inAddress->mSelector == kCrosspointDevicePropertyLatency) {
        return SetLatencyProperty(inDataSize, inData);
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
    Boolean slotsChanged = false;
    OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (!(gHostTicksPerPeriod > 0.0)) {
        return kAudioHardwareNotReadyError;
    }

    pthread_mutex_lock(&gStateMutex);
    Loopback* const loop = &gLoops[LoopOf(device.role)];
    const UInt32 deviceCount = atomic_load(&gDeviceIOCount[device.role]);
    const UInt32 loopCount = atomic_load(&loop->ioCount);
    if (loopCount == UINT32_MAX) {
        status = kAudioHardwareIllegalOperationError;
    } else {
        if (loopCount == 0) {
            // First IO of the pair while neither device runs: start a new timeline at "now" with an
            // empty ring. No IO thread of the pair is running at this point.
            LoopBeginRun(loop, 0);
            atomic_fetch_add(&loop->clockSeed, 1);
            atomic_store(&loop->anchorHostTime, HostTimeNow());
        }
        if (device.role == kRoleReturn && deviceCount == 0) {
            atomic_store(&gReturnStarting, 1);
        }
        if (device.role == kRoleOutput && deviceCount == 0) {
            // The output device's IO thread is not running, so whatever clients played ahead
            // before it stopped is abandoned. It must not pass for sound of the new run, which can
            // begin at the same sample times (on a new timeline, for one).
            gOutputWriter.running = false;
        }
        if (device.role == kRoleOutput) {
            slotsChanged = StartOutputClient(inClientID);
        }
        atomic_store(&gDeviceIOCount[device.role], deviceCount + 1);
        atomic_store(&loop->ioCount, loopCount + 1);
    }
    pthread_mutex_unlock(&gStateMutex);
    if (slotsChanged) {
        Notify(&kAppSlotsChanged);
    }
    return status;
}

static OSStatus Crosspoint_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                  UInt32 inClientID)
{
    ObjectRef device;
    Boolean slotsChanged = false;
    OSStatus status = ValidateDevice(inDriver, inDeviceObjectID, &device);
    if (status != kAudioHardwareNoError) {
        return status;
    }

    pthread_mutex_lock(&gStateMutex);
    const UInt32 deviceCount = atomic_load(&gDeviceIOCount[device.role]);
    if (deviceCount == 0) {
        status = kAudioHardwareNotRunningError;
    } else {
        // The pair's count is the sum of both device counts, so it is non-zero here. Nothing else
        // needs to happen: once the writer stops writing, the reader runs past writeEnd and reads
        // silence.
        if (device.role == kRoleOutput) {
            slotsChanged = StopOutputClient(inClientID);
        }
        atomic_store(&gDeviceIOCount[device.role], deviceCount - 1);
        atomic_fetch_sub(&gLoops[LoopOf(device.role)].ioCount, 1);
    }
    pthread_mutex_unlock(&gStateMutex);
    if (slotsChanged) {
        Notify(&kAppSlotsChanged);
    }
    return status;
}

// Reports the most recent period boundary of the pair's timeline. The result is a pure function of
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
    const Loopback* const loop = &gLoops[LoopOf(device.role)];
    if (atomic_load(&loop->ioCount) == 0) {
        return kAudioHardwareNotRunningError;
    }

    const UInt64 anchor = atomic_load(&loop->anchorHostTime);
    const UInt64 now = HostTimeNow();
    const UInt64 elapsed = (now > anchor) ? now - anchor : 0;
    // Each boundary is computed from the anchor rather than accumulated, so rounding never adds up.
    const UInt64 periods = (UInt64)((Float64)elapsed / gHostTicksPerPeriod);
    *outSampleTime = (Float64)periods * (Float64)kZeroTimeStampPeriod;
    *outHostTime = anchor + (UInt64)((Float64)periods * gHostTicksPerPeriod);
    *outSeed = atomic_load(&loop->clockSeed);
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
    // The readers only fill input buffers, the Feed only consumes the finished mix, and the output
    // device takes every client's sound before the mix and closes the cycle with the mix.
    switch (device.role) {
    case kRoleMic:
    case kRoleReturn:
        *outWillDo = inOperationID == kAudioServerPlugInIOOperationReadInput;
        break;
    case kRoleFeed:
        *outWillDo = inOperationID == kAudioServerPlugInIOOperationWriteMix;
        break;
    case kRoleOutput:
        *outWillDo = inOperationID == kAudioServerPlugInIOOperationProcessOutput
                  || inOperationID == kAudioServerPlugInIOOperationWriteMix;
        break;
    }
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

    switch (device.role) {
    case kRoleFeed:
        if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
            LoopWrite(&gLoops[kLoopMic], inIOCycleInfo->mOutputTime.mSampleTime, ioMainBuffer, inIOBufferFrameSize);
        }
        break;
    case kRoleMic:
        if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
            // The slot is looked up once per buffer, so a buffer never mixes two slots when the map
            // changes; the change takes effect with the client's next buffer.
            UInt32 slot = 0;
            const Boolean hasSlot = SlotForClient(inClientID, &slot);
            MicRead(inIOCycleInfo->mInputTime.mSampleTime, hasSlot, slot, ioMainBuffer, inIOBufferFrameSize);
        }
        break;
    case kRoleOutput:
        if (inOperationID == kAudioServerPlugInIOOperationProcessOutput) {
            OutputAdd(inClientID, inIOCycleInfo->mOutputTime.mSampleTime, ioMainBuffer, inIOBufferFrameSize);
        } else if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
            OutputPublish(inIOCycleInfo->mOutputTime.mSampleTime, inIOBufferFrameSize);
        }
        break;
    case kRoleReturn:
        if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
            ReturnRead(inIOCycleInfo->mInputTime.mSampleTime, ioMainBuffer, inIOBufferFrameSize);
        }
        break;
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
