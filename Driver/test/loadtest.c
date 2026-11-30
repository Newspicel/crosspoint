// loadtest.c
//
// Load test for the Crosspoint audio driver. It does not need the driver to be installed: it loads
// the built bundle through CFPlugIn exactly like the audio server does, hands it a stub host and
// then exercises the whole driver interface: every property of every object (including hostile
// arguments), the published device layout, the slot map, and simulated IO with several recording
// clients that each have to hear their own slot.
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
    kRoleCount           = 2,
    kRoleMic             = 0,
    kRoleFeed            = 1,
    kDeviceCount         = kRoleCount,
    kSlotCount           = 8,
    kMicChannels         = 2,
    kFeedChannels        = kSlotCount * kMicChannels,
    kMaxClients          = 64,      // Mic clients the driver tells apart
    kMaxMapPairs         = 64,      // pairs the slot map holds
    kZeroTimeStampPeriod = 16384,
    kOneSecond           = 48000,
    kSlotMapSelector     = 'cpsl'
};

static const char* const kExpectedName[kRoleCount] = { "Crosspoint Mic", "Crosspoint Mic Feed" };
static const char* const kExpectedUID[kRoleCount] = { "CrosspointMic:0", "CrosspointFeed:0" };
static const char* const kExpectedModelUID[kRoleCount] = { "CrosspointMic", "CrosspointFeed" };
static const UInt32 kExpectedChannels[kRoleCount] = { kMicChannels, kFeedChannels };

#define kFactoryFunctionName "CrosspointDriver_Create"
#define kExpectedBundleID    "app.crosspoint.driver"
#define kExpectedManufacturer "Crosspoint"

#define COUNT(array) (sizeof(array) / sizeof((array)[0]))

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

// The objects found by walking the driver.
static AudioObjectID gDevice[kRoleCount];
static AudioObjectID gStream[kRoleCount];

//==================================================================================================
// Stub host
//
// The only thing the driver has to tell the host is that the slot map changed. Every notification
// is checked here; anything else the driver might call is counted as unexpected.
//==================================================================================================

static _Atomic int gNotifications = 0;          // well-formed slot map notifications
static _Atomic int gBadNotifications = 0;       // PropertiesChanged calls for anything else
static _Atomic int gOtherHostCalls = 0;         // storage and configuration change calls
static _Atomic int gExpectedNotifications = 0;  // slot map changes the test has made

static OSStatus Host_PropertiesChanged(AudioServerPlugInHostRef host, AudioObjectID objectID, UInt32 count,
                                       const AudioObjectPropertyAddress* addresses);
