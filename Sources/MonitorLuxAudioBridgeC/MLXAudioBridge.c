/*
 * MLXAudioBridge.c — Zero-Permission Output-Only AUHAL Audio Bridge
 *
 * Pulls Float32 stereo frames from MonitorLuxAudio.driver's custom CFPropertyList ('MLXP')
 * on a lightweight background thread (0 Microphone TCC, 0 Accessibility TCC, 0 orange mic dot)
 * and renders to the physical external monitor via an Output-only AUHAL with adaptive
 * fractional-rate PLL drift lock (~16ms latency) and click-free gain/mute ramping.
 *
 * SPDX-License-Identifier: MIT
 */

#include "MLXAudioBridge.h"
#include <CoreFoundation/CoreFoundation.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define kBridgeChannels        2U
#define kBridgeBytesPerFrame   (kBridgeChannels * (UInt32)sizeof(float))
#define kBridgeRingFrames      16384U
#define kBridgeRingMask        (kBridgeRingFrames - 1U)
#define kBridgeMaxFramesSlice  4096U
#define kBridgeTargetFill      768.0   // ~16ms at 48 kHz
#define kPullPropertySelector  0x4D4C5850U // 'MLXP'

struct MLXAudioBridge {
    AudioUnit       playbackUnit;
    AudioDeviceID   proxyDeviceID;
    pthread_t       pullThread;
    bool            pullThreadStarted;
    _Atomic bool    stopRequested;
    bool            running;

    // SPSC lock-free stereo interleaved Float32 ring buffer
    // Producer: pullThreadMain, Consumer: playbackRenderCallback
    float           ring[kBridgeRingFrames * kBridgeChannels];
    _Atomic uint64_t writeIndex;
    _Atomic uint64_t readIndex;
    _Atomic uint64_t pulledFramesTotal;

    // Consumer-owned playback state (only touched by renderCallback when running)
    double          readPos;
    double          smoothedFill;
    float           currentGain;
    bool            primed;

    // Lock-free atomic target gain (Float32 bit-cast)
    _Atomic uint32_t targetGainBits;
};

static inline uint32_t f32ToBits(float f) {
    uint32_t b = 0;
    memcpy(&b, &f, sizeof(b));
    return b;
}

static inline float bitsToF32(uint32_t b) {
    float f = 0.0f;
    memcpy(&f, &b, sizeof(f));
    return f;
}

