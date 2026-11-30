// loadtest.c
//
// Load test for the Crosspoint audio driver. It does not need the driver to be installed: it loads
// the built bundle through CFPlugIn exactly like the audio server does, hands it a stub host and
// then exercises the whole driver interface: every property of every object (including hostile
// arguments), the published device layout, and simulated IO on both buses.
//
// Usage: loadtest <path to CrosspointDriver.driver>
//
// SPDX-License-Identifier: MIT

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

//==================================================================================================
// What the driver is specified to publish
//==================================================================================================

enum {
    kBusCount            = 2,
    kRoleCount           = 2,
    kRoleMic             = 0,
    kRoleFeed            = 1,
    kDeviceCount         = kBusCount * kRoleCount,
    kChannels            = 2,
    kZeroTimeStampPeriod = 16384,
    kOneSecond           = 48000
};

static const char* const kExpectedName[kBusCount][kRoleCount] = {
    { "Crosspoint Mic", "Crosspoint Mic Feed" },
    { "Crosspoint Mic 2", "Crosspoint Mic 2 Feed" }
};
static const char* const kExpectedUID[kBusCount][kRoleCount] = {
    { "CrosspointMic:0", "CrosspointFeed:0" },
    { "CrosspointMic:1", "CrosspointFeed:1" }
};
static const char* const kExpectedModelUID[kRoleCount] = { "CrosspointMic", "CrosspointFeed" };
static const char* const kRoleName[kRoleCount] = { "Mic", "Feed" };

#define kFactoryFunctionName "CrosspointDriver_Create"
#define kExpectedBundleID    "app.crosspoint.driver"
#define kExpectedManufacturer "Crosspoint"

//==================================================================================================
// Check bookkeeping
//==================================================================================================

static int gChecks = 0;
static int gFailures = 0;

#define CHECK(condition, ...)                                           \
    do {                                                                \
        ++gChecks;                                                      \
        if (!(condition)) {                                             \
            if (++gFailures <= 60) {                                    \
                printf("  FAIL %s:%d: ", __func__, __LINE__);           \
                printf(__VA_ARGS__);                                    \
                printf("\n");                                           \
            }                                                           \
        }                                                               \
    } while (0)

static const char* FourCC(UInt32 code, char buffer[16])
{
    const unsigned char bytes[4] = { (unsigned char)(code >> 24), (unsigned char)(code >> 16),
                                     (unsigned char)(code >> 8), (unsigned char)code };
    Boolean printable = true;
    for (int i = 0; i < 4; ++i) {
        printable = printable && bytes[i] >= 32 && bytes[i] < 127;
    }
    if (printable) {
        snprintf(buffer, 16, "'%c%c%c%c'", bytes[0], bytes[1], bytes[2], bytes[3]);
    } else {
        snprintf(buffer, 16, "0x%08X", (unsigned)code);
    }
    return buffer;
}

//==================================================================================================
// Stub host
//==================================================================================================

static _Atomic int gHostCalls = 0;

static OSStatus Host_PropertiesChanged(AudioServerPlugInHostRef host, AudioObjectID objectID, UInt32 count,
                                       const AudioObjectPropertyAddress* addresses)
{
    (void)host; (void)objectID; (void)count; (void)addresses;
    atomic_fetch_add(&gHostCalls, 1);
    return kAudioHardwareNoError;
}

static OSStatus Host_CopyFromStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef* outData)
{
    (void)host; (void)key;
    atomic_fetch_add(&gHostCalls, 1);
    if (outData != NULL) {
        *outData = NULL;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Host_WriteToStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef data)
{
    (void)host; (void)key; (void)data;
    atomic_fetch_add(&gHostCalls, 1);
    return kAudioHardwareNoError;
}

static OSStatus Host_DeleteFromStorage(AudioServerPlugInHostRef host, CFStringRef key)
{
    (void)host; (void)key;
    atomic_fetch_add(&gHostCalls, 1);
    return kAudioHardwareNoError;
}

static OSStatus Host_RequestDeviceConfigurationChange(AudioServerPlugInHostRef host, AudioObjectID deviceID,
                                                      UInt64 action, void* info)
{
    (void)host; (void)deviceID; (void)action; (void)info;
    atomic_fetch_add(&gHostCalls, 1);
    return kAudioHardwareNoError;
}

static const AudioServerPlugInHostInterface gHost = {
    .PropertiesChanged = Host_PropertiesChanged,
    .CopyFromStorage = Host_CopyFromStorage,
    .WriteToStorage = Host_WriteToStorage,
    .DeleteFromStorage = Host_DeleteFromStorage,
    .RequestDeviceConfigurationChange = Host_RequestDeviceConfigurationChange
};

//==================================================================================================
// Driver access
//==================================================================================================

static AudioServerPlugInDriverRef gDriver = NULL;
#define DRV (*gDriver)

// The driver interface declares its pointer parameters non-null, but the driver is expected to
// survive a NULL anyway. This hands the compiler a NULL it cannot see through.
static void* volatile gNull = NULL;
static void* Null(void)
{
    return gNull;
}

// The objects found by walking the driver, sorted into the bus/role grid.
static AudioObjectID gDevice[kBusCount][kRoleCount];
static AudioObjectID gStream[kBusCount][kRoleCount];

static AudioObjectPropertyAddress Address(AudioObjectPropertySelector selector, AudioObjectPropertyScope scope)
{
    const AudioObjectPropertyAddress address = { selector, scope, kAudioObjectPropertyElementMain };
    return address;
}

// Fetches a fixed-size property through the regular size-then-data sequence.
static Boolean GetFixed(AudioObjectID objectID, AudioObjectPropertySelector selector,
                        AudioObjectPropertyScope scope, void* outValue, UInt32 valueSize)
{
    char name[16];
    const AudioObjectPropertyAddress address = Address(selector, scope);
    UInt32 size = 0;
    UInt32 used = 0;
    OSStatus status = DRV->GetPropertyDataSize(gDriver, objectID, 0, &address, 0, NULL, &size);
    CHECK(status == kAudioHardwareNoError && size == valueSize, "object %u %s: size query status %d size %u (want %u)",
          (unsigned)objectID, FourCC(selector, name), (int)status, (unsigned)size, (unsigned)valueSize);
    if (status != kAudioHardwareNoError || size != valueSize) {
        return false;
    }
    status = DRV->GetPropertyData(gDriver, objectID, 0, &address, 0, NULL, valueSize, &used, outValue);
    CHECK(status == kAudioHardwareNoError && used == valueSize, "object %u %s: get status %d used %u",
          (unsigned)objectID, FourCC(selector, name), (int)status, (unsigned)used);
    return status == kAudioHardwareNoError && used == valueSize;
}

static void ExpectUInt32(AudioObjectID objectID, AudioObjectPropertySelector selector,
                         AudioObjectPropertyScope scope, UInt32 expected, const char* what)
{
    char name[16];
    UInt32 value = 0xDEADBEEF;
    if (GetFixed(objectID, selector, scope, &value, sizeof(value))) {
        CHECK(value == expected, "%s: object %u %s is %u (0x%08X), expected %u (0x%08X)", what, (unsigned)objectID,
              FourCC(selector, name), (unsigned)value, (unsigned)value, (unsigned)expected, (unsigned)expected);
    }
}

static void ExpectString(AudioObjectID objectID, AudioObjectPropertySelector selector, const char* expected,
                         const char* what)
{
    char name[16];
    char text[256] = "";
    CFStringRef string = NULL;
    if (!GetFixed(objectID, selector, kAudioObjectPropertyScopeGlobal, &string, sizeof(string))) {
        return;
    }
    const Boolean isString = string != NULL && CFGetTypeID(string) == CFStringGetTypeID();
    CHECK(isString, "%s: object %u %s is not a CFString", what, (unsigned)objectID, FourCC(selector, name));
    if (isString) {
        CFStringGetCString(string, text, sizeof(text), kCFStringEncodingUTF8);
        CHECK(strcmp(text, expected) == 0, "%s: object %u %s is \"%s\", expected \"%s\"", what, (unsigned)objectID,
              FourCC(selector, name), text, expected);
    }
    if (string != NULL) {
        CFRelease(string);  // CF properties are returned with a reference owned by the caller
    }
}

// Fetches a list of object IDs; returns the number of IDs.
static UInt32 GetObjectList(AudioObjectID objectID, AudioObjectPropertySelector selector,
                            AudioObjectPropertyScope scope, UInt32 qualifierSize, const void* qualifier,
                            AudioObjectID* outIDs, UInt32 maxIDs)
{
    char name[16];
    const AudioObjectPropertyAddress address = Address(selector, scope);
    UInt32 size = 0;
    UInt32 used = 0;
    OSStatus status = DRV->GetPropertyDataSize(gDriver, objectID, 0, &address, qualifierSize, qualifier, &size);
    CHECK(status == kAudioHardwareNoError && size % sizeof(AudioObjectID) == 0 && size <= maxIDs * sizeof(AudioObjectID),
          "object %u %s: list size status %d size %u", (unsigned)objectID, FourCC(selector, name), (int)status,
          (unsigned)size);
    if (status != kAudioHardwareNoError || size > maxIDs * sizeof(AudioObjectID)) {
        return 0;
    }
    status = DRV->GetPropertyData(gDriver, objectID, 0, &address, qualifierSize, qualifier, size, &used, outIDs);
    CHECK(status == kAudioHardwareNoError && used == size, "object %u %s: list get status %d used %u of %u",
          (unsigned)objectID, FourCC(selector, name), (int)status, (unsigned)used, (unsigned)size);
    return (status == kAudioHardwareNoError) ? used / (UInt32)sizeof(AudioObjectID) : 0;
}

//==================================================================================================
// Loading
//==================================================================================================

static Boolean LoadDriver(const char* bundlePath)
{
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8*)bundlePath, (CFIndex)strlen(bundlePath), true);
    CFBundleRef bundle = (url != NULL) ? CFBundleCreate(NULL, url) : NULL;
    if (url != NULL) {
        CFRelease(url);
    }
    CHECK(bundle != NULL, "cannot open bundle at %s", bundlePath);
    if (bundle == NULL) {
        return false;
    }
    // The bundle is deliberately never released: the driver's code must stay loaded.

    CFStringRef identifier = CFBundleGetIdentifier(bundle);
    CHECK(identifier != NULL && CFEqual(identifier, CFSTR(kExpectedBundleID)), "bundle identifier is not " kExpectedBundleID);
    CFTypeRef version = CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("CFBundleShortVersionString"));
    CHECK(version != NULL && CFEqual(version, CFSTR("0.1.0")), "bundle version is not 0.1.0");
    CFTypeRef packageType = CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("CFBundlePackageType"));
    CHECK(packageType != NULL && CFEqual(packageType, CFSTR("BNDL")), "bundle package type is not BNDL");

    // Find the factory the way the audio server does: by plug-in type, through Info.plist.
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, bundle);
    const CFIndex factoryCount = (factories != NULL) ? CFArrayGetCount(factories) : 0;
    CHECK(factoryCount == 1, "Info.plist registers %ld factories for the audio server plug-in type, expected 1",
          (long)factoryCount);
    if (factoryCount != 1) {
        if (factories != NULL) {
            CFRelease(factories);
        }
        return false;
    }
    CFUUIDRef factoryID = (CFUUIDRef)CFArrayGetValueAtIndex(factories, 0);
    IUnknownVTbl** unknown = (IUnknownVTbl**)CFPlugInInstanceCreate(NULL, factoryID, kAudioServerPlugInTypeUUID);
    CFRelease(factories);
    CHECK(unknown != NULL, "the factory returned no instance");
    if (unknown == NULL) {
        return false;
    }

    // The factory must refuse every other plug-in type.
    typedef void* (*FactoryFunction)(CFAllocatorRef, CFUUIDRef);
    FactoryFunction factory = (FactoryFunction)CFBundleGetFunctionPointerForName(bundle, CFSTR(kFactoryFunctionName));
    CHECK(factory != NULL, "the bundle does not export " kFactoryFunctionName);
    if (factory != NULL) {
        CFUUIDRef otherType = CFUUIDCreate(NULL);
        CHECK(factory(NULL, otherType) == NULL, "the factory accepted a foreign plug-in type");
        CHECK(factory(NULL, NULL) == NULL, "the factory accepted a NULL plug-in type");
        CFRelease(otherType);
    }

    // IUnknown: a foreign interface is refused, the driver interface is handed out.
    void* interface = (void*)(uintptr_t)1;
    CFUUIDRef otherInterface = CFUUIDCreate(NULL);
    HRESULT result = (*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(otherInterface), &interface);
    CHECK(result == E_NOINTERFACE && interface == NULL, "QueryInterface for a foreign interface returned 0x%08X",
          (unsigned)result);
    CFRelease(otherInterface);
    result = (*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(IUnknownUUID), &interface);
    CHECK(result == S_OK && interface == (void*)unknown, "QueryInterface for IUnknown returned 0x%08X", (unsigned)result);
    if (result == S_OK) {
        (*unknown)->Release(unknown);
    }
    result = (*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &interface);
    CHECK(result == S_OK && interface != NULL, "QueryInterface for the driver interface returned 0x%08X", (unsigned)result);
    if (result != S_OK || interface == NULL) {
        return false;
    }
    gDriver = (AudioServerPlugInDriverRef)interface;

    // Reference counting: the instance reference plus the one QueryInterface just added.
    const ULONG afterAdd = DRV->AddRef(gDriver);
    const ULONG afterRelease = DRV->Release(gDriver);
    CHECK(afterAdd == 3 && afterRelease == 2, "reference counts are %u/%u, expected 3/2", (unsigned)afterAdd,
          (unsigned)afterRelease);
    (*unknown)->Release(unknown);
    return true;
}

//==================================================================================================
// Property walk
//==================================================================================================

typedef enum { kKindPlugIn, kKindDevice, kKindStream } ObjectKind;
typedef enum { kTypeData, kTypeString, kTypeList } ValueType;
typedef enum {
    kScopesGlobal,      // global scope only (plug-in and stream objects)
    kScopesDevice,      // global, input and output scope
    kScopesStreamSide   // only the scope of the side that has the stream
} ScopeRule;

typedef struct {
    AudioObjectPropertySelector selector;
    ValueType                   type;
    UInt32                      size;       // value size, or item size for lists
    Boolean                     settable;
} ExpectedProperty;

enum { kStereoLayoutSize = offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription) };

