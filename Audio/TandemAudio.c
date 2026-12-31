// Tandem's sound driver: an AudioServerPlugIn that coreaudiod loads from
// /Library/Audio/Plug-Ins/HAL/TandemAudio.driver.
//
// It adds two devices that share one ring of audio and one clock:
//   "Tandem Speakers"      an output the user picks in the Sound menu, with volume and mute,
//                           so the volume keys work as with any speakers;
//   "Tandem Speakers Reader" a hidden input. Tandem records it and sends what it hears over the
//                           Thunderbolt cable to the display Mac, which plays it.
// What's written to the output at sample time T is read back from the reader at sample time T.
// The reader's input times are always behind the output's, so the sound is there by then.
//
// 48 kHz, stereo, 32-bit float. No state outside this file; nothing is saved between runs but
// the volume, which coreaudiod keeps itself through the host's storage.

#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <math.h>
#include <stdatomic.h>
#include <string.h>

#pragma mark Objects and constants

enum {
    kObject_PlugIn = kAudioObjectPlugInObject,
    kObject_Output = 2,
    kObject_OutputStream = 3,
    kObject_Volume = 4,
    kObject_Mute = 5,
    kObject_Reader = 6,
    kObject_ReaderStream = 7,
};

#define kOutputUID          "com.tandem.audio.speakers"
#define kReaderUID          "com.tandem.audio.reader"
#define kModelUID           "com.tandem.audio.model"
#define kOutputName         "Tandem Speakers"
#define kReaderName         "Tandem Speakers Reader"
#define kManufacturer       "Tandem"
#define kVolumeStorageKey   CFSTR("volume")

static const Float64 kSampleRate = 48000;
static const UInt32 kChannels = 2;
static const UInt32 kBytesPerFrame = 8;          // two Float32s
/// Frames of audio kept, and the clock's period: 16384 frames, about a third of a second.
#define kRingFrames 16384u
/// Frames reported as the output's latency: about what the trip to the other Mac and its
/// buffer add, so video players can hold the picture back to match (measured, roughly).
static const UInt32 kOutputLatency = 2400;      // 50 ms
static const UInt32 kSafetyOffset = 64;
static const UInt32 kClockDomain = 0x54414e44;  // 'TAND': both devices share it
/// Lowest volume in dB; the slider's bottom is silent.
static const Float32 kMinDB = -64;

/// Custom properties Tandem sets on the output device: dynamic name (e.g. "iMac Headphones",
/// empty restores "Tandem Speakers") and passthrough (unity gain while the display Mac handles volume).
static const AudioObjectPropertySelector kProperty_OutputName  = 0x746e616d; // 'tnam'
static const AudioObjectPropertySelector kProperty_Passthrough = 0x74706173; // 'tpas'

static const AudioServerPlugInCustomPropertyInfo kCustomProperties[] = {
    { kProperty_OutputName,  kAudioServerPlugInCustomPropertyDataTypeCFString,       kAudioServerPlugInCustomPropertyDataTypeNone },
    { kProperty_Passthrough, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
};

#pragma mark State

static AudioServerPlugInHostRef gHost = NULL;
static UInt32 gRefCount = 0;
static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;

/// IO running on each device, and the host time both clocks count from while either runs.
static UInt32 gOutputIO = 0;
static UInt32 gReaderIO = 0;
static UInt64 gAnchor = 0;
static Float64 gTicksPerFrame = 0;

static Float32 gVolume = 1;   // scalar, 0…1
static bool gMuted = false;
static CFStringRef gOutputName = NULL;
static bool gPassthrough = false;

/// The ring, and how far the output has written into it, in sample time.
static Float32 gRing[kRingFrames * 2];
static Float64 gWriteEnd = 0;

#pragma mark Helpers

static Float32 ScalarToDB(Float32 scalar) {
    if (scalar <= 0) return kMinDB;
    Float32 dB = 20 * log10f(scalar * scalar);
    return dB < kMinDB ? kMinDB : (dB > 0 ? 0 : dB);
}

static Float32 DBToScalar(Float32 dB) {
    if (!(dB > kMinDB)) return 0;
    if (dB >= 0) return 1;
    return sqrtf(powf(10, dB / 20));
}

static Float32 Gain(void) {
    if (gMuted) return 0;
    return gPassthrough ? 1 : gVolume * gVolume;
}

static bool IsDevice(AudioObjectID id) { return id == kObject_Output || id == kObject_Reader; }
static bool IsStream(AudioObjectID id) { return id == kObject_OutputStream || id == kObject_ReaderStream; }

static AudioStreamBasicDescription Format(void) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = kBytesPerFrame;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = kBytesPerFrame;
    f.mChannelsPerFrame = kChannels;
    f.mBitsPerChannel = 32;
    return f;
}