static OSStatus Host_CopyFromStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef* outData)
{
    (void)host; (void)key;
    atomic_fetch_add(&gOtherHostCalls, 1);
    if (outData != NULL) {
        *outData = NULL;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Host_WriteToStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef data)
{
    (void)host; (void)key; (void)data;
    atomic_fetch_add(&gOtherHostCalls, 1);
    return kAudioHardwareNoError;
}

static OSStatus Host_DeleteFromStorage(AudioServerPlugInHostRef host, CFStringRef key)
{
    (void)host; (void)key;
    atomic_fetch_add(&gOtherHostCalls, 1);
    return kAudioHardwareNoError;
}

static OSStatus Host_RequestDeviceConfigurationChange(AudioServerPlugInHostRef host, AudioObjectID deviceID,
                                                      UInt64 action, void* info)
{
    (void)host; (void)deviceID; (void)action; (void)info;
    atomic_fetch_add(&gOtherHostCalls, 1);
    return kAudioHardwareNoError;
}

static const AudioServerPlugInHostInterface gHost = {
    .PropertiesChanged = Host_PropertiesChanged,
    .CopyFromStorage = Host_CopyFromStorage,
    .WriteToStorage = Host_WriteToStorage,
    .DeleteFromStorage = Host_DeleteFromStorage,
    .RequestDeviceConfigurationChange = Host_RequestDeviceConfigurationChange
};

static OSStatus Host_PropertiesChanged(AudioServerPlugInHostRef host, AudioObjectID objectID, UInt32 count,
                                       const AudioObjectPropertyAddress* addresses)
{
    const Boolean ok = host == &gHost && objectID == gDevice[kRoleFeed] && count == 1 && addresses != NULL
                    && addresses[0].mSelector == kSlotMapSelector
                    && addresses[0].mScope == kAudioObjectPropertyScopeGlobal
                    && addresses[0].mElement == kAudioObjectPropertyElementMain;
    atomic_fetch_add(ok ? &gNotifications : &gBadNotifications, 1);
    return kAudioHardwareNoError;
}

//==================================================================================================
// Property helpers
//==================================================================================================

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
typedef enum { kTypeData, kTypeString, kTypeDataObject, kTypeList } ValueType;
typedef enum {
    kScopesGlobal,      // global scope only (plug-in and stream objects)
    kScopesDevice,      // global, input and output scope
    kScopesStreamSide,  // only the scope of the side that has the stream
    kScopesFeedGlobal   // only on the Feed device, global scope only
} ScopeRule;

typedef struct {
    AudioObjectPropertySelector selector;
    ValueType                   type;
    UInt32                      size;       // value size, or item size for lists; 0 = depends on the device
    Boolean                     settable;
} ExpectedProperty;

static UInt32 LayoutSize(int role)
{
    return (UInt32)offsetof(AudioChannelLayout, mChannelDescriptions) + kExpectedChannels[role] * (UInt32)sizeof(AudioChannelDescription);
}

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
    { kAudioDevicePropertyPreferredChannelLayout, kTypeData, 0, false },
    { kAudioObjectPropertyCustomPropertyInfoList, kTypeList, sizeof(AudioServerPlugInCustomPropertyInfo), false },
    { kSlotMapSelector, kTypeDataObject, sizeof(CFPropertyListRef), true }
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

// Every selector the walk probes: everything the headers define for these classes, the driver's
// custom property, the properties the HAL itself implements on top of a driver, and garbage.
static const AudioObjectPropertySelector kProbedSelectors[] = {
    kAudioObjectPropertyBaseClass, kAudioObjectPropertyClass, kAudioObjectPropertyOwner, kAudioObjectPropertyName,
    kAudioObjectPropertyModelName, kAudioObjectPropertyManufacturer, kAudioObjectPropertyElementName,
    kAudioObjectPropertyElementCategoryName, kAudioObjectPropertyElementNumberName, kAudioObjectPropertyOwnedObjects,
    kAudioObjectPropertyIdentify, kAudioObjectPropertySerialNumber, kAudioObjectPropertyFirmwareVersion,
    kAudioObjectPropertyCustomPropertyInfoList, kSlotMapSelector,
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
    'fsiz', 'fsz#', 'slay', 'hogr', 'volm', 'mute', 'cpsm', 'CPSL',
    'zzzz', 0, 1, 0xFFFFFFFF, kAudioObjectPropertySelectorWildcard
};

static const AudioObjectPropertyScope kProbedScopes[] = {
    kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput,
    kAudioObjectPropertyScopePlayThrough, kAudioObjectPropertyScopeWildcard, 'zzzz', 0
};

static const AudioObjectPropertyElement kProbedElements[] = {
    kAudioObjectPropertyElementMain, 1, 2, 3, kAudioObjectPropertyElementWildcard
};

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
    if (kind == kKindDevice) {
        if (address->mSelector == kAudioDevicePropertyPreferredChannelsForStereo
            || address->mSelector == kAudioDevicePropertyPreferredChannelLayout) {
            rule = kScopesStreamSide;
        } else if (address->mSelector == kAudioObjectPropertyCustomPropertyInfoList
                   || address->mSelector == kSlotMapSelector) {
            rule = kScopesFeedGlobal;
        }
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
    case kScopesFeedGlobal:
        scopeOK = role == kRoleFeed && scope == kAudioObjectPropertyScopeGlobal;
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

static void ReleaseObjectAt(const UInt8* bytes)
{
    CFTypeRef object = NULL;
    memcpy(&object, bytes, sizeof(object));
    if (object != NULL) {
        CFRelease(object);
    }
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
        const UInt32 expectedSize = (expected->size != 0) ? expected->size : LayoutSize(role);
        if (expected->type == kTypeList) {
            CHECK(size % expectedSize == 0, WHERE ": list size %u is not a multiple of %u", WHERE_ARGS, (unsigned)size, (unsigned)expectedSize);
        } else {
            CHECK(size == expectedSize, WHERE ": size is %u, expected %u", WHERE_ARGS, (unsigned)size, (unsigned)expectedSize);
        }
    }
    const Boolean isObject = expected != NULL && (expected->type == kTypeString || expected->type == kTypeDataObject);
    const CFTypeID objectType = (expected != NULL && expected->type == kTypeDataObject) ? CFDataGetTypeID() : CFStringGetTypeID();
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
        if (isObject) {
            CFTypeRef a = NULL;
            CFTypeRef b = NULL;
            memcpy(&a, first, sizeof(a));
            memcpy(&b, second, sizeof(b));
            const Boolean valid = a != NULL && b != NULL && CFGetTypeID(a) == objectType && CFGetTypeID(b) == objectType;
            CHECK(valid, WHERE ": value is not a CoreFoundation object of the expected type", WHERE_ARGS);
            CHECK(valid && CFEqual(a, b), WHERE ": value changed between two reads", WHERE_ARGS);
        } else {
            CHECK(memcmp(first, second, size) == 0, WHERE ": value changed between two reads", WHERE_ARGS);
        }
    }
    if (isObject) {
        // Each successful read handed over one reference.
        if (gotFirst) {
            ReleaseObjectAt(first);
        }
        if (gotSecond) {
            ReleaseObjectAt(second);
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
    if (isObject && status == kAudioHardwareNoError) {
        ReleaseObjectAt(buffer);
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
    static const AudioObjectID kBadObjects[] = { kAudioObjectUnknown, 6, 7, 8, 9, 10, 100, 0x7FFFFFFF, 0xFFFFFFFE, 0xFFFFFFFF };
    const AudioObjectPropertyAddress address = Address(kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal);
    UInt32 value = 0x5A5A5A5A;
    UInt32 size = 0;
    UInt32 used = 0;
    Boolean settable = false;

    for (size_t i = 0; i < COUNT(kBadObjects); ++i) {
        const AudioObjectID objectID = kBadObjects[i];
        Boolean published = objectID == kAudioObjectPlugInObject;
        for (int role = 0; role < kRoleCount; ++role) {
            published = published || objectID == gDevice[role] || objectID == gStream[role];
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
        Float32 samples[4 * kFeedChannels] = { 0 };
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
    CHECK(DRV->StartIO(gDriver, gStream[kRoleMic], 1) == kAudioHardwareBadDeviceError, "StartIO accepted a stream object");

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
    CHECK(DRV->StartIO(foreign, gDevice[kRoleMic], 1) == kAudioHardwareBadObjectError, "StartIO accepted a foreign driver reference");
    CHECK(DRV->QueryInterface(foreign, CFUUIDGetUUIDBytes(IUnknownUUID), &interface) != S_OK && interface == NULL, "QueryInterface accepted a foreign driver reference");
    CHECK(DRV->QueryInterface(gDriver, CFUUIDGetUUIDBytes(IUnknownUUID), NULL) != S_OK, "QueryInterface accepted a NULL result pointer");
    CHECK(DRV->AddRef(foreign) == 0 && DRV->Release(foreign) == 0, "AddRef/Release accepted a foreign driver reference");

    // Devices cannot be created or destroyed.
    AudioObjectID created = 0;
    AudioServerPlugInClientInfo client = { 0, getpid(), true, NULL };
    CFDictionaryRef description = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CHECK(DRV->CreateDevice(gDriver, description, &client, &created) == kAudioHardwareUnsupportedOperationError, "CreateDevice did not refuse");
    CHECK(DRV->DestroyDevice(gDriver, gDevice[kRoleMic]) == kAudioHardwareUnsupportedOperationError, "DestroyDevice did not refuse");
    CFRelease(description);
}

//==================================================================================================
// Published layout
//==================================================================================================

static AudioStreamBasicDescription ExpectedFormat(int role)
{
    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = 48000.0;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = 4 * kExpectedChannels[role];
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = 4 * kExpectedChannels[role];
    format.mChannelsPerFrame = kExpectedChannels[role];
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

// Finds the two devices and their streams and sorts them into gDevice/gStream by UID.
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
        for (int role = 0; role < kRoleCount; ++role) {
            if (strcmp(uid, kExpectedUID[role]) == 0 && gDevice[role] == kAudioObjectUnknown) {
                gDevice[role] = devices[i];
                known = true;
                ++found;
            }
        }
        CHECK(known, "device %u has the unexpected or duplicate UID \"%s\"", (unsigned)devices[i], uid);
    }
    CHECK(found == kDeviceCount, "found %d of the %d expected device UIDs", found, kDeviceCount);
    if (found != kDeviceCount) {
        return false;
    }

    for (int role = 0; role < kRoleCount; ++role) {
        AudioObjectID streams[4];
        const UInt32 count = GetObjectList(gDevice[role], kAudioDevicePropertyStreams,
                                           kAudioObjectPropertyScopeGlobal, 0, NULL, streams, 4);
        CHECK(count == 1, "device %s has %u streams, expected 1", kExpectedUID[role], (unsigned)count);
        if (count != 1) {
            return false;
        }
        gStream[role] = streams[0];
    }

    // All five object IDs must be distinct.
    const AudioObjectID all[] = { kAudioObjectPlugInObject, gDevice[kRoleMic], gStream[kRoleMic], gDevice[kRoleFeed], gStream[kRoleFeed] };
    for (size_t i = 0; i < COUNT(all); ++i) {
        for (size_t j = i + 1; j < COUNT(all); ++j) {
            CHECK(all[i] != all[j], "object ID %u is used twice", (unsigned)all[i]);
        }
    }
    return true;
}

static void TestLayout(void)
{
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

    // UID translation. The devices of the previous driver generation are gone.
    const AudioObjectPropertyAddress translate = Address(kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal);
    for (int role = 0; role < kRoleCount; ++role) {
        CFStringRef uid = CFStringCreateWithCString(NULL, kExpectedUID[role], kCFStringEncodingUTF8);
        AudioObjectID translated = 0xDEADBEEF;
        UInt32 used = 0;
        const OSStatus status = DRV->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &translate, sizeof(uid), &uid, sizeof(translated), &used, &translated);
        CHECK(status == kAudioHardwareNoError && translated == gDevice[role], "UID %s translates to %u (status %d), expected %u",
              kExpectedUID[role], (unsigned)translated, (int)status, (unsigned)gDevice[role]);
        CFRelease(uid);
    }
    {
        static const char* const kGoneUIDs[] = { "CrosspointMic:1", "CrosspointFeed:1", "CrosspointMic", "" };
        for (size_t i = 0; i < COUNT(kGoneUIDs); ++i) {
            CFStringRef uid = CFStringCreateWithCString(NULL, kGoneUIDs[i], kCFStringEncodingUTF8);
            AudioObjectID translated = 0xDEADBEEF;
            UInt32 used = 0;
            const OSStatus status = DRV->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &translate, sizeof(uid), &uid, sizeof(translated), &used, &translated);
            CHECK(status == kAudioHardwareNoError && translated == kAudioObjectUnknown, "the unknown UID \"%s\" translates to %u (status %d)", kGoneUIDs[i], (unsigned)translated, (int)status);
            CFRelease(uid);
        }
    }

    for (int role = 0; role < kRoleCount; ++role) {
        const AudioObjectID device = gDevice[role];
        const AudioObjectID stream = gStream[role];
        const char* what = kExpectedUID[role];
        const Boolean isMic = role == kRoleMic;
        const AudioStreamBasicDescription expectedFormat = ExpectedFormat(role);
        const AudioObjectPropertyScope ownScope = isMic ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
        const AudioObjectPropertyScope otherScope = isMic ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput;

        // Identity.
        ExpectUInt32(device, kAudioObjectPropertyBaseClass, kAudioObjectPropertyScopeGlobal, kAudioObjectClassID, what);
        ExpectUInt32(device, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, kAudioDeviceClassID, what);
        ExpectUInt32(device, kAudioObjectPropertyOwner, kAudioObjectPropertyScopeGlobal, kAudioObjectPlugInObject, what);
        ExpectString(device, kAudioObjectPropertyName, kExpectedName[role], what);
        ExpectString(device, kAudioObjectPropertyManufacturer, kExpectedManufacturer, what);
        ExpectString(device, kAudioDevicePropertyDeviceUID, kExpectedUID[role], what);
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

        // Channels: stereo on the Mic, sixteen discrete channels on the Feed.
        UInt32 stereo[2] = { 0, 0 };
        if (GetFixed(device, kAudioDevicePropertyPreferredChannelsForStereo, ownScope, stereo, sizeof(stereo))) {
            CHECK(stereo[0] == 1 && stereo[1] == 2, "%s: preferred stereo channels are %u/%u", what, (unsigned)stereo[0], (unsigned)stereo[1]);
        }
        UInt8 layoutBytes[offsetof(AudioChannelLayout, mChannelDescriptions) + kFeedChannels * sizeof(AudioChannelDescription)];
        if (GetFixed(device, kAudioDevicePropertyPreferredChannelLayout, ownScope, layoutBytes, LayoutSize(role))) {
            AudioChannelLayout header;
            AudioChannelDescription descriptions[kFeedChannels];
            memcpy(&header, layoutBytes, offsetof(AudioChannelLayout, mChannelDescriptions));
            memcpy(descriptions, layoutBytes + offsetof(AudioChannelLayout, mChannelDescriptions), kExpectedChannels[role] * sizeof(AudioChannelDescription));
            CHECK(header.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions && header.mNumberChannelDescriptions == kExpectedChannels[role],
                  "%s: the preferred channel layout does not describe %u channels", what, (unsigned)kExpectedChannels[role]);
            for (UInt32 channel = 0; channel < kExpectedChannels[role]; ++channel) {
                const AudioChannelLabel expectedLabel = isMic ? (channel == 0 ? kAudioChannelLabel_Left : kAudioChannelLabel_Right)
                                                              : kAudioChannelLabel_Discrete_0 + channel;
                CHECK(descriptions[channel].mChannelLabel == expectedLabel, "%s: channel %u has label 0x%X, expected 0x%X", what,
                      (unsigned)channel, (unsigned)descriptions[channel].mChannelLabel, (unsigned)expectedLabel);
            }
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
                CHECK(FormatsEqual(&format, &expectedFormat), "%s: the current format is not 48 kHz %u-channel Float32 interleaved (it has %u channels)",
                      what, (unsigned)kExpectedChannels[role], (unsigned)format.mChannelsPerFrame);
            }
            if (GetFixed(stream, kFormatListSelectors[f], kAudioObjectPropertyScopeGlobal, &ranged, sizeof(ranged))) {
                CHECK(FormatsEqual(&ranged.mFormat, &expectedFormat) && ranged.mSampleRateRange.mMinimum == 48000.0
                      && ranged.mSampleRateRange.mMaximum == 48000.0, "%s: the available formats are not exactly the one format", what);
            }

            // Setting the one valid format succeeds, anything else is refused - including the
            // format of the other device.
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
            other = ExpectedFormat(isMic ? kRoleFeed : kRoleMic);
            CHECK(DRV->SetPropertyData(gDriver, stream, 0, &address, 0, NULL, sizeof(other), &other) == kAudioDeviceUnsupportedFormatError,
                  "%s: setting the other device's format was not refused", what);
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
    CHECK(atomic_load(&gNotifications) == 0 && atomic_load(&gBadNotifications) == 0, "the driver notified the host although nothing changed");
}

//==================================================================================================
// Slot map: the custom property on the Feed that maps process IDs to slots
//==================================================================================================

// Passes `value` as the slot map property of `device`.
static OSStatus SetSlotMapValue(AudioObjectID device, AudioObjectPropertyScope scope, CFTypeRef value)
{
    const AudioObjectPropertyAddress address = Address(kSlotMapSelector, scope);
    return DRV->SetPropertyData(gDriver, device, 0, &address, 0, NULL, sizeof(value), &value);
}

// Sets the slot map from `byteCount` raw bytes. Safe to call from any thread.
static OSStatus SetSlotMapBytes(const void* bytes, size_t byteCount)
{
    CFDataRef data = CFDataCreate(NULL, bytes, (CFIndex)byteCount);
    if (data == NULL) {
        abort();
    }
    const OSStatus status = SetSlotMapValue(gDevice[kRoleFeed], kAudioObjectPropertyScopeGlobal, data);
    CFRelease(data);
    return status;
}

// Reads the slot map into `outPairs` (room for kMaxMapPairs pairs). Returns the number of pairs,
// or -1 if the property could not be read as a CFData of whole pairs.
static int GetSlotMap(SInt32* outPairs)
{
    const AudioObjectPropertyAddress address = Address(kSlotMapSelector, kAudioObjectPropertyScopeGlobal);
    CFTypeRef value = NULL;
    UInt32 used = 0;
    int count = -1;
    if (DRV->GetPropertyData(gDriver, gDevice[kRoleFeed], 0, &address, 0, NULL, sizeof(value), &used, &value) != kAudioHardwareNoError
        || used != sizeof(value) || value == NULL) {
        return -1;
    }
    if (CFGetTypeID(value) == CFDataGetTypeID()) {
        const CFIndex length = CFDataGetLength((CFDataRef)value);
        if (length % 8 == 0 && length <= kMaxMapPairs * 8) {
            if (length > 0) {
                memcpy(outPairs, CFDataGetBytePtr((CFDataRef)value), (size_t)length);
            }
            count = (int)(length / 8);
        }
    }
    CFRelease(value);   // returned with a reference owned by the caller
    return count;
}

// Requires the slot map to be exactly the `count` pairs in `pairs`.
static void ExpectSlotMap(const SInt32* pairs, int count, const char* what)
{
    SInt32 current[kMaxMapPairs * 2];
    const int currentCount = GetSlotMap(current);
    CHECK(currentCount == count && (count == 0 || memcmp(current, pairs, (size_t)count * 8) == 0),
          "%s: the slot map has %d pairs and is not the expected map of %d pairs", what, currentCount, count);
}

// Sets a valid slot map that differs from the current one, and requires exactly one notification.
static void ChangeSlotMap(const SInt32* pairs, int count, const char* what)
{
    const int before = atomic_load(&gNotifications);
    const OSStatus status = SetSlotMapBytes(pairs, (size_t)count * 8);
    CHECK(status == kAudioHardwareNoError, "%s: setting a slot map of %d pairs failed with %d", what, count, (int)status);
    CHECK(atomic_load(&gNotifications) == before + 1, "%s: the host got %d notifications for one slot map change", what,
          atomic_load(&gNotifications) - before);
    atomic_fetch_add(&gExpectedNotifications, 1);
    ExpectSlotMap(pairs, count, what);
}

// Tries to set an invalid slot map and requires it to be refused with `expected`, without any
// effect on the current map (`pairs`/`count`) and without a notification.
static void ExpectRejected(OSStatus status, OSStatus expected, const SInt32* pairs, int count, int notificationsBefore,
                           const char* what)
{
    CHECK(status == expected, "%s: returned %d, expected %d", what, (int)status, (int)expected);
    CHECK(atomic_load(&gNotifications) == notificationsBefore, "%s: the host was notified about a refused change", what);
    ExpectSlotMap(pairs, count, what);
}

static void TestSlotMapProperty(void)
{
    const AudioObjectID feed = gDevice[kRoleFeed];
    const AudioObjectPropertyAddress mapAddress = Address(kSlotMapSelector, kAudioObjectPropertyScopeGlobal);

    // The Feed announces the property to the host: selector, a property list as value, no qualifier.
    {
        const AudioObjectPropertyAddress address = Address(kAudioObjectPropertyCustomPropertyInfoList, kAudioObjectPropertyScopeGlobal);
        AudioServerPlugInCustomPropertyInfo info[2];
        UInt32 size = 0;
        UInt32 used = 0;
        memset(info, 0xFF, sizeof(info));
        OSStatus status = DRV->GetPropertyDataSize(gDriver, feed, 0, &address, 0, NULL, &size);
        CHECK(status == kAudioHardwareNoError && size == sizeof(AudioServerPlugInCustomPropertyInfo), "custom property list size is %u (status %d)", (unsigned)size, (int)status);
        status = DRV->GetPropertyData(gDriver, feed, 0, &address, 0, NULL, sizeof(info), &used, info);
        CHECK(status == kAudioHardwareNoError && used == sizeof(AudioServerPlugInCustomPropertyInfo), "custom property list get used %u (status %d)", (unsigned)used, (int)status);
        CHECK(info[0].mSelector == kSlotMapSelector, "the custom property has selector 0x%08X", (unsigned)info[0].mSelector);
        CHECK(info[0].mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, "the custom property's data type is 0x%08X", (unsigned)info[0].mPropertyDataType);
        CHECK(info[0].mQualifierDataType == kAudioServerPlugInCustomPropertyDataTypeNone, "the custom property's qualifier type is 0x%08X", (unsigned)info[0].mQualifierDataType);
        CHECK(!DRV->HasProperty(gDriver, gDevice[kRoleMic], 0, &address) && !DRV->HasProperty(gDriver, gDevice[kRoleMic], 0, &mapAddress),
              "the Mic device has the slot map or announces custom properties");
        CHECK(!DRV->HasProperty(gDriver, kAudioObjectPlugInObject, 0, &mapAddress) && !DRV->HasProperty(gDriver, gStream[kRoleFeed], 0, &mapAddress),
              "an object other than the Feed device has the slot map");
    }

    // The map starts out empty; its size is that of one object reference.
    UInt32 size = 0;
    Boolean settable = false;
    CHECK(DRV->GetPropertyDataSize(gDriver, feed, 0, &mapAddress, 0, NULL, &size) == kAudioHardwareNoError && size == sizeof(CFPropertyListRef), "slot map size is %u", (unsigned)size);
    CHECK(DRV->IsPropertySettable(gDriver, feed, 0, &mapAddress, &settable) == kAudioHardwareNoError && settable == true, "the slot map is not settable");
    ExpectSlotMap(NULL, 0, "initial map");

    // Round trip. Setting the same map again is not a change.
    const SInt32 map[] = { 5001, 0, 5002, 5, 77, 7 };
    const int mapCount = (int)COUNT(map) / 2;
    ChangeSlotMap(map, mapCount, "first map");
    int notifications = atomic_load(&gNotifications);
    CHECK(SetSlotMapBytes(map, sizeof(map)) == kAudioHardwareNoError, "setting the same map again failed");
    CHECK(atomic_load(&gNotifications) == notifications, "the host was notified although the map did not change");
    ExpectSlotMap(map, mapCount, "same map again");
    {
        // A mutable CFData is a CFData too.
        const SInt32 other[] = { 5001, 3 };
        CFMutableDataRef mutable = CFDataCreateMutable(NULL, 0);
        CFDataAppendBytes(mutable, (const UInt8*)other, sizeof(other));
        CHECK(SetSlotMapValue(feed, kAudioObjectPropertyScopeGlobal, mutable) == kAudioHardwareNoError, "setting a mutable CFData failed");
        CFRelease(mutable);
        atomic_fetch_add(&gExpectedNotifications, 1);
        ExpectSlotMap(other, 1, "mutable data");
        ChangeSlotMap(map, mapCount, "back to the first map");
    }
    notifications = atomic_load(&gNotifications);

    // Every malformed value is refused as a whole and leaves the map as it was.
    {
        UInt8 bytes[(kMaxMapPairs + 1) * 8];
        SInt32 pairs[(kMaxMapPairs + 1) * 2];
        memset(bytes, 0, sizeof(bytes));
        for (int i = 0; i <= kMaxMapPairs; ++i) {
            pairs[2 * i] = 9000 + i;
            pairs[2 * i + 1] = i % kSlotCount;
        }
        static const size_t kBadLengths[] = { 1, 4, 7, 9, 12, 15, 8 * kMaxMapPairs - 1, 8 * kMaxMapPairs + 1, 8 * kMaxMapPairs + 4 };
        for (size_t i = 0; i < COUNT(kBadLengths); ++i) {
            ExpectRejected(SetSlotMapBytes(pairs, kBadLengths[i]), kAudioHardwareBadPropertySizeError, map, mapCount, notifications, "a length that is not a whole number of pairs");
        }
        ExpectRejected(SetSlotMapBytes(pairs, sizeof(pairs)), kAudioHardwareBadPropertySizeError, map, mapCount, notifications, "one pair too many");

        static const SInt32 kBadPairs[][2] = {
            { 5001, kSlotCount }, { 5001, kSlotCount + 1 }, { 5001, -1 }, { 5001, INT32_MAX }, { 5001, INT32_MIN }, { 5001, 256 },
            { 0, 0 }, { -1, 0 }, { -5001, 1 }, { INT32_MIN, 0 }, { 0, -1 }
        };
        for (size_t i = 0; i < COUNT(kBadPairs); ++i) {
            char what[96];
            snprintf(what, sizeof(what), "the pair { %d, %d }", (int)kBadPairs[i][0], (int)kBadPairs[i][1]);
            ExpectRejected(SetSlotMapBytes(kBadPairs[i], 8), kAudioHardwareIllegalOperationError, map, mapCount, notifications, what);

            // The same bad pair behind, between and before good ones: nothing may be applied.
            for (int position = 0; position < 3; ++position) {
                SInt32 mixed[6] = { 6001, 1, 6002, 2, 6003, 3 };
                mixed[2 * position] = kBadPairs[i][0];
                mixed[2 * position + 1] = kBadPairs[i][1];
                ExpectRejected(SetSlotMapBytes(mixed, sizeof(mixed)), kAudioHardwareIllegalOperationError, map, mapCount, notifications, what);
            }
        }

        // Values that are not a CFData at all.
        const CFTypeRef notData[] = { CFSTR("5001=0"), kCFBooleanTrue, kCFNull };
        for (size_t i = 0; i < COUNT(notData); ++i) {
            ExpectRejected(SetSlotMapValue(feed, kAudioObjectPropertyScopeGlobal, notData[i]), kAudioHardwareIllegalOperationError, map, mapCount, notifications, "a value that is not a CFData");
        }
        ExpectRejected(SetSlotMapValue(feed, kAudioObjectPropertyScopeGlobal, NULL), kAudioHardwareIllegalOperationError, map, mapCount, notifications, "a NULL object");

        // A property value that is not one object reference.
        CFDataRef good = CFDataCreate(NULL, (const UInt8*)pairs, 16);
        CFDataRef two[2] = { good, good };
        ExpectRejected(DRV->SetPropertyData(gDriver, feed, 0, &mapAddress, 0, NULL, 4, two), kAudioHardwareBadPropertySizeError, map, mapCount, notifications, "half an object reference");
        ExpectRejected(DRV->SetPropertyData(gDriver, feed, 0, &mapAddress, 0, NULL, sizeof(two), two), kAudioHardwareBadPropertySizeError, map, mapCount, notifications, "two object references");
        ExpectRejected(DRV->SetPropertyData(gDriver, feed, 0, &mapAddress, 0, NULL, 0, two), kAudioHardwareBadPropertySizeError, map, mapCount, notifications, "no object reference");
        ExpectRejected(DRV->SetPropertyData(gDriver, feed, 0, &mapAddress, 0, NULL, sizeof(good), Null()), kAudioHardwareIllegalOperationError, map, mapCount, notifications, "a NULL value pointer");

        // The right value at the wrong address.
        ExpectRejected(SetSlotMapValue(feed, kAudioObjectPropertyScopeInput, good), kAudioHardwareUnknownPropertyError, map, mapCount, notifications, "input scope");
        ExpectRejected(SetSlotMapValue(feed, kAudioObjectPropertyScopeOutput, good), kAudioHardwareUnknownPropertyError, map, mapCount, notifications, "output scope");
        ExpectRejected(SetSlotMapValue(gDevice[kRoleMic], kAudioObjectPropertyScopeGlobal, good), kAudioHardwareUnknownPropertyError, map, mapCount, notifications, "the Mic device");
        ExpectRejected(SetSlotMapValue(gStream[kRoleFeed], kAudioObjectPropertyScopeGlobal, good), kAudioHardwareUnknownPropertyError, map, mapCount, notifications, "the Feed stream");
        ExpectRejected(SetSlotMapValue(kAudioObjectPlugInObject, kAudioObjectPropertyScopeGlobal, good), kAudioHardwareUnknownPropertyError, map, mapCount, notifications, "the plug-in");
        const AudioObjectPropertyAddress elementAddress = { kSlotMapSelector, kAudioObjectPropertyScopeGlobal, 1 };
        ExpectRejected(DRV->SetPropertyData(gDriver, feed, 0, &elementAddress, 0, NULL, sizeof(good), &good), kAudioHardwareUnknownPropertyError, map, mapCount, notifications, "element 1");
        CFRelease(good);

        // The largest map that fits, every slot and INT32_MAX as process ID included.
        pairs[0] = INT32_MAX;
        ChangeSlotMap(pairs, kMaxMapPairs, "a full map");
    }

    // A process may be listed twice; the map is kept as given. An empty CFData clears it.
    const SInt32 twice[] = { 5001, 1, 5001, 6 };
    ChangeSlotMap(twice, 2, "a process listed twice");
    ChangeSlotMap(NULL, 0, "clearing the map");
    notifications = atomic_load(&gNotifications);
    CHECK(SetSlotMapBytes(NULL, 0) == kAudioHardwareNoError && atomic_load(&gNotifications) == notifications, "clearing an empty map failed or notified the host");
    CHECK(atomic_load(&gBadNotifications) == 0, "the driver sent %d malformed notifications", atomic_load(&gBadNotifications));
}

//==================================================================================================
// IO simulation
//==================================================================================================

enum {
    kFeedClient    = 11,
    // Mic clients, each in its own (made-up) process.
    kClientA       = 21,
    kClientB       = 22,
    kClientC       = 23,    // its process never gets a slot
    kClientUnknown = 99,    // never announced to the driver
    kPidA          = 5001,
    kPidB          = 5002,
    kPidC          = 5003,
    kCycleFrames   = 480    // deliberately not a divisor of any power-of-two ring size
};

// The test signal: a distinct, non-zero, exactly representable value for every slot, frame and
// channel. Its period (a prime) is unrelated to any plausible ring size, so audio that is replayed
// from a previous lap of the ring never passes for the real thing, and no value of one slot ever
// occurs in another.
static Float32 Signal(int slot, SInt64 frame, int channel)
{
    const SInt64 value = ((frame * kMicChannels + channel) % 65521 + 65521) % 65521 + 1;
    return (Float32)(slot * 100000 + value);
}

// Fills a Feed buffer (all slots) for the sample times starting at `firstFrame`.
static void FillFeed(Float32* buffer, SInt64 firstFrame, UInt32 frames)
{
    for (UInt32 i = 0; i < frames; ++i) {
        for (int slot = 0; slot < kSlotCount; ++slot) {
            for (int channel = 0; channel < kMicChannels; ++channel) {
                buffer[i * kFeedChannels + (UInt32)(slot * kMicChannels + channel)] = Signal(slot, firstFrame + i, channel);
            }
        }
    }
}

static void FillJunk(Float32* buffer, UInt32 samples)
{
    for (UInt32 i = 0; i < samples; ++i) {
        buffer[i] = 12345.0f;
    }
}

static Boolean FrameIsSignal(const Float32* micBuffer, UInt32 index, int slot, SInt64 frame)
{
    return micBuffer[index * kMicChannels] == Signal(slot, frame, 0) && micBuffer[index * kMicChannels + 1] == Signal(slot, frame, 1);
}

static Boolean FrameIsSilent(const Float32* micBuffer, UInt32 index)
{
    return micBuffer[index * kMicChannels] == 0.0f && micBuffer[index * kMicChannels + 1] == 0.0f;
}

// Number of frames in [from, to) of a Mic buffer (which starts at sample time `firstFrame`) that
// are not the signal of `slot`.
static UInt32 CountNotSignal(const Float32* buffer, int slot, SInt64 firstFrame, UInt32 from, UInt32 to)
{
    UInt32 wrong = 0;
    for (UInt32 i = from; i < to; ++i) {
        wrong += FrameIsSignal(buffer, i, slot, firstFrame + i) ? 0 : 1;
    }
    return wrong;
}

static UInt32 CountNotSilent(const Float32* buffer, UInt32 from, UInt32 to)
{
    UInt32 wrong = 0;
    for (UInt32 i = from; i < to; ++i) {
        wrong += FrameIsSilent(buffer, i) ? 0 : 1;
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
static OSStatus RunOperation(int role, UInt32 client, UInt32 operation, Float64 sampleTime, Float32* buffer, UInt32 frames)
{
    const AudioServerPlugInIOCycleInfo cycle = MakeCycle(++gCycleCounter, frames, sampleTime, sampleTime);
    OSStatus status = DRV->BeginIOOperation(gDriver, gDevice[role], client, operation, frames, &cycle);
    if (status == kAudioHardwareNoError) {
        status = DRV->DoIOOperation(gDriver, gDevice[role], gStream[role], client, operation, frames, &cycle, buffer, NULL);
    }
    const OSStatus endStatus = DRV->EndIOOperation(gDriver, gDevice[role], client, operation, frames, &cycle);
    return (status != kAudioHardwareNoError) ? status : endStatus;
}

// Writes the signal of all slots for [firstFrame, firstFrame + frames) into the Feed.
static void FeedWrite(SInt64 firstFrame, UInt32 frames)
{
    const size_t bytes = (size_t)frames * kFeedChannels * sizeof(Float32);
    Float32* buffer = malloc(bytes > 0 ? bytes : 1);
    Float32* copy = malloc(bytes > 0 ? bytes : 1);
    if (buffer == NULL || copy == NULL) {
        abort();
    }
    FillFeed(buffer, firstFrame, frames);
    memcpy(copy, buffer, bytes);
    const OSStatus status = RunOperation(kRoleFeed, kFeedClient, kAudioServerPlugInIOOperationWriteMix, (Float64)firstFrame, buffer, frames);
    CHECK(status == kAudioHardwareNoError, "WriteMix at %lld failed with %d", (long long)firstFrame, (int)status);
    // WriteMix must not modify the host's buffer.
    CHECK(memcmp(buffer, copy, bytes) == 0, "WriteMix at %lld modified its input", (long long)firstFrame);
    free(buffer);
    free(copy);
}

// Reads `frames` frames at `sampleTime` from the Mic as `client`, into a fresh buffer (caller frees).
static Float32* MicRead(UInt32 client, Float64 sampleTime, UInt32 frames)
{
    const size_t bytes = (size_t)frames * kMicChannels * sizeof(Float32);
    Float32* buffer = malloc(bytes > 0 ? bytes : 1);
    if (buffer == NULL) {
        abort();
    }
    FillJunk(buffer, frames * kMicChannels);
    const OSStatus status = RunOperation(kRoleMic, client, kAudioServerPlugInIOOperationReadInput, sampleTime, buffer, frames);
    CHECK(status == kAudioHardwareNoError, "client %u: ReadInput at %f failed with %d", (unsigned)client, sampleTime, (int)status);
    return buffer;
}

// Reads from the Mic as `client` and requires frames [signalFrom, signalTo) of the result to be
// the signal of `slot` and all other frames to be silence.
static void ExpectRead(UInt32 client, int slot, SInt64 firstFrame, UInt32 frames, UInt32 signalFrom, UInt32 signalTo, const char* what)
{
    Float32* buffer = MicRead(client, (Float64)firstFrame, frames);
    const UInt32 wrongSilence = CountNotSilent(buffer, 0, signalFrom) + CountNotSilent(buffer, signalTo, frames);
    const UInt32 wrongSignal = CountNotSignal(buffer, slot, firstFrame, signalFrom, signalTo);
    CHECK(wrongSignal == 0, "%s: client %u read at %lld: %u of %u frames are not the signal of slot %d (first value %.0f)", what, (unsigned)client,
          (long long)firstFrame, (unsigned)wrongSignal, (unsigned)(signalTo - signalFrom), slot, (double)buffer[signalFrom * kMicChannels]);
    CHECK(wrongSilence == 0, "%s: client %u read at %lld: %u of %u frames are not silent", what, (unsigned)client, (long long)firstFrame,
          (unsigned)wrongSilence, (unsigned)(frames - (signalTo - signalFrom)));
    free(buffer);
}

static void ExpectSignal(UInt32 client, int slot, SInt64 firstFrame, UInt32 frames, const char* what)
{
    ExpectRead(client, slot, firstFrame, frames, 0, frames, what);
}

static void ExpectSilence(UInt32 client, SInt64 firstFrame, UInt32 frames, const char* what)
{
    ExpectRead(client, 0, firstFrame, frames, 0, 0, what);
}

static OSStatus AddClient(int role, UInt32 clientID, pid_t pid)
{
    const AudioServerPlugInClientInfo info = { clientID, pid, true, CFSTR("app.crosspoint.loadtest") };
    return DRV->AddDeviceClient(gDriver, gDevice[role], &info);
}

static OSStatus RemoveClient(int role, UInt32 clientID, pid_t pid)
{
    const AudioServerPlugInClientInfo info = { clientID, pid, true, CFSTR("app.crosspoint.loadtest") };
    return DRV->RemoveDeviceClient(gDriver, gDevice[role], &info);
}

static UInt32 IsRunning(int role)
{
    UInt32 running = 0xDEADBEEF;
    GetFixed(gDevice[role], kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, &running, sizeof(running));
    return running;
}

typedef struct {
    OSStatus status;
    Float64  sampleTime;
    UInt64   hostTime;
    UInt64   seed;
} ZeroTimeStamp;

static ZeroTimeStamp GetZero(int role)
{
    ZeroTimeStamp stamp = { 0, -1.0, 0, 0 };
    stamp.status = DRV->GetZeroTimeStamp(gDriver, gDevice[role], role == kRoleMic ? kClientA : kFeedClient,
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
    for (int role = 0; role < kRoleCount; ++role) {
        for (size_t i = 0; i < COUNT(kOperations); ++i) {
            Boolean willDo = 2;
            Boolean inPlace = 2;
            const UInt32 operation = kOperations[i];
            const Boolean expected = (role == kRoleMic) ? operation == kAudioServerPlugInIOOperationReadInput
                                                        : operation == kAudioServerPlugInIOOperationWriteMix;
            const OSStatus status = DRV->WillDoIOOperation(gDriver, gDevice[role], kClientA, operation, &willDo, &inPlace);
            CHECK(status == kAudioHardwareNoError && willDo == expected, "%s %s: WillDoIOOperation says %d (status %d), expected %d",
                  kExpectedUID[role], FourCC(operation, name), (int)willDo, (int)status, (int)expected);
            CHECK(!expected || inPlace == true, "%s %s is not done in place", kExpectedUID[role], FourCC(operation, name));
        }
        CHECK(DRV->WillDoIOOperation(gDriver, gDevice[role], kClientA, kAudioServerPlugInIOOperationReadInput, Null(), Null()) != kAudioHardwareNoError,
              "WillDoIOOperation accepted NULL result pointers");
    }
}

// Client registration, start and stop bookkeeping, and the shared clock.
static void TestStartStopAndClock(void)
{
    const Float64 ticksPerPeriod = HostTicksPerFrame() * kZeroTimeStampPeriod;

    CHECK(AddClient(kRoleFeed, kFeedClient, getpid()) == kAudioHardwareNoError, "AddDeviceClient failed on the Feed");
    CHECK(AddClient(kRoleMic, kClientA, kPidA) == kAudioHardwareNoError, "AddDeviceClient failed for client A");
    CHECK(AddClient(kRoleMic, kClientB, kPidB) == kAudioHardwareNoError, "AddDeviceClient failed for client B");
    CHECK(AddClient(kRoleMic, kClientC, kPidC) == kAudioHardwareNoError, "AddDeviceClient failed for client C");
    CHECK(DRV->AddDeviceClient(gDriver, gDevice[kRoleMic], Null()) != kAudioHardwareNoError, "AddDeviceClient accepted NULL client info");
    CHECK(DRV->RemoveDeviceClient(gDriver, gDevice[kRoleMic], Null()) != kAudioHardwareNoError, "RemoveDeviceClient accepted NULL client info");
    CHECK(DRV->AddDeviceClient(gDriver, gDevice[kRoleFeed], Null()) != kAudioHardwareNoError, "AddDeviceClient accepted NULL client info on the Feed");

    CHECK(GetZero(kRoleMic).status == kAudioHardwareNotRunningError, "there is a clock before IO started");
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleMic], kClientA) == kAudioHardwareNotRunningError, "StopIO without StartIO was accepted");
    for (int role = 0; role < kRoleCount; ++role) {
        CHECK(DRV->PerformDeviceConfigurationChange(gDriver, gDevice[role], 0, NULL) == kAudioHardwareNoError, "PerformDeviceConfigurationChange failed");
        CHECK(DRV->AbortDeviceConfigurationChange(gDriver, gDevice[role], 0, NULL) == kAudioHardwareNoError, "AbortDeviceConfigurationChange failed");
    }

    // The Mic starts first: it alone is running.
    const UInt64 beforeStart = mach_absolute_time();
    CHECK(DRV->StartIO(gDriver, gDevice[kRoleMic], kClientA) == kAudioHardwareNoError, "StartIO failed on the Mic");
    const UInt64 afterStart = mach_absolute_time();
    CHECK(IsRunning(kRoleMic) == 1 && IsRunning(kRoleFeed) == 0, "after starting the Mic: running flags are %u/%u",
          (unsigned)IsRunning(kRoleMic), (unsigned)IsRunning(kRoleFeed));

    const ZeroTimeStamp first = GetZero(kRoleMic);
    CHECK(first.status == kAudioHardwareNoError && first.sampleTime == 0.0, "the first zero time stamp is at sample %f (status %d)", first.sampleTime, (int)first.status);
    CHECK(first.hostTime >= beforeStart && first.hostTime <= afterStart, "the timeline is not anchored at StartIO");
    {
        Float64 sampleTime = 0;
        UInt64 hostTime = 0;
        UInt64 seed = 0;
        CHECK(DRV->GetZeroTimeStamp(gDriver, gDevice[kRoleMic], kClientA, Null(), &hostTime, &seed) != kAudioHardwareNoError, "GetZeroTimeStamp accepted a NULL sample time pointer");
        CHECK(DRV->GetZeroTimeStamp(gDriver, gDevice[kRoleMic], kClientA, &sampleTime, Null(), &seed) != kAudioHardwareNoError, "GetZeroTimeStamp accepted a NULL host time pointer");
        CHECK(DRV->GetZeroTimeStamp(gDriver, gDevice[kRoleMic], kClientA, &sampleTime, &hostTime, Null()) != kAudioHardwareNoError, "GetZeroTimeStamp accepted a NULL seed pointer");
    }

    // The Feed joins later: same timeline, same seed, no new anchor.
    usleep(30 * 1000);
    CHECK(DRV->StartIO(gDriver, gDevice[kRoleFeed], kFeedClient) == kAudioHardwareNoError, "StartIO failed on the Feed");
    CHECK(IsRunning(kRoleMic) == 1 && IsRunning(kRoleFeed) == 1, "both devices should be running");

    // Watch the clock for a little over three periods. Every stamp must sit on a period boundary
    // of the one timeline anchored at `first`, never run backwards, never be in the future and
    // never be more than one period old; Mic and Feed must agree.
    ZeroTimeStamp previous = first;
    int advances = 0;
    int polls = 0;
    const UInt64 deadline = mach_absolute_time() + (UInt64)(ticksPerPeriod * 3.3);
    while (mach_absolute_time() < deadline) {
        const UInt64 before = mach_absolute_time();
        const ZeroTimeStamp mic = GetZero(kRoleMic);
        const ZeroTimeStamp feed = GetZero(kRoleFeed);
        const ZeroTimeStamp micAgain = GetZero(kRoleMic);
        const UInt64 after = mach_absolute_time();
        ++polls;

        CHECK(mic.status == kAudioHardwareNoError && feed.status == kAudioHardwareNoError, "GetZeroTimeStamp failed while running");
        CHECK(mic.seed == first.seed && feed.seed == first.seed, "the clock seed changed while running");
        CHECK(mic.sampleTime >= previous.sampleTime && mic.hostTime >= previous.hostTime, "the Mic clock ran backwards: %f after %f", mic.sampleTime, previous.sampleTime);
        CHECK(feed.sampleTime >= mic.sampleTime && feed.sampleTime <= micAgain.sampleTime && feed.hostTime >= mic.hostTime && feed.hostTime <= micAgain.hostTime,
              "Mic and Feed disagree about the timeline: %f / %f / %f", mic.sampleTime, feed.sampleTime, micAgain.sampleTime);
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

// Loopback through the slots, silence rules, restarts. Clients A and B hear slots 0 and 5; client
// C's process has no slot.
static void TestLoopback(void)
{
    const SInt32 map[] = { kPidA, 0, kPidB, 5 };
    SInt64 t = 0;

    // Without a map nobody hears anything; with a map but before anything was written, neither.
    FeedWrite(t, kCycleFrames);
    ExpectSilence(kClientA, t, kCycleFrames, "written, but no slot map");
    ChangeSlotMap(map, 2, "loopback map");
    ExpectSignal(kClientA, 0, t, kCycleFrames, "the map applies to audio already written");
    t += kCycleFrames;
    ExpectSilence(kClientA, t, kCycleFrames, "before the write");

    // 500 cycles (5 seconds of audio, several laps of the ring): each client gets the slot of its
    // process, at the sample times it was written for, and nothing else.
    for (int cycle = 0; cycle < 500; ++cycle, t += kCycleFrames) {
        FeedWrite(t, kCycleFrames);
        ExpectSignal(kClientA, 0, t, kCycleFrames, "loopback");
        ExpectSignal(kClientB, 5, t, kCycleFrames, "loopback");
        ExpectSilence(kClientC, t, kCycleFrames, "a client whose process has no slot");
        ExpectSilence(kClientUnknown, t, kCycleFrames, "a client the driver was never told about");
        ExpectSilence(kAudioServerPlugInHostClientID, t, kCycleFrames, "the host's own client ID");
        if (cycle >= 4) {
            // Readers that run a few buffers behind the writer, as real clients do.
            ExpectSignal(kClientA, 0, t - 4 * kCycleFrames, kCycleFrames, "lagging loopback");
            ExpectSignal(kClientB, 5, t - 3 * kCycleFrames - 7, kCycleFrames, "lagging, unaligned loopback");
        }
    }

    // Reads that straddle the end of what was written get signal, then silence.
    ExpectRead(kClientA, 0, t - 100, kCycleFrames, 0, 100, "read across the write position");
    ExpectSilence(kClientA, t, kCycleFrames, "read ahead of the writer");
    ExpectSilence(kClientA, t + 100000, kCycleFrames, "read far ahead of the writer");

    // One second back is still there (the ring holds at least a second).
    ExpectSignal(kClientB, 5, t - kOneSecond, kCycleFrames, "read one second back");

    // A read that begins before the origin of the timeline. Frame 0 left the ring long ago.
    ExpectSilence(kClientA, -200, kCycleFrames, "read across the timeline origin");

    // Every slot, one after the other, for both clients: a slot only ever carries its own signal.
    for (int slot = 0; slot < kSlotCount; ++slot) {
        const int otherSlot = (slot + 3) % kSlotCount;
        const SInt32 sweep[] = { kPidB, otherSlot, kPidA, slot };
        ChangeSlotMap(sweep, 2, "slot sweep");
        FeedWrite(t, kCycleFrames);
        ExpectSignal(kClientA, slot, t, kCycleFrames, "slot sweep");
        ExpectSignal(kClientB, otherSlot, t, kCycleFrames, "slot sweep");
        ExpectSignal(kClientA, slot, t - kCycleFrames, kCycleFrames, "slot sweep, audio written before the map changed");
        ExpectSilence(kClientC, t, kCycleFrames, "slot sweep, client without a slot");
        t += kCycleFrames;
    }
    {
        // Both processes on one slot; one process dropped from the map; a process listed twice
        // (its first entry counts); a second client of the same process.
        const SInt32 shared[] = { kPidA, 6, kPidB, 6 };
        const SInt32 onlyB[] = { kPidB, 2 };
        const SInt32 twice[] = { kPidA, 1, kPidB, 4, kPidA, 7 };
        ChangeSlotMap(shared, 2, "shared slot");
        ExpectSignal(kClientA, 6, t - kCycleFrames, kCycleFrames, "two processes on one slot");
        ExpectSignal(kClientB, 6, t - kCycleFrames, kCycleFrames, "two processes on one slot");
        ChangeSlotMap(onlyB, 1, "map without A");
        ExpectSilence(kClientA, t - kCycleFrames, kCycleFrames, "a process dropped from the map");
        ExpectSignal(kClientB, 2, t - kCycleFrames, kCycleFrames, "the process still in the map");
        ChangeSlotMap(twice, 3, "process listed twice");
        ExpectSignal(kClientA, 1, t - kCycleFrames, kCycleFrames, "a process listed twice hears its first entry");
        CHECK(AddClient(kRoleMic, 24, kPidA) == kAudioHardwareNoError, "adding a second client of process A failed");
        ExpectSignal(24, 1, t - kCycleFrames, kCycleFrames, "a second client of the same process");
        CHECK(RemoveClient(kRoleMic, 24, kPidA) == kAudioHardwareNoError, "removing the second client of process A failed");
        ExpectSilence(24, t - kCycleFrames, kCycleFrames, "a removed client");
        ChangeSlotMap(NULL, 0, "cleared map");
        ExpectSilence(kClientA, t - kCycleFrames, kCycleFrames, "cleared map");
        ExpectSilence(kClientB, t - kCycleFrames, kCycleFrames, "cleared map");
        ChangeSlotMap(map, 2, "loopback map again");
        ExpectSignal(kClientA, 0, t - kCycleFrames, kCycleFrames, "map restored");
    }

    // Timestamps no host should ever send must not crash anything. Reads at them are silent;
    // writes at them are dropped, except for the part of a write that reaches into the timeline.
    {
        static const Float64 kWeirdTimes[] = { -480.0, -1.0e12, 1.0e18, -1.0e18, 1.0e300, (Float64)INFINITY, (Float64)-INFINITY, (Float64)NAN, -1.0 };
        for (size_t i = 0; i < COUNT(kWeirdTimes); ++i) {
            Float32* buffer = MicRead(kClientA, kWeirdTimes[i], kCycleFrames);
            CHECK(CountNotSilent(buffer, 0, kCycleFrames) == 0, "read at sample time %g is not silent", kWeirdTimes[i]);
            free(buffer);

            if (kWeirdTimes[i] == -1.0) {
                // Still untouched by all the bogus writes before this one.
                ExpectSignal(kClientA, 0, t - kCycleFrames, kCycleFrames, "read after dropped writes");
            }
            Float32 junk[16 * kFeedChannels];
            FillJunk(junk, 16 * kFeedChannels);
            CHECK(RunOperation(kRoleFeed, kFeedClient, kAudioServerPlugInIOOperationWriteMix, kWeirdTimes[i], junk, 16) == kAudioHardwareNoError,
                  "write at sample time %g failed", kWeirdTimes[i]);
        }
        // The last write covered sample times -1 to 14: frame -1 is dropped, frames 0 to 14 are a
        // legitimate (if odd) write that replaces everything written before.
        Float32* buffer = MicRead(kClientB, -200.0, kCycleFrames);
        UInt32 wrong = CountNotSilent(buffer, 0, 200) + CountNotSilent(buffer, 215, kCycleFrames);
        for (UInt32 i = 200 * kMicChannels; i < 215 * kMicChannels; ++i) {
            wrong += (buffer[i] == 12345.0f) ? 0 : 1;
        }
        CHECK(wrong == 0, "a write across the timeline origin was not clipped to frames 0..14 (%u wrong values)", (unsigned)wrong);
        free(buffer);
        ExpectSilence(kClientA, t - kCycleFrames, kCycleFrames, "the old run after a write elsewhere");
        ExpectSilence(kClientA, t, kCycleFrames, "read after bogus writes");
    }

    // A Feed that skips a cycle leaves a hole of silence, not old audio - although the ring is
    // full of old audio at exactly these positions.
    for (int cycle = 0; cycle < 200; ++cycle, t += kCycleFrames) {
        FeedWrite(t, kCycleFrames);
    }
    FeedWrite(t + kCycleFrames, kCycleFrames);
    ExpectSilence(kClientA, t, kCycleFrames, "the cycle the Feed skipped");
    ExpectSignal(kClientA, 0, t + kCycleFrames, kCycleFrames, "the cycle after the skipped one");
    ExpectRead(kClientB, 5, t + 240, kCycleFrames, 240, kCycleFrames, "read across the end of the hole");
    ExpectSilence(kClientA, t - kCycleFrames, kCycleFrames, "audio from before the hole");
    t += 2 * kCycleFrames;

    // Buffers far larger than the ring: nothing wrong may come back, and the newest second must.
    {
        const UInt32 hugeFrames = 5 * kOneSecond;
        FeedWrite(t, hugeFrames);
        Float32* buffer = MicRead(kClientB, (Float64)t, hugeFrames);
        UInt32 wrong = 0;
        for (UInt32 i = 0; i < hugeFrames; ++i) {
            if (!FrameIsSignal(buffer, i, 5, t + i) && !FrameIsSilent(buffer, i)) {
                ++wrong;
            }
        }
        CHECK(wrong == 0, "huge read: %u frames are neither the signal nor silence", (unsigned)wrong);
        CHECK(CountNotSignal(buffer, 5, t, hugeFrames - kOneSecond, hugeFrames) == 0, "huge read: the newest second is not intact");
        free(buffer);
        t += hugeFrames;
    }
    FeedWrite(t, 0);
    free(MicRead(kClientA, (Float64)t, 0));

    // Wrong stream, wrong buffer, foreign operations.
    {
        Float32 buffer[kCycleFrames * kFeedChannels];
        const AudioServerPlugInIOCycleInfo cycle = MakeCycle(++gCycleCounter, kCycleFrames, (Float64)t, (Float64)t);
        FillJunk(buffer, kCycleFrames * kFeedChannels);
        CHECK(DRV->DoIOOperation(gDriver, gDevice[kRoleMic], gStream[kRoleFeed], kClientA, kAudioServerPlugInIOOperationReadInput, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareBadStreamError,
              "DoIOOperation accepted the stream of the other device");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[kRoleFeed], gStream[kRoleMic], kFeedClient, kAudioServerPlugInIOOperationWriteMix, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareBadStreamError,
              "DoIOOperation accepted the stream of the other device");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[kRoleMic], gDevice[kRoleMic], kClientA, kAudioServerPlugInIOOperationReadInput, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareBadStreamError,
              "DoIOOperation accepted a device as stream");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[kRoleMic], gStream[kRoleMic], kClientA, kAudioServerPlugInIOOperationReadInput, kCycleFrames, &cycle, NULL, NULL) != kAudioHardwareNoError,
              "DoIOOperation accepted a NULL buffer");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[kRoleMic], gStream[kRoleMic], kClientA, kAudioServerPlugInIOOperationReadInput, kCycleFrames, Null(), buffer, NULL) != kAudioHardwareNoError,
              "DoIOOperation accepted NULL cycle info");
        // Operations the devices declined leave the buffer alone.
        CHECK(DRV->DoIOOperation(gDriver, gDevice[kRoleMic], gStream[kRoleMic], kClientA, kAudioServerPlugInIOOperationWriteMix, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareNoError,
              "WriteMix on the Mic failed");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[kRoleFeed], gStream[kRoleFeed], kFeedClient, kAudioServerPlugInIOOperationReadInput, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareNoError,
              "ReadInput on the Feed failed");
        CHECK(DRV->DoIOOperation(gDriver, gDevice[kRoleFeed], gStream[kRoleFeed], kFeedClient, kAudioServerPlugInIOOperationProcessOutput, kCycleFrames, &cycle, buffer, NULL) == kAudioHardwareNoError,
              "ProcessOutput on the Feed failed");
        Boolean untouched = true;
        for (UInt32 i = 0; i < kCycleFrames * kFeedChannels; ++i) {
            untouched = untouched && buffer[i] == 12345.0f;
        }
        CHECK(untouched, "a declined IO operation modified the buffer");
        ExpectSilence(kClientA, t, kCycleFrames, "after a WriteMix on the Mic");
        CHECK(DRV->BeginIOOperation(gDriver, gDevice[kRoleMic], kClientA, kAudioServerPlugInIOOperationThread, 0, &cycle) == kAudioHardwareNoError, "BeginIOOperation(thread) failed");
        CHECK(DRV->EndIOOperation(gDriver, gDevice[kRoleMic], kClientA, kAudioServerPlugInIOOperationCycle, 0, &cycle) == kAudioHardwareNoError, "EndIOOperation(cycle) failed");
    }

    // The Feed stops while the Mic keeps recording: from the end of the written audio on, the Mic
    // must read silence for as long as it runs - here for 6 seconds, which wraps the ring several
    // times.
    for (int cycle = 0; cycle < 300; ++cycle, t += kCycleFrames) {
        FeedWrite(t, kCycleFrames);
    }
    ExpectSignal(kClientA, 0, t - kCycleFrames, kCycleFrames, "just before the Feed stops");
    const ZeroTimeStamp beforeStop = GetZero(kRoleMic);
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleFeed], kFeedClient) == kAudioHardwareNoError, "StopIO failed on the Feed");
    CHECK(IsRunning(kRoleFeed) == 0 && IsRunning(kRoleMic) == 1, "after stopping the Feed: running flags are wrong");
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleFeed], kFeedClient) == kAudioHardwareNotRunningError, "a second StopIO on the Feed was accepted");
    CHECK(IsRunning(kRoleMic) == 1 && GetZero(kRoleMic).status == kAudioHardwareNoError, "an unbalanced StopIO on the Feed stopped the Mic");
    for (int cycle = 0; cycle < 600; ++cycle, t += kCycleFrames) {
        ExpectSilence(kClientA, t, kCycleFrames, "client A after the Feed stopped");
        ExpectSilence(kClientB, t, kCycleFrames, "client B after the Feed stopped");
    }

    // The Feed comes back: same timeline (the Mic kept the clock alive), audio flows again.
    CHECK(DRV->StartIO(gDriver, gDevice[kRoleFeed], kFeedClient) == kAudioHardwareNoError, "restarting the Feed failed");
    const ZeroTimeStamp afterRestart = GetZero(kRoleFeed);
    CHECK(afterRestart.status == kAudioHardwareNoError && afterRestart.seed == beforeStop.seed && afterRestart.sampleTime >= beforeStop.sampleTime,
          "restarting the Feed disturbed the running clock");
    ExpectSilence(kClientA, t, kCycleFrames, "after the Feed restarted, before it wrote");
    for (int cycle = 0; cycle < 50; ++cycle, t += kCycleFrames) {
        FeedWrite(t, kCycleFrames);
        ExpectSignal(kClientA, 0, t, kCycleFrames, "client A after the Feed restarted");
        ExpectSignal(kClientB, 5, t, kCycleFrames, "client B after the Feed restarted");
    }

    // Everything stops and starts again: a new timeline (new seed, sample time back to zero) on
    // which nothing of the previous session may be audible, although the ring still holds it. The
    // slot map and the clients survive.
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleFeed], kFeedClient) == kAudioHardwareNoError, "StopIO failed on the Feed");
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleMic], kClientA) == kAudioHardwareNoError, "StopIO failed on the Mic");
    CHECK(IsRunning(kRoleFeed) == 0 && IsRunning(kRoleMic) == 0, "still running after both devices stopped");
    CHECK(GetZero(kRoleMic).status == kAudioHardwareNotRunningError && GetZero(kRoleFeed).status == kAudioHardwareNotRunningError, "there still is a clock after both devices stopped");

    CHECK(DRV->StartIO(gDriver, gDevice[kRoleMic], kClientA) == kAudioHardwareNoError, "restarting the Mic failed");
    const ZeroTimeStamp newTimeline = GetZero(kRoleMic);
    CHECK(newTimeline.status == kAudioHardwareNoError && newTimeline.seed != beforeStop.seed && newTimeline.sampleTime == 0.0 && newTimeline.hostTime > beforeStop.hostTime,
          "the restart did not begin a new timeline (seed %llu -> %llu, sample %f)", (unsigned long long)beforeStop.seed, (unsigned long long)newTimeline.seed, newTimeline.sampleTime);
    for (SInt64 old = 0; old < 3 * kOneSecond; old += kCycleFrames) {
        ExpectSilence(kClientA, old, kCycleFrames, "new timeline, before the Feed wrote");
    }
    ExpectSilence(kClientA, t - kCycleFrames, kCycleFrames, "new timeline, at the last position of the old one");
    CHECK(DRV->StartIO(gDriver, gDevice[kRoleFeed], kFeedClient) == kAudioHardwareNoError, "restarting the Feed failed");
    ExpectSlotMap(map, 2, "the slot map after a restart");
    for (SInt64 fresh = 0; fresh < kOneSecond; fresh += kCycleFrames) {
        FeedWrite(fresh, kCycleFrames);
        ExpectSignal(kClientA, 0, fresh, kCycleFrames, "new timeline loopback");
        ExpectSignal(kClientB, 5, fresh, kCycleFrames, "new timeline loopback");
    }

    // Several clients on one device: the device runs until the last one stops.
    CHECK(DRV->StartIO(gDriver, gDevice[kRoleMic], kClientB) == kAudioHardwareNoError, "second client StartIO failed");
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleMic], kClientA) == kAudioHardwareNoError, "first client StopIO failed");
    CHECK(IsRunning(kRoleMic) == 1, "the Mic stopped while a second client is still running");
    CHECK(DRV->StartIO(gDriver, gDevice[kRoleMic], kClientA) == kAudioHardwareNoError, "first client restart failed");
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleMic], kClientB) == kAudioHardwareNoError, "second client StopIO failed");
    CHECK(IsRunning(kRoleMic) == 1, "the Mic is not running after the client shuffle");
}