// The complete property set of each object class. The walk requires the driver to have exactly
// these properties: nothing missing, nothing extra.
static const ExpectedProperty kPlugInProperties[] = {
    { kAudioObjectPropertyBaseClass, kTypeData, sizeof(AudioClassID), false },
    { kAudioObjectPropertyClass, kTypeData, sizeof(AudioClassID), false },
    { kAudioObjectPropertyOwner, kTypeData, sizeof(AudioObjectID), false },
    { kAudioObjectPropertyName, kTypeString, sizeof(CFStringRef), false },
    { kAudioObjectPropertyManufacturer, kTypeString, sizeof(CFStringRef), false },
    { kAudioObjectPropertyOwnedObjects, kTypeList, sizeof(AudioObjectID), false },
    { kAudioPlugInPropertyBundleID, kTypeString, sizeof(CFStringRef), false },
    { kAudioPlugInPropertyResourceBundle, kTypeString, sizeof(CFStringRef), false },
    { kAudioPlugInPropertyDeviceList, kTypeList, sizeof(AudioObjectID), false },
    { kAudioPlugInPropertyTranslateUIDToDevice, kTypeData, sizeof(AudioObjectID), false },
    { kAudioPlugInPropertyBoxList, kTypeList, sizeof(AudioObjectID), false },
    { kAudioPlugInPropertyTranslateUIDToBox, kTypeData, sizeof(AudioObjectID), false },
    { kAudioPlugInPropertyClockDeviceList, kTypeList, sizeof(AudioObjectID), false },
    { kAudioPlugInPropertyTranslateUIDToClockDevice, kTypeData, sizeof(AudioObjectID), false }
};

static const ExpectedProperty kDeviceProperties[] = {
    { kAudioObjectPropertyBaseClass, kTypeData, sizeof(AudioClassID), false },
    { kAudioObjectPropertyClass, kTypeData, sizeof(AudioClassID), false },
    { kAudioObjectPropertyOwner, kTypeData, sizeof(AudioObjectID), false },
    { kAudioObjectPropertyName, kTypeString, sizeof(CFStringRef), false },
    { kAudioObjectPropertyManufacturer, kTypeString, sizeof(CFStringRef), false },
    { kAudioObjectPropertyOwnedObjects, kTypeList, sizeof(AudioObjectID), false },
    { kAudioDevicePropertyDeviceUID, kTypeString, sizeof(CFStringRef), false },
    { kAudioDevicePropertyModelUID, kTypeString, sizeof(CFStringRef), false },
    { kAudioDevicePropertyTransportType, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyRelatedDevices, kTypeList, sizeof(AudioObjectID), false },
    { kAudioDevicePropertyClockDomain, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyClockAlgorithm, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyClockIsStable, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyDeviceIsAlive, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyDeviceIsRunning, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyDeviceCanBeDefaultDevice, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyLatency, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyStreams, kTypeList, sizeof(AudioObjectID), false },
    { kAudioObjectPropertyControlList, kTypeList, sizeof(AudioObjectID), false },
    { kAudioDevicePropertySafetyOffset, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyNominalSampleRate, kTypeData, sizeof(Float64), true },
    { kAudioDevicePropertyAvailableNominalSampleRates, kTypeList, sizeof(AudioValueRange), false },
    { kAudioDevicePropertyIsHidden, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyZeroTimeStampPeriod, kTypeData, sizeof(UInt32), false },
    { kAudioDevicePropertyPreferredChannelsForStereo, kTypeData, 2 * sizeof(UInt32), false },
    { kAudioDevicePropertyPreferredChannelLayout, kTypeData, kStereoLayoutSize, false }
};

static const ExpectedProperty kStreamProperties[] = {
    { kAudioObjectPropertyBaseClass, kTypeData, sizeof(AudioClassID), false },
    { kAudioObjectPropertyClass, kTypeData, sizeof(AudioClassID), false },
    { kAudioObjectPropertyOwner, kTypeData, sizeof(AudioObjectID), false },
    { kAudioObjectPropertyOwnedObjects, kTypeList, sizeof(AudioObjectID), false },
    { kAudioStreamPropertyIsActive, kTypeData, sizeof(UInt32), false },
    { kAudioStreamPropertyDirection, kTypeData, sizeof(UInt32), false },
    { kAudioStreamPropertyTerminalType, kTypeData, sizeof(UInt32), false },
    { kAudioStreamPropertyStartingChannel, kTypeData, sizeof(UInt32), false },
    { kAudioStreamPropertyLatency, kTypeData, sizeof(UInt32), false },
    { kAudioStreamPropertyVirtualFormat, kTypeData, sizeof(AudioStreamBasicDescription), true },
    { kAudioStreamPropertyAvailableVirtualFormats, kTypeList, sizeof(AudioStreamRangedDescription), false },
    { kAudioStreamPropertyPhysicalFormat, kTypeData, sizeof(AudioStreamBasicDescription), true },
    { kAudioStreamPropertyAvailablePhysicalFormats, kTypeList, sizeof(AudioStreamRangedDescription), false }
};

// Every selector the walk probes: everything the headers define for these classes, the properties
// the HAL itself implements on top of a driver, and garbage.
static const AudioObjectPropertySelector kProbedSelectors[] = {
    kAudioObjectPropertyBaseClass, kAudioObjectPropertyClass, kAudioObjectPropertyOwner, kAudioObjectPropertyName,
    kAudioObjectPropertyModelName, kAudioObjectPropertyManufacturer, kAudioObjectPropertyElementName,
    kAudioObjectPropertyElementCategoryName, kAudioObjectPropertyElementNumberName, kAudioObjectPropertyOwnedObjects,
    kAudioObjectPropertyIdentify, kAudioObjectPropertySerialNumber, kAudioObjectPropertyFirmwareVersion,
    kAudioObjectPropertyCustomPropertyInfoList,
    kAudioPlugInPropertyBundleID, kAudioPlugInPropertyDeviceList, kAudioPlugInPropertyTranslateUIDToDevice,
    kAudioPlugInPropertyBoxList, kAudioPlugInPropertyTranslateUIDToBox, kAudioPlugInPropertyClockDeviceList,
    kAudioPlugInPropertyTranslateUIDToClockDevice, kAudioPlugInPropertyResourceBundle,
    kAudioDevicePropertyConfigurationApplication, kAudioDevicePropertyDeviceUID, kAudioDevicePropertyModelUID,
    kAudioDevicePropertyTransportType, kAudioDevicePropertyRelatedDevices, kAudioDevicePropertyClockDomain,
    kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceIsRunning,
    kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice,
    kAudioDevicePropertyLatency, kAudioDevicePropertyStreams, kAudioObjectPropertyControlList,
    kAudioDevicePropertySafetyOffset, kAudioDevicePropertyNominalSampleRate,
    kAudioDevicePropertyAvailableNominalSampleRates, kAudioDevicePropertyIcon, kAudioDevicePropertyIsHidden,
    kAudioDevicePropertyPreferredChannelsForStereo, kAudioDevicePropertyPreferredChannelLayout,
    kAudioDevicePropertyWantsControlsRestored, kAudioDevicePropertyWantsStreamFormatsRestored,
    kAudioDevicePropertyZeroTimeStampPeriod, kAudioDevicePropertyClockAlgorithm, kAudioDevicePropertyClockIsStable,
    kAudioStreamPropertyIsActive, kAudioStreamPropertyDirection, kAudioStreamPropertyTerminalType,
    kAudioStreamPropertyStartingChannel, kAudioStreamPropertyVirtualFormat,
    kAudioStreamPropertyAvailableVirtualFormats, kAudioStreamPropertyPhysicalFormat,
    kAudioStreamPropertyAvailablePhysicalFormats,
    kAudioBoxPropertyBoxUID, kAudioBoxPropertyAcquired, kAudioEndPointDevicePropertyComposition,
    'fsiz', 'fsz#', 'slay', 'hogr', 'volm', 'mute',
    'zzzz', 0, 1, 0xFFFFFFFF, kAudioObjectPropertySelectorWildcard
};

static const AudioObjectPropertyScope kProbedScopes[] = {
    kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput,
    kAudioObjectPropertyScopePlayThrough, kAudioObjectPropertyScopeWildcard, 'zzzz', 0
};

static const AudioObjectPropertyElement kProbedElements[] = {
    kAudioObjectPropertyElementMain, 1, 2, 3, kAudioObjectPropertyElementWildcard
};

#define COUNT(array) (sizeof(array) / sizeof((array)[0]))

static const ExpectedProperty* FindExpected(ObjectKind kind, int role, const AudioObjectPropertyAddress* address)
{
    const ExpectedProperty* table = kPlugInProperties;
    size_t count = COUNT(kPlugInProperties);
    if (kind == kKindDevice) {
        table = kDeviceProperties;
        count = COUNT(kDeviceProperties);
    } else if (kind == kKindStream) {
        table = kStreamProperties;
        count = COUNT(kStreamProperties);
    }
    if (address->mElement != kAudioObjectPropertyElementMain) {
        return NULL;
    }

    ScopeRule rule = (kind == kKindDevice) ? kScopesDevice : kScopesGlobal;
    if (kind == kKindDevice && (address->mSelector == kAudioDevicePropertyPreferredChannelsForStereo
                                || address->mSelector == kAudioDevicePropertyPreferredChannelLayout)) {
        rule = kScopesStreamSide;
    }
    const AudioObjectPropertyScope scope = address->mScope;
    const AudioObjectPropertyScope streamSide =
        (role == kRoleMic) ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
    Boolean scopeOK = false;
    switch (rule) {
    case kScopesGlobal:
        scopeOK = scope == kAudioObjectPropertyScopeGlobal;
        break;
    case kScopesDevice:
        scopeOK = scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeInput
               || scope == kAudioObjectPropertyScopeOutput;
        break;
    case kScopesStreamSide:
        scopeOK = scope == streamSide;
        break;
    }
    if (!scopeOK) {
        return NULL;
    }
    for (size_t i = 0; i < count; ++i) {
        if (table[i].selector == address->mSelector) {
            return &table[i];
        }
    }
    return NULL;
}

enum { kGuardSize = 32, kGuardByte = 0xA5 };

// A buffer of `size` usable bytes followed by guard bytes, all filled with the guard pattern.
static UInt8* GuardedAlloc(UInt32 size)
{
    UInt8* buffer = malloc((size_t)size + kGuardSize);
    if (buffer == NULL) {
        abort();
    }
    memset(buffer, kGuardByte, (size_t)size + kGuardSize);
    return buffer;
}

static Boolean IsUntouched(const UInt8* bytes, size_t count)
{
    for (size_t i = 0; i < count; ++i) {
        if (bytes[i] != kGuardByte) {
            return false;
        }
    }
    return true;
}

