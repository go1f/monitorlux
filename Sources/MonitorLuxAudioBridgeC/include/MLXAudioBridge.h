#ifndef MLX_AUDIO_BRIDGE_H
#define MLX_AUDIO_BRIDGE_H

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MLX_BRIDGE_CHANNELS       2U
#define MLX_BRIDGE_RING_FRAMES    32768U
#define MLX_BRIDGE_RING_MASK      (MLX_BRIDGE_RING_FRAMES - 1U)

/// Pure-C DSP state shared identically by the real-time AUHAL callback and unit tests.
typedef struct MLXBridgeDSPState {
    float           ring[MLX_BRIDGE_RING_FRAMES * MLX_BRIDGE_CHANNELS];
    _Atomic uint64_t writeIndex;
    _Atomic uint64_t readIndex;
    _Atomic uint64_t pulledFramesTotal;
    _Atomic uint64_t underrunCount;
    _Atomic uint32_t targetGainBits;
    _Atomic bool    fadeOutRequested;
    _Atomic bool    fadeOutDone;

    double          sampleRate;
    double          targetFill;
    double          deadband;
    double          maxFill;
    double          readPos;
    double          smoothedFill;
    double          lastRate;
    float           currentGain;
    float           lastOutL;
    float           lastOutR;
    uint32_t        fadeInRemaining;
    uint32_t        bitPerfectBlocks;
    uint32_t        interpolatedBlocks;
    bool            primed;
    bool            isCorrectingDrift;
    bool            forceReadOffsetForTest;
} MLXBridgeDSPState;

void mlx_bridge_dsp_init(MLXBridgeDSPState* _Nonnull state, Float64 sampleRate);
void mlx_bridge_dsp_reset_buffers(MLXBridgeDSPState* _Nonnull state);
uint32_t mlx_bridge_dsp_push(
    MLXBridgeDSPState* _Nonnull state,
    const float* _Nonnull samples,
    uint32_t frameCount
);
void mlx_bridge_dsp_render(
    MLXBridgeDSPState* _Nonnull state,
    float* _Nonnull out,
    uint32_t frameCount,
    bool allowImmediatePrime
);

uint64_t mlx_bridge_dsp_underrun_count(const MLXBridgeDSPState* _Nonnull state);

typedef struct MLXAudioBridge MLXAudioBridge;

MLXAudioBridge* _Nullable mlx_audio_bridge_create(void);
void mlx_audio_bridge_destroy(MLXAudioBridge* _Nullable bridge);

/// Starts zero-permission pull-to-output bridge:
/// Pulls Float32 stereo frames from MonitorLuxAudio's custom 'MLXP' property (no Input stream,
/// zero Microphone TCC permission) and streams to outputDeviceID via Output-only AUHAL.
OSStatus mlx_audio_bridge_start(
    MLXAudioBridge* _Nonnull bridge,
    AudioDeviceID proxyDeviceID,
    AudioDeviceID outputDeviceID,
    Float64 sampleRate
);

void mlx_audio_bridge_stop(MLXAudioBridge* _Nonnull bridge);
bool mlx_audio_bridge_is_running(MLXAudioBridge* _Nonnull bridge);

/// Real-time lock-free gain setter (0.0 = instant smooth mute, 1.0 = unity passthrough)
void mlx_audio_bridge_set_gain(MLXAudioBridge* _Nonnull bridge, float targetGain);

/// Total stereo frames pulled from MonitorLuxAudio.driver since start (diagnostic counter)
uint64_t mlx_audio_bridge_pulled_frames(MLXAudioBridge* _Nullable bridge);

/// Number of underrun events detected by the real-time render callback
uint64_t mlx_audio_bridge_underrun_count(MLXAudioBridge* _Nullable bridge);

/// Number of cross-process 'MLXP' property pulls executed since start
uint64_t mlx_audio_bridge_pull_ipc_count(MLXAudioBridge* _Nullable bridge);

/// True when the physical output path (Direct HAL or AUHAL) is actively streaming (false when sleeping/silent)
bool mlx_audio_bridge_is_playback_active(MLXAudioBridge* _Nullable bridge);

/// True when the bridge bypassed AUHAL and is using direct AudioDeviceCreateIOProcID output
bool mlx_audio_bridge_uses_direct_hal(MLXAudioBridge* _Nullable bridge);

#ifdef __cplusplus
}
#endif

#endif /* MLX_AUDIO_BRIDGE_H */
