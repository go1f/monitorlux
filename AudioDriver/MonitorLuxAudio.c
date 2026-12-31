/*
 * MonitorLuxAudio.c — Pure Output-Only, Zero-Permission CoreAudio HAL AudioServerPlugIn
 *
 * Architecture:
 * - Exposes ONLY a stereo Output stream + native Master Volume & Mute controls (ZERO Input streams).
 * - Never triggers macOS Microphone TCC permission, never shows the orange mic indicator,
 *   never hijacks default microphone, and never requires Accessibility / System Protection Override.
 * - Captures mixed Float32 stereo frames in WriteMix into a lock-free monotonic ring buffer and
 *   serves them to MonitorLux.app via CoreAudio's official custom CFPropertyList (CFData) property
 *   ('MLXP'), avoiding all microphone TCC zeroing while remaining 100% sandbox-safe inside coreaudiod.
 *
 * SPDX-License-Identifier: MIT
 */

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

#pragma mark - Constants & Object IDs

#define kPlugIn_BundleID               "io.github.go1f.monitorlux.audio"
#define kDevice_UID                    "io.github.go1f.monitorlux.audio.device"
#define kDevice_ModelUID               "io.github.go1f.monitorlux.audio.model"
#define kDevice_Manufacturer           "MonitorLux"
#define kDevice_DefaultName            "MonitorLux Audio"

// Custom properties exposed on kObjectID_Device:
// 'MLXN' (CFString, settable): updates display name dynamically (e.g. "P275MV MAX (MonitorLux)")
// 'MLXP' (CFPropertyList / CFData, read-only): drains newly mixed Float32 stereo PCM frames
#define kMonitorLuxPropertyDeviceName  'MLXN'
#define kMonitorLuxPropertyAudioPull   'MLXP'

enum {
    kObjectID_PlugIn               = kAudioObjectPlugInObject, // 1
    kObjectID_Device               = 2,
    kObjectID_Stream_Output        = 4,
    kObjectID_Volume_Output_Master = 5,
    kObjectID_Mute_Output_Master   = 6
};

#define kNumChannels               2U
#define kBitsPerChannel            32U
#define kBytesPerFrame             (kNumChannels * (kBitsPerChannel / 8U))
#define kZeroTimeStampPeriod       16384U
#define kRingBufferFrames          32768U
#define kRingBufferMask            (kRingBufferFrames - 1U)
#define kMaxPullFrames             2048U

#define kVolume_MinDB              (-60.0f)
#define kVolume_MaxDB              (0.0f)

static const Float64 kSupportedSampleRates[] = { 44100.0, 48000.0, 96000.0 };
#define kNumSupportedSampleRates   ((UInt32)(sizeof(kSupportedSampleRates) / sizeof(kSupportedSampleRates[0])))

#pragma mark - Driver Global State

static AudioServerPlugInHostRef     gPlugIn_Host = NULL;
static pthread_mutex_t              gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint32_t             gPlugIn_RefCount = 0;

static CFStringRef                  gDevice_Name = NULL;
static uint32_t                     gIOClientCount = 0;
static _Atomic uint32_t             gIOIsRunning = 0;

// Timing (lock-free readable on real-time audio threads)
static mach_timebase_info_data_t    gTimebase = { 1, 1 };
static Float64                      gSampleRate = 48000.0;
static _Atomic uint64_t             gAnchorHostTime = 0;
static _Atomic uint64_t             gHostTicksPerFrameBits = 0;
static _Atomic uint64_t             gClockSeed = 1;

// Native Volume & Mute controls
static _Atomic uint32_t             gVolumeScalarBits = 0;
static _Atomic uint32_t             gIsMuted = 0;

// Lock-free monotonic stereo Float32 SPSC ring buffer (Producer: WriteMix, Consumer: 'MLXP' pull)
static float                        gRingBuffer[kRingBufferFrames * kNumChannels];
static _Atomic uint64_t             gWriteFrames = 0;
static _Atomic uint64_t             gReadFrames  = 0;

static inline uint32_t floatToBits(float f) {
    uint32_t b = 0;
    memcpy(&b, &f, sizeof(b));
    return b;
}

static inline float bitsToFloat(uint32_t b) {
    float f = 0.0f;
    memcpy(&f, &b, sizeof(f));
    return f;
}

static inline uint64_t doubleToBits(double d) {
    uint64_t b = 0;
    memcpy(&b, &d, sizeof(b));
    return b;
}

static inline double bitsToDouble(uint64_t b) {
    double d = 0.0;
    memcpy(&d, &b, sizeof(d));
    return d;
}