// Probes one property address on one object. Returns true if the driver has the property.
static Boolean ProbeProperty(AudioObjectID objectID, ObjectKind kind, int role, const AudioObjectPropertyAddress* address)
{
    char sel[16];
    char scp[16];
    const ExpectedProperty* expected = FindExpected(kind, role, address);
    const Boolean has = DRV->HasProperty(gDriver, objectID, 0, address);

    // The UID translations take the UID as a qualifier; everything else takes none.
    CFStringRef uidQualifier = CFSTR("no such UID");
    const Boolean takesUID = address->mSelector == kAudioPlugInPropertyTranslateUIDToDevice
                          || address->mSelector == kAudioPlugInPropertyTranslateUIDToBox
                          || address->mSelector == kAudioPlugInPropertyTranslateUIDToClockDevice;
    const UInt32 qualifierSize = takesUID ? sizeof(uidQualifier) : 0;
    const void* qualifier = takesUID ? &uidQualifier : NULL;

#define WHERE "object %u %s/%s/%u"
#define WHERE_ARGS (unsigned)objectID, FourCC(address->mSelector, sel), FourCC(address->mScope, scp), (unsigned)address->mElement

    CHECK(has == (expected != NULL), WHERE ": HasProperty is %d, expected %d", WHERE_ARGS, (int)has, (int)(expected != NULL));

    UInt32 size = 0xDEADBEEF;
    Boolean settable = 2;
    UInt32 used = 0xDEADBEEF;
    const UInt32 junk = 0;
    OSStatus status;

    if (!has) {
        // An unknown property must fail cleanly everywhere and write nothing.
        UInt8* buffer = GuardedAlloc(64);
        status = DRV->GetPropertyDataSize(gDriver, objectID, 0, address, qualifierSize, qualifier, &size);
        CHECK(status == kAudioHardwareUnknownPropertyError, WHERE ": size query on unknown property returned %d", WHERE_ARGS, (int)status);
        status = DRV->GetPropertyData(gDriver, objectID, 0, address, qualifierSize, qualifier, 64, &used, buffer);
        CHECK(status == kAudioHardwareUnknownPropertyError && used == 0, WHERE ": get on unknown property returned %d, used %u",
              WHERE_ARGS, (int)status, (unsigned)used);
        CHECK(IsUntouched(buffer, 64 + kGuardSize), WHERE ": get on unknown property wrote to the buffer", WHERE_ARGS);
        status = DRV->IsPropertySettable(gDriver, objectID, 0, address, &settable);
        CHECK(status == kAudioHardwareUnknownPropertyError, WHERE ": settable query on unknown property returned %d", WHERE_ARGS, (int)status);
        status = DRV->SetPropertyData(gDriver, objectID, 0, address, 0, NULL, sizeof(junk), &junk);
        CHECK(status == kAudioHardwareUnknownPropertyError, WHERE ": set on unknown property returned %d", WHERE_ARGS, (int)status);
        free(buffer);
        return false;
    }

    // Size.
    status = DRV->GetPropertyDataSize(gDriver, objectID, 0, address, qualifierSize, qualifier, &size);
    CHECK(status == kAudioHardwareNoError, WHERE ": size query returned %d", WHERE_ARGS, (int)status);
    if (status != kAudioHardwareNoError) {
        return true;
    }
    if (expected != NULL) {
        if (expected->type == kTypeList) {
            CHECK(size % expected->size == 0, WHERE ": list size %u is not a multiple of %u", WHERE_ARGS, (unsigned)size, (unsigned)expected->size);
        } else {
            CHECK(size == expected->size, WHERE ": size is %u, expected %u", WHERE_ARGS, (unsigned)size, (unsigned)expected->size);
        }
    }
    const Boolean isString = expected != NULL && expected->type == kTypeString;
    const Boolean isList = expected != NULL && expected->type == kTypeList;

    // Data with exactly the reported size, into an allocation of exactly that size (so that the
    // address sanitizer sees any overrun), twice: the value has to be stable.
    UInt8* first = malloc(size > 0 ? size : 1);
    UInt8* second = malloc(size > 0 ? size : 1);
    if (first == NULL || second == NULL) {
        abort();
    }
    status = DRV->GetPropertyData(gDriver, objectID, 0, address, qualifierSize, qualifier, size, &used, first);
    CHECK(status == kAudioHardwareNoError && used == size, WHERE ": get returned %d, used %u of %u", WHERE_ARGS, (int)status, (unsigned)used, (unsigned)size);
    const Boolean gotFirst = status == kAudioHardwareNoError && used == size;
    used = 0xDEADBEEF;
    status = DRV->GetPropertyData(gDriver, objectID, 0, address, qualifierSize, qualifier, size, &used, second);
    const Boolean gotSecond = status == kAudioHardwareNoError && used == size;
    CHECK(gotSecond, WHERE ": second get returned %d, used %u of %u", WHERE_ARGS, (int)status, (unsigned)used, (unsigned)size);
    if (gotFirst && gotSecond) {
        if (isString) {
            CFStringRef a = NULL;
            CFStringRef b = NULL;
            memcpy(&a, first, sizeof(a));
            memcpy(&b, second, sizeof(b));
            const Boolean valid = a != NULL && b != NULL && CFGetTypeID(a) == CFStringGetTypeID()
                               && CFGetTypeID(b) == CFStringGetTypeID();
            CHECK(valid, WHERE ": value is not a CFString", WHERE_ARGS);
            CHECK(valid && CFEqual(a, b), WHERE ": value changed between two reads", WHERE_ARGS);
        } else {
            CHECK(memcmp(first, second, size) == 0, WHERE ": value changed between two reads", WHERE_ARGS);
        }
    }
    if (isString) {
        // Each successful read handed over one reference.
        CFStringRef string = NULL;
        if (gotFirst) {
            memcpy(&string, first, sizeof(string));
            if (string != NULL) {
                CFRelease(string);
            }
        }
        if (gotSecond) {
            memcpy(&string, second, sizeof(string));
            if (string != NULL) {
                CFRelease(string);
            }
        }
    }
    free(first);
    free(second);

    // A larger buffer: only the reported size may be used.
    UInt8* buffer = GuardedAlloc(size + 64);
    used = 0xDEADBEEF;
    status = DRV->GetPropertyData(gDriver, objectID, 0, address, qualifierSize, qualifier, size + 64, &used, buffer);
    CHECK(status == kAudioHardwareNoError && used == size, WHERE ": get into a larger buffer returned %d, used %u of %u", WHERE_ARGS,
          (int)status, (unsigned)used, (unsigned)size);
    CHECK(IsUntouched(buffer + size, 64 + kGuardSize), WHERE ": get wrote beyond the reported size", WHERE_ARGS);
    if (isString && status == kAudioHardwareNoError) {
        CFStringRef string = NULL;
        memcpy(&string, buffer, sizeof(string));
        if (string != NULL) {
            CFRelease(string);
        }
    }
    free(buffer);

    // Too-small buffers: one byte short, and no buffer at all. Fixed-size values must be refused
    // without writing anything; lists are truncated to the whole items that fit.
    if (size > 0) {
        const UInt32 smallSizes[2] = { size - 1, 0 };
        for (int i = 0; i < 2; ++i) {
            const UInt32 capacity = smallSizes[i];
            buffer = GuardedAlloc(capacity);
            used = 0xDEADBEEF;
            status = DRV->GetPropertyData(gDriver, objectID, 0, address, qualifierSize, qualifier, capacity, &used,
                                          (capacity > 0) ? buffer : NULL);
            if (isList) {
                const UInt32 fit = capacity - capacity % expected->size;
                CHECK(status == kAudioHardwareNoError && used == fit, WHERE ": truncated list get (%u bytes) returned %d, used %u, expected %u",
                      WHERE_ARGS, (unsigned)capacity, (int)status, (unsigned)used, (unsigned)fit);
                CHECK(IsUntouched(buffer + (used <= capacity ? used : capacity), kGuardSize + capacity - (used <= capacity ? used : capacity)),
                      WHERE ": truncated list get wrote beyond what it reported", WHERE_ARGS);
            } else {
                CHECK(status == kAudioHardwareBadPropertySizeError && used == 0, WHERE ": get into %u bytes returned %d, used %u", WHERE_ARGS,
                      (unsigned)capacity, (int)status, (unsigned)used);
                CHECK(IsUntouched(buffer, (size_t)capacity + kGuardSize), WHERE ": refused get wrote to the buffer", WHERE_ARGS);
            }
            free(buffer);
        }
        // A NULL buffer with a non-zero size is a caller bug that must not be dereferenced.
        used = 0xDEADBEEF;
        status = DRV->GetPropertyData(gDriver, objectID, 0, address, qualifierSize, qualifier, size, &used, Null());
        CHECK(status != kAudioHardwareNoError, WHERE ": get into a NULL buffer succeeded", WHERE_ARGS);
    }

    // NULL out-parameters.
    status = DRV->GetPropertyDataSize(gDriver, objectID, 0, address, qualifierSize, qualifier, Null());
    CHECK(status != kAudioHardwareNoError, WHERE ": size query with NULL result pointer succeeded", WHERE_ARGS);
    buffer = GuardedAlloc(size);
    status = DRV->GetPropertyData(gDriver, objectID, 0, address, qualifierSize, qualifier, size, Null(), buffer);
    CHECK(status != kAudioHardwareNoError, WHERE ": get with NULL size pointer succeeded", WHERE_ARGS);
    CHECK(IsUntouched(buffer, (size_t)size + kGuardSize), WHERE ": get with NULL size pointer wrote to the buffer", WHERE_ARGS);
    free(buffer);

    // The UID translations need their qualifier for data, but must survive its absence.
    if (takesUID && address->mSelector == kAudioPlugInPropertyTranslateUIDToDevice) {
        AudioObjectID translated = 0xDEADBEEF;
        const CFTypeRef notAString = kCFBooleanTrue;
        status = DRV->GetPropertyData(gDriver, objectID, 0, address, 0, NULL, sizeof(translated), &used, &translated);
        CHECK(status != kAudioHardwareNoError, WHERE ": translation without a qualifier succeeded", WHERE_ARGS);
        status = DRV->GetPropertyData(gDriver, objectID, 0, address, 3, &uidQualifier, sizeof(translated), &used, &translated);
        CHECK(status != kAudioHardwareNoError, WHERE ": translation with a short qualifier succeeded", WHERE_ARGS);
        status = DRV->GetPropertyData(gDriver, objectID, 0, address, sizeof(notAString), &notAString, sizeof(translated), &used, &translated);
        CHECK(status != kAudioHardwareNoError, WHERE ": translation with a non-string qualifier succeeded", WHERE_ARGS);
    }

    // Settability.
    status = DRV->IsPropertySettable(gDriver, objectID, 0, address, &settable);
    CHECK(status == kAudioHardwareNoError && settable <= 1, WHERE ": settable query returned %d", WHERE_ARGS, (int)status);
    if (expected != NULL && status == kAudioHardwareNoError) {
        CHECK(settable == expected->settable, WHERE ": settable is %d, expected %d", WHERE_ARGS, (int)settable, (int)expected->settable);
    }
    status = DRV->IsPropertySettable(gDriver, objectID, 0, address, Null());
    CHECK(status != kAudioHardwareNoError, WHERE ": settable query with NULL result pointer succeeded", WHERE_ARGS);
    if (settable != 1) {
        status = DRV->SetPropertyData(gDriver, objectID, 0, address, 0, NULL, sizeof(junk), &junk);
        CHECK(status == kAudioHardwareIllegalOperationError, WHERE ": set on a read-only property returned %d", WHERE_ARGS, (int)status);
    } else {
        // Settable: wrong sizes and a NULL value must be refused.
        UInt8 bytes[128];
        memset(bytes, 0, sizeof(bytes));
        status = DRV->SetPropertyData(gDriver, objectID, 0, address, 0, NULL, size - 1, bytes);
        CHECK(status == kAudioHardwareBadPropertySizeError, WHERE ": set with a short value returned %d", WHERE_ARGS, (int)status);
        status = DRV->SetPropertyData(gDriver, objectID, 0, address, 0, NULL, size + 1, bytes);
        CHECK(status == kAudioHardwareBadPropertySizeError, WHERE ": set with a long value returned %d", WHERE_ARGS, (int)status);
        status = DRV->SetPropertyData(gDriver, objectID, 0, address, 0, NULL, size, Null());
        CHECK(status != kAudioHardwareNoError, WHERE ": set with a NULL value succeeded", WHERE_ARGS);
    }

#undef WHERE
#undef WHERE_ARGS
    return true;
}

static void WalkObject(AudioObjectID objectID, ObjectKind kind, int role, const char* label)
{
    int found = 0;
    int probed = 0;
    for (size_t s = 0; s < COUNT(kProbedSelectors); ++s) {
        for (size_t c = 0; c < COUNT(kProbedScopes); ++c) {
            for (size_t e = 0; e < COUNT(kProbedElements); ++e) {
                const AudioObjectPropertyAddress address = { kProbedSelectors[s], kProbedScopes[c], kProbedElements[e] };
                found += ProbeProperty(objectID, kind, role, &address) ? 1 : 0;
                ++probed;
            }
        }
    }
    printf("  object %2u (%s): %d of %d probed addresses are properties\n", (unsigned)objectID, label, found, probed);
}

// Calls with object IDs the driver does not own, and with a driver reference that is not ours.
static void TestBadObjects(void)
{
    static const AudioObjectID kBadObjects[] = { kAudioObjectUnknown, 10, 11, 12, 100, 0x7FFFFFFF, 0xFFFFFFFE, 0xFFFFFFFF };
    const AudioObjectPropertyAddress address = Address(kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal);
    UInt32 value = 0x5A5A5A5A;
    UInt32 size = 0;
    UInt32 used = 0;
    Boolean settable = false;

    for (size_t i = 0; i < COUNT(kBadObjects); ++i) {
        const AudioObjectID objectID = kBadObjects[i];
        // The published objects are contiguous, so anything not found by the walk is foreign.
        Boolean published = objectID == kAudioObjectPlugInObject;
        for (int bus = 0; bus < kBusCount; ++bus) {
            for (int role = 0; role < kRoleCount; ++role) {
                published = published || objectID == gDevice[bus][role] || objectID == gStream[bus][role];
            }
        }
        if (published) {
            continue;
        }
        CHECK(!DRV->HasProperty(gDriver, objectID, 0, &address), "bad object %u has a class", (unsigned)objectID);
        OSStatus status = DRV->GetPropertyDataSize(gDriver, objectID, 0, &address, 0, NULL, &size);
        CHECK(status == kAudioHardwareBadObjectError, "bad object %u: size query returned %d", (unsigned)objectID, (int)status);
        status = DRV->GetPropertyData(gDriver, objectID, 0, &address, 0, NULL, sizeof(value), &used, &value);
        CHECK(status == kAudioHardwareBadObjectError && value == 0x5A5A5A5A, "bad object %u: get returned %d", (unsigned)objectID, (int)status);
        status = DRV->IsPropertySettable(gDriver, objectID, 0, &address, &settable);
        CHECK(status == kAudioHardwareBadObjectError, "bad object %u: settable query returned %d", (unsigned)objectID, (int)status);
        status = DRV->SetPropertyData(gDriver, objectID, 0, &address, 0, NULL, sizeof(value), &value);
        CHECK(status == kAudioHardwareBadObjectError, "bad object %u: set returned %d", (unsigned)objectID, (int)status);

        // Device operations on something that is not a device.
        AudioServerPlugInClientInfo client = { 1, getpid(), true, NULL };
        Float64 sampleTime = 0;
        UInt64 hostTime = 0;
        UInt64 seed = 0;
        Boolean willDo = false;
        Boolean inPlace = false;
        Float32 samples[8] = { 0 };
        AudioServerPlugInIOCycleInfo cycle;
        memset(&cycle, 0, sizeof(cycle));
        CHECK(DRV->AddDeviceClient(gDriver, objectID, &client) == kAudioHardwareBadDeviceError, "AddDeviceClient accepted object %u", (unsigned)objectID);
        CHECK(DRV->RemoveDeviceClient(gDriver, objectID, &client) == kAudioHardwareBadDeviceError, "RemoveDeviceClient accepted object %u", (unsigned)objectID);
        CHECK(DRV->PerformDeviceConfigurationChange(gDriver, objectID, 0, NULL) == kAudioHardwareBadDeviceError, "PerformDeviceConfigurationChange accepted object %u", (unsigned)objectID);
        CHECK(DRV->AbortDeviceConfigurationChange(gDriver, objectID, 0, NULL) == kAudioHardwareBadDeviceError, "AbortDeviceConfigurationChange accepted object %u", (unsigned)objectID);
        CHECK(DRV->StartIO(gDriver, objectID, 1) == kAudioHardwareBadDeviceError, "StartIO accepted object %u", (unsigned)objectID);
        CHECK(DRV->StopIO(gDriver, objectID, 1) == kAudioHardwareBadDeviceError, "StopIO accepted object %u", (unsigned)objectID);
        CHECK(DRV->GetZeroTimeStamp(gDriver, objectID, 1, &sampleTime, &hostTime, &seed) == kAudioHardwareBadDeviceError, "GetZeroTimeStamp accepted object %u", (unsigned)objectID);
        CHECK(DRV->WillDoIOOperation(gDriver, objectID, 1, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace) == kAudioHardwareBadDeviceError, "WillDoIOOperation accepted object %u", (unsigned)objectID);
        CHECK(DRV->BeginIOOperation(gDriver, objectID, 1, kAudioServerPlugInIOOperationReadInput, 4, &cycle) == kAudioHardwareBadDeviceError, "BeginIOOperation accepted object %u", (unsigned)objectID);
        CHECK(DRV->DoIOOperation(gDriver, objectID, objectID, 1, kAudioServerPlugInIOOperationReadInput, 4, &cycle, samples, NULL) == kAudioHardwareBadDeviceError, "DoIOOperation accepted object %u", (unsigned)objectID);
        CHECK(DRV->EndIOOperation(gDriver, objectID, 1, kAudioServerPlugInIOOperationReadInput, 4, &cycle) == kAudioHardwareBadDeviceError, "EndIOOperation accepted object %u", (unsigned)objectID);
    }

    // The plug-in and the streams are valid objects but not devices either.
    CHECK(DRV->StartIO(gDriver, kAudioObjectPlugInObject, 1) == kAudioHardwareBadDeviceError, "StartIO accepted the plug-in object");
    CHECK(DRV->StartIO(gDriver, gStream[0][kRoleMic], 1) == kAudioHardwareBadDeviceError, "StartIO accepted a stream object");

    // NULL property address.
    CHECK(!DRV->HasProperty(gDriver, kAudioObjectPlugInObject, 0, Null()), "HasProperty accepted a NULL address");
    CHECK(DRV->GetPropertyDataSize(gDriver, kAudioObjectPlugInObject, 0, Null(), 0, NULL, &size) != kAudioHardwareNoError, "size query accepted a NULL address");
    CHECK(DRV->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, Null(), 0, NULL, sizeof(value), &used, &value) != kAudioHardwareNoError, "get accepted a NULL address");
    CHECK(DRV->IsPropertySettable(gDriver, kAudioObjectPlugInObject, 0, Null(), &settable) != kAudioHardwareNoError, "settable query accepted a NULL address");
    CHECK(DRV->SetPropertyData(gDriver, kAudioObjectPlugInObject, 0, Null(), 0, NULL, sizeof(value), &value) != kAudioHardwareNoError, "set accepted a NULL address");

    // A driver reference that is not this driver.
    AudioServerPlugInDriverInterface* foreignInterface = NULL;
    AudioServerPlugInDriverRef foreign = &foreignInterface;
    void* interface = NULL;
    CHECK(!DRV->HasProperty(foreign, kAudioObjectPlugInObject, 0, &address), "HasProperty accepted a foreign driver reference");
    CHECK(DRV->GetPropertyData(foreign, kAudioObjectPlugInObject, 0, &address, 0, NULL, sizeof(value), &used, &value) == kAudioHardwareBadObjectError, "get accepted a foreign driver reference");
    CHECK(DRV->Initialize(foreign, &gHost) == kAudioHardwareBadObjectError, "Initialize accepted a foreign driver reference");
    CHECK(DRV->StartIO(foreign, gDevice[0][kRoleMic], 1) == kAudioHardwareBadObjectError, "StartIO accepted a foreign driver reference");
    CHECK(DRV->QueryInterface(foreign, CFUUIDGetUUIDBytes(IUnknownUUID), &interface) != S_OK && interface == NULL, "QueryInterface accepted a foreign driver reference");
    CHECK(DRV->QueryInterface(gDriver, CFUUIDGetUUIDBytes(IUnknownUUID), NULL) != S_OK, "QueryInterface accepted a NULL result pointer");
    CHECK(DRV->AddRef(foreign) == 0 && DRV->Release(foreign) == 0, "AddRef/Release accepted a foreign driver reference");

    // Devices cannot be created or destroyed.
    AudioObjectID created = 0;
    AudioServerPlugInClientInfo client = { 0, getpid(), true, NULL };
    CFDictionaryRef description = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CHECK(DRV->CreateDevice(gDriver, description, &client, &created) == kAudioHardwareUnsupportedOperationError, "CreateDevice did not refuse");
    CHECK(DRV->DestroyDevice(gDriver, gDevice[0][kRoleMic]) == kAudioHardwareUnsupportedOperationError, "DestroyDevice did not refuse");
    CFRelease(description);
}