static inline double clampd(double v, double lo, double hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static AudioStreamBasicDescription makeCanonicalStereoFormat(Float64 sampleRate) {
    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate       = sampleRate;
    asbd.mFormatID         = kAudioFormatLinearPCM;
    asbd.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket   = kBridgeBytesPerFrame;
    asbd.mFramesPerPacket  = 1;
    asbd.mBytesPerFrame    = kBridgeBytesPerFrame;
    asbd.mChannelsPerFrame = kBridgeChannels;
    asbd.mBitsPerChannel   = 32;
    return asbd;
}

static void pushStereoFrames(MLXAudioBridge* b, const float* samples, uint32_t frameCount) {
    if (frameCount == 0 || samples == NULL) return;

    uint64_t w = atomic_load_explicit(&b->writeIndex, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&b->readIndex, memory_order_acquire);
    uint64_t used = (w >= r) ? (w - r) : 0;

    if (used + frameCount >= (kBridgeRingFrames - 256U)) {
        return;
    }

    uint32_t offset = (uint32_t)(w & kBridgeRingMask);
    uint32_t firstPart = kBridgeRingFrames - offset;

    if (firstPart >= frameCount) {
        memcpy(&b->ring[offset * kBridgeChannels], samples, (size_t)frameCount * kBridgeBytesPerFrame);
    } else {
        uint32_t secondPart = frameCount - firstPart;
        memcpy(&b->ring[offset * kBridgeChannels], samples, (size_t)firstPart * kBridgeBytesPerFrame);
        memcpy(&b->ring[0], &samples[firstPart * kBridgeChannels], (size_t)secondPart * kBridgeBytesPerFrame);
    }

    atomic_store_explicit(&b->writeIndex, w + (uint64_t)frameCount, memory_order_release);
    atomic_fetch_add_explicit(&b->pulledFramesTotal, (uint64_t)frameCount, memory_order_relaxed);
}

static void* pullThreadMain(void* arg) {
    MLXAudioBridge* b = (MLXAudioBridge*)arg;
    pthread_setname_np("io.github.go1f.monitorlux.audiopull");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    AudioObjectPropertyAddress pullAddr = {
        kPullPropertySelector,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };

    uint32_t idleStreaks = 0;

    while (!atomic_load_explicit(&b->stopRequested, memory_order_acquire)) {
        CFPropertyListRef plist = NULL;
        UInt32 dataSize = (UInt32)sizeof(CFPropertyListRef);
        OSStatus err = AudioObjectGetPropertyData(b->proxyDeviceID, &pullAddr, 0, NULL, &dataSize, &plist);

        uint32_t pulled = 0;
        if (err == noErr && plist != NULL) {
            if (CFGetTypeID(plist) == CFDataGetTypeID()) {
                CFDataRef data = (CFDataRef)plist;
                CFIndex byteLen = CFDataGetLength(data);
                if (byteLen >= (CFIndex)kBridgeBytesPerFrame) {
                    pulled = (uint32_t)(byteLen / (CFIndex)kBridgeBytesPerFrame);
                    const float* ptr = (const float*)CFDataGetBytePtr(data);
                    pushStereoFrames(b, ptr, pulled);
                }
            }
            CFRelease(plist);
        }

        if (pulled > 0) {
            idleStreaks = 0;
            // Tight ~3.5ms cadence while streaming keeps buffer locked near 16ms
            usleep(3500);
        } else {
            if (idleStreaks < 40) {
                idleStreaks += 1;
                usleep(4500);
            } else {
                // Idle backoff (~18ms) when no audio is playing -> negligible CPU
                usleep(18000);
            }
        }
    }
    return NULL;
}

static OSStatus playbackRenderCallback(
    void* inRefCon,
    AudioUnitRenderActionFlags* ioActionFlags,
    const AudioTimeStamp* inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList* ioData
) {
    (void)ioActionFlags; (void)inTimeStamp; (void)inBusNumber;
    MLXAudioBridge* b = (MLXAudioBridge*)inRefCon;
    if (b == NULL || ioData == NULL || ioData->mNumberBuffers < 1 || ioData->mBuffers[0].mData == NULL) {
        return noErr;
    }

    float* out = (float*)ioData->mBuffers[0].mData;
    size_t totalBytes = (size_t)inNumberFrames * kBridgeBytesPerFrame;
    uint64_t w = atomic_load_explicit(&b->writeIndex, memory_order_acquire);
    float targetGain = bitsToF32(atomic_load_explicit(&b->targetGainBits, memory_order_acquire));

    if (!b->primed) {
        double avail = (double)w - b->readPos;
        if (avail < kBridgeTargetFill) {
            memset(out, 0, totalBytes);
            b->currentGain = targetGain;
            return noErr;
        }
        b->readPos = (double)w - kBridgeTargetFill;
        b->smoothedFill = kBridgeTargetFill;
        b->primed = true;
    }

    double available = (double)w - b->readPos;

    // Severe overrun (e.g. wake from sleep): snap cleanly back to target fill
    if (available > 4096.0) {
        b->readPos = (double)w - kBridgeTargetFill;
        b->smoothedFill = kBridgeTargetFill;
        available = kBridgeTargetFill;
    }

    // Underrun guard: output clean silence and wait to re-prime
    if (available < (double)inNumberFrames + 4.0) {
        memset(out, 0, totalBytes);
        b->readPos = (double)w;
        b->primed = false;
        atomic_store_explicit(&b->readIndex, w, memory_order_release);
        return noErr;
    }

    // Gentle adaptive fractional-rate PLL lock (+/- 0.25% max, inaudible, eliminates clock drift permanently)
    b->smoothedFill = b->smoothedFill * 0.96 + available * 0.04;
    double fillError = b->smoothedFill - kBridgeTargetFill;
    double rate = 1.0 + clampd(fillError * 0.000005, -0.0025, 0.0025);

    double pos = b->readPos;
    float gain = b->currentGain;
    const float slew = 0.005f;

    for (UInt32 i = 0; i < inNumberFrames; ++i) {
        uint64_t idx0 = (uint64_t)pos;
        uint64_t idx1 = idx0 + 1ULL;
        float frac = (float)(pos - (double)idx0);

        uint32_t slot0 = (uint32_t)(idx0 & kBridgeRingMask) * kBridgeChannels;
        uint32_t slot1 = (uint32_t)(idx1 & kBridgeRingMask) * kBridgeChannels;

        float l = b->ring[slot0]     + (b->ring[slot1]     - b->ring[slot0])     * frac;
        float r = b->ring[slot0 + 1] + (b->ring[slot1 + 1] - b->ring[slot0 + 1]) * frac;

        gain += (targetGain - gain) * slew;
        if (gain < 0.00005f && targetGain == 0.0f) {
            gain = 0.0f;
        }

        out[i * kBridgeChannels]     = l * gain;
        out[i * kBridgeChannels + 1] = r * gain;
        pos += rate;
    }

    b->readPos = pos;
    b->currentGain = gain;
    atomic_store_explicit(&b->readIndex, (uint64_t)pos, memory_order_release);
    return noErr;
}

static AudioUnit createHALUnit(void) {
    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.componentType         = kAudioUnitType_Output;
    desc.componentSubType      = kAudioUnitSubType_HALOutput;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (comp == NULL) return NULL;
    AudioUnit unit = NULL;
    if (AudioComponentInstanceNew(comp, &unit) != noErr) return NULL;
    return unit;
}

MLXAudioBridge* mlx_audio_bridge_create(void) {
    MLXAudioBridge* b = (MLXAudioBridge*)calloc(1, sizeof(MLXAudioBridge));
    if (b == NULL) return NULL;
    atomic_store_explicit(&b->targetGainBits, f32ToBits(1.0f), memory_order_release);
    b->currentGain = 1.0f;
    return b;
}

void mlx_audio_bridge_destroy(MLXAudioBridge* bridge) {
    if (bridge == NULL) return;
    mlx_audio_bridge_stop(bridge);
    free(bridge);
}

OSStatus mlx_audio_bridge_start(
    MLXAudioBridge* bridge,
    AudioDeviceID proxyDeviceID,
    AudioDeviceID outputDeviceID,
    Float64 sampleRate
) {
    if (bridge == NULL || proxyDeviceID == kAudioObjectUnknown || outputDeviceID == kAudioObjectUnknown) {
        return kAudioHardwareBadObjectError;
    }
    mlx_audio_bridge_stop(bridge);

    Float64 sr = (sampleRate > 0.0) ? sampleRate : 48000.0;
    AudioStreamBasicDescription fmt = makeCanonicalStereoFormat(sr);
    UInt32 maxFrames = kBridgeMaxFramesSlice;

    // Output-ONLY AUHAL targeting physical external monitor (requires ZERO microphone / accessibility permissions)
    AudioUnit play = createHALUnit();
    if (play == NULL) return kAudioHardwareUnspecifiedError;

    UInt32 enable = 1, disable = 0;
    OSStatus err = AudioUnitSetProperty(play, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enable, sizeof(enable));
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disable, sizeof(disable));
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &outputDeviceID, sizeof(outputDeviceID));
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof(fmt));
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, sizeof(maxFrames));

    AURenderCallbackStruct outCB = { playbackRenderCallback, bridge };
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &outCB, sizeof(outCB));
    if (err == noErr) err = AudioUnitInitialize(play);
    if (err != noErr) {
        AudioComponentInstanceDispose(play);
        return err;
    }

    memset(bridge->ring, 0, sizeof(bridge->ring));
    atomic_store_explicit(&bridge->writeIndex, 0ULL, memory_order_release);
    atomic_store_explicit(&bridge->readIndex, 0ULL, memory_order_release);
    atomic_store_explicit(&bridge->pulledFramesTotal, 0ULL, memory_order_release);
    atomic_store_explicit(&bridge->stopRequested, false, memory_order_release);
    bridge->readPos = 0.0;
    bridge->smoothedFill = kBridgeTargetFill;
    bridge->primed = false;
    bridge->proxyDeviceID = proxyDeviceID;
    bridge->playbackUnit = play;

    if (pthread_create(&bridge->pullThread, NULL, pullThreadMain, bridge) != 0) {
        AudioUnitUninitialize(play);
        AudioComponentInstanceDispose(play);
        bridge->playbackUnit = NULL;
        return kAudioHardwareUnspecifiedError;
    }
    bridge->pullThreadStarted = true;

    err = AudioOutputUnitStart(play);
    if (err != noErr) {
        mlx_audio_bridge_stop(bridge);
        return err;
    }

    bridge->running = true;
    return noErr;
}