static inline float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float scalarToDecibels(float scalar) {
    float s = clampf(scalar, 0.0f, 1.0f);
    return kVolume_MinDB + s * (kVolume_MaxDB - kVolume_MinDB);
}

static inline float decibelsToScalar(float db) {
    float clamped = clampf(db, kVolume_MinDB, kVolume_MaxDB);
    return clampf((clamped - kVolume_MinDB) / (kVolume_MaxDB - kVolume_MinDB), 0.0f, 1.0f);
}

static void updateTimingForSampleRateLocked(Float64 sampleRate) {
    gSampleRate = sampleRate;
    double ticksPerSec = ((double)gTimebase.denom / (double)gTimebase.numer) * 1e9;
    double ticksPerFrame = ticksPerSec / sampleRate;
    atomic_store_explicit(&gHostTicksPerFrameBits, doubleToBits(ticksPerFrame), memory_order_release);
    atomic_store_explicit(&gAnchorHostTime, mach_absolute_time(), memory_order_release);
    atomic_fetch_add_explicit(&gClockSeed, 1ULL, memory_order_acq_rel);
}

static Boolean isSupportedSampleRate(Float64 rate) {
    for (UInt32 i = 0; i < kNumSupportedSampleRates; ++i) {
        if (kSupportedSampleRates[i] == rate) {
            return true;
        }
    }
    return false;
}

static AudioStreamBasicDescription makeStreamFormat(Float64 sampleRate) {
    AudioStreamBasicDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.mSampleRate       = sampleRate;
    desc.mFormatID         = kAudioFormatLinearPCM;
    desc.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    desc.mBytesPerPacket   = kBytesPerFrame;
    desc.mFramesPerPacket  = 1;
    desc.mBytesPerFrame    = kBytesPerFrame;
    desc.mChannelsPerFrame = kNumChannels;
    desc.mBitsPerChannel   = kBitsPerChannel;
    return desc;
}

#pragma mark - Forward Declarations

static HRESULT  MonitorLux_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    MonitorLux_AddRef(void* inDriver);
static ULONG    MonitorLux_Release(void* inDriver);
static OSStatus MonitorLux_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus MonitorLux_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus MonitorLux_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus MonitorLux_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus MonitorLux_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus MonitorLux_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus MonitorLux_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean  MonitorLux_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus MonitorLux_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus MonitorLux_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus MonitorLux_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus MonitorLux_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus MonitorLux_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus MonitorLux_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus MonitorLux_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus MonitorLux_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus MonitorLux_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus MonitorLux_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus MonitorLux_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    MonitorLux_QueryInterface,
    MonitorLux_AddRef,
    MonitorLux_Release,
    MonitorLux_Initialize,
    MonitorLux_CreateDevice,
    MonitorLux_DestroyDevice,
    MonitorLux_AddDeviceClient,
    MonitorLux_RemoveDeviceClient,
    MonitorLux_PerformDeviceConfigurationChange,
    MonitorLux_AbortDeviceConfigurationChange,
    MonitorLux_HasProperty,
    MonitorLux_IsPropertySettable,
    MonitorLux_GetPropertyDataSize,
    MonitorLux_GetPropertyData,
    MonitorLux_SetPropertyData,
    MonitorLux_StartIO,
    MonitorLux_StopIO,
    MonitorLux_GetZeroTimeStamp,
    MonitorLux_WillDoIOOperation,
    MonitorLux_BeginIOOperation,
    MonitorLux_DoIOOperation,
    MonitorLux_EndIOOperation
};

static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;
static AudioServerPlugInDriverRef        gDriverRef          = &gDriverInterfacePtr;

#pragma mark - Factory & IUnknown

__attribute__((visibility("default")))
void* MonitorLuxAudioFactory(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return gDriverRef;
    }
    return NULL;
}

static HRESULT MonitorLux_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) {
        return E_POINTER;
    }
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    Boolean match = (req != NULL) && (CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID));
    if (req != NULL) {
        CFRelease(req);
    }
    if (match) {
        MonitorLux_AddRef(inDriver);
        *outInterface = gDriverRef;
        return S_OK;
    }
    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG MonitorLux_AddRef(void* inDriver) {
    (void)inDriver;
    return (ULONG)(atomic_fetch_add_explicit(&gPlugIn_RefCount, 1U, memory_order_acq_rel) + 1U);
}