//==================================================================================================
// Published layout
//==================================================================================================

static AudioStreamBasicDescription ExpectedFormat(void)
{
    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = 48000.0;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = 8;
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = 8;
    format.mChannelsPerFrame = 2;
    format.mBitsPerChannel = 32;
    return format;
}

static Boolean FormatsEqual(const AudioStreamBasicDescription* a, const AudioStreamBasicDescription* b)
{
    return a->mSampleRate == b->mSampleRate && a->mFormatID == b->mFormatID && a->mFormatFlags == b->mFormatFlags
        && a->mBytesPerPacket == b->mBytesPerPacket && a->mFramesPerPacket == b->mFramesPerPacket
        && a->mBytesPerFrame == b->mBytesPerFrame && a->mChannelsPerFrame == b->mChannelsPerFrame
        && a->mBitsPerChannel == b->mBitsPerChannel;
}

// Finds the four devices and their streams and sorts them into gDevice/gStream by UID.
static Boolean DiscoverObjects(void)
{
    AudioObjectID devices[16];
    AudioObjectID owned[16];
    const UInt32 deviceCount = GetObjectList(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList,
                                             kAudioObjectPropertyScopeGlobal, 0, NULL, devices, 16);
    CHECK(deviceCount == kDeviceCount, "the plug-in lists %u devices, expected %d", (unsigned)deviceCount, kDeviceCount);
    const UInt32 ownedCount = GetObjectList(kAudioObjectPlugInObject, kAudioObjectPropertyOwnedObjects,
                                            kAudioObjectPropertyScopeGlobal, 0, NULL, owned, 16);
    CHECK(ownedCount == deviceCount && memcmp(devices, owned, deviceCount * sizeof(AudioObjectID)) == 0,
          "the plug-in's owned objects differ from its device list");
    if (deviceCount != kDeviceCount) {
        return false;
    }

    int found = 0;
    for (UInt32 i = 0; i < deviceCount; ++i) {
        char uid[128] = "";
        CFStringRef string = NULL;
        CHECK(devices[i] != kAudioObjectUnknown && devices[i] != kAudioObjectPlugInObject, "device ID %u is reserved", (unsigned)devices[i]);
        if (!GetFixed(devices[i], kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, &string, sizeof(string))
            || string == NULL) {
            continue;
        }
        CFStringGetCString(string, uid, sizeof(uid), kCFStringEncodingUTF8);
        CFRelease(string);
        Boolean known = false;
        for (int bus = 0; bus < kBusCount; ++bus) {
            for (int role = 0; role < kRoleCount; ++role) {
                if (strcmp(uid, kExpectedUID[bus][role]) == 0 && gDevice[bus][role] == kAudioObjectUnknown) {
                    gDevice[bus][role] = devices[i];
                    known = true;
                    ++found;
                }
            }
        }
        CHECK(known, "device %u has the unexpected or duplicate UID \"%s\"", (unsigned)devices[i], uid);
    }
    CHECK(found == kDeviceCount, "found %d of the %d expected device UIDs", found, kDeviceCount);
    if (found != kDeviceCount) {
        return false;
    }

    for (int bus = 0; bus < kBusCount; ++bus) {
        for (int role = 0; role < kRoleCount; ++role) {
            AudioObjectID streams[4];
            const UInt32 count = GetObjectList(gDevice[bus][role], kAudioDevicePropertyStreams,
                                               kAudioObjectPropertyScopeGlobal, 0, NULL, streams, 4);
            CHECK(count == 1, "device %s has %u streams, expected 1", kExpectedUID[bus][role], (unsigned)count);
            if (count != 1) {
                return false;
            }
            gStream[bus][role] = streams[0];
        }
    }

    // All nine object IDs must be distinct.
    AudioObjectID all[1 + 2 * kDeviceCount];
    int n = 0;
    all[n++] = kAudioObjectPlugInObject;
    for (int bus = 0; bus < kBusCount; ++bus) {
        for (int role = 0; role < kRoleCount; ++role) {
            all[n++] = gDevice[bus][role];
            all[n++] = gStream[bus][role];
        }
    }
    for (int i = 0; i < n; ++i) {
        for (int j = i + 1; j < n; ++j) {
            CHECK(all[i] != all[j], "object ID %u is used twice", (unsigned)all[i]);
        }
    }
    return true;
}

