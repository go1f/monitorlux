/*
 * MLXAudioBridge.c — Lock-free, real-time-safe AUHAL stereo passthrough engine
 * with adaptive drift compensation (~16ms locked latency) and click-free gain slew.
 *
 * SPDX-License-Identifier: MIT
 */

#include "MLXAudioBridge.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define kBridgeChannels        2U
#define kBridgeRingFrames      16384U
#define kBridgeRingMask        (kBridgeRingFrames - 1U)
#define kBridgeMaxFramesSlice  4096U
#define kBridgeTargetFill      768.0   // ~16ms at 48 kHz

struct MLXAudioBridge {
    AudioUnit captureUnit;
    AudioUnit playbackUnit;
    bool      running;

    // Pre-allocated capture scratch buffer (zero allocations on audio thread)
    float*    captureScratch;

    // SPSC lock-free stereo interleaved Float32 ring buffer
    float     ring[kBridgeRingFrames * kBridgeChannels];
    _Atomic uint64_t writeIndex;
    _Atomic uint64_t readIndex;

    // Consumer-owned playback state (only touched by renderCallback when running)
    double    readPos;
    double    smoothedFill;
    float     currentGain;
    bool      primed;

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
    asbd.mBytesPerPacket   = kBridgeChannels * sizeof(float);
    asbd.mFramesPerPacket  = 1;
    asbd.mBytesPerFrame    = kBridgeChannels * sizeof(float);
    asbd.mChannelsPerFrame = kBridgeChannels;
    asbd.mBitsPerChannel   = 32;
    return asbd;
}

static OSStatus captureInputCallback(
    void* inRefCon,
    AudioUnitRenderActionFlags* ioActionFlags,
    const AudioTimeStamp* inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList* ioData
) {
    (void)ioData;
    MLXAudioBridge* b = (MLXAudioBridge*)inRefCon;
    if (b == NULL || b->captureUnit == NULL || b->captureScratch == NULL) {
        return noErr;
    }
    if (inNumberFrames == 0 || inNumberFrames > kBridgeMaxFramesSlice) {
        return noErr;
    }

    AudioBufferList abl;
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = kBridgeChannels;
    abl.mBuffers[0].mDataByteSize   = inNumberFrames * kBridgeChannels * (UInt32)sizeof(float);
    abl.mBuffers[0].mData           = b->captureScratch;

    OSStatus err = AudioUnitRender(b->captureUnit, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &abl);
    if (err != noErr) {
        return noErr;
    }

    uint64_t w = atomic_load_explicit(&b->writeIndex, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&b->readIndex, memory_order_acquire);
    uint64_t used = (w >= r) ? (w - r) : 0;

    // Protect ring from overwriting unread frames
    if (used + inNumberFrames >= (kBridgeRingFrames - 256U)) {
        return noErr;
    }

    uint32_t offset = (uint32_t)(w & kBridgeRingMask);
    uint32_t firstPart = kBridgeRingFrames - offset;
    size_t bytesPerFrame = kBridgeChannels * sizeof(float);

    if (firstPart >= inNumberFrames) {
        memcpy(&b->ring[offset * kBridgeChannels], b->captureScratch, (size_t)inNumberFrames * bytesPerFrame);
    } else {
        uint32_t secondPart = inNumberFrames - firstPart;
        memcpy(&b->ring[offset * kBridgeChannels], b->captureScratch, (size_t)firstPart * bytesPerFrame);
        memcpy(&b->ring[0], &b->captureScratch[firstPart * kBridgeChannels], (size_t)secondPart * bytesPerFrame);
    }

    atomic_store_explicit(&b->writeIndex, w + inNumberFrames, memory_order_release);
    return noErr;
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
    size_t totalBytes = (size_t)inNumberFrames * kBridgeChannels * sizeof(float);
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

    // Severe overrun (e.g., wake from sleep): snap back cleanly to target latency
    if (available > 4096.0) {
        b->readPos = (double)w - kBridgeTargetFill;
        b->smoothedFill = kBridgeTargetFill;
        available = kBridgeTargetFill;
    }

    // Underrun guard: output clean silence and re-prime
    if (available < (double)inNumberFrames + 4.0) {
        memset(out, 0, totalBytes);
        b->readPos = (double)w;
        b->primed = false;
        atomic_store_explicit(&b->readIndex, w, memory_order_release);
        return noErr;
    }

    // Ultra-gentle adaptive rate lock (+/- 0.2% max, completely inaudible, eliminates PLL drift permanently)
    b->smoothedFill = b->smoothedFill * 0.96 + available * 0.04;
    double fillError = b->smoothedFill - kBridgeTargetFill;
    double rate = 1.0 + clampd(fillError * 0.000004, -0.002, 0.002);

    double pos = b->readPos;
    float gain = b->currentGain;
    const float slew = 0.005f; // ~10ms click-free ramp at 48 kHz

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
    b->captureScratch = (float*)calloc(kBridgeMaxFramesSlice * kBridgeChannels, sizeof(float));
    if (b->captureScratch == NULL) {
        free(b);
        return NULL;
    }
    atomic_store_explicit(&b->targetGainBits, f32ToBits(1.0f), memory_order_release);
    b->currentGain = 1.0f;
    return b;
}

