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

OSStatus mlx_audio_bridge_start(
    MLXAudioBridge* _Nonnull bridge,
    AudioDeviceID inputDeviceID,
    AudioDeviceID outputDeviceID,
    Float64 sampleRate
);

void mlx_audio_bridge_stop(MLXAudioBridge* _Nonnull bridge);
bool mlx_audio_bridge_is_running(MLXAudioBridge* _Nonnull bridge);

/// Real-time lock-free gain setter (0.0 = instant smooth mute, 1.0 = unity passthrough)
void mlx_audio_bridge_set_gain(MLXAudioBridge* _Nonnull bridge, float targetGain);

/// Pure unit-testable helper for adaptive ring buffer verification
typedef struct MLXRingBufferTestState {
    uint64_t written;
    uint64_t read;
    double   readPos;
    double   smoothedFill;
    float    currentGain;
    bool     primed;
} MLXRingBufferTestState;

#ifdef __cplusplus
}
#endif

#endif /* MLX_AUDIO_BRIDGE_H */