static ULONG MonitorLux_Release(void* inDriver) {
    (void)inDriver;
    uint32_t prev = atomic_load_explicit(&gPlugIn_RefCount, memory_order_acquire);
    while (prev > 0 && !atomic_compare_exchange_weak_explicit(&gPlugIn_RefCount, &prev, prev - 1U, memory_order_acq_rel, memory_order_acquire)) {
    }
    return (ULONG)(prev > 0 ? prev - 1U : 0U);
}

#pragma mark - Basic Lifecycle

static OSStatus MonitorLux_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef || inHost == NULL) {
        return kAudioHardwareBadObjectError;
    }
    pthread_mutex_lock(&gStateMutex);
    gPlugIn_Host = inHost;
    mach_timebase_info(&gTimebase);
    if (gDevice_Name == NULL) {
        gDevice_Name = CFStringCreateWithCString(kCFAllocatorDefault, kDevice_DefaultName, kCFStringEncodingUTF8);
    }
    atomic_store_explicit(&gVolumeScalarBits, floatToBits(0.50f), memory_order_release);
    atomic_store_explicit(&gIsMuted, 0U, memory_order_release);
    memset(gRingBuffer, 0, sizeof(gRingBuffer));
    atomic_store_explicit(&gWriteFrames, 0ULL, memory_order_release);
    atomic_store_explicit(&gReadFrames, 0ULL, memory_order_release);
    updateTimingForSampleRateLocked(48000.0);
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus MonitorLux_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus MonitorLux_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus MonitorLux_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inClientInfo;
    return (inDeviceObjectID == kObjectID_Device) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus MonitorLux_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inClientInfo;
    return (inDeviceObjectID == kObjectID_Device) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus MonitorLux_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inChangeInfo;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    Float64 newRate = (Float64)inChangeAction;
    if (!isSupportedSampleRate(newRate)) {
        return kAudioDeviceUnsupportedFormatError;
    }
    pthread_mutex_lock(&gStateMutex);
    updateTimingForSampleRateLocked(newRate);
    memset(gRingBuffer, 0, sizeof(gRingBuffer));
    atomic_store_explicit(&gWriteFrames, 0ULL, memory_order_release);
    atomic_store_explicit(&gReadFrames, 0ULL, memory_order_release);
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus MonitorLux_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return kAudioHardwareNoError;
}

#pragma mark - Property Helpers

static Boolean hasPlugInProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyResourceBundle:
            return (addr->mScope == kAudioObjectPropertyScopeGlobal) && (addr->mElement == kAudioObjectPropertyElementMain);
        default:
            return false;
    }
}

static Boolean hasDeviceProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kMonitorLuxPropertyDeviceName:
        case kMonitorLuxPropertyAudioPull:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockIsStable:
            return (addr->mScope == kAudioObjectPropertyScopeGlobal) && (addr->mElement == kAudioObjectPropertyElementMain);

        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
        case kAudioDevicePropertyStreams:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
            return (addr->mElement == kAudioObjectPropertyElementMain) &&
                   (addr->mScope == kAudioObjectPropertyScopeGlobal ||
                    addr->mScope == kAudioObjectPropertyScopeInput ||
                    addr->mScope == kAudioObjectPropertyScopeOutput);
        default:
            return false;
    }
}

static Boolean hasStreamProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return (addr->mScope == kAudioObjectPropertyScopeGlobal) && (addr->mElement == kAudioObjectPropertyElementMain);
        default:
            return false;
    }
}

static Boolean hasVolumeControlProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyDecibelRange:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            return (addr->mScope == kAudioObjectPropertyScopeGlobal) && (addr->mElement == kAudioObjectPropertyElementMain);
        default:
            return false;
    }
}

static Boolean hasMuteControlProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioBooleanControlPropertyValue:
            return (addr->mScope == kAudioObjectPropertyScopeGlobal) && (addr->mElement == kAudioObjectPropertyElementMain);
        default:
            return false;
    }
}

#pragma mark - Property Dispatch

static Boolean MonitorLux_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL) {
        return false;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:               return hasPlugInProperty(inAddress);
        case kObjectID_Device:               return hasDeviceProperty(inAddress);
        case kObjectID_Stream_Output:        return hasStreamProperty(inAddress);
        case kObjectID_Volume_Output_Master: return hasVolumeControlProperty(inAddress);
        case kObjectID_Mute_Output_Master:   return hasMuteControlProperty(inAddress);
        default:                             return false;
    }
}