/// Writes `value` to `out` if there's room, setting the size written.
#define PUT(type, value) do { \
    if (inDataSize < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
    *(type *)outData = (value); *outDataSize = sizeof(type); return 0; } while (0)

static OSStatus PutIDs(const AudioObjectID *ids, UInt32 count, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    UInt32 n = inDataSize / sizeof(AudioObjectID);
    if (n > count) n = count;
    memcpy(outData, ids, n * sizeof(AudioObjectID));
    *outDataSize = n * sizeof(AudioObjectID);
    return 0;
}

static void Notify(AudioObjectID object, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress address = { selector, scope, kAudioObjectPropertyElementMain };
    if (gHost) gHost->PropertiesChanged(gHost, object, 1, &address);
}

/// Says that the name has changed, and that the device has: macOS's Sound menu listens only for the
/// second, and would otherwise go on showing the old name.
static void NotifyOutputName(void *context) {
    (void)context;
    const AudioObjectPropertyAddress changed[] = {
        { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
        { kAudioDevicePropertyDeviceHasChanged, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
    };
    if (gHost) gHost->PropertiesChanged(gHost, kObject_Output, 2, changed);
}

#pragma mark Plug-in interface

static HRESULT QueryInterface(void *driver, REFIID iid, LPVOID *out);
static ULONG AddRef(void *driver);
static ULONG Release(void *driver);
static OSStatus Initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host);
static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *c, AudioObjectID *out) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) { return 0; }
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) { return 0; }
static OSStatus PerformConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) { return 0; }
static OSStatus AbortConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) { return 0; }
static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a);
static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out);
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out);
static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 size, const void *data);
static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client);
static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client);
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, Float64 *sampleTime, UInt64 *hostTime, UInt64 *seed);
static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, UInt32 op, Boolean *will, Boolean *inPlace);
static OSStatus BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info) { return 0; }
static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info, void *main, void *secondary);
static OSStatus EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info) { return 0; }

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice,
    AddDeviceClient, RemoveDeviceClient, PerformConfigurationChange, AbortConfigurationChange,
    HasProperty, IsPropertySettable, GetPropertyDataSize, GetPropertyData, SetPropertyData,
    StartIO, StopIO, GetZeroTimeStamp, WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriver = &gInterfacePtr;

/// The factory named in Info.plist.
void *TandemAudio_Create(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriver;
}

static HRESULT QueryInterface(void *driver, REFIID iid, LPVOID *out) {
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, iid);
    if (!requested) return kAudioHardwareIllegalOperationError;
    bool ok = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (!ok) return E_NOINTERFACE;
    os_unfair_lock_lock(&gLock);
    gRefCount++;
    os_unfair_lock_unlock(&gLock);
    *out = gDriver;
    return 0;
}

static ULONG AddRef(void *driver) {
    os_unfair_lock_lock(&gLock);
    ULONG n = ++gRefCount;
    os_unfair_lock_unlock(&gLock);
    return n;
}

static ULONG Release(void *driver) {
    os_unfair_lock_lock(&gLock);
    if (gRefCount > 0) gRefCount--;
    ULONG n = gRefCount;
    os_unfair_lock_unlock(&gLock);
    return n;
}

