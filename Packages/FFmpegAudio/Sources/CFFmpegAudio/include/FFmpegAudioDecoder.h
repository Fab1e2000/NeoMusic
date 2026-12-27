#ifndef FFMPEG_AUDIO_DECODER_H
#define FFMPEG_AUDIO_DECODER_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FFAudioDecoder FFAudioDecoder;

typedef int (*FFAudioReadCallback)(void *opaque, uint8_t *buf, int buf_size);
typedef int64_t (*FFAudioSeekCallback)(void *opaque, int64_t offset, int whence);

// Standard whence flags mirrored from AVIO / stdio so Swift needs no FFmpeg macros.
#define FF_SEEK_SET 0
#define FF_SEEK_CUR 1
#define FF_SEEK_END 2
#define FF_SEEK_SIZE 0x10000

// Result codes returned by ff_audio_read_pcm
#define FF_AUDIO_OK 0
#define FF_AUDIO_EOF 1
#define FF_AUDIO_INTERRUPTED 2
#define FF_AUDIO_ERROR -1

FFAudioDecoder *ff_audio_create(void);
void ff_audio_destroy(FFAudioDecoder *decoder);

/// Interrupts any blocked AVIO read/seek immediately. Thread-safe.
void ff_audio_interrupt(FFAudioDecoder *decoder);
void ff_audio_clear_interrupt(FFAudioDecoder *decoder);

/// Opens an audio stream via custom read/seek callbacks and configures resampling to
/// interleaved Float32 PCM at `out_sample_rate` and `out_channels`.
/// Returns 0 on success, negative FFmpeg error code on failure.
int ff_audio_open(
    FFAudioDecoder *decoder,
    FFAudioReadCallback read_cb,
    FFAudioSeekCallback seek_cb,
    void *opaque,
    int out_sample_rate,
    int out_channels,
    double *out_duration_seconds
);

/// Seeks to `target_seconds` (clamped >= 0). Subsequent reads discard any leading
/// frames from the nearest keyframe up to `target_seconds` for sample-accurate alignment.
/// Returns 0 on success, negative error code on failure.
int ff_audio_seek(FFAudioDecoder *decoder, double target_seconds);

/// Decodes and resamples up to `max_frames` interleaved Float32 stereo frames into `out_pcm`.
/// Writes actual frames produced to `out_frames_read` and timestamp of the first frame to `out_pts_seconds`.
/// Returns FF_AUDIO_OK, FF_AUDIO_EOF, FF_AUDIO_INTERRUPTED, or FF_AUDIO_ERROR.
int ff_audio_read_pcm(
    FFAudioDecoder *decoder,
    float *out_pcm,
    int max_frames,
    int *out_frames_read,
    double *out_pts_seconds
);

/// Returns total duration in seconds, or 0 if unknown.
double ff_audio_duration(const FFAudioDecoder *decoder);

// MARK: - Real-Time Lock-Free SPSC PCM Ring Buffer & Render Control

typedef struct FFPCMRingBuffer FFPCMRingBuffer;

FFPCMRingBuffer *ff_pcm_ring_create(int capacity_frames, int channels, double sample_rate);
void ff_pcm_ring_destroy(FFPCMRingBuffer *ring);

int ff_pcm_ring_used_frames(const FFPCMRingBuffer *ring);
int ff_pcm_ring_free_frames(const FFPCMRingBuffer *ring);
double ff_pcm_ring_current_pts(const FFPCMRingBuffer *ring);

/// Flushes unread frames and updates PTS anchor. Must be called from control/decode thread (not RT thread).
void ff_pcm_ring_reset(
    FFPCMRingBuffer *ring,
    double pts_seconds,
    uint64_t session_id,
    bool set_session,
    uint64_t matching_session_id,
    bool check_matching
);

/// Single-producer lock-free write (called on FFmpeg decode thread).
int ff_pcm_ring_write(
    FFPCMRingBuffer *ring,
    const float *frames,
    int count,
    double pts_seconds,
    uint64_t session_id
);

/// Single-consumer wait-free read (called on CoreAudio real-time I/O thread).
int ff_pcm_ring_read(
    FFPCMRingBuffer *ring,
    float *destination,
    int count,
    double *out_new_pts,
    int *out_remaining
);

typedef struct FFStreamRenderControl FFStreamRenderControl;

// Player state codes stored in FFStreamRenderControl
#define FF_RENDER_STATE_IDLE      0
#define FF_RENDER_STATE_BUFFERING 1
#define FF_RENDER_STATE_PLAYING   2
#define FF_RENDER_STATE_PAUSED    3
#define FF_RENDER_STATE_STOPPED   4
#define FF_RENDER_STATE_ERROR     5

