/*
 * MLXAudioBridge.c — Zero-Permission Bit-Perfect Output-Only AUHAL Audio Bridge
 *
 * Features:
 * - Pulls Float32 stereo frames from MonitorLuxAudio.driver's custom CFPropertyList ('MLXP')
 *   with 0 Microphone TCC, 0 Accessibility TCC, and 0 orange mic dot.
 * - Deadband-locked 1:1 integer bit-perfect passthrough inside ±12ms around a 32ms target
 *   fill (1536 frames @ 48 kHz) with Schmitt-trigger hysteresis and exact integer landing
 *   to eliminate FM flutter limit cycles and maximize bit-perfect playback time.
 * - 512-phase × 8-tap Blackman-windowed sinc interpolation with [-1, +1] output clamping
 *   when compensating real clock drift, preventing HF rolloff and transient overshoot clipping.
 * - Direct AudioDeviceCreateIOProcID output fast-path when physical output stream is already
 *   canonical 2ch Float32 interleaved at matching sample rate (falls back to Mastering AUHAL).
 * - Click-free fade-in / fade-out envelopes on prime, underrun, gain ramp, and idle stop.
 * - Event-driven sleep via kAudioDevicePropertyDeviceIsRunningSomewhere ('gone') plus
 *   3-second silence auto-pause and 10ms active pull cadence for near-zero idle CPU.
 *
 * SPDX-License-Identifier: MIT
 */

#include "MLXAudioBridge.h"
#include <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <unistd.h>

#define kBridgeChannels          MLX_BRIDGE_CHANNELS
#define kBridgeBytesPerFrame     (kBridgeChannels * (UInt32)sizeof(float))
#define kBridgeRingFrames        MLX_BRIDGE_RING_FRAMES
#define kBridgeRingMask          MLX_BRIDGE_RING_MASK
#define kBridgeMaxFramesSlice    4096U
#define kPullPropertySelector    0x4D4C5850U // 'MLXP'
#define kFadeInSamples           128U
#define kFadeOutSamples          64U
#define kActivePullIntervalUs    10000U      // 10ms (~95 IPC/s aligned with 512-frame DP blocks)
#define kSilentPullIntervalUs    25000U      // 25ms when client open but sending pure silence
#define kMaxPulledBatchFrames    2048U       // matches driver kMaxPullFrames
#define kTailGraceSeconds        1.5
#define kSilencePauseSeconds     3.0
#define kSilenceThreshold        1e-7f
#define kSincTaps                8U
#define kSincTablePhases         512U

static float gSincTable[kSincTablePhases + 1U][kSincTaps];
static pthread_once_t gSincTableOnce = PTHREAD_ONCE_INIT;

static void initSincTable(void) {
    for (uint32_t p = 0; p <= kSincTablePhases; ++p) {
        double t = (double)p / (double)kSincTablePhases;
        double sum = 0.0;
        double tmp[kSincTaps];
        for (uint32_t j = 0; j < kSincTaps; ++j) {
            int k = (int)j - 3; // taps -3..+4
            double x = (double)k - t;
            double w = 0.0;
            if (fabs(x) < 4.0) {
                double sinc = (fabs(x) < 1e-9) ? 1.0 : (sin(M_PI * x) / (M_PI * x));
                double win = 0.42 + 0.5 * cos(M_PI * x * 0.25) + 0.08 * cos(M_PI * x * 0.5);
                w = sinc * win;
            }
            tmp[j] = w;
            sum += w;
        }
        double invSum = (fabs(sum) > 1e-12) ? (1.0 / sum) : 1.0;
        for (uint32_t j = 0; j < kSincTaps; ++j) {
            gSincTable[p][j] = (float)(tmp[j] * invSum);
        }
    }
}

struct MLXAudioBridge {
    AudioUnit           playbackUnit;
    AudioDeviceID       outputDeviceID;
    AudioDeviceIOProcID directIOProcID;
    bool                useDirectHAL;
    AudioDeviceID       proxyDeviceID;
    pthread_t           pullThread;
    bool                pullThreadStarted;
    bool                listenerInstalled;
    bool                running;

    pthread_mutex_t wakeMutex;
    pthread_cond_t  wakeCond;
    _Atomic bool    stopRequested;
    _Atomic bool    proxyRunning;
    _Atomic bool    playbackActive;
    _Atomic uint64_t pullIPCCount;