static OSStatus Initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    gHost = host;
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    gTicksPerFrame = (1e9 * (Float64)timebase.denom / (Float64)timebase.numer) / kSampleRate;
    CFPropertyListRef saved = NULL;
    if (host->CopyFromStorage(host, kVolumeStorageKey, &saved) == 0 && saved) {
        if (CFGetTypeID(saved) == CFNumberGetTypeID()) {
            Float32 v;
            if (CFNumberGetValue(saved, kCFNumberFloat32Type, &v) && v >= 0 && v <= 1) gVolume = v;
        }
        CFRelease(saved);
    }
    return 0;
}

#pragma mark Properties

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a) {
    // Needs a qualifier to answer, so asking without one would say no.
    if (id == kObject_PlugIn && a->mSelector == kAudioPlugInPropertyTranslateUIDToDevice) return true;
    UInt32 size;
    return GetPropertyDataSize(d, id, pid, a, 0, NULL, &size) == 0;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    if (!HasProperty(d, id, pid, a)) return kAudioHardwareUnknownPropertyError;
    *out = false;
    if (id == kObject_Volume && (a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue)) *out = true;
    if (id == kObject_Mute && a->mSelector == kAudioBooleanControlPropertyValue) *out = true;
    if (id == kObject_Output && (a->mSelector == kProperty_OutputName || a->mSelector == kProperty_Passthrough)) *out = true;
    if (IsDevice(id) && a->mSelector == kAudioDevicePropertyNominalSampleRate) *out = true;
    if (IsStream(id) && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) *out = true;
    return 0;
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out) {
    if (id == kObject_PlugIn && a->mSelector == kAudioPlugInPropertyTranslateUIDToDevice) { *out = sizeof(AudioObjectID); return 0; }
    if (IsDevice(id) && a->mSelector == kAudioObjectPropertyName) { *out = sizeof(CFStringRef); return 0; }
    if (id == kObject_Output && a->mSelector == kProperty_OutputName) { *out = sizeof(CFStringRef); return 0; }
    if (id == kObject_Output && a->mSelector == kProperty_Passthrough) { *out = sizeof(CFPropertyListRef); return 0; }
    // Asks for the value into a buffer large enough for any of them, and reports the size taken.
    UInt8 scratch[512];
    UInt32 size = 0;
    OSStatus status = GetPropertyData(d, id, pid, a, qs, q, sizeof(scratch), &size, scratch);
    if (status == 0) *out = size;
    return status;
}