// Atomic flag bits in FFStreamRenderControl
#define FF_RENDER_FLAG_WANTS_PLAYING      (1u << 0)
#define FF_RENDER_FLAG_IS_SEEKING         (1u << 1)
#define FF_RENDER_FLAG_HAS_PENDING_SEEK   (1u << 2)
#define FF_RENDER_FLAG_REACHED_EOF        (1u << 3)
#define FF_RENDER_FLAG_EOF_NOTIFIED       (1u << 4)
#define FF_RENDER_FLAG_WAITING_AFTER_SEEK (1u << 5)
#define FF_RENDER_FLAG_STOP_REQUESTED     (1u << 6)

// Atomic event bits emitted by RT thread and drained by decode thread
#define FF_RENDER_EVENT_PLAYING   (1u << 0)
#define FF_RENDER_EVENT_BUFFERING (1u << 1)
#define FF_RENDER_EVENT_FINISHED  (1u << 2)

FFStreamRenderControl *ff_render_control_create(void);
void ff_render_control_destroy(FFStreamRenderControl *ctrl);

int ff_render_control_get_state(const FFStreamRenderControl *ctrl);
void ff_render_control_set_state(FFStreamRenderControl *ctrl, int state);
bool ff_render_control_cas_state(FFStreamRenderControl *ctrl, int expected, int desired);

uint32_t ff_render_control_get_flags(const FFStreamRenderControl *ctrl);
void ff_render_control_set_flags(FFStreamRenderControl *ctrl, uint32_t mask, bool enabled);
void ff_render_control_replace_flags(FFStreamRenderControl *ctrl, uint32_t flags);
/// Atomically sets `bit` and returns true if it was previously unset.
bool ff_render_control_test_and_set_flag(FFStreamRenderControl *ctrl, uint32_t bit);

float ff_render_control_get_volume(const FFStreamRenderControl *ctrl);
void ff_render_control_set_volume(FFStreamRenderControl *ctrl, float volume);

float ff_render_control_get_vocal_volume(const FFStreamRenderControl *ctrl);
void ff_render_control_set_vocal_volume(FFStreamRenderControl *ctrl, float volume);
float ff_render_control_get_smoothed_vocal_volume(const FFStreamRenderControl *ctrl);
void ff_render_control_set_smoothed_vocal_volume(FFStreamRenderControl *ctrl, float volume);
void ff_render_control_reset_smoothed_vocal_volume(FFStreamRenderControl *ctrl, float volume);

double ff_render_control_get_progress(const FFStreamRenderControl *ctrl);
void ff_render_control_set_progress(FFStreamRenderControl *ctrl, double seconds);

double ff_render_control_get_duration(const FFStreamRenderControl *ctrl);
void ff_render_control_set_duration(FFStreamRenderControl *ctrl, double seconds);

uint64_t ff_render_control_get_exact_end_host_time(const FFStreamRenderControl *ctrl);
void ff_render_control_set_exact_end_host_time(FFStreamRenderControl *ctrl, uint64_t host_time);

uint64_t ff_render_control_get_estimated_end_host_time(const FFStreamRenderControl *ctrl);
void ff_render_control_set_estimated_end_host_time(FFStreamRenderControl *ctrl, uint64_t host_time);

void ff_render_control_post_events(FFStreamRenderControl *ctrl, uint32_t events, double finished_pts);
uint32_t ff_render_control_take_events(FFStreamRenderControl *ctrl, double *out_finished_pts);
void ff_render_control_clear_events(FFStreamRenderControl *ctrl);
void ff_render_control_clear_events_mask(FFStreamRenderControl *ctrl, uint32_t mask);

typedef struct FFAtomicGateControl FFAtomicGateControl;

FFAtomicGateControl *ff_atomic_gate_create(void);
void ff_atomic_gate_destroy(FFAtomicGateControl *gate);
void ff_atomic_gate_activate(FFAtomicGateControl *gate, uint64_t start_host_time);
void ff_atomic_gate_deactivate(FFAtomicGateControl *gate);
bool ff_atomic_gate_load(const FFAtomicGateControl *gate, uint64_t *out_start_host_time);
void ff_atomic_gate_clear_start_time(FFAtomicGateControl *gate, uint64_t expected_host_time);
void ff_atomic_gate_clear_start_time_if_reached(FFAtomicGateControl *gate, uint64_t slice_end_host_time);
void ff_atomic_gate_update_start_time(FFAtomicGateControl *gate, uint64_t new_start_host_time);

#ifdef __cplusplus
}
#endif

#endif /* FFMPEG_AUDIO_DECODER_H */