    MLXBridgeDSPState dsp;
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

static inline float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline double monotonicSeconds(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec * 1e-6;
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

// MARK: - Pure-C Shared DSP Kernel

void mlx_bridge_dsp_init(MLXBridgeDSPState* state, Float64 sampleRate) {
    if (state == NULL) return;
    pthread_once(&gSincTableOnce, initSincTable);
    double sr = (sampleRate > 0.0) ? sampleRate : 48000.0;
    double target = clampd(round(sr * 0.032), 1024.0, 4096.0);
    double deadband = clampd(round(sr * 0.012), 576.0, 1024.0);

    memset(state->ring, 0, sizeof(state->ring));
    atomic_store_explicit(&state->writeIndex, 0ULL, memory_order_release);
    atomic_store_explicit(&state->readIndex, 0ULL, memory_order_release);
    atomic_store_explicit(&state->pulledFramesTotal, 0ULL, memory_order_release);
    atomic_store_explicit(&state->underrunCount, 0ULL, memory_order_release);
    atomic_store_explicit(&state->targetGainBits, f32ToBits(1.0f), memory_order_release);
    atomic_store_explicit(&state->fadeOutRequested, false, memory_order_release);
    atomic_store_explicit(&state->fadeOutDone, false, memory_order_release);

    state->sampleRate = sr;
    state->targetFill = target;
    state->deadband = deadband;
    state->maxFill = target * 3.5;
    state->readPos = 0.0;
    state->smoothedFill = target;
    state->lastRate = 1.0;
    state->currentGain = 1.0f;
    state->lastOutL = 0.0f;
    state->lastOutR = 0.0f;
    state->fadeInRemaining = kFadeInSamples;
    state->bitPerfectBlocks = 0;
    state->interpolatedBlocks = 0;
    state->primed = false;
    state->isCorrectingDrift = false;
    state->forceReadOffsetForTest = false;
}

void mlx_bridge_dsp_reset_buffers(MLXBridgeDSPState* state) {
    if (state == NULL) return;
    memset(state->ring, 0, sizeof(state->ring));
    atomic_store_explicit(&state->writeIndex, 0ULL, memory_order_release);
    atomic_store_explicit(&state->readIndex, 0ULL, memory_order_release);
    atomic_store_explicit(&state->fadeOutRequested, false, memory_order_release);
    atomic_store_explicit(&state->fadeOutDone, false, memory_order_release);
    state->readPos = 0.0;
    state->smoothedFill = state->targetFill;
    state->lastRate = 1.0;
    state->lastOutL = 0.0f;
    state->lastOutR = 0.0f;
    state->fadeInRemaining = kFadeInSamples;
    state->primed = false;
    state->isCorrectingDrift = false;
}

uint32_t mlx_bridge_dsp_push(MLXBridgeDSPState* state, const float* samples, uint32_t frameCount) {
    if (state == NULL || frameCount == 0 || samples == NULL) return 0;

    uint64_t w = atomic_load_explicit(&state->writeIndex, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&state->readIndex, memory_order_acquire);
    uint64_t used = (w >= r) ? (w - r) : 0ULL;

    if (used + frameCount >= (kBridgeRingFrames - 512U)) {
        return 0;
    }

    uint32_t offset = (uint32_t)(w & kBridgeRingMask);
    uint32_t firstPart = kBridgeRingFrames - offset;

    if (firstPart >= frameCount) {
        memcpy(&state->ring[offset * kBridgeChannels], samples, (size_t)frameCount * kBridgeBytesPerFrame);
    } else {
        uint32_t secondPart = frameCount - firstPart;
        memcpy(&state->ring[offset * kBridgeChannels], samples, (size_t)firstPart * kBridgeBytesPerFrame);
        memcpy(&state->ring[0], &samples[firstPart * kBridgeChannels], (size_t)secondPart * kBridgeBytesPerFrame);
    }

    atomic_store_explicit(&state->writeIndex, w + (uint64_t)frameCount, memory_order_release);
    atomic_fetch_add_explicit(&state->pulledFramesTotal, (uint64_t)frameCount, memory_order_relaxed);
    return frameCount;
}

static void renderFadeOutSilence(MLXBridgeDSPState* state, float* out, uint32_t frameCount) {
    uint32_t ramp = (frameCount < kFadeOutSamples) ? frameCount : kFadeOutSamples;
    float startL = state->lastOutL;
    float startR = state->lastOutR;

    if (fabsf(startL) > 1e-6f || fabsf(startR) > 1e-6f) {
        for (uint32_t i = 0; i < ramp; ++i) {
            float g = 1.0f - ((float)(i + 1U) / (float)ramp);
            out[i * kBridgeChannels]     = startL * g;
            out[i * kBridgeChannels + 1] = startR * g;
        }
        if (frameCount > ramp) {
            memset(&out[ramp * kBridgeChannels], 0, (size_t)(frameCount - ramp) * kBridgeBytesPerFrame);
        }
    } else {
        memset(out, 0, (size_t)frameCount * kBridgeBytesPerFrame);
    }

    state->lastOutL = 0.0f;
    state->lastOutR = 0.0f;
}

void mlx_bridge_dsp_render(
    MLXBridgeDSPState* state,
    float* out,
    uint32_t frameCount,
    bool allowImmediatePrime
) {
    if (state == NULL || out == NULL || frameCount == 0) return;

    uint64_t w = atomic_load_explicit(&state->writeIndex, memory_order_acquire);
    float targetGain = bitsToF32(atomic_load_explicit(&state->targetGainBits, memory_order_acquire));

    if (atomic_load_explicit(&state->fadeOutRequested, memory_order_acquire)) {
        renderFadeOutSilence(state, out, frameCount);
        state->currentGain = targetGain;
        state->primed = false;
        atomic_store_explicit(&state->fadeOutDone, true, memory_order_release);
        return;
    }

    if (!state->primed) {
        double avail = (double)w - state->readPos;
        double primeThreshold = allowImmediatePrime ? (double)frameCount : state->targetFill;
        if (avail < primeThreshold) {
            memset(out, 0, (size_t)frameCount * kBridgeBytesPerFrame);
            state->currentGain = targetGain;
            state->lastOutL = 0.0f;
            state->lastOutR = 0.0f;
            return;
        }
        double targetStart = (avail > state->targetFill) ? ((double)w - state->targetFill) : state->readPos;
        state->readPos = floor(targetStart);
        state->smoothedFill = (double)w - state->readPos;
        state->lastRate = 1.0;
        state->fadeInRemaining = kFadeInSamples;
        state->primed = true;
        state->isCorrectingDrift = false;
    }

    double available = (double)w - state->readPos;

    // Severe overrun (e.g. wake from sleep or stalled playback unit): smoothly snap back to target fill.
    if (available > state->maxFill) {
        uint64_t newPos = (w > (uint64_t)state->targetFill) ? (w - (uint64_t)state->targetFill) : 0ULL;
        state->readPos = (double)newPos;
        state->smoothedFill = (double)(w - newPos);
        state->fadeInRemaining = kFadeInSamples;
        state->isCorrectingDrift = false;
        available = state->smoothedFill;
    }

    // Underrun guard: fade out smoothly from last output sample instead of hard-zeroing (click-free).
    // Include +8.0 frame lookahead so the 8-tap sinc kernel (idx0 + 4) never reads unwritten ring slots.
    double needed = (double)frameCount * 1.002 + 8.0;
    if (available < needed) {
        atomic_fetch_add_explicit(&state->underrunCount, 1ULL, memory_order_relaxed);
        renderFadeOutSilence(state, out, frameCount);
        state->readPos = (double)w;
        state->primed = false;
        state->isCorrectingDrift = false;
        state->fadeInRemaining = kFadeInSamples;
        atomic_store_explicit(&state->readIndex, w, memory_order_release);
        return;
    }

    // Ultra-slow (~2s) smoothed fill estimate ignores 10ms batch-pull sawtooth jitter.
    state->smoothedFill = state->smoothedFill * 0.995 + available * 0.005;
    double fillError = state->smoothedFill - state->targetFill;
    double releaseBand = state->deadband * 0.15;
    double pos = state->readPos;
    double intPos = floor(pos);
    double frac = pos - intPos;
    double rate = 1.0;
    bool snapToIntAtEnd = false;

    if (!state->forceReadOffsetForTest) {
        if (!state->isCorrectingDrift && fabs(fillError) > state->deadband) {
            state->isCorrectingDrift = true;
        } else if (state->isCorrectingDrift && fabs(fillError) <= releaseBand) {
            state->isCorrectingDrift = false;
        }
    }

    if (state->forceReadOffsetForTest) {
        rate = 1.0;
    } else if (!state->isCorrectingDrift) {
        if (frac <= 1e-6 || (1.0 - frac) <= 1e-6) {
            pos = round(pos);
            intPos = pos;
            frac = 0.0;
            rate = 1.0;
        } else {
            // Exact integer landing: choose a constant block rate that lands cleanly on the nearest
            // integer frame boundary without oscillating across 0/1 (eliminates 47 Hz FM flutter).
            double distToZero = frac;
            double distToOne = 1.0 - frac;
            double deltaToInt = (distToZero <= distToOne) ? -distToZero : distToOne;
            double maxBlockDelta = 0.0002 * (double)frameCount;
            if (fabs(deltaToInt) <= maxBlockDelta) {
                rate = 1.0 + (deltaToInt / (double)frameCount);
                snapToIntAtEnd = true;
            } else {
                rate = (deltaToInt < 0.0) ? (1.0 - 0.0002) : (1.0 + 0.0002);
            }
        }
    } else {
        // Schmitt-trigger pull-back toward targetFill with minimum 500 ppm authority (0.86 cent, inaudible).
        double corr = clampd(fillError * 0.0000030, -0.0010, 0.0010);
        if (fabs(corr) < 0.0005) {
            corr = (fillError > 0.0) ? 0.0005 : -0.0005;
        }
        rate = 1.0 + corr;
    }

    state->lastRate = rate;
    float gain = state->currentGain;
    const float slew = 0.005f;
    uint32_t fadeRem = state->fadeInRemaining;
    const bool isIntegerLocked = (rate == 1.0 && frac == 0.0);

    if (isIntegerLocked) {
        state->bitPerfectBlocks += 1U;
        uint64_t idx = (uint64_t)intPos;
        if (fadeRem == 0 && gain == targetGain && targetGain == 1.0f) {
            // Exact bit-for-bit unity passthrough (zero arithmetic, zero interpolation).
            uint32_t offset = (uint32_t)(idx & kBridgeRingMask);
            uint32_t firstPart = kBridgeRingFrames - offset;
            if (firstPart >= frameCount) {
                memcpy(out, &state->ring[offset * kBridgeChannels], (size_t)frameCount * kBridgeBytesPerFrame);
            } else {
                uint32_t secondPart = frameCount - firstPart;
                memcpy(out, &state->ring[offset * kBridgeChannels], (size_t)firstPart * kBridgeBytesPerFrame);
                memcpy(&out[firstPart * kBridgeChannels], &state->ring[0], (size_t)secondPart * kBridgeBytesPerFrame);
            }
            pos += (double)frameCount;
            state->lastOutL = out[(frameCount - 1U) * kBridgeChannels];
            state->lastOutR = out[(frameCount - 1U) * kBridgeChannels + 1U];
        } else {
            float lastL = state->lastOutL;
            float lastR = state->lastOutR;
            for (uint32_t i = 0; i < frameCount; ++i) {
                uint32_t slot = (uint32_t)((idx + (uint64_t)i) & kBridgeRingMask) * kBridgeChannels;
                float l = state->ring[slot];
                float r = state->ring[slot + 1U];

                float diff = targetGain - gain;
                if (fabsf(diff) < 1e-6f) {
                    gain = targetGain;
                } else {
                    gain += diff * slew;
                }

                float env = 1.0f;
                if (fadeRem > 0) {
                    env = (float)(kFadeInSamples - fadeRem + 1U) / (float)kFadeInSamples;
                    fadeRem -= 1U;
                }

                float totalG = gain * env;
                lastL = l * totalG;
                lastR = r * totalG;
                out[i * kBridgeChannels]     = lastL;
                out[i * kBridgeChannels + 1U] = lastR;
            }
            pos += (double)frameCount;
            state->lastOutL = lastL;
            state->lastOutR = lastR;
        }
    } else {
        // 512-phase × 8-tap Blackman-windowed sinc interpolation with [-1, +1] clamp
        // preserves HF fidelity on clock drift and prevents transient overshoot clipping.
        state->interpolatedBlocks += 1U;
        float lastL = state->lastOutL;
        float lastR = state->lastOutR;
        for (uint32_t i = 0; i < frameCount; ++i) {
            uint64_t idx0 = (uint64_t)pos;
            double t = pos - (double)idx0;
            double scaled = t * (double)kSincTablePhases;
            uint32_t pi = (uint32_t)scaled;
            if (pi >= kSincTablePhases) pi = kSincTablePhases - 1U;
            float pf = (float)(scaled - (double)pi);

            float l = 0.0f;
            float r = 0.0f;
            for (uint32_t j = 0; j < kSincTaps; ++j) {
                int k = (int)j - 3; // taps -3..+4
                uint64_t tapIdx;
                if (k < 0) {
                    uint64_t back = (uint64_t)(-k);
                    tapIdx = (idx0 >= back) ? (idx0 - back) : 0ULL;
                } else {
                    tapIdx = idx0 + (uint64_t)k;
                }
                float w0 = gSincTable[pi][j];
                float w = w0 + (gSincTable[pi + 1U][j] - w0) * pf;
                uint32_t slot = (uint32_t)(tapIdx & kBridgeRingMask) * kBridgeChannels;
                l += state->ring[slot] * w;
                r += state->ring[slot + 1U] * w;
            }
            l = clampf(l, -1.0f, 1.0f);
            r = clampf(r, -1.0f, 1.0f);

            float diff = targetGain - gain;
            if (fabsf(diff) < 1e-6f) {
                gain = targetGain;
            } else {
                gain += diff * slew;
            }

            float env = 1.0f;
            if (fadeRem > 0) {
                env = (float)(kFadeInSamples - fadeRem + 1U) / (float)kFadeInSamples;
                fadeRem -= 1U;
            }

            float totalG = gain * env;
            lastL = l * totalG;
            lastR = r * totalG;
            out[i * kBridgeChannels]     = lastL;
            out[i * kBridgeChannels + 1U] = lastR;
            pos += rate;
        }
        if (snapToIntAtEnd) {
            pos = round(pos);
        }
        state->lastOutL = lastL;
        state->lastOutR = lastR;
    }

    state->readPos = pos;
    state->currentGain = gain;
    state->fadeInRemaining = fadeRem;
    atomic_store_explicit(&state->readIndex, (uint64_t)pos, memory_order_release);
}

uint64_t mlx_bridge_dsp_underrun_count(const MLXBridgeDSPState* state) {
    if (state == NULL) return 0;
    return atomic_load_explicit(&state->underrunCount, memory_order_acquire);
}

// MARK: - CoreAudio Helpers & Pull Thread (Single Owner of AUHAL Start/Stop)

static bool queryProxyIsRunningSomewhere(AudioDeviceID proxyDeviceID) {
    UInt32 isRunning = 0;
    UInt32 size = (UInt32)sizeof(isRunning);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(proxyDeviceID, &addr, 0, NULL, &size, &isRunning) == noErr) {
        return isRunning != 0;
    }
    return false;
}

static OSStatus proxyRunningListener(
    AudioObjectID inObjectID,
    UInt32 inNumberAddresses,
    const AudioObjectPropertyAddress* inAddresses,
    void* inClientData
) {
    (void)inNumberAddresses; (void)inAddresses;
    MLXAudioBridge* b = (MLXAudioBridge*)inClientData;
    if (b == NULL) return noErr;
    bool runningNow = queryProxyIsRunningSomewhere(inObjectID);
    atomic_store_explicit(&b->proxyRunning, runningNow, memory_order_release);
    if (runningNow) {
        pthread_mutex_lock(&b->wakeMutex);
        pthread_cond_signal(&b->wakeCond);
        pthread_mutex_unlock(&b->wakeMutex);
    }
    return noErr;
}

static bool hasNonSilentSample(const float* samples, uint32_t frameCount) {
    uint32_t total = frameCount * kBridgeChannels;
    for (uint32_t i = 0; i < total; ++i) {
        if (fabsf(samples[i]) > kSilenceThreshold) {
            return true;
        }
    }
    return false;
}

static bool isCanonicalStereoFloat32Output(AudioDeviceID deviceID, Float64 expectedSR) {
    AudioObjectPropertyAddress streamsAddr = {
        kAudioDevicePropertyStreams,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain
    };
    UInt32 dataSize = 0;
    if (AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, NULL, &dataSize) != noErr) {
        return false;
    }
    if (dataSize != sizeof(AudioStreamID)) {
        // Require exactly one interleaved output stream for zero-conversion direct HAL fast-path.
        return false;
    }
    AudioStreamID streamID = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(deviceID, &streamsAddr, 0, NULL, &dataSize, &streamID) != noErr) {
        return false;
    }
    if (streamID == kAudioObjectUnknown) return false;

    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    UInt32 fmtSize = (UInt32)sizeof(fmt);
    AudioObjectPropertyAddress fmtAddr = {
        kAudioStreamPropertyVirtualFormat,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(streamID, &fmtAddr, 0, NULL, &fmtSize, &fmt) != noErr) {
        return false;
    }

    if (fmt.mFormatID != kAudioFormatLinearPCM) return false;
    if (fmt.mChannelsPerFrame != kBridgeChannels) return false;
    if (fmt.mBitsPerChannel != 32U) return false;
    if (fmt.mBytesPerFrame != kBridgeBytesPerFrame) return false;
    if ((fmt.mFormatFlags & kAudioFormatFlagIsFloat) == 0) return false;
    if ((fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0) return false;
    if ((fmt.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0) return false;
    if (fabs(fmt.mSampleRate - expectedSR) >= 1.0) return false;
    return true;
}

static OSStatus directHALIOProc(
    AudioObjectID inDevice,
    const AudioTimeStamp* inNow,
    const AudioBufferList* inInputData,
    const AudioTimeStamp* inInputTime,
    AudioBufferList* outOutputData,
    const AudioTimeStamp* inOutputTime,
    void* inClientData
) {
    (void)inDevice; (void)inNow; (void)inInputData; (void)inInputTime; (void)inOutputTime;
    MLXAudioBridge* b = (MLXAudioBridge*)inClientData;
    if (b == NULL || outOutputData == NULL || outOutputData->mNumberBuffers < 1 || outOutputData->mBuffers[0].mData == NULL) {
        return noErr;
    }

    UInt32 frameCount = outOutputData->mBuffers[0].mDataByteSize / kBridgeBytesPerFrame;
    if (frameCount == 0) return noErr;

    float* out = (float*)outOutputData->mBuffers[0].mData;
    bool allowImmediate = !atomic_load_explicit(&b->proxyRunning, memory_order_acquire);
    mlx_bridge_dsp_render(&b->dsp, out, frameCount, allowImmediate);

    for (UInt32 i = 1; i < outOutputData->mNumberBuffers; ++i) {
        if (outOutputData->mBuffers[i].mData != NULL && outOutputData->mBuffers[i].mDataByteSize > 0) {
            memset(outOutputData->mBuffers[i].mData, 0, outOutputData->mBuffers[i].mDataByteSize);
        }
    }
    return noErr;
}

static void startPlaybackIfNeeded(MLXAudioBridge* b) {
    if (atomic_load_explicit(&b->playbackActive, memory_order_relaxed)) return;
    atomic_store_explicit(&b->dsp.fadeOutRequested, false, memory_order_release);
    atomic_store_explicit(&b->dsp.fadeOutDone, false, memory_order_release);
    OSStatus err = kAudioHardwareUnspecifiedError;
    if (b->useDirectHAL) {
        if (b->directIOProcID != NULL) {
            err = AudioDeviceStart(b->outputDeviceID, b->directIOProcID);
        }
    } else if (b->playbackUnit != NULL) {
        err = AudioOutputUnitStart(b->playbackUnit);
    }
    if (err == noErr) {
        atomic_store_explicit(&b->playbackActive, true, memory_order_release);
    }
}

static void stopPlaybackSmoothly(MLXAudioBridge* b) {
    if (!atomic_load_explicit(&b->playbackActive, memory_order_relaxed)) return;
    atomic_store_explicit(&b->dsp.fadeOutRequested, true, memory_order_release);
    // Allow one ~10.7ms render callback (+ margin) to fade out cleanly to zero.
    for (int i = 0; i < 6; ++i) {
        if (atomic_load_explicit(&b->dsp.fadeOutDone, memory_order_acquire)) break;
        usleep(5000);
    }
    if (b->useDirectHAL) {
        if (b->directIOProcID != NULL) {
            AudioDeviceStop(b->outputDeviceID, b->directIOProcID);
        }
    } else if (b->playbackUnit != NULL) {
        AudioOutputUnitStop(b->playbackUnit);
    }
    atomic_store_explicit(&b->playbackActive, false, memory_order_release);
    mlx_bridge_dsp_reset_buffers(&b->dsp);
}

static void waitForWakeOrTimeout(MLXAudioBridge* b, uint32_t timeoutMs) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct timespec ts;
    ts.tv_sec = tv.tv_sec + (time_t)(timeoutMs / 1000U);
    long addNsec = (long)tv.tv_usec * 1000L + (long)(timeoutMs % 1000U) * 1000000L;
    if (addNsec >= 1000000000L) {
        ts.tv_sec += 1;
        addNsec -= 1000000000L;
    }
    ts.tv_nsec = addNsec;

    pthread_mutex_lock(&b->wakeMutex);
    if (!atomic_load_explicit(&b->stopRequested, memory_order_acquire) &&
        !atomic_load_explicit(&b->proxyRunning, memory_order_acquire)) {
        pthread_cond_timedwait(&b->wakeCond, &b->wakeMutex, &ts);
    }
    pthread_mutex_unlock(&b->wakeMutex);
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

    double lastActiveClientAt = 0.0;
    double lastNonSilentAt = 0.0;

    while (!atomic_load_explicit(&b->stopRequested, memory_order_acquire)) {
        bool clientRunning = atomic_load_explicit(&b->proxyRunning, memory_order_acquire);
        double now = monotonicSeconds();

        if (!clientRunning) {
            // Poll fallback in case CoreAudio missed a 'gone' notification.
            clientRunning = queryProxyIsRunningSomewhere(b->proxyDeviceID);
            if (clientRunning) {
                atomic_store_explicit(&b->proxyRunning, true, memory_order_release);
            }
        }

        if (clientRunning) {
            lastActiveClientAt = now;
        }

        bool inTailGrace = (!clientRunning) && atomic_load_explicit(&b->playbackActive, memory_order_relaxed)
            && ((now - lastActiveClientAt) < kTailGraceSeconds);

        // Idle sleep: no audio client and tail grace expired -> stop physical AUHAL and block on condvar.
        if (!clientRunning && !inTailGrace) {
            stopPlaybackSmoothly(b);
            waitForWakeOrTimeout(b, 2000U);
            continue;
        }

        CFPropertyListRef plist = NULL;
        UInt32 dataSize = (UInt32)sizeof(CFPropertyListRef);
        atomic_fetch_add_explicit(&b->pullIPCCount, 1ULL, memory_order_relaxed);
        OSStatus err = AudioObjectGetPropertyData(b->proxyDeviceID, &pullAddr, 0, NULL, &dataSize, &plist);

        uint32_t pulled = 0;
        bool nonSilent = false;
        if (err == noErr && plist != NULL) {
            if (CFGetTypeID(plist) == CFDataGetTypeID()) {
                CFDataRef data = (CFDataRef)plist;
                CFIndex byteLen = CFDataGetLength(data);
                if (byteLen >= (CFIndex)kBridgeBytesPerFrame) {
                    pulled = (uint32_t)(byteLen / (CFIndex)kBridgeBytesPerFrame);
                    const float* ptr = (const float*)CFDataGetBytePtr(data);
                    nonSilent = hasNonSilentSample(ptr, pulled);
                    if (nonSilent) {
                        lastNonSilentAt = now;
                        if (!atomic_load_explicit(&b->playbackActive, memory_order_relaxed)) {
                            startPlaybackIfNeeded(b);
                        }
                        mlx_bridge_dsp_push(&b->dsp, ptr, pulled);
                    } else if (atomic_load_explicit(&b->playbackActive, memory_order_relaxed)) {
                        mlx_bridge_dsp_push(&b->dsp, ptr, pulled);
                    }
                }
            }
            CFRelease(plist);
        }

        bool playing = atomic_load_explicit(&b->playbackActive, memory_order_relaxed);
        if (playing && !nonSilent && lastNonSilentAt > 0.0 && (now - lastNonSilentAt) >= kSilencePauseSeconds) {
            stopPlaybackSmoothly(b);
            playing = false;
        } else if (playing && !nonSilent && lastNonSilentAt == 0.0) {
            lastNonSilentAt = now;
        }

        if (pulled >= kMaxPulledBatchFrames) {
            // Drain backlog immediately without sleeping.
            continue;
        }

        if (playing || inTailGrace) {
            usleep(kActivePullIntervalUs);
        } else {
            // Client is open (e.g. paused video tab) but outputting pure silence -> low-rate probe.
            usleep(kSilentPullIntervalUs);
        }
    }

    stopPlaybackSmoothly(b);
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
    bool allowImmediate = !atomic_load_explicit(&b->proxyRunning, memory_order_acquire);
    mlx_bridge_dsp_render(&b->dsp, out, inNumberFrames, allowImmediate);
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
    pthread_mutex_init(&b->wakeMutex, NULL);
    pthread_cond_init(&b->wakeCond, NULL);
    mlx_bridge_dsp_init(&b->dsp, 48000.0);
    return b;
}