static OSStatus MonitorLux_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!MonitorLux_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    *outIsSettable = false;
    switch (inObjectID) {
        case kObjectID_Device:
            if (inAddress->mSelector == kAudioDevicePropertyNominalSampleRate ||
                inAddress->mSelector == kMonitorLuxPropertyDeviceName) {
                *outIsSettable = true;
            }
            break;
        case kObjectID_Stream_Output:
            if (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                inAddress->mSelector == kAudioStreamPropertyPhysicalFormat) {
                *outIsSettable = true;
            }
            break;
        case kObjectID_Volume_Output_Master:
            if (inAddress->mSelector == kAudioLevelControlPropertyScalarValue ||
                inAddress->mSelector == kAudioLevelControlPropertyDecibelValue) {
                *outIsSettable = true;
            }
            break;
        case kObjectID_Mute_Output_Master:
            if (inAddress->mSelector == kAudioBooleanControlPropertyValue) {
                *outIsSettable = true;
            }
            break;
        default:
            break;
    }
    return kAudioHardwareNoError;
}

static OSStatus MonitorLux_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef || inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!MonitorLux_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                    *outDataSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
                case kAudioObjectPropertyManufacturer:
                case kAudioPlugInPropertyResourceBundle:
                    *outDataSize = sizeof(CFStringRef); return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                case kAudioDevicePropertyRelatedDevices:
                    *outDataSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kMonitorLuxPropertyDeviceName:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                    *outDataSize = sizeof(CFStringRef); return kAudioHardwareNoError;
                case kMonitorLuxPropertyAudioPull:
                    *outDataSize = sizeof(CFPropertyListRef); return kAudioHardwareNoError;
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = 2U * sizeof(AudioServerPlugInCustomPropertyInfo); return kAudioHardwareNoError;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput)
                        ? 0U
                        : (3U * sizeof(AudioObjectID));
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyControlList:
                    *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput)
                        ? 0U
                        : (2U * sizeof(AudioObjectID));
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyStreams:
                    *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput)
                        ? 0U
                        : (1U * sizeof(AudioObjectID));
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyClockIsStable:
                    *outDataSize = sizeof(UInt32); return kAudioHardwareNoError;
                case kAudioDevicePropertyNominalSampleRate:
                    *outDataSize = sizeof(Float64); return kAudioHardwareNoError;
                case kAudioDevicePropertyAvailableNominalSampleRates:
                    *outDataSize = kNumSupportedSampleRates * sizeof(AudioValueRange); return kAudioHardwareNoError;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput)
                        ? 0U
                        : (2U * sizeof(UInt32));
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyPreferredChannelLayout:
                    *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput)
                        ? 0U
                        : (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kNumChannels * sizeof(AudioChannelDescription));
                    return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                    *outDataSize = sizeof(UInt32); return kAudioHardwareNoError;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    *outDataSize = sizeof(AudioStreamBasicDescription); return kAudioHardwareNoError;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    *outDataSize = kNumSupportedSampleRates * sizeof(AudioStreamRangedDescription); return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Volume_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                    *outDataSize = sizeof(UInt32); return kAudioHardwareNoError;
                case kAudioLevelControlPropertyScalarValue:
                case kAudioLevelControlPropertyDecibelValue:
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    *outDataSize = sizeof(Float32); return kAudioHardwareNoError;
                case kAudioLevelControlPropertyDecibelRange:
                    *outDataSize = sizeof(AudioValueRange); return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Mute_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioBooleanControlPropertyValue:
                    *outDataSize = sizeof(UInt32); return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        default:
            return kAudioHardwareBadObjectError;
    }
}

static CFDataRef drainAudioFramesToCFData(void) {
    uint64_t w = atomic_load_explicit(&gWriteFrames, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&gReadFrames, memory_order_relaxed);
    if (w <= r) {
        return CFDataCreate(kCFAllocatorDefault, NULL, 0);
    }

    uint64_t avail = w - r;
    if (avail > (kRingBufferFrames - 2048U)) {
        // Consumer fell far behind (e.g. sleep/wake) — snap to recent frames cleanly
        r = w - 1024ULL;
        avail = 1024ULL;
    }

    uint32_t count = (avail > kMaxPullFrames) ? kMaxPullFrames : (uint32_t)avail;
    float tmp[kMaxPullFrames * kNumChannels];
    uint32_t offset = (uint32_t)(r & kRingBufferMask);
    uint32_t firstPart = kRingBufferFrames - offset;

    if (firstPart >= count) {
        memcpy(tmp, &gRingBuffer[offset * kNumChannels], (size_t)count * kBytesPerFrame);
    } else {
        uint32_t secondPart = count - firstPart;
        memcpy(tmp, &gRingBuffer[offset * kNumChannels], (size_t)firstPart * kBytesPerFrame);
        memcpy(&tmp[firstPart * kNumChannels], &gRingBuffer[0], (size_t)secondPart * kBytesPerFrame);
    }

    atomic_store_explicit(&gReadFrames, r + (uint64_t)count, memory_order_release);
    return CFDataCreate(kCFAllocatorDefault, (const UInt8*)tmp, (CFIndex)((size_t)count * kBytesPerFrame));
}