static void TestLayout(void)
{
    const AudioStreamBasicDescription expectedFormat = ExpectedFormat();
    const AudioClassID deviceClass = kAudioDeviceClassID;
    const AudioClassID streamClass = kAudioStreamClassID;
    const AudioClassID controlClass = kAudioControlClassID;
    const AudioClassID objectClass = kAudioObjectClassID;
    const AudioClassID mixedClasses[2] = { kAudioControlClassID, kAudioStreamClassID };
    AudioObjectID list[16];

    // Plug-in.
    ExpectUInt32(kAudioObjectPlugInObject, kAudioObjectPropertyBaseClass, kAudioObjectPropertyScopeGlobal, kAudioObjectClassID, "plug-in base class");
    ExpectUInt32(kAudioObjectPlugInObject, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, kAudioPlugInClassID, "plug-in class");
    ExpectUInt32(kAudioObjectPlugInObject, kAudioObjectPropertyOwner, kAudioObjectPropertyScopeGlobal, kAudioObjectUnknown, "plug-in owner");
    ExpectString(kAudioObjectPlugInObject, kAudioObjectPropertyManufacturer, kExpectedManufacturer, "plug-in manufacturer");
    ExpectString(kAudioObjectPlugInObject, kAudioPlugInPropertyBundleID, kExpectedBundleID, "plug-in bundle ID");
    CHECK(GetObjectList(kAudioObjectPlugInObject, kAudioPlugInPropertyBoxList, kAudioObjectPropertyScopeGlobal, 0, NULL, list, 16) == 0, "the plug-in lists boxes");
    CHECK(GetObjectList(kAudioObjectPlugInObject, kAudioPlugInPropertyClockDeviceList, kAudioObjectPropertyScopeGlobal, 0, NULL, list, 16) == 0, "the plug-in lists clock devices");

    // Owned objects honour the class qualifier.
    CHECK(GetObjectList(kAudioObjectPlugInObject, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, sizeof(deviceClass), &deviceClass, list, 16) == kDeviceCount, "plug-in owned objects filtered by device class");
    CHECK(GetObjectList(kAudioObjectPlugInObject, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, sizeof(objectClass), &objectClass, list, 16) == kDeviceCount, "plug-in owned objects filtered by base class");
    CHECK(GetObjectList(kAudioObjectPlugInObject, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, sizeof(streamClass), &streamClass, list, 16) == 0, "plug-in owned objects filtered by stream class");

    // UID translation.
    const AudioObjectPropertyAddress translate = Address(kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal);
    for (int bus = 0; bus < kBusCount; ++bus) {
        for (int role = 0; role < kRoleCount; ++role) {
            CFStringRef uid = CFStringCreateWithCString(NULL, kExpectedUID[bus][role], kCFStringEncodingUTF8);
            AudioObjectID translated = 0xDEADBEEF;
            UInt32 used = 0;
            const OSStatus status = DRV->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &translate, sizeof(uid), &uid, sizeof(translated), &used, &translated);
            CHECK(status == kAudioHardwareNoError && translated == gDevice[bus][role], "UID %s translates to %u (status %d), expected %u",
                  kExpectedUID[bus][role], (unsigned)translated, (int)status, (unsigned)gDevice[bus][role]);
            CFRelease(uid);
        }
    }
    {
        CFStringRef uid = CFSTR("CrosspointMic:2");
        AudioObjectID translated = 0xDEADBEEF;
        UInt32 used = 0;
        const OSStatus status = DRV->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &translate, sizeof(uid), &uid, sizeof(translated), &used, &translated);
        CHECK(status == kAudioHardwareNoError && translated == kAudioObjectUnknown, "an unknown UID translates to %u (status %d)", (unsigned)translated, (int)status);
    }

    for (int bus = 0; bus < kBusCount; ++bus) {
        for (int role = 0; role < kRoleCount; ++role) {
            const AudioObjectID device = gDevice[bus][role];
            const AudioObjectID stream = gStream[bus][role];
            const char* what = kExpectedUID[bus][role];
            const Boolean isMic = role == kRoleMic;
            const AudioObjectPropertyScope ownScope = isMic ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
            const AudioObjectPropertyScope otherScope = isMic ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput;

            // Identity.
            ExpectUInt32(device, kAudioObjectPropertyBaseClass, kAudioObjectPropertyScopeGlobal, kAudioObjectClassID, what);
            ExpectUInt32(device, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, kAudioDeviceClassID, what);
            ExpectUInt32(device, kAudioObjectPropertyOwner, kAudioObjectPropertyScopeGlobal, kAudioObjectPlugInObject, what);
            ExpectString(device, kAudioObjectPropertyName, kExpectedName[bus][role], what);
            ExpectString(device, kAudioObjectPropertyManufacturer, kExpectedManufacturer, what);
            ExpectString(device, kAudioDevicePropertyDeviceUID, kExpectedUID[bus][role], what);
            ExpectString(device, kAudioDevicePropertyModelUID, kExpectedModelUID[role], what);
            ExpectUInt32(device, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, kAudioDeviceTransportTypeVirtual, what);

            // Visibility and default-device eligibility.
            ExpectUInt32(device, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, isMic ? 0 : 1, what);
            ExpectUInt32(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput, isMic ? 1 : 0, what);
            ExpectUInt32(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput, 0, what);
            ExpectUInt32(device, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeInput, 0, what);
            ExpectUInt32(device, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeOutput, 0, what);
            ExpectUInt32(device, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeGlobal, 0, what);

            // State and timing.
            ExpectUInt32(device, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, 1, what);
            ExpectUInt32(device, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, 0, what);
            ExpectUInt32(device, kAudioDevicePropertyClockDomain, kAudioObjectPropertyScopeGlobal, 0, what);
            ExpectUInt32(device, kAudioDevicePropertyClockIsStable, kAudioObjectPropertyScopeGlobal, 1, what);
            ExpectUInt32(device, kAudioDevicePropertyClockAlgorithm, kAudioObjectPropertyScopeGlobal, kAudioDeviceClockAlgorithmRaw, what);
            ExpectUInt32(device, kAudioDevicePropertyZeroTimeStampPeriod, kAudioObjectPropertyScopeGlobal, kZeroTimeStampPeriod, what);
            ExpectUInt32(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput, 0, what);
            ExpectUInt32(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, 0, what);
            ExpectUInt32(device, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeInput, 0, what);
            ExpectUInt32(device, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, 0, what);

            Float64 rate = 0;
            if (GetFixed(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate, sizeof(rate))) {
                CHECK(rate == 48000.0, "%s: nominal sample rate is %f", what, rate);
            }
            AudioValueRange rates[4];
            {
                const AudioObjectPropertyAddress address = Address(kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal);
                UInt32 size = 0;
                UInt32 used = 0;
                OSStatus status = DRV->GetPropertyDataSize(gDriver, device, 0, &address, 0, NULL, &size);
                CHECK(status == kAudioHardwareNoError && size == sizeof(AudioValueRange), "%s: %u bytes of sample rate ranges", what, (unsigned)size);
                status = DRV->GetPropertyData(gDriver, device, 0, &address, 0, NULL, sizeof(rates), &used, rates);
                CHECK(status == kAudioHardwareNoError && used == sizeof(AudioValueRange) && rates[0].mMinimum == 48000.0 && rates[0].mMaximum == 48000.0,
                      "%s: the available sample rates are not exactly 48000", what);
            }

            // Streams, per scope.
            CHECK(GetObjectList(device, kAudioDevicePropertyStreams, ownScope, 0, NULL, list, 16) == 1 && list[0] == stream, "%s: stream list in its own scope", what);
            CHECK(GetObjectList(device, kAudioDevicePropertyStreams, otherScope, 0, NULL, list, 16) == 0, "%s: has streams in the opposite scope", what);
            CHECK(GetObjectList(device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, 0, NULL, list, 16) == 1 && list[0] == stream, "%s: owned objects", what);
            CHECK(GetObjectList(device, kAudioObjectPropertyOwnedObjects, otherScope, 0, NULL, list, 16) == 0, "%s: owns objects in the opposite scope", what);
            CHECK(GetObjectList(device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, sizeof(streamClass), &streamClass, list, 16) == 1, "%s: owned objects filtered by stream class", what);
            CHECK(GetObjectList(device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, sizeof(mixedClasses), mixedClasses, list, 16) == 1, "%s: owned objects filtered by control and stream class", what);
            CHECK(GetObjectList(device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, sizeof(controlClass), &controlClass, list, 16) == 0, "%s: owned objects filtered by control class", what);
            CHECK(GetObjectList(device, kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal, 0, NULL, list, 16) == 0, "%s: has controls", what);
            CHECK(GetObjectList(device, kAudioDevicePropertyRelatedDevices, kAudioObjectPropertyScopeGlobal, 0, NULL, list, 16) == 1 && list[0] == device, "%s: related devices", what);

            // Channels.
            UInt32 stereo[2] = { 0, 0 };
            if (GetFixed(device, kAudioDevicePropertyPreferredChannelsForStereo, ownScope, stereo, sizeof(stereo))) {
                CHECK(stereo[0] == 1 && stereo[1] == 2, "%s: preferred stereo channels are %u/%u", what, (unsigned)stereo[0], (unsigned)stereo[1]);
            }
            UInt8 layoutBytes[kStereoLayoutSize];
            if (GetFixed(device, kAudioDevicePropertyPreferredChannelLayout, ownScope, layoutBytes, sizeof(layoutBytes))) {
                AudioChannelLayout header;
                AudioChannelDescription descriptions[kChannels];
                memcpy(&header, layoutBytes, offsetof(AudioChannelLayout, mChannelDescriptions));
                memcpy(descriptions, layoutBytes + offsetof(AudioChannelLayout, mChannelDescriptions), sizeof(descriptions));
                CHECK(header.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions && header.mNumberChannelDescriptions == kChannels
                      && descriptions[0].mChannelLabel == kAudioChannelLabel_Left && descriptions[1].mChannelLabel == kAudioChannelLabel_Right,
                      "%s: the preferred channel layout is not left/right", what);
            }

            // Stream.
            ExpectUInt32(stream, kAudioObjectPropertyBaseClass, kAudioObjectPropertyScopeGlobal, kAudioObjectClassID, what);
            ExpectUInt32(stream, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, kAudioStreamClassID, what);
            ExpectUInt32(stream, kAudioObjectPropertyOwner, kAudioObjectPropertyScopeGlobal, device, what);
            ExpectUInt32(stream, kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, 1, what);
            ExpectUInt32(stream, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal, isMic ? 1 : 0, what);
            ExpectUInt32(stream, kAudioStreamPropertyTerminalType, kAudioObjectPropertyScopeGlobal,
                         isMic ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine, what);
            ExpectUInt32(stream, kAudioStreamPropertyStartingChannel, kAudioObjectPropertyScopeGlobal, 1, what);
            ExpectUInt32(stream, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal, 0, what);
            CHECK(GetObjectList(stream, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, 0, NULL, list, 16) == 0, "%s: the stream owns objects", what);

            static const AudioObjectPropertySelector kFormatSelectors[2] = { kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyPhysicalFormat };
            static const AudioObjectPropertySelector kFormatListSelectors[2] = { kAudioStreamPropertyAvailableVirtualFormats, kAudioStreamPropertyAvailablePhysicalFormats };
            for (int f = 0; f < 2; ++f) {
                AudioStreamBasicDescription format;
                AudioStreamRangedDescription ranged;
                memset(&format, 0xFF, sizeof(format));
                memset(&ranged, 0xFF, sizeof(ranged));
                if (GetFixed(stream, kFormatSelectors[f], kAudioObjectPropertyScopeGlobal, &format, sizeof(format))) {
                    CHECK(FormatsEqual(&format, &expectedFormat), "%s: the current format is not 48 kHz stereo Float32 interleaved", what);
                }
                if (GetFixed(stream, kFormatListSelectors[f], kAudioObjectPropertyScopeGlobal, &ranged, sizeof(ranged))) {
                    CHECK(FormatsEqual(&ranged.mFormat, &expectedFormat) && ranged.mSampleRateRange.mMinimum == 48000.0
                          && ranged.mSampleRateRange.mMaximum == 48000.0, "%s: the available formats are not exactly the one format", what);
                }

                // Setting the one valid format succeeds, anything else is refused.
                const AudioObjectPropertyAddress address = Address(kFormatSelectors[f], kAudioObjectPropertyScopeGlobal);
                CHECK(DRV->SetPropertyData(gDriver, stream, 0, &address, 0, NULL, sizeof(expectedFormat), &expectedFormat) == kAudioHardwareNoError,
                      "%s: setting the current format failed", what);
                AudioStreamBasicDescription other = expectedFormat;
                other.mSampleRate = 44100.0;
                CHECK(DRV->SetPropertyData(gDriver, stream, 0, &address, 0, NULL, sizeof(other), &other) == kAudioDeviceUnsupportedFormatError,
                      "%s: setting a 44.1 kHz format was not refused", what);
                other = expectedFormat;
                other.mChannelsPerFrame = 1;
                other.mBytesPerFrame = 4;
                other.mBytesPerPacket = 4;
                CHECK(DRV->SetPropertyData(gDriver, stream, 0, &address, 0, NULL, sizeof(other), &other) == kAudioDeviceUnsupportedFormatError,
                      "%s: setting a mono format was not refused", what);
                if (GetFixed(stream, kFormatSelectors[f], kAudioObjectPropertyScopeGlobal, &format, sizeof(format))) {
                    CHECK(FormatsEqual(&format, &expectedFormat), "%s: the format changed after refused sets", what);
                }
            }

            // Sample rate: same rule.
            const AudioObjectPropertyAddress rateAddress = Address(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
            Float64 newRate = 48000.0;
            CHECK(DRV->SetPropertyData(gDriver, device, 0, &rateAddress, 0, NULL, sizeof(newRate), &newRate) == kAudioHardwareNoError, "%s: setting 48 kHz failed", what);
            newRate = 44100.0;
            CHECK(DRV->SetPropertyData(gDriver, device, 0, &rateAddress, 0, NULL, sizeof(newRate), &newRate) == kAudioDeviceUnsupportedFormatError, "%s: setting 44.1 kHz was not refused", what);
            newRate = NAN;
            CHECK(DRV->SetPropertyData(gDriver, device, 0, &rateAddress, 0, NULL, sizeof(newRate), &newRate) == kAudioDeviceUnsupportedFormatError, "%s: setting a NaN rate was not refused", what);
            if (GetFixed(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate, sizeof(rate))) {
                CHECK(rate == 48000.0, "%s: the sample rate changed after refused sets", what);
            }
        }
    }
}

//==================================================================================================
// IO simulation
//==================================================================================================

enum {
    kFeedClient = 11,
    kMicClient  = 22,
    kCycleFrames = 480      // deliberately not a divisor of any power-of-two ring size
};

// The test signal: a distinct, non-zero, exactly representable value for every bus, frame and
// channel. Its period (a prime) is unrelated to any plausible ring size, so audio that is replayed
// from a previous lap of the ring never passes for the real thing.
static Float32 Signal(int bus, SInt64 frame, int channel)
{
    const SInt64 value = ((frame * kChannels + channel) % 65521 + 65521) % 65521 + 1;
    return (bus == 0) ? (Float32)value : -(Float32)value;
}

static void FillSignal(Float32* buffer, int bus, SInt64 firstFrame, UInt32 frames)
{
    for (UInt32 i = 0; i < frames; ++i) {
        for (int channel = 0; channel < kChannels; ++channel) {
            buffer[i * kChannels + (UInt32)channel] = Signal(bus, firstFrame + i, channel);
        }
    }
}

static void FillJunk(Float32* buffer, UInt32 frames)
{
    for (UInt32 i = 0; i < frames * kChannels; ++i) {
        buffer[i] = 12345.0f;
    }
}

// Number of frames in [from, to) of `buffer` (which starts at sample time `firstFrame`) that are
// not the signal of `bus`.
static UInt32 CountNotSignal(const Float32* buffer, int bus, SInt64 firstFrame, UInt32 from, UInt32 to)
{
    UInt32 wrong = 0;
    for (UInt32 i = from; i < to; ++i) {
        Boolean ok = true;
        for (int channel = 0; channel < kChannels; ++channel) {
            ok = ok && buffer[i * kChannels + (UInt32)channel] == Signal(bus, firstFrame + i, channel);
        }
        wrong += ok ? 0 : 1;
    }
    return wrong;
}

static UInt32 CountNotSilent(const Float32* buffer, UInt32 from, UInt32 to)
{
    UInt32 wrong = 0;
    for (UInt32 i = from; i < to; ++i) {
        Boolean ok = true;
        for (int channel = 0; channel < kChannels; ++channel) {
            ok = ok && buffer[i * kChannels + (UInt32)channel] == 0.0f;
        }
        wrong += ok ? 0 : 1;
    }
    return wrong;
}

static AudioServerPlugInIOCycleInfo MakeCycle(UInt64 counter, UInt32 frames, Float64 inputTime, Float64 outputTime)
{
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mIOCycleCounter = counter;
    cycle.mNominalIOBufferFrameSize = frames;
    cycle.mCurrentTime.mSampleTime = outputTime;
    cycle.mCurrentTime.mHostTime = mach_absolute_time();
    cycle.mCurrentTime.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
    cycle.mInputTime.mSampleTime = inputTime;
    cycle.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    cycle.mOutputTime.mSampleTime = outputTime;
    cycle.mOutputTime.mFlags = kAudioTimeStampSampleTimeValid;
    cycle.mMainHostTicksPerFrame = 500.0;
    cycle.mDeviceHostTicksPerFrame = 500.0;
    return cycle;
}

static UInt64 gCycleCounter = 0;

// One complete host IO sequence for a single operation: Begin, Do, End. Returns the first error.
static OSStatus RunOperation(AudioObjectID device, AudioObjectID stream, UInt32 client, UInt32 operation,
                             Float64 sampleTime, Float32* buffer, UInt32 frames)
{
    const AudioServerPlugInIOCycleInfo cycle = MakeCycle(++gCycleCounter, frames, sampleTime, sampleTime);
    OSStatus status = DRV->BeginIOOperation(gDriver, device, client, operation, frames, &cycle);
    if (status == kAudioHardwareNoError) {
        status = DRV->DoIOOperation(gDriver, device, stream, client, operation, frames, &cycle, buffer, NULL);
    }
    const OSStatus endStatus = DRV->EndIOOperation(gDriver, device, client, operation, frames, &cycle);
    return (status != kAudioHardwareNoError) ? status : endStatus;
}

// Writes the signal of `bus` for [firstFrame, firstFrame + frames) into the bus's Feed.
static void FeedWrite(int bus, SInt64 firstFrame, UInt32 frames)
{
    Float32* buffer = malloc((size_t)frames * kChannels * sizeof(Float32));
    if (buffer == NULL) {
        abort();
    }
    FillSignal(buffer, bus, firstFrame, frames);
    const OSStatus status = RunOperation(gDevice[bus][kRoleFeed], gStream[bus][kRoleFeed], kFeedClient,
                                         kAudioServerPlugInIOOperationWriteMix, (Float64)firstFrame, buffer, frames);
    CHECK(status == kAudioHardwareNoError, "bus %d: WriteMix at %lld failed with %d", bus, (long long)firstFrame, (int)status);
    // WriteMix must not modify the host's buffer.
    CHECK(CountNotSignal(buffer, bus, firstFrame, 0, frames) == 0, "bus %d: WriteMix at %lld modified its input", bus, (long long)firstFrame);
    free(buffer);
}

// Reads [firstFrame, firstFrame + frames) from the bus's Mic into a fresh buffer (caller frees).
static Float32* MicRead(int bus, Float64 sampleTime, UInt32 frames)
{
    Float32* buffer = malloc((size_t)frames * kChannels * sizeof(Float32));
    if (buffer == NULL) {
        abort();
    }
    FillJunk(buffer, frames);
    const OSStatus status = RunOperation(gDevice[bus][kRoleMic], gStream[bus][kRoleMic], kMicClient,
                                         kAudioServerPlugInIOOperationReadInput, sampleTime, buffer, frames);
    CHECK(status == kAudioHardwareNoError, "bus %d: ReadInput at %f failed with %d", bus, sampleTime, (int)status);
    return buffer;
}

// Reads from the Mic and requires frames [signalFrom, signalTo) of the result to be the bus's
// signal and all other frames to be silence.
static void ExpectRead(int bus, SInt64 firstFrame, UInt32 frames, UInt32 signalFrom, UInt32 signalTo, const char* what)
{
    Float32* buffer = MicRead(bus, (Float64)firstFrame, frames);
    const UInt32 wrongSilence = CountNotSilent(buffer, 0, signalFrom) + CountNotSilent(buffer, signalTo, frames);
    const UInt32 wrongSignal = CountNotSignal(buffer, bus, firstFrame, signalFrom, signalTo);
    CHECK(wrongSignal == 0, "%s: bus %d read at %lld: %u of %u frames differ from what was written", what, bus,
          (long long)firstFrame, (unsigned)wrongSignal, (unsigned)(signalTo - signalFrom));
    CHECK(wrongSilence == 0, "%s: bus %d read at %lld: %u of %u frames are not silent", what, bus, (long long)firstFrame,
          (unsigned)wrongSilence, (unsigned)(frames - (signalTo - signalFrom)));
    free(buffer);
}

static void ExpectSignal(int bus, SInt64 firstFrame, UInt32 frames, const char* what)
{
    ExpectRead(bus, firstFrame, frames, 0, frames, what);
}

static void ExpectSilence(int bus, SInt64 firstFrame, UInt32 frames, const char* what)
{
    ExpectRead(bus, firstFrame, frames, 0, 0, what);
}

