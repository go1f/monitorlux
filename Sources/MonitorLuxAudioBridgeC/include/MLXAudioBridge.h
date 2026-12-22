#ifndef MLX_AUDIO_BRIDGE_H
#define MLX_AUDIO_BRIDGE_H

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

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

#ifdef __cplusplus
}
#endif

#endif /* MLX_AUDIO_BRIDGE_H */