void mlx_audio_bridge_destroy(MLXAudioBridge* bridge) {
    if (bridge == NULL) return;
    mlx_audio_bridge_stop(bridge);
    free(bridge->captureScratch);
    bridge->captureScratch = NULL;
    free(bridge);
}

OSStatus mlx_audio_bridge_start(
    MLXAudioBridge* bridge,
    AudioDeviceID inputDeviceID,
    AudioDeviceID outputDeviceID,
    Float64 sampleRate
) {
    if (bridge == NULL || inputDeviceID == kAudioObjectUnknown || outputDeviceID == kAudioObjectUnknown) {
        return kAudioHardwareBadObjectError;
    }
    mlx_audio_bridge_stop(bridge);

    Float64 sr = (sampleRate > 0.0) ? sampleRate : 48000.0;
    AudioStreamBasicDescription fmt = makeCanonicalStereoFormat(sr);
    UInt32 maxFrames = kBridgeMaxFramesSlice;

    // 1. Setup Capture AUHAL (reads loopback Input from MonitorLuxAudio)
    AudioUnit cap = createHALUnit();
    if (cap == NULL) return kAudioHardwareUnspecifiedError;

    UInt32 enable = 1, disable = 0;
    OSStatus err = AudioUnitSetProperty(cap, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enable, sizeof(enable));
    if (err == noErr) err = AudioUnitSetProperty(cap, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disable, sizeof(disable));
    if (err == noErr) err = AudioUnitSetProperty(cap, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &inputDeviceID, sizeof(inputDeviceID));
    if (err == noErr) err = AudioUnitSetProperty(cap, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt, sizeof(fmt));
    if (err == noErr) err = AudioUnitSetProperty(cap, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, sizeof(maxFrames));

    AURenderCallbackStruct inCB = { captureInputCallback, bridge };
    if (err == noErr) err = AudioUnitSetProperty(cap, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &inCB, sizeof(inCB));
    if (err == noErr) err = AudioUnitInitialize(cap);
    if (err != noErr) {
        AudioComponentInstanceDispose(cap);
        return err;
    }

    // 2. Setup Playback AUHAL (writes stereo Float32 to physical external monitor)
    AudioUnit play = createHALUnit();
    if (play == NULL) {
        AudioUnitUninitialize(cap);
        AudioComponentInstanceDispose(cap);
        return kAudioHardwareUnspecifiedError;
    }

    err = AudioUnitSetProperty(play, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enable, sizeof(enable));
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disable, sizeof(disable));
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &outputDeviceID, sizeof(outputDeviceID));
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof(fmt));
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, sizeof(maxFrames));

    AURenderCallbackStruct outCB = { playbackRenderCallback, bridge };
    if (err == noErr) err = AudioUnitSetProperty(play, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &outCB, sizeof(outCB));
    if (err == noErr) err = AudioUnitInitialize(play);
    if (err != noErr) {
        AudioComponentInstanceDispose(play);
        AudioUnitUninitialize(cap);
        AudioComponentInstanceDispose(cap);
        return err;
    }

    memset(bridge->ring, 0, sizeof(bridge->ring));
    atomic_store_explicit(&bridge->writeIndex, 0ULL, memory_order_release);
    atomic_store_explicit(&bridge->readIndex, 0ULL, memory_order_release);
    bridge->readPos = 0.0;
    bridge->smoothedFill = kBridgeTargetFill;
    bridge->primed = false;
    bridge->captureUnit = cap;
    bridge->playbackUnit = play;

    err = AudioOutputUnitStart(cap);
    if (err == noErr) {
        err = AudioOutputUnitStart(play);
    }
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
    if (bridge->playbackUnit != NULL) {
        AudioOutputUnitStop(bridge->playbackUnit);
        AudioUnitUninitialize(bridge->playbackUnit);
        AudioComponentInstanceDispose(bridge->playbackUnit);
        bridge->playbackUnit = NULL;
    }
    if (bridge->captureUnit != NULL) {
        AudioOutputUnitStop(bridge->captureUnit);
        AudioUnitUninitialize(bridge->captureUnit);
        AudioComponentInstanceDispose(bridge->captureUnit);
        bridge->captureUnit = NULL;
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