static UInt32 IsRunning(int bus, int role)
{
    UInt32 running = 0xDEADBEEF;
    GetFixed(gDevice[bus][role], kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, &running, sizeof(running));
    return running;
}

typedef struct {
    OSStatus status;
    Float64  sampleTime;
    UInt64   hostTime;
    UInt64   seed;
} ZeroTimeStamp;

static ZeroTimeStamp GetZero(int bus, int role)
{
    ZeroTimeStamp stamp = { 0, -1.0, 0, 0 };
    stamp.status = DRV->GetZeroTimeStamp(gDriver, gDevice[bus][role], role == kRoleMic ? kMicClient : kFeedClient,
                                         &stamp.sampleTime, &stamp.hostTime, &stamp.seed);
    return stamp;
}

static Float64 HostTicksPerFrame(void)
{
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    return 1.0e9 * (Float64)timebase.denom / (Float64)timebase.numer / 48000.0;
}

static void TestWillDoIO(void)
{
    static const UInt32 kOperations[] = {
        kAudioServerPlugInIOOperationThread, kAudioServerPlugInIOOperationCycle, kAudioServerPlugInIOOperationReadInput,
        kAudioServerPlugInIOOperationConvertInput, kAudioServerPlugInIOOperationProcessInput,
        kAudioServerPlugInIOOperationProcessOutput, kAudioServerPlugInIOOperationMixOutput,
        kAudioServerPlugInIOOperationProcessMix, kAudioServerPlugInIOOperationConvertMix,
        kAudioServerPlugInIOOperationWriteMix, 'zzzz', 0
    };
    char name[16];
    for (int bus = 0; bus < kBusCount; ++bus) {
        for (int role = 0; role < kRoleCount; ++role) {
            for (size_t i = 0; i < COUNT(kOperations); ++i) {
                Boolean willDo = 2;
                Boolean inPlace = 2;
                const UInt32 operation = kOperations[i];
                const Boolean expected = (role == kRoleMic) ? operation == kAudioServerPlugInIOOperationReadInput
                                                            : operation == kAudioServerPlugInIOOperationWriteMix;
                const OSStatus status = DRV->WillDoIOOperation(gDriver, gDevice[bus][role], kMicClient, operation, &willDo, &inPlace);
                CHECK(status == kAudioHardwareNoError && willDo == expected, "%s %s: WillDoIOOperation says %d (status %d), expected %d",
                      kExpectedUID[bus][role], FourCC(operation, name), (int)willDo, (int)status, (int)expected);
                CHECK(!expected || inPlace == true, "%s %s is not done in place", kExpectedUID[bus][role], FourCC(operation, name));
            }
            CHECK(DRV->WillDoIOOperation(gDriver, gDevice[bus][role], kMicClient, kAudioServerPlugInIOOperationReadInput, Null(), Null()) != kAudioHardwareNoError,
                  "WillDoIOOperation accepted NULL result pointers");
        }
    }
}

// Start and stop bookkeeping, and the per-bus clock.
static void TestStartStopAndClock(void)
{
    const Float64 ticksPerPeriod = HostTicksPerFrame() * kZeroTimeStampPeriod;
    AudioServerPlugInClientInfo feedClient = { kFeedClient, getpid(), true, CFSTR("app.crosspoint.loadtest") };
    AudioServerPlugInClientInfo micClient = { kMicClient, getpid(), true, CFSTR("app.crosspoint.loadtest") };

    for (int bus = 0; bus < kBusCount; ++bus) {
        CHECK(DRV->AddDeviceClient(gDriver, gDevice[bus][kRoleFeed], &feedClient) == kAudioHardwareNoError, "AddDeviceClient failed on the Feed of bus %d", bus);
        CHECK(DRV->AddDeviceClient(gDriver, gDevice[bus][kRoleMic], &micClient) == kAudioHardwareNoError, "AddDeviceClient failed on the Mic of bus %d", bus);
        CHECK(GetZero(bus, kRoleMic).status == kAudioHardwareNotRunningError, "bus %d has a clock before IO started", bus);
        CHECK(DRV->StopIO(gDriver, gDevice[bus][kRoleMic], kMicClient) == kAudioHardwareNotRunningError, "bus %d: StopIO without StartIO was accepted", bus);
        CHECK(DRV->PerformDeviceConfigurationChange(gDriver, gDevice[bus][kRoleMic], 0, NULL) == kAudioHardwareNoError, "PerformDeviceConfigurationChange failed");
        CHECK(DRV->AbortDeviceConfigurationChange(gDriver, gDevice[bus][kRoleMic], 0, NULL) == kAudioHardwareNoError, "AbortDeviceConfigurationChange failed");
    }

    // The Mic of bus 0 starts first: it alone is running, and bus 1 is untouched.
    const UInt64 beforeStart = mach_absolute_time();
    CHECK(DRV->StartIO(gDriver, gDevice[0][kRoleMic], kMicClient) == kAudioHardwareNoError, "StartIO failed on the Mic of bus 0");
    const UInt64 afterStart = mach_absolute_time();
    CHECK(IsRunning(0, kRoleMic) == 1 && IsRunning(0, kRoleFeed) == 0, "after starting the Mic of bus 0: running flags are %u/%u",
          (unsigned)IsRunning(0, kRoleMic), (unsigned)IsRunning(0, kRoleFeed));
    CHECK(IsRunning(1, kRoleMic) == 0 && IsRunning(1, kRoleFeed) == 0, "starting bus 0 made bus 1 run");
    CHECK(GetZero(1, kRoleMic).status == kAudioHardwareNotRunningError, "starting bus 0 started the clock of bus 1");

    const ZeroTimeStamp first = GetZero(0, kRoleMic);
    CHECK(first.status == kAudioHardwareNoError && first.sampleTime == 0.0, "the first zero time stamp is at sample %f (status %d)", first.sampleTime, (int)first.status);
    CHECK(first.hostTime >= beforeStart && first.hostTime <= afterStart, "the timeline is not anchored at StartIO");
    CHECK(GetZero(0, kRoleMic).status == kAudioHardwareNoError, "second zero time stamp failed");
    {
        Float64 sampleTime = 0;
        UInt64 hostTime = 0;
        UInt64 seed = 0;
        CHECK(DRV->GetZeroTimeStamp(gDriver, gDevice[0][kRoleMic], kMicClient, Null(), &hostTime, &seed) != kAudioHardwareNoError, "GetZeroTimeStamp accepted a NULL sample time pointer");
        CHECK(DRV->GetZeroTimeStamp(gDriver, gDevice[0][kRoleMic], kMicClient, &sampleTime, Null(), &seed) != kAudioHardwareNoError, "GetZeroTimeStamp accepted a NULL host time pointer");
        CHECK(DRV->GetZeroTimeStamp(gDriver, gDevice[0][kRoleMic], kMicClient, &sampleTime, &hostTime, Null()) != kAudioHardwareNoError, "GetZeroTimeStamp accepted a NULL seed pointer");
    }

    // The Feed joins later: same timeline, same seed, no new anchor.
    usleep(30 * 1000);
    CHECK(DRV->StartIO(gDriver, gDevice[0][kRoleFeed], kFeedClient) == kAudioHardwareNoError, "StartIO failed on the Feed of bus 0");
    CHECK(IsRunning(0, kRoleMic) == 1 && IsRunning(0, kRoleFeed) == 1, "both devices of bus 0 should be running");

    // Bus 1 the other way round: Feed first, then Mic.
    usleep(5 * 1000);
    CHECK(DRV->StartIO(gDriver, gDevice[1][kRoleFeed], kFeedClient) == kAudioHardwareNoError, "StartIO failed on the Feed of bus 1");
    CHECK(IsRunning(1, kRoleMic) == 0 && IsRunning(1, kRoleFeed) == 1, "after starting the Feed of bus 1: running flags are wrong");
    CHECK(DRV->StartIO(gDriver, gDevice[1][kRoleMic], kMicClient) == kAudioHardwareNoError, "StartIO failed on the Mic of bus 1");
    const ZeroTimeStamp otherBus = GetZero(1, kRoleMic);
    CHECK(otherBus.status == kAudioHardwareNoError && otherBus.hostTime > first.hostTime, "bus 1 does not have its own, later anchor");

    // Watch the clock for a little over three periods. Every stamp must sit on a period boundary
    // of the one timeline anchored at `first`, never run backwards, never be in the future and
    // never be more than one period old; Mic and Feed must agree.
    ZeroTimeStamp previous = first;
    int advances = 0;
    int polls = 0;
    const UInt64 deadline = mach_absolute_time() + (UInt64)(ticksPerPeriod * 3.3);
    while (mach_absolute_time() < deadline) {
        const UInt64 before = mach_absolute_time();
        const ZeroTimeStamp mic = GetZero(0, kRoleMic);
        const ZeroTimeStamp feed = GetZero(0, kRoleFeed);
        const ZeroTimeStamp micAgain = GetZero(0, kRoleMic);
        const UInt64 after = mach_absolute_time();
        ++polls;

        CHECK(mic.status == kAudioHardwareNoError && feed.status == kAudioHardwareNoError, "GetZeroTimeStamp failed while running");
        CHECK(mic.seed == first.seed && feed.seed == first.seed, "the clock seed changed while running");
        CHECK(mic.sampleTime >= previous.sampleTime && mic.hostTime >= previous.hostTime, "the Mic clock ran backwards: %f after %f", mic.sampleTime, previous.sampleTime);
        CHECK(feed.sampleTime >= mic.sampleTime && feed.sampleTime <= micAgain.sampleTime && feed.hostTime >= mic.hostTime && feed.hostTime <= micAgain.hostTime,
              "Mic and Feed of bus 0 disagree about the timeline: %f / %f / %f", mic.sampleTime, feed.sampleTime, micAgain.sampleTime);
        CHECK(fmod(mic.sampleTime, kZeroTimeStampPeriod) == 0.0, "zero time stamp at sample %f is not on a period boundary", mic.sampleTime);
        const Float64 expectedHost = (Float64)first.hostTime + mic.sampleTime / kZeroTimeStampPeriod * ticksPerPeriod;
        CHECK(fabs((Float64)mic.hostTime - expectedHost) <= 2.0, "host time of sample %f is off the timeline by %f ticks", mic.sampleTime, (Float64)mic.hostTime - expectedHost);
        CHECK(mic.hostTime <= after, "zero time stamp lies in the future");
        CHECK((Float64)before - (Float64)mic.hostTime < ticksPerPeriod + 2.0, "zero time stamp is more than one period old");
        if (mic.sampleTime > previous.sampleTime) {
            CHECK(mic.sampleTime - previous.sampleTime == kZeroTimeStampPeriod, "the clock jumped by %f frames", mic.sampleTime - previous.sampleTime);
            ++advances;
        }
        previous = mic;
        usleep(7 * 1000);
    }
    CHECK(advances >= 3, "the clock advanced only %d times in 3.3 periods", advances);
    printf("  clock: %d polls, %d period advances, last zero time stamp at sample %.0f\n", polls, advances, previous.sampleTime);
}