void mlx_audio_bridge_destroy(MLXAudioBridge* bridge) {
    if (bridge == NULL) return;
    mlx_audio_bridge_stop(bridge);
    pthread_cond_destroy(&bridge->wakeCond);
    pthread_mutex_destroy(&bridge->wakeMutex);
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
    mlx_bridge_dsp_init(&bridge->dsp, sr);

    bridge->outputDeviceID = kAudioObjectUnknown;
    bridge->directIOProcID = NULL;
    bridge->useDirectHAL = false;
    bridge->playbackUnit = NULL;

    // Fast-path: bypass AUHAL + internal AudioConverter completely when the output stream
    // is already canonical 2ch Float32 interleaved at the matching sample rate.
    if (isCanonicalStereoFloat32Output(outputDeviceID, sr)) {
        AudioDeviceIOProcID procID = NULL;
        if (AudioDeviceCreateIOProcID(outputDeviceID, directHALIOProc, bridge, &procID) == noErr && procID != NULL) {
            bridge->outputDeviceID = outputDeviceID;
            bridge->directIOProcID = procID;
            bridge->useDirectHAL = true;
        }
    }

    if (!bridge->useDirectHAL) {
        AudioStreamBasicDescription fmt = makeCanonicalStereoFormat(sr);
        UInt32 maxFrames = kBridgeMaxFramesSlice;

        // Output-ONLY AUHAL fallback targeting physical external monitor (configured to Mastering quality)
        AudioUnit play = createHALUnit();
        if (play == NULL) return kAudioHardwareUnspecifiedError;

        UInt32 enable = 1, disable = 0;
        OSStatus err = AudioUnitSetProperty(play, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enable, sizeof(enable));
        if (err == noErr) err = AudioUnitSetProperty(play, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disable, sizeof(disable));
        if (err == noErr) err = AudioUnitSetProperty(play, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &outputDeviceID, sizeof(outputDeviceID));
        if (err == noErr) err = AudioUnitSetProperty(play, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof(fmt));
        if (err == noErr) err = AudioUnitSetProperty(play, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, sizeof(maxFrames));

        // Best-effort Mastering quality overrides (non-fatal if a particular device rejects them)
        UInt32 maxQuality = kRenderQuality_Max;
        (void)AudioUnitSetProperty(play, kAudioUnitProperty_RenderQuality, kAudioUnitScope_Global, 0, &maxQuality, sizeof(maxQuality));
        UInt32 masteringSRC = kAudioUnitSampleRateConverterComplexity_Mastering;
        (void)AudioUnitSetProperty(play, kAudioUnitProperty_SampleRateConverterComplexity, kAudioUnitScope_Global, 0, &masteringSRC, sizeof(masteringSRC));

        AURenderCallbackStruct outCB = { playbackRenderCallback, bridge };
        if (err == noErr) err = AudioUnitSetProperty(play, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &outCB, sizeof(outCB));
        if (err == noErr) err = AudioUnitInitialize(play);
        if (err != noErr) {
            AudioComponentInstanceDispose(play);
            return err;
        }
        bridge->playbackUnit = play;
    }

    atomic_store_explicit(&bridge->stopRequested, false, memory_order_release);
    atomic_store_explicit(&bridge->playbackActive, false, memory_order_release);
    atomic_store_explicit(&bridge->pullIPCCount, 0ULL, memory_order_release);
    atomic_store_explicit(&bridge->proxyRunning, queryProxyIsRunningSomewhere(proxyDeviceID), memory_order_release);

    bridge->proxyDeviceID = proxyDeviceID;

    AudioObjectPropertyAddress goneAddr = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectAddPropertyListener(proxyDeviceID, &goneAddr, proxyRunningListener, bridge) == noErr) {
        bridge->listenerInstalled = true;
    }

    if (pthread_create(&bridge->pullThread, NULL, pullThreadMain, bridge) != 0) {
        if (bridge->listenerInstalled) {
            AudioObjectRemovePropertyListener(proxyDeviceID, &goneAddr, proxyRunningListener, bridge);
            bridge->listenerInstalled = false;
        }
        if (bridge->useDirectHAL && bridge->directIOProcID != NULL) {
            AudioDeviceDestroyIOProcID(bridge->outputDeviceID, bridge->directIOProcID);
            bridge->directIOProcID = NULL;
            bridge->outputDeviceID = kAudioObjectUnknown;
            bridge->useDirectHAL = false;
        } else if (bridge->playbackUnit != NULL) {
            AudioUnitUninitialize(bridge->playbackUnit);
            AudioComponentInstanceDispose(bridge->playbackUnit);
            bridge->playbackUnit = NULL;
        }
        return kAudioHardwareUnspecifiedError;
    }
    bridge->pullThreadStarted = true;
    bridge->running = true;
    return noErr;
}