static OSStatus MonitorLux_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL || outDataSize == NULL || outData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!MonitorLux_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioPlugInClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR(kDevice_Manufacturer);
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioPlugInPropertyTranslateUIDToDevice: {
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    if (inQualifierDataSize < sizeof(CFStringRef) || inQualifierData == NULL) return kAudioHardwareBadPropertySizeError;
                    CFStringRef q = *((const CFStringRef*)inQualifierData);
                    if (q != NULL && CFEqual(q, CFSTR(kDevice_UID))) {
                        *((AudioObjectID*)outData) = kObjectID_Device;
                    } else {
                        *((AudioObjectID*)outData) = kAudioObjectUnknown;
                    }
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                }
                case kAudioPlugInPropertyResourceBundle:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR("");
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioDeviceClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_PlugIn;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyName:
                case kMonitorLuxPropertyDeviceName: {
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    CFStringRef name = gDevice_Name ? CFRetain(gDevice_Name) : CFSTR(kDevice_DefaultName);
                    pthread_mutex_unlock(&gStateMutex);
                    *((CFStringRef*)outData) = name;
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                }
                case kMonitorLuxPropertyAudioPull: {
                    if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFPropertyListRef*)outData) = drainAudioFramesToCFData();
                    *outDataSize = sizeof(CFPropertyListRef);
                    return kAudioHardwareNoError;
                }
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR(kDevice_Manufacturer);
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyCustomPropertyInfoList: {
                    AudioServerPlugInCustomPropertyInfo list[2] = {
                        { kMonitorLuxPropertyDeviceName, kAudioServerPlugInCustomPropertyDataTypeCFString,       kAudioServerPlugInCustomPropertyDataTypeNone },
                        { kMonitorLuxPropertyAudioPull,  kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone }
                    };
                    UInt32 maxItems = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
                    UInt32 toCopy = 2U < maxItems ? 2U : maxItems;
                    memcpy(outData, list, toCopy * sizeof(AudioServerPlugInCustomPropertyInfo));
                    *outDataSize = toCopy * sizeof(AudioServerPlugInCustomPropertyInfo);
                    return kAudioHardwareNoError;
                }
                case kAudioObjectPropertyOwnedObjects: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    AudioObjectID objs[3] = { kObjectID_Stream_Output, kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master };
                    UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
                    UInt32 toCopy = 3U < maxItems ? 3U : maxItems;
                    memcpy(outData, objs, toCopy * sizeof(AudioObjectID));
                    *outDataSize = toCopy * sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                }
                case kAudioObjectPropertyControlList: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    AudioObjectID ctrls[2] = { kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master };
                    UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
                    UInt32 toCopy = 2U < maxItems ? 2U : maxItems;
                    memcpy(outData, ctrls, toCopy * sizeof(AudioObjectID));
                    *outDataSize = toCopy * sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                }
                case kAudioDevicePropertyDeviceUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR(kDevice_UID);
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyModelUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = CFSTR(kDevice_ModelUID);
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyTransportType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kAudioDeviceTransportTypeVirtual;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyRelatedDevices:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 0;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyClockIsStable:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyDeviceIsRunning:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = atomic_load_explicit(&gIOIsRunning, memory_order_acquire) ? 1U : 0U;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0U : 1U;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyStreams: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Stream_Output;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                }
                case kAudioDevicePropertyNominalSampleRate:
                    if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *((Float64*)outData) = gSampleRate;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float64);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyAvailableNominalSampleRates: {
                    UInt32 maxItems = inDataSize / sizeof(AudioValueRange);
                    UInt32 toCopy = kNumSupportedSampleRates < maxItems ? kNumSupportedSampleRates : maxItems;
                    AudioValueRange* ranges = (AudioValueRange*)outData;
                    for (UInt32 i = 0; i < toCopy; ++i) {
                        ranges[i].mMinimum = kSupportedSampleRates[i];
                        ranges[i].mMaximum = kSupportedSampleRates[i];
                    }
                    *outDataSize = toCopy * sizeof(AudioValueRange);
                    return kAudioHardwareNoError;
                }
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    if (inDataSize < 2U * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    ((UInt32*)outData)[0] = 1;
                    ((UInt32*)outData)[1] = 2;
                    *outDataSize = 2U * sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyPreferredChannelLayout: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    UInt32 needed = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kNumChannels * sizeof(AudioChannelDescription));
                    if (inDataSize < needed) return kAudioHardwareBadPropertySizeError;
                    AudioChannelLayout* layout = (AudioChannelLayout*)outData;
                    memset(layout, 0, needed);
                    layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                    layout->mChannelBitmap = 0;
                    layout->mNumberChannelDescriptions = kNumChannels;
                    layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
                    layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
                    *outDataSize = needed;
                    return kAudioHardwareNoError;
                }
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kZeroTimeStampPeriod;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioStreamClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyIsActive:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyDirection:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 0; // Output
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyTerminalType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kAudioStreamTerminalTypeSpeaker;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyStartingChannel:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyLatency:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 0;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *((AudioStreamBasicDescription*)outData) = makeStreamFormat(gSampleRate);
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(AudioStreamBasicDescription);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats: {
                    UInt32 maxItems = inDataSize / sizeof(AudioStreamRangedDescription);
                    UInt32 toCopy = kNumSupportedSampleRates < maxItems ? kNumSupportedSampleRates : maxItems;
                    AudioStreamRangedDescription* descs = (AudioStreamRangedDescription*)outData;
                    for (UInt32 i = 0; i < toCopy; ++i) {
                        descs[i].mFormat = makeStreamFormat(kSupportedSampleRates[i]);
                        descs[i].mSampleRateRange.mMinimum = kSupportedSampleRates[i];
                        descs[i].mSampleRateRange.mMaximum = kSupportedSampleRates[i];
                    }
                    *outDataSize = toCopy * sizeof(AudioStreamRangedDescription);
                    return kAudioHardwareNoError;
                }
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Volume_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioLevelControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioVolumeControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioControlPropertyScope:
                    if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectPropertyScope*)outData) = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope);
                    return kAudioHardwareNoError;
                case kAudioControlPropertyElement:
                    if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectPropertyElement*)outData) = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement);
                    return kAudioHardwareNoError;
                case kAudioLevelControlPropertyScalarValue:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    *((Float32*)outData) = bitsToFloat(atomic_load_explicit(&gVolumeScalarBits, memory_order_acquire));
                    *outDataSize = sizeof(Float32);
                    return kAudioHardwareNoError;
                case kAudioLevelControlPropertyDecibelValue:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    *((Float32*)outData) = scalarToDecibels(bitsToFloat(atomic_load_explicit(&gVolumeScalarBits, memory_order_acquire)));
                    *outDataSize = sizeof(Float32);
                    return kAudioHardwareNoError;
                case kAudioLevelControlPropertyDecibelRange: {
                    if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
                    AudioValueRange r = { kVolume_MinDB, kVolume_MaxDB };
                    *((AudioValueRange*)outData) = r;
                    *outDataSize = sizeof(AudioValueRange);
                    return kAudioHardwareNoError;
                }
                case kAudioLevelControlPropertyConvertScalarToDecibels: {
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    Float32 scalar = *((Float32*)outData);
                    *((Float32*)outData) = scalarToDecibels(scalar);
                    *outDataSize = sizeof(Float32);
                    return kAudioHardwareNoError;
                }
                case kAudioLevelControlPropertyConvertDecibelsToScalar: {
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    Float32 db = *((Float32*)outData);
                    *((Float32*)outData) = decibelsToScalar(db);
                    *outDataSize = sizeof(Float32);
                    return kAudioHardwareNoError;
                }
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Mute_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioBooleanControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioMuteControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioControlPropertyScope:
                    if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectPropertyScope*)outData) = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope);
                    return kAudioHardwareNoError;
                case kAudioControlPropertyElement:
                    if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectPropertyElement*)outData) = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement);
                    return kAudioHardwareNoError;
                case kAudioBooleanControlPropertyValue:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = atomic_load_explicit(&gIsMuted, memory_order_acquire) ? 1U : 0U;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus MonitorLux_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef || inAddress == NULL || inData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    switch (inObjectID) {
        case kObjectID_Device:
            if (inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
                if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
                Float64 newRate = *((const Float64*)inData);
                if (!isSupportedSampleRate(newRate)) return kAudioDeviceUnsupportedFormatError;
                pthread_mutex_lock(&gStateMutex);
                Float64 oldRate = gSampleRate;
                AudioServerPlugInHostRef host = gPlugIn_Host;
                pthread_mutex_unlock(&gStateMutex);
                if (newRate != oldRate && host != NULL) {
                    return host->RequestDeviceConfigurationChange(host, kObjectID_Device, (UInt64)newRate, NULL);
                }
                return kAudioHardwareNoError;
            }
            if (inAddress->mSelector == kMonitorLuxPropertyDeviceName) {
                if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                CFStringRef incoming = *((const CFStringRef*)inData);
                if (incoming == NULL || CFStringGetLength(incoming) == 0) return kAudioHardwareIllegalOperationError;
                pthread_mutex_lock(&gStateMutex);
                if (gDevice_Name != NULL) CFRelease(gDevice_Name);
                gDevice_Name = CFStringCreateCopy(kCFAllocatorDefault, incoming);
                AudioServerPlugInHostRef host = gPlugIn_Host;
                pthread_mutex_unlock(&gStateMutex);
                if (host != NULL) {
                    AudioObjectPropertyAddress changed[2] = {
                        { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                        { kMonitorLuxPropertyDeviceName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
                    };
                    host->PropertiesChanged(host, kObjectID_Device, 2, changed);
                }
                return kAudioHardwareNoError;
            }
            return kAudioHardwareUnsupportedOperationError;

        case kObjectID_Stream_Output:
            if (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                inAddress->mSelector == kAudioStreamPropertyPhysicalFormat) {
                if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
                const AudioStreamBasicDescription* req = (const AudioStreamBasicDescription*)inData;
                if (req->mFormatID != kAudioFormatLinearPCM ||
                    req->mChannelsPerFrame != kNumChannels ||
                    req->mBitsPerChannel != kBitsPerChannel ||
                    !isSupportedSampleRate(req->mSampleRate)) {
                    return kAudioDeviceUnsupportedFormatError;
                }
                pthread_mutex_lock(&gStateMutex);
                Float64 oldRate = gSampleRate;
                AudioServerPlugInHostRef host = gPlugIn_Host;
                pthread_mutex_unlock(&gStateMutex);
                if (req->mSampleRate != oldRate && host != NULL) {
                    return host->RequestDeviceConfigurationChange(host, kObjectID_Device, (UInt64)req->mSampleRate, NULL);
                }
                return kAudioHardwareNoError;
            }
            return kAudioHardwareUnsupportedOperationError;

        case kObjectID_Volume_Output_Master: {
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            float newScalar = 0.0f;
            if (inAddress->mSelector == kAudioLevelControlPropertyScalarValue) {
                newScalar = clampf(*((const Float32*)inData), 0.0f, 1.0f);
            } else if (inAddress->mSelector == kAudioLevelControlPropertyDecibelValue) {
                newScalar = decibelsToScalar(*((const Float32*)inData));
            } else {
                return kAudioHardwareUnsupportedOperationError;
            }
            uint32_t newBits = floatToBits(newScalar);
            uint32_t oldBits = atomic_exchange_explicit(&gVolumeScalarBits, newBits, memory_order_acq_rel);
            if (oldBits != newBits) {
                pthread_mutex_lock(&gStateMutex);
                AudioServerPlugInHostRef host = gPlugIn_Host;
                pthread_mutex_unlock(&gStateMutex);
                if (host != NULL) {
                    AudioObjectPropertyAddress changed[2] = {
                        { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                        { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
                    };
                    host->PropertiesChanged(host, kObjectID_Volume_Output_Master, 2, changed);
                }
            }
            return kAudioHardwareNoError;
        }

        case kObjectID_Mute_Output_Master: {
            if (inAddress->mSelector != kAudioBooleanControlPropertyValue) {
                return kAudioHardwareUnsupportedOperationError;
            }
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            uint32_t newMuted = (*((const UInt32*)inData) != 0U) ? 1U : 0U;
            uint32_t oldMuted = atomic_exchange_explicit(&gIsMuted, newMuted, memory_order_acq_rel);
            if (oldMuted != newMuted) {
                pthread_mutex_lock(&gStateMutex);
                AudioServerPlugInHostRef host = gPlugIn_Host;
                pthread_mutex_unlock(&gStateMutex);
                if (host != NULL) {
                    AudioObjectPropertyAddress changed = {
                        kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
                    };
                    host->PropertiesChanged(host, kObjectID_Mute_Output_Master, 1, &changed);
                }
            }
            return kAudioHardwareNoError;
        }

        default:
            return kAudioHardwareBadObjectError;
    }
}

#pragma mark - IO Operations (Real-Time Lock-Free Output Only)

static OSStatus MonitorLux_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    AudioServerPlugInHostRef notifyHost = NULL;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClientCount == 0) {
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
        atomic_store_explicit(&gWriteFrames, 0ULL, memory_order_release);
        atomic_store_explicit(&gReadFrames, 0ULL, memory_order_release);
        atomic_store_explicit(&gAnchorHostTime, mach_absolute_time(), memory_order_release);
        atomic_store_explicit(&gIOIsRunning, 1U, memory_order_release);
        notifyHost = gPlugIn_Host;
    }
    gIOClientCount += 1;
    pthread_mutex_unlock(&gStateMutex);
    if (notifyHost != NULL) {
        AudioObjectPropertyAddress changed = {
            kAudioDevicePropertyDeviceIsRunning,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        notifyHost->PropertiesChanged(notifyHost, kObjectID_Device, 1, &changed);
    }
    return kAudioHardwareNoError;
}

static OSStatus MonitorLux_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    AudioServerPlugInHostRef notifyHost = NULL;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClientCount > 0) {
        gIOClientCount -= 1;
        if (gIOClientCount == 0) {
            atomic_store_explicit(&gIOIsRunning, 0U, memory_order_release);
            atomic_store_explicit(&gWriteFrames, 0ULL, memory_order_release);
            atomic_store_explicit(&gReadFrames, 0ULL, memory_order_release);
            memset(gRingBuffer, 0, sizeof(gRingBuffer));
            notifyHost = gPlugIn_Host;
        }
    }
    pthread_mutex_unlock(&gStateMutex);
    if (notifyHost != NULL) {
        AudioObjectPropertyAddress changed = {
            kAudioDevicePropertyDeviceIsRunning,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        notifyHost->PropertiesChanged(notifyHost, kObjectID_Device, 1, &changed);
    }
    return kAudioHardwareNoError;
}

static OSStatus MonitorLux_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    uint64_t currentHost = mach_absolute_time();
    uint64_t anchor      = atomic_load_explicit(&gAnchorHostTime, memory_order_acquire);
    double ticksPerFrame = bitsToDouble(atomic_load_explicit(&gHostTicksPerFrameBits, memory_order_acquire));
    uint64_t seed        = atomic_load_explicit(&gClockSeed, memory_order_acquire);

    if (currentHost < anchor || ticksPerFrame <= 0.0) {
        *outSampleTime = 0.0;
        *outHostTime   = anchor;
        *outSeed       = seed;
        return kAudioHardwareNoError;
    }

    double ticksPerPeriod = ticksPerFrame * (double)kZeroTimeStampPeriod;
    uint64_t periods = (uint64_t)((double)(currentHost - anchor) / ticksPerPeriod);
    *outSampleTime = (Float64)(periods * (uint64_t)kZeroTimeStampPeriod);
    *outHostTime   = anchor + (uint64_t)((double)periods * ticksPerPeriod);
    *outSeed       = seed;
    return kAudioHardwareNoError;
}