// Loopback, bus isolation, gaps, silence after the Feed stops, restarts.
static void TestLoopback(void)
{
    SInt64 t = 0;

    // Before anything was written, the Mic delivers silence.
    for (int bus = 0; bus < kBusCount; ++bus) {
        ExpectSilence(bus, 0, kCycleFrames, "before the first write");
    }

    // 500 cycles (5 seconds of audio, several laps of any sensible ring): what goes into the Feed
    // of a bus comes out of the Mic of the same bus, at the same sample times.
    for (int cycle = 0; cycle < 500; ++cycle, t += kCycleFrames) {
        FeedWrite(0, t, kCycleFrames);
        FeedWrite(1, t, kCycleFrames);
        ExpectSignal(0, t, kCycleFrames, "loopback");
        ExpectSignal(1, t, kCycleFrames, "loopback");
        if (cycle >= 4) {
            // A reader that runs a few buffers behind the writer, as real clients do.
            ExpectSignal(0, t - 4 * kCycleFrames, kCycleFrames, "lagging loopback");
            ExpectSignal(1, t - 3 * kCycleFrames - 7, kCycleFrames, "lagging, unaligned loopback");
        }
    }

    // Reads that straddle the end of what was written get signal, then silence.
    ExpectRead(0, t - 100, kCycleFrames, 0, 100, "read across the write position");
    ExpectSilence(0, t, kCycleFrames, "read ahead of the writer");
    ExpectSilence(0, t + 100000, kCycleFrames, "read far ahead of the writer");

    // One second back is still there (the ring holds at least a second).
    ExpectSignal(0, t - kOneSecond, kCycleFrames, "read one second back");

    // A read that begins before the origin of the timeline. Frame 0 left the ring long ago.
    ExpectSilence(0, -200, kCycleFrames, "read across the timeline origin");

    // Timestamps no host should ever send must not crash anything. Reads at them are silent;
    // writes at them are dropped, except for the part of a write that reaches into the timeline.
    {
        static const Float64 kWeirdTimes[] = { -480.0, -1.0e12, 1.0e18, -1.0e18, 1.0e300, (Float64)INFINITY, (Float64)-INFINITY, (Float64)NAN, -1.0 };
        for (size_t i = 0; i < COUNT(kWeirdTimes); ++i) {
            Float32* buffer = MicRead(0, kWeirdTimes[i], kCycleFrames);
            CHECK(CountNotSilent(buffer, 0, kCycleFrames) == 0, "read at sample time %g is not silent", kWeirdTimes[i]);
            free(buffer);

            if (kWeirdTimes[i] == -1.0) {
                // Still untouched by all the bogus writes before this one.
                ExpectSignal(0, t - kCycleFrames, kCycleFrames, "read after dropped writes");
            }
            Float32 junk[16 * kChannels];
            FillJunk(junk, 16);
            CHECK(RunOperation(gDevice[0][kRoleFeed], gStream[0][kRoleFeed], kFeedClient, kAudioServerPlugInIOOperationWriteMix, kWeirdTimes[i], junk, 16) == kAudioHardwareNoError,
                  "write at sample time %g failed", kWeirdTimes[i]);
        }
        // The last write covered sample times -1 to 14: frame -1 is dropped, frames 0 to 14 are a
        // legitimate (if odd) write that replaces everything written before.
        Float32* buffer = MicRead(0, -200.0, kCycleFrames);
        UInt32 wrong = CountNotSilent(buffer, 0, 200) + CountNotSilent(buffer, 215, kCycleFrames);
        for (UInt32 i = 200 * kChannels; i < 215 * kChannels; ++i) {
            wrong += (buffer[i] == 12345.0f) ? 0 : 1;
        }
        CHECK(wrong == 0, "a write across the timeline origin was not clipped to frames 0..14 (%u wrong values)", (unsigned)wrong);
        free(buffer);
        ExpectSilence(0, t - kCycleFrames, kCycleFrames, "the old run after a write elsewhere");
        ExpectSilence(0, t, kCycleFrames, "read after bogus writes");
    }

    // Isolation: only bus 1 is fed for a while. Bus 0 must stay silent although its ring is full
    // of old audio at exactly these positions.
    for (int cycle = 0; cycle < 300; ++cycle, t += kCycleFrames) {
        FeedWrite(1, t, kCycleFrames);
        ExpectSilence(0, t, kCycleFrames, "bus 0 while only bus 1 is fed");
        ExpectSignal(1, t, kCycleFrames, "bus 1 while only bus 1 is fed");
    }
    // And the other way round.
    for (int cycle = 0; cycle < 300; ++cycle, t += kCycleFrames) {
        FeedWrite(0, t, kCycleFrames);
        ExpectSignal(0, t, kCycleFrames, "bus 0 while only bus 0 is fed");
        ExpectSilence(1, t, kCycleFrames, "bus 1 while only bus 0 is fed");
    }

    // A Feed that skips a cycle leaves a hole of silence, not old audio.
    FeedWrite(0, t, kCycleFrames);
    FeedWrite(0, t + 2 * kCycleFrames, kCycleFrames);
    ExpectSilence(0, t + kCycleFrames, kCycleFrames, "the cycle the Feed skipped");
    ExpectSignal(0, t + 2 * kCycleFrames, kCycleFrames, "the cycle after the skipped one");
    ExpectRead(0, t + kCycleFrames + 240, kCycleFrames, 240, kCycleFrames, "read across the end of the hole");
    t += 3 * kCycleFrames;

    // Buffers far larger than any ring: nothing wrong may come back, and the newest second must.
    {
        const UInt32 hugeFrames = 5 * kOneSecond;
        FeedWrite(0, t, hugeFrames);
        Float32* buffer = MicRead(0, (Float64)t, hugeFrames);
        UInt32 wrong = 0;
        for (UInt32 i = 0; i < hugeFrames; ++i) {
            if (CountNotSignal(buffer, 0, t, i, i + 1) != 0 && CountNotSilent(buffer, i, i + 1) != 0) {
                ++wrong;
            }
        }
        CHECK(wrong == 0, "huge read: %u frames are neither the signal nor silence", (unsigned)wrong);
        CHECK(CountNotSignal(buffer, 0, t, hugeFrames - kOneSecond, hugeFrames) == 0, "huge read: the newest second is not intact");
        free(buffer);
        t += hugeFrames;
    }
    FeedWrite(0, t, 0);
    free(MicRead(0, (Float64)t, 0));

    // Wrong stream, wrong buffer, foreign operations.
    {
        Float32 buffer[kCycleFrames * kChannels];
        const AudioServerPlugInIOCycleInfo cycle = MakeCycle(++gCycleCounter, kCycleFrames, (Float64)t, (Float64)t);
        FillJunk(buffer, kCycleFrames);
        CHECK(DRV->DoIOOperation(gDriver, gDevice[0][kRoleMic], gStream[0][kRoleFeed], kMicClient, kAudioServerPlugInIOOperationReadInput, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareBadStreamError,
              "DoIOOperation accepted the stream of another device");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[0][kRoleMic], gStream[1][kRoleMic], kMicClient, kAudioServerPlugInIOOperationReadInput, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareBadStreamError,
              "DoIOOperation accepted the stream of another bus");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[0][kRoleMic], gDevice[0][kRoleMic], kMicClient, kAudioServerPlugInIOOperationReadInput, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareBadStreamError,
              "DoIOOperation accepted a device as stream");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[0][kRoleMic], gStream[0][kRoleMic], kMicClient, kAudioServerPlugInIOOperationReadInput, kCycleFrames, &cycle, NULL, NULL) != kAudioHardwareNoError,
              "DoIOOperation accepted a NULL buffer");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[0][kRoleMic], gStream[0][kRoleMic], kMicClient, kAudioServerPlugInIOOperationReadInput, kCycleFrames, Null(), buffer, NULL) != kAudioHardwareNoError,
              "DoIOOperation accepted NULL cycle info");
        // Operations the devices declined leave the buffer alone.
        CHECK(DRV->DoIOOperation(gDriver, gDevice[0][kRoleMic], gStream[0][kRoleMic], kMicClient, kAudioServerPlugInIOOperationWriteMix, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareNoError,
              "WriteMix on the Mic failed");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[0][kRoleFeed], gStream[0][kRoleFeed], kFeedClient, kAudioServerPlugInIOOperationReadInput, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareNoError,
              "ReadInput on the Feed failed");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[0][kRoleFeed], gStream[0][kRoleFeed], kFeedClient, kAudioServerPlugInIOOperationProcessOutput, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareNoError,
              "ProcessOutput on the Feed failed");
        Boolean untouched = true;
        for (UInt32 i = 0; i < kCycleFrames * kChannels; ++i) {
            untouched = untouched && buffer[i] == 12345.0f;
        }
        CHECK(untouched, "a declined IO operation modified the buffer");
        ExpectSilence(0, t, kCycleFrames, "after a WriteMix on the Mic");
        CHECK(DRV->BeginIOOperation(gDriver, gDevice[0][kRoleMic], kMicClient, kAudioServerPlugInIOOperationThread, 0, &cycle) == kAudioHardwareNoError, "BeginIOOperation(thread) failed");
        CHECK(DRV->EndIOOperation(gDriver, gDevice[0][kRoleMic], kMicClient, kAudioServerPlugInIOOperationCycle, 0, &cycle) == kAudioHardwareNoError, "EndIOOperation(cycle) failed");
    }

    // Both buses get audio again, then the Feed of bus 0 stops while its Mic keeps recording:
    // from the end of the written audio on, the Mic must read silence for as long as it runs -
    // here for 6 seconds, which wraps any ring several times.
    for (int cycle = 0; cycle < 300; ++cycle, t += kCycleFrames) {
        FeedWrite(0, t, kCycleFrames);
        FeedWrite(1, t, kCycleFrames);
    }
    ExpectSignal(0, t - kCycleFrames, kCycleFrames, "just before the Feed stops");
    const ZeroTimeStamp beforeStop = GetZero(0, kRoleMic);
    CHECK(DRV->StopIO(gDriver, gDevice[0][kRoleFeed], kFeedClient) == kAudioHardwareNoError, "StopIO failed on the Feed of bus 0");
    CHECK(IsRunning(0, kRoleFeed) == 0 && IsRunning(0, kRoleMic) == 1, "after stopping the Feed of bus 0: running flags are wrong");
    CHECK(DRV->StopIO(gDriver, gDevice[0][kRoleFeed], kFeedClient) == kAudioHardwareNotRunningError, "a second StopIO on the Feed was accepted");
    CHECK(IsRunning(0, kRoleMic) == 1 && GetZero(0, kRoleMic).status == kAudioHardwareNoError, "an unbalanced StopIO on the Feed stopped the Mic");
    for (int cycle = 0; cycle < 600; ++cycle, t += kCycleFrames) {
        FeedWrite(1, t, kCycleFrames);
        ExpectSilence(0, t, kCycleFrames, "bus 0 after its Feed stopped");
        ExpectSignal(1, t, kCycleFrames, "bus 1 after the Feed of bus 0 stopped");
    }

    // The Feed comes back: same timeline (the Mic kept the bus clock alive), audio flows again.
    CHECK(DRV->StartIO(gDriver, gDevice[0][kRoleFeed], kFeedClient) == kAudioHardwareNoError, "restarting the Feed of bus 0 failed");
    const ZeroTimeStamp afterRestart = GetZero(0, kRoleFeed);
    CHECK(afterRestart.status == kAudioHardwareNoError && afterRestart.seed == beforeStop.seed && afterRestart.sampleTime >= beforeStop.sampleTime,
          "restarting the Feed disturbed the running bus clock");
    ExpectSilence(0, t, kCycleFrames, "after the Feed restarted, before it wrote");
    for (int cycle = 0; cycle < 50; ++cycle, t += kCycleFrames) {
        FeedWrite(0, t, kCycleFrames);
        ExpectSignal(0, t, kCycleFrames, "bus 0 after its Feed restarted");
    }

    // The whole bus stops and starts again: a new timeline (new seed, sample time back to zero)
    // on which nothing of the previous session may be audible, although the ring still holds it.
    CHECK(DRV->StopIO(gDriver, gDevice[0][kRoleFeed], kFeedClient) == kAudioHardwareNoError, "StopIO failed on the Feed of bus 0");
    CHECK(DRV->StopIO(gDriver, gDevice[0][kRoleMic], kMicClient) == kAudioHardwareNoError, "StopIO failed on the Mic of bus 0");
    CHECK(IsRunning(0, kRoleFeed) == 0 && IsRunning(0, kRoleMic) == 0, "bus 0 still running after both devices stopped");
    CHECK(GetZero(0, kRoleMic).status == kAudioHardwareNotRunningError && GetZero(0, kRoleFeed).status == kAudioHardwareNotRunningError, "bus 0 still has a clock after both devices stopped");
    CHECK(GetZero(1, kRoleMic).status == kAudioHardwareNoError && IsRunning(1, kRoleMic) == 1, "stopping bus 0 stopped bus 1");

    CHECK(DRV->StartIO(gDriver, gDevice[0][kRoleMic], kMicClient) == kAudioHardwareNoError, "restarting the Mic of bus 0 failed");
    const ZeroTimeStamp newTimeline = GetZero(0, kRoleMic);
    CHECK(newTimeline.status == kAudioHardwareNoError && newTimeline.seed != beforeStop.seed && newTimeline.sampleTime == 0.0 && newTimeline.hostTime > beforeStop.hostTime,
          "restarting bus 0 did not begin a new timeline (seed %llu -> %llu, sample %f)", (unsigned long long)beforeStop.seed, (unsigned long long)newTimeline.seed, newTimeline.sampleTime);
    for (SInt64 old = 0; old < 3 * kOneSecond; old += kCycleFrames) {
        ExpectSilence(0, old, kCycleFrames, "new timeline, before the Feed wrote");
    }
    ExpectSilence(0, t - kCycleFrames, kCycleFrames, "new timeline, at the last position of the old one");
    CHECK(DRV->StartIO(gDriver, gDevice[0][kRoleFeed], kFeedClient) == kAudioHardwareNoError, "restarting the Feed of bus 0 failed");
    for (SInt64 fresh = 0; fresh < kOneSecond; fresh += kCycleFrames) {
        FeedWrite(0, fresh, kCycleFrames);
        ExpectSignal(0, fresh, kCycleFrames, "new timeline loopback");
    }

    // Several clients on one device: the device runs until the last one stops.
    CHECK(DRV->StartIO(gDriver, gDevice[0][kRoleMic], 33) == kAudioHardwareNoError, "second client StartIO failed");
    CHECK(DRV->StopIO(gDriver, gDevice[0][kRoleMic], kMicClient) == kAudioHardwareNoError, "first client StopIO failed");
    CHECK(IsRunning(0, kRoleMic) == 1, "the Mic stopped while a second client is still running");
    CHECK(DRV->StartIO(gDriver, gDevice[0][kRoleMic], kMicClient) == kAudioHardwareNoError, "first client restart failed");
    CHECK(DRV->StopIO(gDriver, gDevice[0][kRoleMic], 33) == kAudioHardwareNoError, "second client StopIO failed");
    CHECK(IsRunning(0, kRoleMic) == 1, "the Mic is not running after the client shuffle");
}

//==================================================================================================
// Concurrency: one writer (the Feed's IO thread), two readers (Mic clients) and a thread that
// starts/stops IO and reads properties, all on bus 1. Every frame a reader gets must be either the
// exact signal for its sample time or silence - never torn, stale or foreign audio.
//==================================================================================================

enum { kStressCycles = 40000, kStressFrames = 256 };

typedef struct {
    _Atomic SInt64  written;        // sample time up to which the writer has written
    _Atomic int     done;
    SInt64          base;
} StressShared;

typedef struct {
    StressShared*   shared;
    unsigned        seed;
    SInt64          maxLag;         // readers pick lags in [maxLag - spread, maxLag]
    SInt64          spread;
    long            badFrames;
    long            signalFrames;
    long            silentFrames;
    long            errors;
    long            jumps;          // writer: number of discontinuities it produced
} StressThread;

static void* StressWriter(void* context)
{
    StressThread* self = context;
    const int bus = 1;
    Float32 buffer[kStressFrames * kChannels];
    UInt64 counter = 1000000;
    SInt64 t = self->shared->base;
    for (int cycle = 0; cycle < kStressCycles; ++cycle) {
        // Mostly a steady stream, as from a healthy Feed. Now and then the stream jumps: forward
        // (a skipped cycle, a long stall) or backward (which no host should do, by a little, by
        // about one ring, by a lot). None of it may ever make a reader see wrong audio.
        if (rand_r(&self->seed) % 97 == 0) {
            switch (rand_r(&self->seed) % 6) {
            case 0: t += 1 + (SInt64)(rand_r(&self->seed) % 2000); break;
            case 1: t += 60000 + (SInt64)(rand_r(&self->seed) % 140000); break;
            case 2: t -= 1 + (SInt64)(rand_r(&self->seed) % 2000); break;
            case 3: t -= 65536 - 600 + (SInt64)(rand_r(&self->seed) % 1200); break;
            case 4: t -= 2 * 65536 - 600 + (SInt64)(rand_r(&self->seed) % 1200); break;
            default: t -= (SInt64)(rand_r(&self->seed) % 300000); break;
            }
            if (t < self->shared->base) {
                t = self->shared->base;
            }
            ++self->jumps;
        }
        FillSignal(buffer, bus, t, kStressFrames);
        const AudioServerPlugInIOCycleInfo info = MakeCycle(++counter, kStressFrames, (Float64)t, (Float64)t);
        if (DRV->DoIOOperation(gDriver, gDevice[bus][kRoleFeed], gStream[bus][kRoleFeed], kFeedClient,
                               kAudioServerPlugInIOOperationWriteMix, kStressFrames, &info, buffer, NULL) != kAudioHardwareNoError) {
            ++self->errors;
        }
        t += kStressFrames;
        atomic_store(&self->shared->written, t);
    }
    atomic_store(&self->shared->done, 1);
    return NULL;
}