// The client table: removal, reuse of client IDs, more clients than the driver can tell apart.
// Runs on the timeline left by TestLoopback, where sample times 0 to one second hold the signal
// and the map is { A -> 0, B -> 5 }.
static void TestClients(void)
{
    enum { kPidFill = 7000, kFirstFiller = 1000, kExtraClient = 2000 };
    const SInt64 t = kOneSecond - kCycleFrames;
    const SInt32 map[] = { kPidA, 0, kPidB, 5, kPidFill, 3 };
    ChangeSlotMap(map, 3, "client test map");

    // A removed client hears nothing; the others are not affected.
    ExpectSignal(kClientA, 0, t, kCycleFrames, "client A before removal");
    CHECK(RemoveClient(kRoleMic, kClientA, kPidA) == kAudioHardwareNoError, "removing client A failed");
    ExpectSilence(kClientA, t, kCycleFrames, "client A after removal");
    ExpectSignal(kClientB, 5, t, kCycleFrames, "client B after A was removed");
    CHECK(RemoveClient(kRoleMic, kClientA, kPidA) == kAudioHardwareNoError, "removing client A twice failed");
    CHECK(RemoveClient(kRoleMic, 31337, 1) == kAudioHardwareNoError, "removing a client that never existed failed");
    ExpectSignal(kClientB, 5, t, kCycleFrames, "client B after bogus removals");

    // The client ID is reused by another process: it hears that process's slot.
    CHECK(AddClient(kRoleMic, kClientA, kPidB) == kAudioHardwareNoError, "reusing client A's ID failed");
    ExpectSignal(kClientA, 5, t, kCycleFrames, "client A's ID reused by process B");
    // Announced again without a removal in between: the newer announcement counts.
    CHECK(AddClient(kRoleMic, kClientA, kPidFill) == kAudioHardwareNoError, "re-announcing client A failed");
    ExpectSignal(kClientA, 3, t, kCycleFrames, "client A re-announced for another process");
    CHECK(AddClient(kRoleMic, kClientA, kPidA) == kAudioHardwareNoError, "re-announcing client A failed");
    ExpectSignal(kClientA, 0, t, kCycleFrames, "client A back in its own process");
    ExpectSignal(kClientB, 5, t, kCycleFrames, "client B after the shuffle");

    // Clients without a usable process ID hear nothing, and announcing one forgets what was known.
    CHECK(AddClient(kRoleMic, 40, 0) == kAudioHardwareNoError && AddClient(kRoleMic, 41, -1) == kAudioHardwareNoError, "announcing clients without a process failed");
    ExpectSilence(40, t, kCycleFrames, "a client with process ID 0");
    ExpectSilence(41, t, kCycleFrames, "a client with process ID -1");
    CHECK(AddClient(kRoleMic, 42, kPidA) == kAudioHardwareNoError, "announcing client 42 failed");
    ExpectSignal(42, 0, t, kCycleFrames, "client 42 in process A");
    CHECK(AddClient(kRoleMic, 42, 0) == kAudioHardwareNoError, "re-announcing client 42 failed");
    ExpectSilence(42, t, kCycleFrames, "client 42 re-announced without a process");

    // Clients of the Feed are a different matter: they never change what a Mic client hears.
    CHECK(AddClient(kRoleFeed, kClientA, kPidB) == kAudioHardwareNoError, "announcing a Feed client failed");
    ExpectSignal(kClientA, 0, t, kCycleFrames, "client A after a Feed client took the same ID");
    CHECK(RemoveClient(kRoleFeed, kClientA, kPidB) == kAudioHardwareNoError, "removing the Feed client failed");
    ExpectSignal(kClientA, 0, t, kCycleFrames, "client A after the Feed client with the same ID left");

    // Fill the table: A, B and C are in it, the fillers take the rest. Each filler hears slot 3.
    const int fillers = kMaxClients - 3;
    for (int i = 0; i < fillers; ++i) {
        CHECK(AddClient(kRoleMic, (UInt32)(kFirstFiller + i), kPidFill) == kAudioHardwareNoError, "announcing filler client %d failed", i);
    }
    for (int i = 0; i < fillers; ++i) {
        ExpectSignal((UInt32)(kFirstFiller + i), 3, t, kCycleFrames, "a filler client");
    }
    // One more than fits: accepted, but it hears silence. Nobody else is disturbed.
    CHECK(AddClient(kRoleMic, kExtraClient, kPidFill) == kAudioHardwareNoError, "announcing a client beyond the table failed");
    ExpectSilence(kExtraClient, t, kCycleFrames, "the client that did not fit");
    ExpectSignal(kClientA, 0, t, kCycleFrames, "client A with a full table");
    ExpectSignal(kClientB, 5, t, kCycleFrames, "client B with a full table");
    ExpectSignal((UInt32)(kFirstFiller + fillers - 1), 3, t, kCycleFrames, "the last filler with a full table");
    // A known client can still be updated while the table is full.
    CHECK(AddClient(kRoleMic, kClientB, kPidA) == kAudioHardwareNoError, "updating client B with a full table failed");
    ExpectSignal(kClientB, 0, t, kCycleFrames, "client B updated with a full table");
    CHECK(AddClient(kRoleMic, kClientB, kPidB) == kAudioHardwareNoError, "updating client B with a full table failed");
    // Its removal (it was never stored) must not evict anyone.
    CHECK(RemoveClient(kRoleMic, kExtraClient, kPidFill) == kAudioHardwareNoError, "removing the client that did not fit failed");
    ExpectSignal((UInt32)kFirstFiller, 3, t, kCycleFrames, "the first filler after the extra client left");
    // Once a place is free, it fits.
    CHECK(RemoveClient(kRoleMic, (UInt32)kFirstFiller, kPidFill) == kAudioHardwareNoError, "removing a filler failed");
    ExpectSilence((UInt32)kFirstFiller, t, kCycleFrames, "the removed filler");
    CHECK(AddClient(kRoleMic, kExtraClient, kPidFill) == kAudioHardwareNoError, "announcing the extra client again failed");
    ExpectSignal(kExtraClient, 3, t, kCycleFrames, "the extra client once there was room");

    // Clean up: only A, B and C remain.
    CHECK(RemoveClient(kRoleMic, kExtraClient, kPidFill) == kAudioHardwareNoError, "removing the extra client failed");
    for (int i = 1; i < fillers; ++i) {
        CHECK(RemoveClient(kRoleMic, (UInt32)(kFirstFiller + i), kPidFill) == kAudioHardwareNoError, "removing filler client %d failed", i);
    }
    ExpectSilence((UInt32)(kFirstFiller + 1), t, kCycleFrames, "a filler after cleanup");
    ExpectSignal(kClientA, 0, t, kCycleFrames, "client A after cleanup");
    ExpectSignal(kClientB, 5, t, kCycleFrames, "client B after cleanup");
    ExpectSilence(kClientC, t, kCycleFrames, "client C after cleanup");
}