static OSStatus MonitorLux_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    Boolean willDo = (inOperationID == kAudioServerPlugInIOOperationWriteMix);
    if (outWillDo != NULL)        *outWillDo = willDo;
    if (outWillDoInPlace != NULL) *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus MonitorLux_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

static OSStatus MonitorLux_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer) {
    (void)inStreamObjectID; (void)inClientID; (void)inIOCycleInfo; (void)ioSecondaryBuffer;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device || ioMainBuffer == NULL) {
        return kAudioHardwareBadObjectError;
    }

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        const float* buf = (const float*)ioMainBuffer;
        uint64_t w = atomic_load_explicit(&gWriteFrames, memory_order_relaxed);
        uint32_t offset = (uint32_t)(w & kRingBufferMask);
        uint32_t firstPart = kRingBufferFrames - offset;

        if (firstPart >= inIOBufferFrameSize) {
            memcpy(&gRingBuffer[offset * kNumChannels], buf, (size_t)inIOBufferFrameSize * kBytesPerFrame);
        } else {
            uint32_t secondPart = inIOBufferFrameSize - firstPart;
            memcpy(&gRingBuffer[offset * kNumChannels], buf, (size_t)firstPart * kBytesPerFrame);
            memcpy(&gRingBuffer[0], &buf[firstPart * kNumChannels], (size_t)secondPart * kBytesPerFrame);
        }
        atomic_store_explicit(&gWriteFrames, w + (uint64_t)inIOBufferFrameSize, memory_order_release);
    }

    return kAudioHardwareNoError;
}

static OSStatus MonitorLux_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}