static void* StressReader(void* context)
{
    StressThread* self = context;
    const int bus = 1;
    Float32 buffer[kStressFrames * kChannels];
    UInt64 counter = 2000000;
    while (!atomic_load(&self->shared->done)) {
        const SInt64 lag = self->maxLag - (SInt64)(rand_r(&self->seed) % (unsigned)self->spread);
        const SInt64 t = atomic_load(&self->shared->written) - lag;
        const AudioServerPlugInIOCycleInfo info = MakeCycle(++counter, kStressFrames, (Float64)t, (Float64)t);
        FillJunk(buffer, kStressFrames);
        if (DRV->DoIOOperation(gDriver, gDevice[bus][kRoleMic], gStream[bus][kRoleMic], kMicClient,
                               kAudioServerPlugInIOOperationReadInput, kStressFrames, &info, buffer, NULL) != kAudioHardwareNoError) {
            ++self->errors;
        }
        for (UInt32 i = 0; i < kStressFrames; ++i) {
            if (CountNotSignal(buffer, bus, t, i, i + 1) == 0) {
                ++self->signalFrames;
            } else if (CountNotSilent(buffer, i, i + 1) == 0) {
                ++self->silentFrames;
            } else {
                ++self->badFrames;
            }
        }
    }
    return NULL;
}

static void* StressControl(void* context)
{
    StressThread* self = context;
    const int bus = 1;
    const AudioObjectPropertyAddress nameAddress = Address(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal);
    const AudioObjectPropertyAddress runningAddress = Address(kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal);
    while (!atomic_load(&self->shared->done)) {
        CFStringRef name = NULL;
        UInt32 running = 0;
        UInt32 used = 0;
        Float64 sampleTime = 0;
        UInt64 hostTime = 0;
        UInt64 seed = 0;
        if (DRV->StartIO(gDriver, gDevice[bus][kRoleMic], 44) != kAudioHardwareNoError) {
            ++self->errors;
        }
        if (DRV->GetPropertyData(gDriver, gDevice[bus][kRoleMic], 0, &runningAddress, 0, NULL, sizeof(running), &used, &running) != kAudioHardwareNoError || running != 1) {
            ++self->errors;
        }
        if (DRV->GetPropertyData(gDriver, gDevice[bus][kRoleMic], 0, &nameAddress, 0, NULL, sizeof(name), &used, &name) != kAudioHardwareNoError || name == NULL) {
            ++self->errors;
        } else {
            CFRelease(name);
        }
        if (DRV->GetZeroTimeStamp(gDriver, gDevice[bus][kRoleFeed], 44, &sampleTime, &hostTime, &seed) != kAudioHardwareNoError) {
            ++self->errors;
        }
        if (DRV->StopIO(gDriver, gDevice[bus][kRoleMic], 44) != kAudioHardwareNoError) {
            ++self->errors;
        }
    }
    return NULL;
}

static void TestConcurrency(void)
{
    // Start well past everything the earlier tests wrote on bus 1.
    StressShared shared = { .base = 100 * (SInt64)kOneSecond };
    atomic_store(&shared.written, shared.base);
    StressThread writer = { .shared = &shared, .seed = 3 };
    // One reader close behind the writer, one right where audio expires from the ring (65536
    // frames back), where the writer overwrites what the reader is reading.
    StressThread nearReader = { .shared = &shared, .seed = 1, .maxLag = 4096, .spread = 4096 + 512 };
    StressThread farReader = { .shared = &shared, .seed = 2, .maxLag = 65536 + 1024, .spread = 2048 };
    StressThread control = { .shared = &shared };
    pthread_t threads[4];

    const UInt64 seedBefore = GetZero(1, kRoleMic).seed;
    CHECK(pthread_create(&threads[0], NULL, StressReader, &nearReader) == 0, "pthread_create failed");
    CHECK(pthread_create(&threads[1], NULL, StressReader, &farReader) == 0, "pthread_create failed");
    CHECK(pthread_create(&threads[2], NULL, StressControl, &control) == 0, "pthread_create failed");
    CHECK(pthread_create(&threads[3], NULL, StressWriter, &writer) == 0, "pthread_create failed");
    for (int i = 0; i < 4; ++i) {
        pthread_join(threads[i], NULL);
    }

    CHECK(writer.errors == 0 && nearReader.errors == 0 && farReader.errors == 0 && control.errors == 0, "driver calls failed under concurrency: %ld/%ld/%ld/%ld",
          writer.errors, nearReader.errors, farReader.errors, control.errors);
    CHECK(nearReader.badFrames == 0, "near reader got %ld frames that are neither signal nor silence", nearReader.badFrames);
    CHECK(farReader.badFrames == 0, "far reader got %ld frames that are neither signal nor silence", farReader.badFrames);
    CHECK(nearReader.signalFrames > 0, "near reader never saw the signal");
    CHECK(IsRunning(1, kRoleMic) == 1 && IsRunning(1, kRoleFeed) == 1, "bus 1 is not running after the stress test");
    CHECK(GetZero(1, kRoleMic).seed == seedBefore, "the clock of bus 1 was restarted by the stress test");
    CHECK(writer.jumps > 100, "the writer produced only %ld discontinuities", writer.jumps);
    printf("  concurrency: %d writes with %ld jumps; near reader %ld signal / %ld silent / %ld bad frames, far reader %ld signal / %ld silent / %ld bad frames\n",
           kStressCycles, writer.jumps, nearReader.signalFrames, nearReader.silentFrames, nearReader.badFrames,
           farReader.signalFrames, farReader.silentFrames, farReader.badFrames);
}

//==================================================================================================
// Run boundaries under concurrency. The writer alternates between two positions exactly one ring
// length (65536 frames) apart, so every write begins a new run and overwrites precisely the ring
// slots that hold the other position's audio, half of the time moving backwards. Readers hammer
// both positions. This is the worst case for a reader that is in the middle of copying when the
// run changes under it; it must still only ever see the signal for its sample time, or silence.
//==================================================================================================

enum { kPingPongCycles = 400000, kPingPongDistance = 65536 };

static void* PingPongWriter(void* context)
{
    StressThread* self = context;
    const int bus = 0;
    Float32 buffer[kStressFrames * kChannels];
    for (int cycle = 0; cycle < kPingPongCycles; ++cycle) {
        // Generating the buffer afresh for every write is what gives readers time to find the
        // previous write in place, like a Feed that works between its IO cycles.
        const SInt64 t = self->shared->base + (SInt64)(cycle & 1) * kPingPongDistance;
        FillSignal(buffer, bus, t, kStressFrames);
        const AudioServerPlugInIOCycleInfo info = MakeCycle((UInt64)cycle + 1, kStressFrames, (Float64)t, (Float64)t);
        if (DRV->DoIOOperation(gDriver, gDevice[bus][kRoleFeed], gStream[bus][kRoleFeed], kFeedClient,
                               kAudioServerPlugInIOOperationWriteMix, kStressFrames, &info, buffer, NULL) != kAudioHardwareNoError) {
            ++self->errors;
        }
    }
    atomic_store(&self->shared->done, 1);
    return NULL;
}

static void* PingPongReader(void* context)
{
    StressThread* self = context;
    const int bus = 0;
    Float32 buffer[kStressFrames * kChannels];
    Float32 expected[2][kStressFrames * kChannels];
    AudioServerPlugInIOCycleInfo cycles[2];
    for (int side = 0; side < 2; ++side) {
        const SInt64 t = self->shared->base + (SInt64)side * kPingPongDistance;
        FillSignal(expected[side], bus, t, kStressFrames);
        cycles[side] = MakeCycle((UInt64)side + 1, kStressFrames, (Float64)t, (Float64)t);
    }
    while (!atomic_load(&self->shared->done)) {
        const int side = (int)(rand_r(&self->seed) & 1);
        if (DRV->DoIOOperation(gDriver, gDevice[bus][kRoleMic], gStream[bus][kRoleMic], kMicClient,
                               kAudioServerPlugInIOOperationReadInput, kStressFrames, &cycles[side], buffer, NULL) != kAudioHardwareNoError) {
            ++self->errors;
        }
        // The check is kept short so that the reader spends most of its time inside the driver.
        for (UInt32 i = 0; i < kStressFrames; ++i) {
            const Float32 left = buffer[i * kChannels];
            const Float32 right = buffer[i * kChannels + 1];
            if (left == expected[side][i * kChannels] && right == expected[side][i * kChannels + 1]) {
                ++self->signalFrames;
            } else if (left == 0.0f && right == 0.0f) {
                ++self->silentFrames;
            } else {
                ++self->badFrames;
            }
        }
    }
    return NULL;
}

static void TestRunBoundaries(void)
{
    // Far beyond anything written on bus 0 so far.
    StressShared shared = { .base = 200 * (SInt64)kOneSecond };
    StressThread writer = { .shared = &shared };
    StressThread readers[2] = { { .shared = &shared, .seed = 5 }, { .shared = &shared, .seed = 6 } };
    pthread_t threads[3];

    CHECK(pthread_create(&threads[0], NULL, PingPongReader, &readers[0]) == 0, "pthread_create failed");
    CHECK(pthread_create(&threads[1], NULL, PingPongReader, &readers[1]) == 0, "pthread_create failed");
    CHECK(pthread_create(&threads[2], NULL, PingPongWriter, &writer) == 0, "pthread_create failed");
    for (int i = 0; i < 3; ++i) {
        pthread_join(threads[i], NULL);
    }

    const long bad = readers[0].badFrames + readers[1].badFrames;
    const long signal = readers[0].signalFrames + readers[1].signalFrames;
    const long silent = readers[0].silentFrames + readers[1].silentFrames;
    CHECK(writer.errors == 0 && readers[0].errors == 0 && readers[1].errors == 0, "driver calls failed while runs alternated");
    CHECK(bad == 0, "readers got %ld frames that are neither signal nor silence while runs alternated", bad);
    CHECK(signal > 0 && silent > 0, "readers saw %ld signal and %ld silent frames; expected both", signal, silent);
    printf("  run boundaries: %d alternating writes; readers saw %ld signal / %ld silent / %ld bad frames\n", kPingPongCycles,
           signal, silent, bad);

    // The last write was at the upper position: that, and only that, is what is readable now.
    ExpectSilence(0, shared.base, kStressFrames, "lower position after the last alternating write");
    ExpectSignal(0, shared.base + kPingPongDistance, kStressFrames, "upper position after the last alternating write");
}

static void StopEverything(void)
{
    AudioServerPlugInClientInfo feedClient = { kFeedClient, getpid(), true, NULL };
    AudioServerPlugInClientInfo micClient = { kMicClient, getpid(), true, NULL };
    for (int bus = 0; bus < kBusCount; ++bus) {
        CHECK(DRV->StopIO(gDriver, gDevice[bus][kRoleFeed], kFeedClient) == kAudioHardwareNoError, "final StopIO failed on the Feed of bus %d", bus);
        CHECK(DRV->StopIO(gDriver, gDevice[bus][kRoleMic], kMicClient) == kAudioHardwareNoError, "final StopIO failed on the Mic of bus %d", bus);
        CHECK(IsRunning(bus, kRoleFeed) == 0 && IsRunning(bus, kRoleMic) == 0, "bus %d is still running at the end", bus);
        CHECK(DRV->StopIO(gDriver, gDevice[bus][kRoleMic], kMicClient) == kAudioHardwareNotRunningError, "bus %d accepted one StopIO too many", bus);
        CHECK(DRV->RemoveDeviceClient(gDriver, gDevice[bus][kRoleFeed], &feedClient) == kAudioHardwareNoError, "RemoveDeviceClient failed on the Feed of bus %d", bus);
        CHECK(DRV->RemoveDeviceClient(gDriver, gDevice[bus][kRoleMic], &micClient) == kAudioHardwareNoError, "RemoveDeviceClient failed on the Mic of bus %d", bus);
    }
}

//==================================================================================================

int main(int argc, char** argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: %s <path to CrosspointDriver.driver>\n", argv[0]);
        return 2;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);

    printf("[load] %s\n", argv[1]);
    if (!LoadDriver(argv[1])) {
        printf("FAIL: could not load the driver (%d checks, %d failed)\n", gChecks, gFailures);
        return 1;
    }

    printf("[discover]\n");
    if (!DiscoverObjects()) {
        printf("FAIL: the driver does not publish the expected objects (%d checks, %d failed)\n", gChecks, gFailures);
        return 1;
    }
    for (int bus = 0; bus < kBusCount; ++bus) {
        for (int role = 0; role < kRoleCount; ++role) {
            printf("  %-16s device %u, stream %u\n", kExpectedUID[bus][role], (unsigned)gDevice[bus][role], (unsigned)gStream[bus][role]);
        }
    }

    printf("[initialize]\n");
    CHECK(DRV->StartIO(gDriver, gDevice[0][kRoleMic], kMicClient) == kAudioHardwareNotReadyError, "StartIO before Initialize was accepted");
    CHECK(DRV->Initialize(gDriver, Null()) != kAudioHardwareNoError, "Initialize accepted a NULL host");
    CHECK(DRV->Initialize(gDriver, &gHost) == kAudioHardwareNoError, "Initialize failed");

    printf("[properties]\n");
    WalkObject(kAudioObjectPlugInObject, kKindPlugIn, kRoleMic, "plug-in");
    for (int bus = 0; bus < kBusCount; ++bus) {
        for (int role = 0; role < kRoleCount; ++role) {
            char label[64];
            snprintf(label, sizeof(label), "%s device, bus %d", kRoleName[role], bus);
            WalkObject(gDevice[bus][role], kKindDevice, role, label);
            snprintf(label, sizeof(label), "%s stream, bus %d", kRoleName[role], bus);
            WalkObject(gStream[bus][role], kKindStream, role, label);
        }
    }
    TestBadObjects();

    printf("[layout]\n");
    TestLayout();

    printf("[io: start/stop and clock]\n");
    TestWillDoIO();
    TestStartStopAndClock();

    printf("[io: loopback]\n");
    TestLoopback();

    printf("[io: concurrency]\n");
    TestConcurrency();
    TestRunBoundaries();

    printf("[shutdown]\n");
    StopEverything();
    CHECK(atomic_load(&gHostCalls) == 0, "the driver called the host %d times; it has nothing to tell it", atomic_load(&gHostCalls));
    CHECK(DRV->Release(gDriver) == 0, "the driver still has references after the last Release");
    CHECK(DRV->Release(gDriver) == 0, "Release below zero misbehaved");

    printf("%s: %d checks, %d failed\n", gFailures == 0 ? "PASS" : "FAIL", gChecks, gFailures);
    return gFailures == 0 ? 0 : 1;
}
