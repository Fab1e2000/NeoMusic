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

#ifdef __cplusplus
}
#endif

#endif /* FFMPEG_AUDIO_DECODER_H */