//==================================================================================================
// Concurrency
//
// Worker threads never use CHECK; they count what they see and the main thread judges afterwards.
// A reader classifies every buffer it gets: each frame has to be silence or the exact signal of
// one of the slots the reader is allowed to hear, and all non-silent frames of one buffer have to
// come from the same slot. Anything else is a bad frame: torn, stale or foreign audio.
//==================================================================================================

enum { kStressCycles = 40000, kStressFrames = 256 };

typedef struct {
    _Atomic SInt64  written;        // sample time up to which the writer has written
    _Atomic int     done;
    SInt64          base;
    _Atomic long    mapChanges;         // how often the map switcher has changed the map so far
    long            wantedMapChanges;   // the writer goes on until there were this many; 0: no switcher
} StressShared;

typedef struct {
    StressShared*   shared;
    unsigned        seed;
    UInt32          client;         // readers: the Mic client they read as
    UInt32          allowedSlots;   // readers: bit mask of the slots this client may ever hear
    SInt64          maxLag;         // readers pick lags in (maxLag - spread, maxLag]
    SInt64          spread;
    Boolean         mustHear;       // readers: the client has a slot at all times, so audio that
                                    // is in the ring must never come out as silence
    long            badFrames;
    long            signalFrames;
    long            silentFrames;
    long            missedFrames;   // silent although mustHear and the audio was there
    long            buffersOfSlot[kSlotCount];
    long            errors;
    long            jumps;          // writer: number of discontinuities it produced
    long            changes;        // map switcher: number of maps it set
    // Readers: the first bad frame, for the failure message.
    SInt64          badTime;        // its sample time
    SInt64          badLag;         // how far behind the writer the buffer was requested
    UInt32          badIndex;       // its index in the buffer
    int             badBufferSlot;  // the slot the buffer was taken to be from, or -1
    Float32         badValue[2];
} StressThread;