static OSStatus GetPlugInProperty(const AudioObjectPropertyAddress *a, const void *q, UInt32 qs, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    static const AudioObjectID devices[] = { kObject_Output, kObject_Reader };
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioPlugInClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kAudioObjectUnknown);
    case kAudioObjectPropertyManufacturer: PUT(CFStringRef, CFSTR(kManufacturer));
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList:
        return PutIDs(devices, 2, inDataSize, outDataSize, outData);
    case kAudioPlugInPropertyBoxList:
        *outDataSize = 0;
        return 0;
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        if (qs != sizeof(CFStringRef) || !q) return kAudioHardwareBadPropertySizeError;
        CFStringRef uid = *(const CFStringRef *)q;
        AudioObjectID found = kAudioObjectUnknown;
        if (uid && CFStringCompare(uid, CFSTR(kOutputUID), 0) == kCFCompareEqualTo) found = kObject_Output;
        if (uid && CFStringCompare(uid, CFSTR(kReaderUID), 0) == kCFCompareEqualTo) found = kObject_Reader;
        PUT(AudioObjectID, found);
    }
    case kAudioPlugInPropertyResourceBundle: PUT(CFStringRef, CFSTR(""));
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus GetDeviceProperty(AudioObjectID id, const AudioObjectPropertyAddress *a, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    bool output = id == kObject_Output;
    AudioObjectPropertyScope scope = a->mScope;
    // The scope a device has streams in: output for the speakers, input for the reader.
    bool inOwnScope = scope == kAudioObjectPropertyScopeGlobal
        || (output && scope == kAudioObjectPropertyScopeOutput) || (!output && scope == kAudioObjectPropertyScopeInput);
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioDeviceClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kObject_PlugIn);
    case kAudioObjectPropertyName:
    case kProperty_OutputName: {
        if (!output && a->mSelector == kProperty_OutputName) return kAudioHardwareUnknownPropertyError;
        if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
        os_unfair_lock_lock(&gLock);
        CFStringRef name = output ? (gOutputName ? gOutputName : CFSTR(kOutputName)) : CFSTR(kReaderName);
        CFRetain(name);
        os_unfair_lock_unlock(&gLock);
        *(CFStringRef *)outData = name;
        *outDataSize = sizeof(CFStringRef);
        return 0;
    }
    case kAudioObjectPropertyManufacturer: PUT(CFStringRef, CFSTR(kManufacturer));
    case kAudioObjectPropertyCustomPropertyInfoList: {
        UInt32 count = output ? (UInt32)(sizeof(kCustomProperties) / sizeof(kCustomProperties[0])) : 0;
        UInt32 n = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
        if (n > count) n = count;
        if (n) memcpy(outData, kCustomProperties, n * sizeof(AudioServerPlugInCustomPropertyInfo));
        *outDataSize = n * sizeof(AudioServerPlugInCustomPropertyInfo);
        return 0;
    }
    case kProperty_Passthrough: {
        if (!output) return kAudioHardwareUnknownPropertyError;
        os_unfair_lock_lock(&gLock);
        CFBooleanRef v = gPassthrough ? kCFBooleanTrue : kCFBooleanFalse;
        os_unfair_lock_unlock(&gLock);
        PUT(CFPropertyListRef, v);
    }
    case kAudioObjectPropertyOwnedObjects: {
        AudioObjectID ids[3]; UInt32 n = 0;
        if (output) {
            if (inOwnScope) ids[n++] = kObject_OutputStream;
            if (inOwnScope) { ids[n++] = kObject_Volume; ids[n++] = kObject_Mute; }
        } else if (inOwnScope) {
            ids[n++] = kObject_ReaderStream;
        }
        return PutIDs(ids, n, inDataSize, outDataSize, outData);
    }
    case kAudioDevicePropertyDeviceUID: PUT(CFStringRef, output ? CFSTR(kOutputUID) : CFSTR(kReaderUID));
    case kAudioDevicePropertyModelUID: PUT(CFStringRef, CFSTR(kModelUID));
    case kAudioDevicePropertyTransportType: PUT(UInt32, kAudioDeviceTransportTypeVirtual);
    case kAudioDevicePropertyRelatedDevices: {
        AudioObjectID self = id;
        return PutIDs(&self, 1, inDataSize, outDataSize, outData);
    }
    case kAudioDevicePropertyClockDomain: PUT(UInt32, kClockDomain);
    case kAudioDevicePropertyDeviceIsAlive: PUT(UInt32, 1);
    case kAudioDevicePropertyDeviceIsRunning: {
        os_unfair_lock_lock(&gLock);
        UInt32 running = output ? gOutputIO > 0 : gReaderIO > 0;
        os_unfair_lock_unlock(&gLock);
        PUT(UInt32, running);
    }
    case kAudioDevicePropertyDeviceCanBeDefaultDevice: PUT(UInt32, output ? 1 : 0);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: PUT(UInt32, output ? 1 : 0);
    case kAudioDevicePropertyIsHidden: PUT(UInt32, output ? 0 : 1);
    case kAudioDevicePropertyLatency: PUT(UInt32, output ? kOutputLatency : 0);
    case kAudioDevicePropertySafetyOffset: PUT(UInt32, kSafetyOffset);
    case kAudioDevicePropertyStreams: {
        AudioObjectID stream = output ? kObject_OutputStream : kObject_ReaderStream;
        return PutIDs(&stream, inOwnScope ? 1 : 0, inDataSize, outDataSize, outData);
    }
    case kAudioObjectPropertyControlList: {
        static const AudioObjectID controls[] = { kObject_Volume, kObject_Mute };
        return PutIDs(controls, output ? 2 : 0, inDataSize, outDataSize, outData);
    }
    case kAudioDevicePropertyNominalSampleRate: PUT(Float64, kSampleRate);
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        AudioValueRange range = { kSampleRate, kSampleRate };
        PUT(AudioValueRange, range);
    }
    case kAudioDevicePropertyZeroTimeStampPeriod: PUT(UInt32, kRingFrames);
    case kAudioDevicePropertyIcon: return kAudioHardwareUnknownPropertyError;
    case kAudioDevicePropertyPreferredChannelsForStereo: {
        if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        ((UInt32 *)outData)[0] = 1; ((UInt32 *)outData)[1] = 2;
        *outDataSize = 2 * sizeof(UInt32);
        return 0;
    }
    case kAudioDevicePropertyPreferredChannelLayout: {
        UInt32 size = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription));
        if (inDataSize < size) return kAudioHardwareBadPropertySizeError;
        AudioChannelLayout *layout = outData;
        memset(layout, 0, size);
        layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
        layout->mNumberChannelDescriptions = kChannels;
        layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
        layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
        *outDataSize = size;
        return 0;
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus GetStreamProperty(AudioObjectID id, const AudioObjectPropertyAddress *a, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    bool output = id == kObject_OutputStream;
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioStreamClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, output ? kObject_Output : kObject_Reader);
    case kAudioObjectPropertyOwnedObjects: *outDataSize = 0; return 0;
    case kAudioStreamPropertyIsActive: PUT(UInt32, 1);
    case kAudioStreamPropertyDirection: PUT(UInt32, output ? 0 : 1);
    case kAudioStreamPropertyTerminalType: PUT(UInt32, output ? kAudioStreamTerminalTypeSpeaker : kAudioStreamTerminalTypeMicrophone);
    case kAudioStreamPropertyStartingChannel: PUT(UInt32, 1);
    case kAudioStreamPropertyLatency: PUT(UInt32, 0);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: PUT(AudioStreamBasicDescription, Format());
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        AudioStreamRangedDescription r = { Format(), { kSampleRate, kSampleRate } };
        PUT(AudioStreamRangedDescription, r);
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus GetControlProperty(AudioObjectID id, const AudioObjectPropertyAddress *a, const void *q, UInt32 qs, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    bool volume = id == kObject_Volume;
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, volume ? kAudioLevelControlClassID : kAudioBooleanControlClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, volume ? kAudioVolumeControlClassID : kAudioMuteControlClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kObject_Output);
    case kAudioObjectPropertyOwnedObjects: *outDataSize = 0; return 0;
    case kAudioControlPropertyScope: PUT(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
    case kAudioControlPropertyElement: PUT(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
    }
    if (volume) {
        switch (a->mSelector) {
        case kAudioLevelControlPropertyScalarValue: {
            os_unfair_lock_lock(&gLock); Float32 v = gVolume; os_unfair_lock_unlock(&gLock);
            PUT(Float32, v);
        }
        case kAudioLevelControlPropertyDecibelValue: {
            os_unfair_lock_lock(&gLock); Float32 v = gVolume; os_unfair_lock_unlock(&gLock);
            PUT(Float32, ScalarToDB(v));
        }
        case kAudioLevelControlPropertyDecibelRange: {
            AudioValueRange r = { kMinDB, 0 };
            PUT(AudioValueRange, r);
        }
        case kAudioLevelControlPropertyConvertScalarToDecibels:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            *(Float32 *)outData = ScalarToDB(*(Float32 *)outData);
            *outDataSize = sizeof(Float32);
            return 0;
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            *(Float32 *)outData = DBToScalar(*(Float32 *)outData);
            *outDataSize = sizeof(Float32);
            return 0;
        }
    } else if (a->mSelector == kAudioBooleanControlPropertyValue) {
        os_unfair_lock_lock(&gLock); UInt32 m = gMuted; os_unfair_lock_unlock(&gLock);
        PUT(UInt32, m);
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    if (!a || !outDataSize || !outData) return kAudioHardwareIllegalOperationError;
    if (id == kObject_PlugIn) return GetPlugInProperty(a, q, qs, inDataSize, outDataSize, outData);
    if (IsDevice(id)) return GetDeviceProperty(id, a, inDataSize, outDataSize, outData);
    if (IsStream(id)) return GetStreamProperty(id, a, inDataSize, outDataSize, outData);
    if (id == kObject_Volume || id == kObject_Mute) return GetControlProperty(id, a, q, qs, inDataSize, outDataSize, outData);
    return kAudioHardwareBadObjectError;
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 size, const void *data) {
    if (!a || !data) return kAudioHardwareIllegalOperationError;
    if (id == kObject_Volume && (a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue)) {
        if (size < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        Float32 v = *(const Float32 *)data;
        v = a->mSelector == kAudioLevelControlPropertyDecibelValue ? DBToScalar(v) : (!(v >= 0) ? 0 : (v > 1 ? 1 : v));
        os_unfair_lock_lock(&gLock);
        bool changed = gVolume != v;
        gVolume = v;
        os_unfair_lock_unlock(&gLock);
        if (changed) {
            Notify(kObject_Volume, kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal);
            Notify(kObject_Volume, kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal);
            CFNumberRef number = CFNumberCreate(NULL, kCFNumberFloat32Type, &v);
            if (number && gHost) gHost->WriteToStorage(gHost, kVolumeStorageKey, number);
            if (number) CFRelease(number);
        }
        return 0;
    }
    if (id == kObject_Mute && a->mSelector == kAudioBooleanControlPropertyValue) {
        if (size < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        bool m = *(const UInt32 *)data != 0;
        os_unfair_lock_lock(&gLock);
        bool changed = gMuted != m;
        gMuted = m;
        os_unfair_lock_unlock(&gLock);
        if (changed) Notify(kObject_Mute, kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal);
        return 0;
    }
    if (id == kObject_Output && a->mSelector == kProperty_OutputName) {
        if (size < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
        CFStringRef s = *(const CFStringRef *)data;
        CFStringRef next = (s && CFGetTypeID(s) == CFStringGetTypeID() && CFStringGetLength(s) > 0) ? CFStringCreateCopy(NULL, s) : NULL;
        os_unfair_lock_lock(&gLock);
        CFStringRef old = gOutputName;
        bool changed = CFStringCompare(old ? old : CFSTR(kOutputName), next ? next : CFSTR(kOutputName), 0) != kCFCompareEqualTo;
        if (changed) { gOutputName = next; next = NULL; }
        os_unfair_lock_unlock(&gLock);
        if (changed) {
            if (old) CFRelease(old);
            dispatch_async_f(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), NULL, NotifyOutputName);
        } else if (next) {
            CFRelease(next);
        }
        return 0;
    }
    if (id == kObject_Output && a->mSelector == kProperty_Passthrough) {
        if (size < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        CFPropertyListRef v = *(const CFPropertyListRef *)data;
        bool p = v && CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)v);
        os_unfair_lock_lock(&gLock);
        gPassthrough = p;
        os_unfair_lock_unlock(&gLock);
        return 0;
    }
    // One sample rate and one format: setting them to what they are is fine.
    if (IsDevice(id) && a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        return size >= sizeof(Float64) && *(const Float64 *)data == kSampleRate ? 0 : kAudioDeviceUnsupportedFormatError;
    }
    if (IsStream(id) && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (size < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *f = data;
        return f->mSampleRate == kSampleRate && f->mChannelsPerFrame == kChannels && f->mFormatID == kAudioFormatLinearPCM
            ? 0 : kAudioDeviceUnsupportedFormatError;
    }
    return kAudioHardwareUnknownPropertyError;
}

#pragma mark IO

static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client) {
    if (!IsDevice(id)) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    if (gOutputIO == 0 && gReaderIO == 0) {
        gAnchor = mach_absolute_time();
        gWriteEnd = 0;
        memset(gRing, 0, sizeof(gRing));
    }
    if (id == kObject_Output) gOutputIO++; else gReaderIO++;
    os_unfair_lock_unlock(&gLock);
    Notify(id, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal);
    return 0;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client) {
    if (!IsDevice(id)) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    if (id == kObject_Output) { if (gOutputIO) gOutputIO--; } else { if (gReaderIO) gReaderIO--; }
    os_unfair_lock_unlock(&gLock);
    Notify(id, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal);
    return 0;
}

/// Both devices tick from the same anchor, so a sample time means the same moment on each.
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, Float64 *sampleTime, UInt64 *hostTime, UInt64 *seed) {
    os_unfair_lock_lock(&gLock);
    UInt64 anchor = gAnchor;
    os_unfair_lock_unlock(&gLock);
    Float64 ticksPerPeriod = gTicksPerFrame * kRingFrames;
    UInt64 now = mach_absolute_time();
    UInt64 periods = now > anchor ? (UInt64)((Float64)(now - anchor) / ticksPerPeriod) : 0;
    *sampleTime = (Float64)(periods * kRingFrames);
    *hostTime = anchor + (UInt64)((Float64)periods * ticksPerPeriod);
    *seed = 1;
    return 0;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, UInt32 op, Boolean *will, Boolean *inPlace) {
    *will = (id == kObject_Output && op == kAudioServerPlugInIOOperationWriteMix)
        || (id == kObject_Reader && op == kAudioServerPlugInIOOperationReadInput);
    *inPlace = true;
    return 0;
}

static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info, void *main, void *secondary) {
    Float32 *buffer = main;
    if (!buffer || frames == 0) return 0;
    if (id == kObject_Output && op == kAudioServerPlugInIOOperationWriteMix) {
        Float64 start = info->mOutputTime.mSampleTime;
        os_unfair_lock_lock(&gLock);
        Float32 gain = Gain();
        // A gap since the last write (nothing played for a while): silence it, so the reader
        // never hears audio from a lap of the ring ago.
        if (start > gWriteEnd) {
            Float64 gap = start - gWriteEnd;
            if (gap > kRingFrames) gap = kRingFrames;
            for (UInt64 t = (UInt64)(start - gap); t < (UInt64)start; t++) {
                UInt32 slot = (UInt32)(t % kRingFrames);
                gRing[slot * 2] = 0; gRing[slot * 2 + 1] = 0;
            }
        }
        for (UInt32 i = 0; i < frames; i++) {
            UInt32 slot = (UInt32)(((UInt64)start + i) % kRingFrames);
            gRing[slot * 2] = buffer[i * 2] * gain;
            gRing[slot * 2 + 1] = buffer[i * 2 + 1] * gain;
        }
        if (start + frames > gWriteEnd) gWriteEnd = start + frames;
        os_unfair_lock_unlock(&gLock);
    } else if (id == kObject_Reader && op == kAudioServerPlugInIOOperationReadInput) {
        Float64 start = info->mInputTime.mSampleTime;
        os_unfair_lock_lock(&gLock);
        Float64 end = gWriteEnd;
        for (UInt32 i = 0; i < frames; i++) {
            Float64 t = start + i;
            if (t >= 0 && t < end && t >= end - kRingFrames) {
                UInt32 slot = (UInt32)((UInt64)t % kRingFrames);
                buffer[i * 2] = gRing[slot * 2];
                buffer[i * 2 + 1] = gRing[slot * 2 + 1];
            } else {
                buffer[i * 2] = 0; buffer[i * 2 + 1] = 0;
            }
        }
        os_unfair_lock_unlock(&gLock);
    }
    return 0;
}