void mlx_audio_bridge_stop(MLXAudioBridge* bridge) {
    if (bridge == NULL) return;
    bridge->running = false;

    if (bridge->listenerInstalled && bridge->proxyDeviceID != kAudioObjectUnknown) {
        AudioObjectPropertyAddress goneAddr = {
            kAudioDevicePropertyDeviceIsRunningSomewhere,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectRemovePropertyListener(bridge->proxyDeviceID, &goneAddr, proxyRunningListener, bridge);
        bridge->listenerInstalled = false;
    }

    if (bridge->pullThreadStarted) {
        pthread_mutex_lock(&bridge->wakeMutex);
        atomic_store_explicit(&bridge->stopRequested, true, memory_order_release);
        pthread_cond_signal(&bridge->wakeCond);
        pthread_mutex_unlock(&bridge->wakeMutex);
        pthread_join(bridge->pullThread, NULL);
        bridge->pullThreadStarted = false;
    }

    if (bridge->useDirectHAL && bridge->directIOProcID != NULL) {
        AudioDeviceStop(bridge->outputDeviceID, bridge->directIOProcID);
        AudioDeviceDestroyIOProcID(bridge->outputDeviceID, bridge->directIOProcID);
        bridge->directIOProcID = NULL;
        bridge->outputDeviceID = kAudioObjectUnknown;
        bridge->useDirectHAL = false;
    }
    if (bridge->playbackUnit != NULL) {
        AudioOutputUnitStop(bridge->playbackUnit);
        AudioUnitUninitialize(bridge->playbackUnit);
        AudioComponentInstanceDispose(bridge->playbackUnit);
        bridge->playbackUnit = NULL;
    }
    atomic_store_explicit(&bridge->playbackActive, false, memory_order_release);
}

bool mlx_audio_bridge_is_running(MLXAudioBridge* bridge) {
    return bridge != NULL && bridge->running;
}

void mlx_audio_bridge_set_gain(MLXAudioBridge* bridge, float targetGain) {
    if (bridge == NULL) return;
    float clamped = targetGain < 0.0f ? 0.0f : (targetGain > 1.0f ? 1.0f : targetGain);
    atomic_store_explicit(&bridge->dsp.targetGainBits, f32ToBits(clamped), memory_order_release);
}

uint64_t mlx_audio_bridge_pulled_frames(MLXAudioBridge* bridge) {
    if (bridge == NULL) return 0;
    return atomic_load_explicit(&bridge->dsp.pulledFramesTotal, memory_order_acquire);
}

uint64_t mlx_audio_bridge_underrun_count(MLXAudioBridge* bridge) {
    if (bridge == NULL) return 0;
    return atomic_load_explicit(&bridge->dsp.underrunCount, memory_order_acquire);
}

uint64_t mlx_audio_bridge_pull_ipc_count(MLXAudioBridge* bridge) {
    if (bridge == NULL) return 0;
    return atomic_load_explicit(&bridge->pullIPCCount, memory_order_acquire);
}

bool mlx_audio_bridge_is_playback_active(MLXAudioBridge* bridge) {
    return bridge != NULL && atomic_load_explicit(&bridge->playbackActive, memory_order_acquire);
}

bool mlx_audio_bridge_uses_direct_hal(MLXAudioBridge* bridge) {
    return bridge != NULL && bridge->useDirectHAL;
}