// Describes a reader's first bad frame.
static const char* DescribeBad(const StressThread* reader, char text[160])
{
    if (reader->badFrames == 0) {
        snprintf(text, 160, "no bad frames");
    } else {
        snprintf(text, 160, "first: frame %u of the buffer at %lld (%lld behind the writer), values %.0f/%.0f, buffer taken as slot %d",
                 (unsigned)reader->badIndex, (long long)reader->badTime, (long long)reader->badLag, (double)reader->badValue[0],
                 (double)reader->badValue[1], reader->badBufferSlot);
    }
    return text;
}

// Reads one buffer at sample time `t` as the thread's client and classifies it. `availableEnd` is
// the sample time up to which the writer was known to have written before the read began (0 if
// that is not known).
static void StressRead(StressThread* self, SInt64 t, SInt64 availableEnd, UInt64 counter)
{
    Float32 buffer[kStressFrames * kMicChannels];
    const AudioServerPlugInIOCycleInfo info = MakeCycle(counter, kStressFrames, (Float64)t, (Float64)t);
    FillJunk(buffer, kStressFrames * kMicChannels);
    if (DRV->DoIOOperation(gDriver, gDevice[kRoleMic], gStream[kRoleMic], self->client,
                           kAudioServerPlugInIOOperationReadInput, kStressFrames, &info, buffer, NULL) != kAudioHardwareNoError) {
        ++self->errors;
    }
    // Audio that had been written before the read began is still in the ring at its end unless
    // the writer has since come within a ring length (65536 frames) of overwriting it; 60000
    // leaves room for the cycle the writer may be in the middle of.
    const Boolean stillThere = atomic_load(&self->shared->written) - t < 60000;
    int bufferSlot = -1;
    for (UInt32 i = 0; i < kStressFrames; ++i) {
        if (FrameIsSilent(buffer, i)) {
            ++self->silentFrames;
            if (self->mustHear && stillThere && t + i >= self->shared->base && t + i < availableEnd) {
                ++self->missedFrames;
            }
            continue;
        }
        if (bufferSlot < 0) {
            // The first audible frame decides which slot this buffer is from.
            for (int slot = 0; slot < kSlotCount; ++slot) {
                if ((self->allowedSlots & (1u << slot)) != 0 && FrameIsSignal(buffer, i, slot, t + i)) {
                    bufferSlot = slot;
                    ++self->buffersOfSlot[slot];
                    break;
                }
            }
        }
        if (bufferSlot >= 0 && FrameIsSignal(buffer, i, bufferSlot, t + i)) {
            ++self->signalFrames;
        } else {
            if (self->badFrames++ == 0) {
                self->badTime = t;
                self->badLag = atomic_load(&self->shared->written) - t;
                self->badIndex = i;
                self->badBufferSlot = bufferSlot;
                self->badValue[0] = buffer[i * kMicChannels];
                self->badValue[1] = buffer[i * kMicChannels + 1];
            }
        }
    }
}