void mlx_audio_bridge_stop(MLXAudioBridge* bridge) {
    if (bridge == NULL) return;
    bridge->running = false;
    if (bridge->pullThreadStarted) {
        atomic_store_explicit(&bridge->stopRequested, true, memory_order_release);
        pthread_join(bridge->pullThread, NULL);
        bridge->pullThreadStarted = false;
    }
    if (bridge->playbackUnit != NULL) {
        AudioOutputUnitStop(bridge->playbackUnit);
        AudioUnitUninitialize(bridge->playbackUnit);
        AudioComponentInstanceDispose(bridge->playbackUnit);
        bridge->playbackUnit = NULL;
    }
}

bool mlx_audio_bridge_is_running(MLXAudioBridge* bridge) {
    return bridge != NULL && bridge->running;
}

void mlx_audio_bridge_set_gain(MLXAudioBridge* bridge, float targetGain) {
    if (bridge == NULL) return;
    float clamped = targetGain < 0.0f ? 0.0f : (targetGain > 1.0f ? 1.0f : targetGain);
    atomic_store_explicit(&bridge->targetGainBits, f32ToBits(clamped), memory_order_release);
}

uint64_t mlx_audio_bridge_pulled_frames(MLXAudioBridge* bridge) {
    if (bridge == NULL) return 0;
    return atomic_load_explicit(&bridge->pulledFramesTotal, memory_order_acquire);
}