// The Feed's IO thread. Mostly a steady stream, as from a healthy Feed; if `jumpy`, the stream now
// and then jumps: forward (a skipped cycle, a long stall) or backward (which no host should do: by
// a little, by about one ring, by a lot). None of it may ever make a reader see wrong audio.
static void* StressWriter(void* context)
{
    StressThread* self = context;
    const Boolean jumpy = self->spread != 0;
    Float32 buffer[kStressFrames * kFeedChannels];
    UInt64 counter = 1000000;
    SInt64 t = self->shared->base;
    // A fixed number of cycles, and while maps are being switched as many more as it takes for the
    // switcher to have had its turns: on a machine with few cores that thread may hardly have run
    // by the time the writer is through. Bounded, so a switcher that is stuck fails the test
    // instead of hanging it.
    for (int cycle = 0;
         cycle < kStressCycles || (cycle < kStressCycles * 50
                                   && atomic_load(&self->shared->mapChanges) < self->shared->wantedMapChanges);
         ++cycle) {
        if (jumpy && rand_r(&self->seed) % 97 == 0) {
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
        FillFeed(buffer, t, kStressFrames);
        const AudioServerPlugInIOCycleInfo info = MakeCycle(++counter, kStressFrames, (Float64)t, (Float64)t);
        if (DRV->DoIOOperation(gDriver, gDevice[kRoleFeed], gStream[kRoleFeed], kFeedClient,
                               kAudioServerPlugInIOOperationWriteMix, kStressFrames, &info, buffer, NULL) != kAudioHardwareNoError) {
            ++self->errors;
        }
        t += kStressFrames;
        atomic_store(&self->shared->written, t);
    }
    atomic_store(&self->shared->done, 1);
    return NULL;
}

// A Mic client's IO thread, reading at a random distance behind the writer.
static void* StressReader(void* context)
{
    StressThread* self = context;
    UInt64 counter = 2000000;
    while (!atomic_load(&self->shared->done)) {
        const SInt64 lag = self->maxLag - (SInt64)(rand_r(&self->seed) % (unsigned)self->spread);
        const SInt64 written = atomic_load(&self->shared->written);
        StressRead(self, written - lag, written, ++counter);
    }
    return NULL;
}

// Everything the host does from non-realtime threads while IO runs: starting and stopping IO,
// reading properties, announcing and removing clients.
static void* StressControl(void* context)
{
    StressThread* self = context;
    const AudioObjectPropertyAddress nameAddress = Address(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal);
    const AudioObjectPropertyAddress runningAddress = Address(kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal);
    UInt32 round = 0;
    while (!atomic_load(&self->shared->done)) {
        CFStringRef name = NULL;
        UInt32 running = 0;
        UInt32 used = 0;
        Float64 sampleTime = 0;
        UInt64 hostTime = 0;
        UInt64 seed = 0;
        const UInt32 transient = 3000 + round++ % 40;
        if (AddClient(kRoleMic, transient, kPidC) != kAudioHardwareNoError) {
            ++self->errors;
        }
        if (DRV->StartIO(gDriver, gDevice[kRoleMic], transient) != kAudioHardwareNoError) {
            ++self->errors;
        }
        if (DRV->GetPropertyData(gDriver, gDevice[kRoleMic], 0, &runningAddress, 0, NULL, sizeof(running), &used, &running) != kAudioHardwareNoError || running != 1) {
            ++self->errors;
        }
        if (DRV->GetPropertyData(gDriver, gDevice[kRoleMic], 0, &nameAddress, 0, NULL, sizeof(name), &used, &name) != kAudioHardwareNoError || name == NULL) {
            ++self->errors;
        } else {
            CFRelease(name);
        }
        if (DRV->GetZeroTimeStamp(gDriver, gDevice[kRoleFeed], transient, &sampleTime, &hostTime, &seed) != kAudioHardwareNoError) {
            ++self->errors;
        }
        if (DRV->StopIO(gDriver, gDevice[kRoleMic], transient) != kAudioHardwareNoError) {
            ++self->errors;
        }
        if (RemoveClient(kRoleMic, transient, kPidC) != kAudioHardwareNoError) {
            ++self->errors;
        }
    }
    return NULL;
}

// A writer that jumps around, a reader close behind it, one right where audio expires from the
// ring (65536 frames back, where the writer overwrites what the reader is reading), and the
// control thread.
static void TestConcurrency(void)
{
    const SInt32 map[] = { kPidA, 4, kPidB, 7 };
    ChangeSlotMap(map, 2, "concurrency map");

    StressShared shared = { .base = 100 * (SInt64)kOneSecond };
    atomic_store(&shared.written, shared.base);
    StressThread writer = { .shared = &shared, .seed = 3, .spread = 1 };
    StressThread nearReader = { .shared = &shared, .seed = 1, .client = kClientA, .allowedSlots = 1u << 4, .maxLag = 4096, .spread = 4096 + 512 };
    StressThread farReader = { .shared = &shared, .seed = 2, .client = kClientB, .allowedSlots = 1u << 7, .maxLag = 65536 + 1024, .spread = 2048 };
    StressThread control = { .shared = &shared };
    pthread_t threads[4];

    const UInt64 seedBefore = GetZero(kRoleMic).seed;
    CHECK(pthread_create(&threads[0], NULL, StressReader, &nearReader) == 0, "pthread_create failed");
    CHECK(pthread_create(&threads[1], NULL, StressReader, &farReader) == 0, "pthread_create failed");
    CHECK(pthread_create(&threads[2], NULL, StressControl, &control) == 0, "pthread_create failed");
    CHECK(pthread_create(&threads[3], NULL, StressWriter, &writer) == 0, "pthread_create failed");
    for (int i = 0; i < 4; ++i) {
        pthread_join(threads[i], NULL);
    }

    CHECK(writer.errors == 0 && nearReader.errors == 0 && farReader.errors == 0 && control.errors == 0, "driver calls failed under concurrency: %ld/%ld/%ld/%ld",
          writer.errors, nearReader.errors, farReader.errors, control.errors);
    char text[160];
    CHECK(nearReader.badFrames == 0, "near reader got %ld frames that are neither its slot's signal nor silence (%s)", nearReader.badFrames, DescribeBad(&nearReader, text));
    CHECK(farReader.badFrames == 0, "far reader got %ld frames that are neither its slot's signal nor silence (%s)", farReader.badFrames, DescribeBad(&farReader, text));
    CHECK(nearReader.signalFrames > 0, "near reader never saw the signal");
    CHECK(writer.jumps > 100, "the writer produced only %ld discontinuities", writer.jumps);
    CHECK(IsRunning(kRoleMic) == 1 && IsRunning(kRoleFeed) == 1, "the devices are not running after the stress test");
    CHECK(GetZero(kRoleMic).seed == seedBefore, "the clock was restarted by the stress test");
    printf("  jumping writer: %d writes with %ld jumps; near reader %ld signal / %ld silent / %ld bad frames, far reader %ld signal / %ld silent / %ld bad frames\n",
           kStressCycles, writer.jumps, nearReader.signalFrames, nearReader.silentFrames, nearReader.badFrames,
           farReader.signalFrames, farReader.silentFrames, farReader.badFrames);
}

// Run boundaries. The writer alternates between two positions exactly one ring length (65536
// frames) apart, so every write begins a new run and overwrites precisely the ring slots that hold
// the other position's audio, half of the time moving backwards. Readers hammer both positions.
// This is the worst case for a reader that is in the middle of copying when the run changes.
enum { kPingPongCycles = 400000, kPingPongDistance = 65536 };

static void* PingPongWriter(void* context)
{
    StressThread* self = context;
    Float32 buffer[kStressFrames * kFeedChannels];
    for (int cycle = 0; cycle < kPingPongCycles; ++cycle) {
        // Generating the buffer afresh for every write is what gives readers time to find the
        // previous write in place, like a Feed that works between its IO cycles.
        const SInt64 t = self->shared->base + (SInt64)(cycle & 1) * kPingPongDistance;
        FillFeed(buffer, t, kStressFrames);
        const AudioServerPlugInIOCycleInfo info = MakeCycle((UInt64)cycle + 1, kStressFrames, (Float64)t, (Float64)t);
        if (DRV->DoIOOperation(gDriver, gDevice[kRoleFeed], gStream[kRoleFeed], kFeedClient,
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
    UInt64 counter = 0;
    while (!atomic_load(&self->shared->done)) {
        StressRead(self, self->shared->base + (SInt64)(rand_r(&self->seed) & 1) * kPingPongDistance, 0, ++counter);
    }
    return NULL;
}

static void TestRunBoundaries(void)
{
    // Far beyond anything written so far. The map is still { A -> 4, B -> 7 }.
    StressShared shared = { .base = 400 * (SInt64)kOneSecond };
    StressThread writer = { .shared = &shared };
    StressThread readers[2] = {
        { .shared = &shared, .seed = 5, .client = kClientA, .allowedSlots = 1u << 4 },
        { .shared = &shared, .seed = 6, .client = kClientB, .allowedSlots = 1u << 7 }
    };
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
    char text[2][160];
    CHECK(bad == 0, "readers got %ld frames that are neither their slot's signal nor silence while runs alternated (%s; %s)", bad,
          DescribeBad(&readers[0], text[0]), DescribeBad(&readers[1], text[1]));
    CHECK(signal > 0 && silent > 0, "readers saw %ld signal and %ld silent frames; expected both", signal, silent);
    printf("  run boundaries: %d alternating writes; readers saw %ld signal / %ld silent / %ld bad frames\n", kPingPongCycles,
           signal, silent, bad);

    // The last write was at the upper position: that, and only that, is what is readable now.
    ExpectSilence(kClientA, shared.base, kStressFrames, "lower position after the last alternating write");
    ExpectSignal(kClientA, 4, shared.base + kPingPongDistance, kStressFrames, "upper position after the last alternating write");
}

// The slot map changes while clients read. The switcher cycles through maps that move A between
// slots 1 and 3 and B between slots 2 and 4 (B is also dropped from the map now and then, and the
// order of the entries varies). What a client may see is defined like this: every buffer is, as a
// whole, from one slot that the client's process had in one of the maps (frames the Feed has not
// provided are silence as always), or it is entirely silent. A buffer is never from a slot the
// process was never given, never a blend of two slots, never garbage. Client C, whose process is in
// none of the maps, only ever gets silence.
//
// And a switch is seamless for a process that has a slot both before and after it: A is in every
// map, so audio that is in the ring must never reach A as silence, however the map changes.
static const SInt32 kSwitchMaps[][6] = {
    { kPidA, 1, kPidB, 2, 0, 0 },
    { kPidA, 3, kPidB, 4, 0, 0 },
    { kPidB, 2, kPidA, 1, 0, 0 },
    { kPidA, 3, 0, 0, 0, 0 },
    { 9999, 0, kPidB, 4, kPidA, 1 },
    { 9999, 6, 9998, 5, kPidA, 3 }
};
static const int kSwitchMapPairs[] = { 2, 2, 2, 1, 3, 3 };

static void* MapSwitcher(void* context)
{
    StressThread* self = context;
    SInt32 current[kMaxMapPairs * 2];
    while (!atomic_load(&self->shared->done)) {
        // The first map is already in force when the threads start; continue with the second.
        const size_t index = (size_t)(self->changes + 1) % COUNT(kSwitchMaps);
        if (SetSlotMapBytes(kSwitchMaps[index], (size_t)kSwitchMapPairs[index] * 8) != kAudioHardwareNoError) {
            ++self->errors;
        }
        ++self->changes;
        atomic_store(&self->shared->mapChanges, self->changes);
        // Only this thread sets the map, so reading it back must give what was just set.
        const int count = GetSlotMap(current);
        if (count != kSwitchMapPairs[index] || memcmp(current, kSwitchMaps[index], (size_t)count * 8) != 0) {
            ++self->errors;
        }
        if (self->changes % 16 == 0) {
            usleep(50);     // now and then let the readers see a map for more than an instant
        }
    }
    return NULL;
}

static void TestMapSwitching(void)
{
    StressShared shared = { .base = 600 * (SInt64)kOneSecond, .wantedMapChanges = 2000 };
    atomic_store(&shared.written, shared.base);
    StressThread writer = { .shared = &shared };
    StressThread readers[3] = {
        { .shared = &shared, .seed = 7, .client = kClientA, .allowedSlots = (1u << 1) | (1u << 3), .maxLag = 2048, .spread = 2048, .mustHear = true },
        { .shared = &shared, .seed = 8, .client = kClientB, .allowedSlots = (1u << 2) | (1u << 4), .maxLag = 2048, .spread = 2048 },
        { .shared = &shared, .seed = 9, .client = kClientC, .allowedSlots = 0, .maxLag = 2048, .spread = 2048 }
    };
    StressThread switcher = { .shared = &shared };
    pthread_t threads[5];

    // The readers must never see a map from an earlier test, so the first one is set up front.
    ChangeSlotMap(kSwitchMaps[0], kSwitchMapPairs[0], "first switching map");
    const int notificationsBefore = atomic_load(&gNotifications);
    for (int i = 0; i < 3; ++i) {
        CHECK(pthread_create(&threads[i], NULL, StressReader, &readers[i]) == 0, "pthread_create failed");
    }
    CHECK(pthread_create(&threads[3], NULL, MapSwitcher, &switcher) == 0, "pthread_create failed");
    CHECK(pthread_create(&threads[4], NULL, StressWriter, &writer) == 0, "pthread_create failed");
    for (int i = 0; i < 5; ++i) {
        pthread_join(threads[i], NULL);
    }
    // Every map the switcher set differs from the one before it, so each one is a change.
    atomic_fetch_add(&gExpectedNotifications, (int)switcher.changes);
    CHECK(atomic_load(&gNotifications) - notificationsBefore == (int)switcher.changes, "%ld map changes produced %d notifications", switcher.changes,
          atomic_load(&gNotifications) - notificationsBefore);

    CHECK(writer.errors == 0 && switcher.errors == 0 && readers[0].errors == 0 && readers[1].errors == 0 && readers[2].errors == 0,
          "driver calls failed while the map changed (%ld switcher errors)", switcher.errors);
    CHECK(switcher.changes > 1000, "the map changed only %ld times", switcher.changes);
    char text[160];
    CHECK(readers[0].badFrames == 0, "client A got %ld frames from a slot it never had, from two slots in one buffer, or garbage (%s)", readers[0].badFrames, DescribeBad(&readers[0], text));
    CHECK(readers[1].badFrames == 0, "client B got %ld frames from a slot it never had, from two slots in one buffer, or garbage (%s)", readers[1].badFrames, DescribeBad(&readers[1], text));
    CHECK(readers[2].badFrames == 0 && readers[2].signalFrames == 0, "client C, which never had a slot, got %ld audible frames (%s)", readers[2].badFrames + readers[2].signalFrames, DescribeBad(&readers[2], text));
    CHECK(readers[0].missedFrames == 0, "client A, which has a slot in every map, got silence for %ld frames that were in the ring", readers[0].missedFrames);
    CHECK(readers[0].signalFrames > 1000000, "client A heard only %ld frames", readers[0].signalFrames);
    CHECK(readers[0].buffersOfSlot[1] > 0 && readers[0].buffersOfSlot[3] > 0, "client A heard slot 1 in %ld and slot 3 in %ld buffers; expected both",
          readers[0].buffersOfSlot[1], readers[0].buffersOfSlot[3]);
    CHECK(readers[1].buffersOfSlot[2] > 0 && readers[1].buffersOfSlot[4] > 0, "client B heard slot 2 in %ld and slot 4 in %ld buffers; expected both",
          readers[1].buffersOfSlot[2], readers[1].buffersOfSlot[4]);
    printf("  map switching: %ld map changes; A heard slot 1 in %ld and slot 3 in %ld buffers, B slot 2 in %ld and slot 4 in %ld; %ld bad frames, %ld missed frames\n",
           switcher.changes, readers[0].buffersOfSlot[1], readers[0].buffersOfSlot[3], readers[1].buffersOfSlot[2], readers[1].buffersOfSlot[4],
           readers[0].badFrames + readers[1].badFrames + readers[2].badFrames, readers[0].missedFrames);

    // The map the switcher set last is the one in force.
    const size_t last = (size_t)switcher.changes % COUNT(kSwitchMaps);
    ExpectSlotMap(kSwitchMaps[last], kSwitchMapPairs[last], "the map after the switcher finished");
}

static void StopEverything(void)
{
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleFeed], kFeedClient) == kAudioHardwareNoError, "final StopIO failed on the Feed");
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleMic], kClientA) == kAudioHardwareNoError, "final StopIO failed on the Mic");
    CHECK(IsRunning(kRoleFeed) == 0 && IsRunning(kRoleMic) == 0, "still running at the end");
    CHECK(DRV->StopIO(gDriver, gDevice[kRoleMic], kClientA) == kAudioHardwareNotRunningError, "one StopIO too many was accepted");
    CHECK(RemoveClient(kRoleFeed, kFeedClient, getpid()) == kAudioHardwareNoError, "RemoveDeviceClient failed on the Feed");
    CHECK(RemoveClient(kRoleMic, kClientA, kPidA) == kAudioHardwareNoError, "RemoveDeviceClient failed for client A");
    CHECK(RemoveClient(kRoleMic, kClientB, kPidB) == kAudioHardwareNoError, "RemoveDeviceClient failed for client B");
    CHECK(RemoveClient(kRoleMic, kClientC, kPidC) == kAudioHardwareNoError, "RemoveDeviceClient failed for client C");
    CHECK(SetSlotMapBytes(NULL, 0) == kAudioHardwareNoError, "clearing the slot map at the end failed");
    atomic_fetch_add(&gExpectedNotifications, 1);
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
    for (int role = 0; role < kRoleCount; ++role) {
        printf("  %-16s device %u, stream %u\n", kExpectedUID[role], (unsigned)gDevice[role], (unsigned)gStream[role]);
    }

    printf("[initialize]\n");
    CHECK(DRV->StartIO(gDriver, gDevice[kRoleMic], kClientA) == kAudioHardwareNotReadyError, "StartIO before Initialize was accepted");
    CHECK(DRV->Initialize(gDriver, Null()) != kAudioHardwareNoError, "Initialize accepted a NULL host");
    CHECK(DRV->Initialize(gDriver, &gHost) == kAudioHardwareNoError, "Initialize failed");

    printf("[properties]\n");
    WalkObject(kAudioObjectPlugInObject, kKindPlugIn, kRoleMic, "plug-in");
    WalkObject(gDevice[kRoleMic], kKindDevice, kRoleMic, "Mic device");
    WalkObject(gStream[kRoleMic], kKindStream, kRoleMic, "Mic stream");
    WalkObject(gDevice[kRoleFeed], kKindDevice, kRoleFeed, "Feed device");
    WalkObject(gStream[kRoleFeed], kKindStream, kRoleFeed, "Feed stream");
    TestBadObjects();

    printf("[layout]\n");
    TestLayout();

    printf("[slot map]\n");
    TestSlotMapProperty();

    printf("[io: start/stop and clock]\n");
    TestWillDoIO();
    TestStartStopAndClock();

    printf("[io: loopback]\n");
    TestLoopback();
    TestClients();

    printf("[io: concurrency]\n");
    TestConcurrency();
    TestRunBoundaries();
    TestMapSwitching();

    printf("[shutdown]\n");
    StopEverything();
    CHECK(atomic_load(&gNotifications) == atomic_load(&gExpectedNotifications), "the host got %d slot map notifications for %d changes",
          atomic_load(&gNotifications), atomic_load(&gExpectedNotifications));
    CHECK(atomic_load(&gBadNotifications) == 0, "the driver sent %d notifications about something other than the slot map", atomic_load(&gBadNotifications));
    CHECK(atomic_load(&gOtherHostCalls) == 0, "the driver made %d unexpected calls to the host", atomic_load(&gOtherHostCalls));
    CHECK(DRV->Release(gDriver) == 0, "the driver still has references after the last Release");
    CHECK(DRV->Release(gDriver) == 0, "Release below zero misbehaved");

    printf("%s: %d checks, %d failed\n", gFailures == 0 ? "PASS" : "FAIL", gChecks, gFailures);
    return gFailures == 0 ? 0 : 1;
}
