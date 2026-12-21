#include "FFmpegAudioDecoder.h"

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libswresample/swresample.h>
#include <libavutil/avutil.h>
#include <libavutil/opt.h>
#include <libavutil/channel_layout.h>

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#define FF_IO_BUFFER_SIZE (32 * 1024)

struct FFAudioDecoder {
    AVFormatContext *fmt_ctx;
    AVIOContext *avio_ctx;
    uint8_t *avio_buffer;
    AVCodecContext *codec_ctx;
    SwrContext *swr_ctx;
    AVPacket *packet;
    AVFrame *frame;

    int audio_stream_index;
    AVRational time_base;
    double duration_seconds;

    int out_sample_rate;
    int out_channels;

    // Overflow staging buffer for decoded Float32 interleaved samples
    float *staging;
    int staging_capacity_frames;
    int staging_head_frame;
    int staging_frame_count;
    double staging_pts_seconds;

    // User IO callbacks wrapped to translate 0 -> AVERROR_EOF cleanly for FFmpeg 6+
    FFAudioReadCallback user_read_cb;
    FFAudioSeekCallback user_seek_cb;
    void *user_opaque;

    // Exact seek trimming: discard frames until reaching target_seek_seconds
    bool has_seek_target;
    double target_seek_seconds;
    double current_pts_seconds;
    bool eof_reached;
    bool draining_codec;
    bool draining_resampler;
    bool has_pending_packet;

    atomic_int interrupted;
};

static double valid_time_base_seconds(AVRational tb) {
    if (tb.num <= 0 || tb.den <= 0) return 0.0;
    double sec = av_q2d(tb);
    return (isfinite(sec) && sec > 0.0) ? sec : 0.0;
}

static int wrapped_read_cb(void *opaque, uint8_t *buf, int buf_size) {
    FFAudioDecoder *decoder = (FFAudioDecoder *)opaque;
    if (!decoder || !decoder->user_read_cb) return AVERROR_EOF;
    if (atomic_load_explicit(&decoder->interrupted, memory_order_acquire) != 0) {
        return AVERROR_EXIT;
    }
    int n = decoder->user_read_cb(decoder->user_opaque, buf, buf_size);
    if (n == 0) return AVERROR_EOF;
    if (n < 0) {
        return atomic_load_explicit(&decoder->interrupted, memory_order_acquire) != 0
            ? AVERROR_EXIT
            : AVERROR(EIO);
    }
    return n;
}

static int64_t wrapped_seek_cb(void *opaque, int64_t offset, int whence) {
    FFAudioDecoder *decoder = (FFAudioDecoder *)opaque;
    if (!decoder || !decoder->user_seek_cb) return AVERROR(ENOSYS);
    return decoder->user_seek_cb(decoder->user_opaque, offset, whence);
}

static int interrupt_cb(void *opaque) {
    FFAudioDecoder *decoder = (FFAudioDecoder *)opaque;
    if (!decoder) return 1;
    return atomic_load_explicit(&decoder->interrupted, memory_order_acquire) != 0 ? 1 : 0;
}

static void close_internal(FFAudioDecoder *decoder) {
    if (!decoder) return;
    if (decoder->swr_ctx) {
        swr_free(&decoder->swr_ctx);
    }
    if (decoder->codec_ctx) {
        avcodec_free_context(&decoder->codec_ctx);
    }
    if (decoder->fmt_ctx) {
        avformat_close_input(&decoder->fmt_ctx);
    }
    if (decoder->avio_ctx) {
        if (decoder->avio_ctx->buffer) {
            av_freep(&decoder->avio_ctx->buffer);
        }
        avio_context_free(&decoder->avio_ctx);
    }
    decoder->avio_buffer = NULL;
    if (decoder->packet) {
        av_packet_unref(decoder->packet);
        av_packet_free(&decoder->packet);
    }
    if (decoder->frame) {
        av_frame_free(&decoder->frame);
    }
    if (decoder->staging) {
        free(decoder->staging);
        decoder->staging = NULL;
    }
    decoder->staging_capacity_frames = 0;
    decoder->staging_head_frame = 0;
    decoder->staging_frame_count = 0;
    decoder->audio_stream_index = -1;
    decoder->duration_seconds = 0.0;
    decoder->has_seek_target = false;
    decoder->target_seek_seconds = 0.0;
    decoder->current_pts_seconds = 0.0;
    decoder->eof_reached = false;
    decoder->draining_codec = false;
    decoder->draining_resampler = false;
    decoder->has_pending_packet = false;
}

FFAudioDecoder *ff_audio_create(void) {
    FFAudioDecoder *decoder = (FFAudioDecoder *)calloc(1, sizeof(FFAudioDecoder));
    if (!decoder) return NULL;
    decoder->audio_stream_index = -1;
    atomic_init(&decoder->interrupted, 0);
    av_log_set_level(AV_LOG_ERROR);
    return decoder;
}

void ff_audio_destroy(FFAudioDecoder *decoder) {
    if (!decoder) return;
    close_internal(decoder);
    free(decoder);
}

void ff_audio_interrupt(FFAudioDecoder *decoder) {
    if (!decoder) return;
    atomic_store_explicit(&decoder->interrupted, 1, memory_order_release);
}

void ff_audio_clear_interrupt(FFAudioDecoder *decoder) {
    if (!decoder) return;
    atomic_store_explicit(&decoder->interrupted, 0, memory_order_release);
}

static int ensure_staging_capacity(FFAudioDecoder *decoder, int required_frames) {
    if (required_frames <= decoder->staging_capacity_frames) return 0;
    int new_cap = decoder->staging_capacity_frames > 0 ? decoder->staging_capacity_frames : 16384;
    while (new_cap < required_frames) {
        new_cap *= 2;
    }
    float *buf = (float *)realloc(decoder->staging, (size_t)new_cap * (size_t)decoder->out_channels * sizeof(float));
    if (!buf) return AVERROR(ENOMEM);
    decoder->staging = buf;
    decoder->staging_capacity_frames = new_cap;
    return 0;
}

int ff_audio_open(
    FFAudioDecoder *decoder,
    FFAudioReadCallback read_cb,
    FFAudioSeekCallback seek_cb,
    void *opaque,
    int out_sample_rate,
    int out_channels,
    double *out_duration_seconds
) {
    if (!decoder || !read_cb || out_sample_rate <= 0 || out_channels <= 0) {
        return AVERROR(EINVAL);
    }
    close_internal(decoder);
    atomic_store_explicit(&decoder->interrupted, 0, memory_order_release);

    decoder->out_sample_rate = out_sample_rate;
    decoder->out_channels = out_channels;
    decoder->user_read_cb = read_cb;
    decoder->user_seek_cb = seek_cb;
    decoder->user_opaque = opaque;

    decoder->avio_buffer = (uint8_t *)av_malloc(FF_IO_BUFFER_SIZE);
    if (!decoder->avio_buffer) {
        return AVERROR(ENOMEM);
    }

    decoder->avio_ctx = avio_alloc_context(
        decoder->avio_buffer,
        FF_IO_BUFFER_SIZE,
        0,
        decoder,
        wrapped_read_cb,
        NULL,
        seek_cb ? wrapped_seek_cb : NULL
    );
    if (!decoder->avio_ctx) {
        av_freep(&decoder->avio_buffer);
        return AVERROR(ENOMEM);
    }
    decoder->avio_ctx->seekable = seek_cb ? AVIO_SEEKABLE_NORMAL : 0;

    decoder->fmt_ctx = avformat_alloc_context();
    if (!decoder->fmt_ctx) {
        close_internal(decoder);
        return AVERROR(ENOMEM);
    }
    decoder->fmt_ctx->pb = decoder->avio_ctx;
    decoder->fmt_ctx->flags |= AVFMT_FLAG_CUSTOM_IO;
    decoder->fmt_ctx->interrupt_callback.callback = interrupt_cb;
    decoder->fmt_ctx->interrupt_callback.opaque = decoder;

    // Keep max_analyze_duration tight for fast startup on slow links, while allowing
    // enough probesize for real-world lossless FLAC files with large embedded cover art.
    decoder->fmt_ctx->probesize = 2 * 1024 * 1024;
    decoder->fmt_ctx->max_analyze_duration = 500000; // 0.5s

    int ret = avformat_open_input(&decoder->fmt_ctx, NULL, NULL, NULL);
    if (ret < 0) {
        close_internal(decoder);
        return ret;
    }

    ret = avformat_find_stream_info(decoder->fmt_ctx, NULL);
    if (ret < 0) {
        close_internal(decoder);
        return ret;
    }

    int stream_idx = av_find_best_stream(decoder->fmt_ctx, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (stream_idx < 0) {
        close_internal(decoder);
        return stream_idx;
    }
    decoder->audio_stream_index = stream_idx;

    AVStream *stream = decoder->fmt_ctx->streams[stream_idx];
    double stream_tb_sec = valid_time_base_seconds(stream->time_base);
    if (stream_tb_sec > 0.0) {
        decoder->time_base = stream->time_base;
    } else if (stream->codecpar && stream->codecpar->sample_rate > 0) {
        decoder->time_base = (AVRational){ 1, stream->codecpar->sample_rate };
    } else {
        decoder->time_base = AV_TIME_BASE_Q;
    }

    double dur = 0.0;
    if (stream_tb_sec > 0.0 && stream->duration != AV_NOPTS_VALUE && stream->duration > 0) {
        dur = (double)stream->duration * stream_tb_sec;
    } else if (decoder->fmt_ctx->duration != AV_NOPTS_VALUE && decoder->fmt_ctx->duration > 0) {
        dur = (double)decoder->fmt_ctx->duration / (double)AV_TIME_BASE;
    }
    if (!isfinite(dur) || dur < 0.0) dur = 0.0;
    decoder->duration_seconds = dur;
    if (out_duration_seconds) *out_duration_seconds = dur;

    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) {
        close_internal(decoder);
        return AVERROR_DECODER_NOT_FOUND;
    }

    decoder->codec_ctx = avcodec_alloc_context3(codec);
    if (!decoder->codec_ctx) {
        close_internal(decoder);
        return AVERROR(ENOMEM);
    }

    ret = avcodec_parameters_to_context(decoder->codec_ctx, stream->codecpar);
    if (ret < 0) {
        close_internal(decoder);
        return ret;
    }

    decoder->codec_ctx->pkt_timebase = decoder->time_base;

    ret = avcodec_open2(decoder->codec_ctx, codec, NULL);
    if (ret < 0) {
        close_internal(decoder);
        return ret;
    }

    AVChannelLayout out_ch_layout;
    av_channel_layout_default(&out_ch_layout, out_channels);

    AVChannelLayout in_ch_layout;
    if (decoder->codec_ctx->ch_layout.nb_channels > 0) {
        av_channel_layout_copy(&in_ch_layout, &decoder->codec_ctx->ch_layout);
    } else {
        av_channel_layout_default(&in_ch_layout, 2);
    }

    ret = swr_alloc_set_opts2(
        &decoder->swr_ctx,
        &out_ch_layout,
        AV_SAMPLE_FMT_FLT,
        out_sample_rate,
        &in_ch_layout,
        decoder->codec_ctx->sample_fmt,
        decoder->codec_ctx->sample_rate > 0 ? decoder->codec_ctx->sample_rate : out_sample_rate,
        0,
        NULL
    );
    av_channel_layout_uninit(&out_ch_layout);
    av_channel_layout_uninit(&in_ch_layout);

    if (ret < 0 || !decoder->swr_ctx) {
        close_internal(decoder);
        return ret < 0 ? ret : AVERROR(ENOMEM);
    }

    ret = swr_init(decoder->swr_ctx);
    if (ret < 0) {
        close_internal(decoder);
        return ret;
    }

    decoder->packet = av_packet_alloc();
    decoder->frame = av_frame_alloc();
    if (!decoder->packet || !decoder->frame) {
        close_internal(decoder);
        return AVERROR(ENOMEM);
    }

    return 0;
}

int ff_audio_seek(FFAudioDecoder *decoder, double target_seconds) {
    if (!decoder || !decoder->fmt_ctx || decoder->audio_stream_index < 0) {
        return AVERROR(EINVAL);
    }
    if (!isfinite(target_seconds) || target_seconds < 0.0) {
        target_seconds = 0.0;
    }

    if (decoder->avio_ctx) {
        decoder->avio_ctx->eof_reached = 0;
        decoder->avio_ctx->error = 0;
    }

    AVStream *stream = decoder->fmt_ctx->streams[decoder->audio_stream_index];
    double tb_sec = valid_time_base_seconds(decoder->time_base);
    int ret = -1;
    if (tb_sec > 0.0) {
        int64_t start_pts = (stream->start_time != AV_NOPTS_VALUE) ? stream->start_time : 0;
        double scaled = target_seconds / tb_sec;
        if (isfinite(scaled)) {
            int64_t target_ts = start_pts + (int64_t)llround(scaled);
            ret = av_seek_frame(decoder->fmt_ctx, decoder->audio_stream_index, target_ts, AVSEEK_FLAG_BACKWARD);
        }
    }
    if (ret < 0 && (target_seconds > 0.0 || tb_sec <= 0.0)) {
        // Fallback to AV_TIME_BASE seek if stream-indexed seek fails or time_base is invalid.
        int64_t fallback_ts = (int64_t)llround(target_seconds * (double)AV_TIME_BASE);
        ret = av_seek_frame(decoder->fmt_ctx, -1, fallback_ts, AVSEEK_FLAG_BACKWARD);
    }
    if (ret < 0) {
        return ret;
    }

    if (decoder->has_pending_packet && decoder->packet) {
        av_packet_unref(decoder->packet);
    }
    decoder->has_pending_packet = false;
    avcodec_flush_buffers(decoder->codec_ctx);
    // Reset resampler internal delay buffer
    swr_init(decoder->swr_ctx);

    decoder->staging_head_frame = 0;
    decoder->staging_frame_count = 0;
    decoder->eof_reached = false;
    decoder->draining_codec = false;
    decoder->draining_resampler = false;
    decoder->has_seek_target = target_seconds > 0.0;
    decoder->target_seek_seconds = target_seconds;
    decoder->current_pts_seconds = target_seconds;

    return 0;
}

static int flush_resampler_into_staging(FFAudioDecoder *decoder) {
    if (!decoder || !decoder->swr_ctx || decoder->draining_resampler || decoder->has_seek_target) {
        return FF_AUDIO_EOF;
    }
    decoder->draining_resampler = true;
    int in_sample_rate = (decoder->codec_ctx && decoder->codec_ctx->sample_rate > 0)
        ? decoder->codec_ctx->sample_rate
        : decoder->out_sample_rate;
    int64_t delay = swr_get_delay(decoder->swr_ctx, in_sample_rate);
    int max_out = (int)av_rescale_rnd(
        delay + 64,
        decoder->out_sample_rate,
        in_sample_rate,
        AV_ROUND_UP
    );
    if (max_out <= 0) {
        return FF_AUDIO_EOF;
    }
    if (ensure_staging_capacity(decoder, max_out) < 0) {
        return FF_AUDIO_ERROR;
    }
    uint8_t *out_planes[1] = { (uint8_t *)decoder->staging };
    int converted = swr_convert(decoder->swr_ctx, out_planes, max_out, NULL, 0);
    if (converted < 0) {
        return FF_AUDIO_ERROR;
    }
    if (converted == 0) {
        return FF_AUDIO_EOF;
    }
    decoder->staging_head_frame = 0;
    decoder->staging_frame_count = converted;
    decoder->staging_pts_seconds = decoder->current_pts_seconds;
    decoder->current_pts_seconds += (double)converted / (double)decoder->out_sample_rate;
    return FF_AUDIO_OK;
}

static int decode_next_frame_into_staging(FFAudioDecoder *decoder) {
    while (true) {
        if (atomic_load_explicit(&decoder->interrupted, memory_order_acquire) != 0) {
            return FF_AUDIO_INTERRUPTED;
        }

        int ret = avcodec_receive_frame(decoder->codec_ctx, decoder->frame);
        if (ret == 0) {
            int64_t best_ts = decoder->frame->best_effort_timestamp;
            double frame_pts = decoder->current_pts_seconds;
            double tb_sec = valid_time_base_seconds(decoder->time_base);
            if (best_ts != AV_NOPTS_VALUE && tb_sec > 0.0) {
                AVStream *stream = decoder->fmt_ctx->streams[decoder->audio_stream_index];
                int64_t start_pts = (stream->start_time != AV_NOPTS_VALUE) ? stream->start_time : 0;
                double candidate_pts = (double)(best_ts - start_pts) * tb_sec;
                if (isfinite(candidate_pts)) {
                    frame_pts = candidate_pts < 0.0 ? 0.0 : candidate_pts;
                }
            }

            int in_sample_rate = decoder->codec_ctx->sample_rate > 0 ? decoder->codec_ctx->sample_rate : decoder->out_sample_rate;
            int64_t delay = swr_get_delay(decoder->swr_ctx, in_sample_rate);
            int max_out = (int)av_rescale_rnd(
                delay + decoder->frame->nb_samples,
                decoder->out_sample_rate,
                in_sample_rate,
                AV_ROUND_UP
            );
            if (max_out <= 0) {
                av_frame_unref(decoder->frame);
                continue;
            }
            if (ensure_staging_capacity(decoder, max_out) < 0) {
                av_frame_unref(decoder->frame);
                return FF_AUDIO_ERROR;
            }

            uint8_t *out_planes[1] = { (uint8_t *)decoder->staging };
            int converted = swr_convert(
                decoder->swr_ctx,
                out_planes,
                max_out,
                (const uint8_t **)decoder->frame->extended_data,
                decoder->frame->nb_samples
            );
            av_frame_unref(decoder->frame);

            if (converted < 0) {
                return FF_AUDIO_ERROR;
            }
            if (converted == 0) {
                continue;
            }

            int head = 0;
            int count = converted;
            double effective_pts = frame_pts;

            if (decoder->has_seek_target) {
                double frame_duration = (double)count / (double)decoder->out_sample_rate;
                double frame_end = frame_pts + frame_duration;
                if (frame_end <= decoder->target_seek_seconds) {
                    // Entire frame is before the exact seek target; discard it.
                    decoder->current_pts_seconds = frame_end;
                    continue;
                }
                if (frame_pts < decoder->target_seek_seconds) {
                    int skip = (int)llround((decoder->target_seek_seconds - frame_pts) * (double)decoder->out_sample_rate);
                    if (skip >= count) {
                        decoder->current_pts_seconds = frame_end;
                        continue;
                    }
                    if (skip > 0) {
                        head = skip;
                        count -= skip;
                        effective_pts = decoder->target_seek_seconds;
                    }
                }
                decoder->has_seek_target = false;
            }

            decoder->staging_head_frame = head;
            decoder->staging_frame_count = count;
            decoder->staging_pts_seconds = effective_pts;
            decoder->current_pts_seconds = effective_pts + (double)count / (double)decoder->out_sample_rate;
            return FF_AUDIO_OK;
        }

        if (ret == AVERROR_EOF) {
            int flush_status = flush_resampler_into_staging(decoder);
            if (flush_status == FF_AUDIO_OK) {
                return FF_AUDIO_OK;
            }
            if (flush_status == FF_AUDIO_ERROR) {
                return FF_AUDIO_ERROR;
            }
            decoder->eof_reached = true;
            return FF_AUDIO_EOF;
        }
        if (ret != AVERROR(EAGAIN)) {
            return FF_AUDIO_ERROR;
        }

        if (decoder->has_pending_packet) {
            int resend_ret = avcodec_send_packet(decoder->codec_ctx, decoder->packet);
            av_packet_unref(decoder->packet);
            decoder->has_pending_packet = false;
            if (resend_ret == 0) {
                continue;
            }
            // If resending after receive_frame EAGAIN still failed (corrupt packet), fall through to read next packet.
        }

        if (decoder->draining_codec) {
            int flush_status = flush_resampler_into_staging(decoder);
            if (flush_status == FF_AUDIO_OK) {
                return FF_AUDIO_OK;
            }
            if (flush_status == FF_AUDIO_ERROR) {
                return FF_AUDIO_ERROR;
            }
            decoder->eof_reached = true;
            return FF_AUDIO_EOF;
        }

        // Feed next packet from demuxer
        while (true) {
            if (atomic_load_explicit(&decoder->interrupted, memory_order_acquire) != 0) {
                return FF_AUDIO_INTERRUPTED;
            }
            ret = av_read_frame(decoder->fmt_ctx, decoder->packet);
            if (ret == AVERROR_EOF) {
                decoder->draining_codec = true;
                avcodec_send_packet(decoder->codec_ctx, NULL);
                break;
            }
            if (ret < 0) {
                if (atomic_load_explicit(&decoder->interrupted, memory_order_acquire) != 0 || ret == AVERROR_EXIT) {
                    return FF_AUDIO_INTERRUPTED;
                }
                return FF_AUDIO_ERROR;
            }
            if (decoder->packet->stream_index != decoder->audio_stream_index) {
                av_packet_unref(decoder->packet);
                continue;
            }
            int send_ret = avcodec_send_packet(decoder->codec_ctx, decoder->packet);
            if (send_ret == AVERROR(EAGAIN)) {
                // Preserve unsent packet until pending output frames are drained via avcodec_receive_frame.
                decoder->has_pending_packet = true;
                break;
            }
            av_packet_unref(decoder->packet);
            if (send_ret < 0) {
                // Skip corrupt packet and keep decoding
                continue;
            }
            break;
        }
    }
}

int ff_audio_read_pcm(
    FFAudioDecoder *decoder,
    float *out_pcm,
    int max_frames,
    int *out_frames_read,
    double *out_pts_seconds
) {
    if (!decoder || !out_pcm || max_frames <= 0 || !out_frames_read) {
        return FF_AUDIO_ERROR;
    }
    *out_frames_read = 0;

    if (decoder->staging_frame_count == 0) {
        if (decoder->eof_reached) {
            return FF_AUDIO_EOF;
        }
        int status = decode_next_frame_into_staging(decoder);
        if (status != FF_AUDIO_OK) {
            return status;
        }
    }

    int to_copy = decoder->staging_frame_count < max_frames ? decoder->staging_frame_count : max_frames;
    size_t sample_offset = (size_t)decoder->staging_head_frame * (size_t)decoder->out_channels;
    size_t sample_count = (size_t)to_copy * (size_t)decoder->out_channels;
    memcpy(out_pcm, decoder->staging + sample_offset, sample_count * sizeof(float));

    if (out_pts_seconds) {
        *out_pts_seconds = decoder->staging_pts_seconds;
    }

    decoder->staging_head_frame += to_copy;
    decoder->staging_frame_count -= to_copy;
    decoder->staging_pts_seconds += (double)to_copy / (double)decoder->out_sample_rate;
    *out_frames_read = to_copy;

    return FF_AUDIO_OK;
}

double ff_audio_duration(const FFAudioDecoder *decoder) {
    return decoder ? decoder->duration_seconds : 0.0;
}

// MARK: - Real-Time Lock-Free SPSC PCM Ring Buffer & Render Control

static inline uint64_t ff_double_to_bits(double v) {
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    return bits;
}

static inline double ff_bits_to_double(uint64_t bits) {
    double v = 0.0;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

static inline uint32_t ff_float_to_bits(float v) {
    uint32_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    return bits;
}

static inline float ff_bits_to_float(uint32_t bits) {
    float v = 0.0f;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

struct FFPCMRingBuffer {
    float *storage;
    int capacity_frames;
    int channels;
    double sample_rate;
    _Atomic uint64_t read_pos;
    _Atomic uint64_t write_pos;
    _Atomic uint64_t active_session_id;
    _Atomic uint64_t pts_anchor_pos;
    _Atomic uint64_t head_pts_bits;
    _Atomic uint32_t in_read;
};

FFPCMRingBuffer *ff_pcm_ring_create(int capacity_frames, int channels, double sample_rate) {
    if (capacity_frames <= 0 || channels <= 0 || sample_rate <= 0.0) return NULL;
    FFPCMRingBuffer *ring = (FFPCMRingBuffer *)calloc(1, sizeof(FFPCMRingBuffer));
    if (!ring) return NULL;
    size_t total_samples = (size_t)capacity_frames * (size_t)channels;
    ring->storage = (float *)calloc(total_samples, sizeof(float));
    if (!ring->storage) {
        free(ring);
        return NULL;
    }
    ring->capacity_frames = capacity_frames;
    ring->channels = channels;
    ring->sample_rate = sample_rate;
    atomic_init(&ring->read_pos, 0);
    atomic_init(&ring->write_pos, 0);
    atomic_init(&ring->active_session_id, 0);
    atomic_init(&ring->pts_anchor_pos, 0);
    atomic_init(&ring->head_pts_bits, ff_double_to_bits(0.0));
    atomic_init(&ring->in_read, 0);
    return ring;
}

void ff_pcm_ring_destroy(FFPCMRingBuffer *ring) {
    if (!ring) return;
    free(ring->storage);
    free(ring);
}

int ff_pcm_ring_used_frames(const FFPCMRingBuffer *ring) {
    if (!ring) return 0;
    uint64_t r = atomic_load_explicit(&ring->read_pos, memory_order_acquire);
    uint64_t w = atomic_load_explicit(&ring->write_pos, memory_order_acquire);
    if (w <= r) return 0;
    uint64_t diff = w - r;
    return diff > (uint64_t)ring->capacity_frames ? ring->capacity_frames : (int)diff;
}

int ff_pcm_ring_free_frames(const FFPCMRingBuffer *ring) {
    if (!ring) return 0;
    return ring->capacity_frames - ff_pcm_ring_used_frames(ring);
}

double ff_pcm_ring_current_pts(const FFPCMRingBuffer *ring) {
    if (!ring) return 0.0;
    uint64_t r = atomic_load_explicit(&ring->read_pos, memory_order_acquire);
    uint64_t anchor_pos = atomic_load_explicit(&ring->pts_anchor_pos, memory_order_acquire);
    double anchor_pts = ff_bits_to_double(atomic_load_explicit(&ring->head_pts_bits, memory_order_acquire));
    return anchor_pts + ((r >= anchor_pos) ? (double)(r - anchor_pos) / ring->sample_rate : 0.0);
}

void ff_pcm_ring_reset(
    FFPCMRingBuffer *ring,
    double pts_seconds,
    uint64_t session_id,
    bool set_session,
    uint64_t matching_session_id,
    bool check_matching
) {
    if (!ring) return;
    if (check_matching && atomic_load_explicit(&ring->active_session_id, memory_order_acquire) != matching_session_id) {
        return;
    }
    if (set_session) {
        atomic_store_explicit(&ring->active_session_id, session_id, memory_order_release);
    }
    uint64_t w = atomic_load_explicit(&ring->write_pos, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&ring->read_pos, memory_order_acquire);
    while (r < w) {
        if (atomic_compare_exchange_weak_explicit(&ring->read_pos, &r, w, memory_order_acq_rel, memory_order_acquire)) {
            break;
        }
    }
    atomic_store_explicit(&ring->pts_anchor_pos, w, memory_order_release);
    atomic_store_explicit(&ring->head_pts_bits, ff_double_to_bits(pts_seconds), memory_order_release);
    while (atomic_load_explicit(&ring->in_read, memory_order_acquire) != 0) {
        // Wait (<1us) on non-RT thread if RT callback was mid-memcpy during flush
    }
}

int ff_pcm_ring_write(
    FFPCMRingBuffer *ring,
    const float *frames,
    int count,
    double pts_seconds,
    uint64_t session_id
) {
    if (!ring || !frames || count <= 0) return 0;
    if (atomic_load_explicit(&ring->active_session_id, memory_order_acquire) != session_id) {
        return 0;
    }
    uint64_t r = atomic_load_explicit(&ring->read_pos, memory_order_acquire);
    uint64_t w = atomic_load_explicit(&ring->write_pos, memory_order_relaxed);
    uint64_t used = (w > r) ? (w - r) : 0;
    if (used >= (uint64_t)ring->capacity_frames) return 0;

    int available = ring->capacity_frames - (int)used;
    int to_write = count < available ? count : available;
    if (to_write <= 0) return 0;

    if (used == 0) {
        atomic_store_explicit(&ring->pts_anchor_pos, w, memory_order_release);
        atomic_store_explicit(&ring->head_pts_bits, ff_double_to_bits(pts_seconds), memory_order_release);
    }

    int write_index = (int)(w % (uint64_t)ring->capacity_frames);
    int first_part = to_write < (ring->capacity_frames - write_index) ? to_write : (ring->capacity_frames - write_index);
    size_t first_samples = (size_t)first_part * (size_t)ring->channels;
    memcpy(ring->storage + (size_t)write_index * (size_t)ring->channels, frames, first_samples * sizeof(float));

    int second_part = to_write - first_part;
    if (second_part > 0) {
        memcpy(ring->storage, frames + first_samples, (size_t)second_part * (size_t)ring->channels * sizeof(float));
    }

    if (atomic_load_explicit(&ring->active_session_id, memory_order_acquire) != session_id) {
        return 0;
    }
    atomic_store_explicit(&ring->write_pos, w + (uint64_t)to_write, memory_order_release);
    return to_write;
}

int ff_pcm_ring_read(
    FFPCMRingBuffer *ring,
    float *destination,
    int count,
    double *out_new_pts,
    int *out_remaining
) {
    if (!ring || !destination || count <= 0) {
        if (out_new_pts) *out_new_pts = 0.0;
        if (out_remaining) *out_remaining = 0;
        return 0;
    }
    atomic_store_explicit(&ring->in_read, 1, memory_order_seq_cst);
    uint64_t r = atomic_load_explicit(&ring->read_pos, memory_order_acquire);
    uint64_t w = atomic_load_explicit(&ring->write_pos, memory_order_acquire);
    uint64_t anchor_pos = atomic_load_explicit(&ring->pts_anchor_pos, memory_order_acquire);
    double anchor_pts = ff_bits_to_double(atomic_load_explicit(&ring->head_pts_bits, memory_order_acquire));

    if (w <= r) {
        if (out_new_pts) *out_new_pts = anchor_pts + ((r >= anchor_pos) ? (double)(r - anchor_pos) / ring->sample_rate : 0.0);
        if (out_remaining) *out_remaining = 0;
        atomic_store_explicit(&ring->in_read, 0, memory_order_release);
        return 0;
    }

    uint64_t avail64 = w - r;
    int avail = avail64 > (uint64_t)ring->capacity_frames ? ring->capacity_frames : (int)avail64;
    int to_read = count < avail ? count : avail;

    int read_index = (int)(r % (uint64_t)ring->capacity_frames);
    int first_part = to_read < (ring->capacity_frames - read_index) ? to_read : (ring->capacity_frames - read_index);
    size_t first_samples = (size_t)first_part * (size_t)ring->channels;
    memcpy(destination, ring->storage + (size_t)read_index * (size_t)ring->channels, first_samples * sizeof(float));

    int second_part = to_read - first_part;
    if (second_part > 0) {
        memcpy(destination + first_samples, ring->storage, (size_t)second_part * (size_t)ring->channels * sizeof(float));
    }

    uint64_t expected_r = r;
    uint64_t next_r = r + (uint64_t)to_read;
    if (!atomic_compare_exchange_strong_explicit(&ring->read_pos, &expected_r, next_r, memory_order_acq_rel, memory_order_acquire)) {
        // Flushed concurrently by seek/stop; zero the slice so stale pre-seek audio never leaks.
        memset(destination, 0, (size_t)to_read * (size_t)ring->channels * sizeof(float));
        uint64_t cur_anchor = atomic_load_explicit(&ring->pts_anchor_pos, memory_order_acquire);
        double cur_pts = ff_bits_to_double(atomic_load_explicit(&ring->head_pts_bits, memory_order_acquire));
        if (out_new_pts) *out_new_pts = cur_pts + ((expected_r >= cur_anchor) ? (double)(expected_r - cur_anchor) / ring->sample_rate : 0.0);
        if (out_remaining) *out_remaining = 0;
        atomic_store_explicit(&ring->in_read, 0, memory_order_release);
        return 0;
    }

    uint64_t latest_w = atomic_load_explicit(&ring->write_pos, memory_order_acquire);
    if (out_new_pts) *out_new_pts = anchor_pts + ((next_r >= anchor_pos) ? (double)(next_r - anchor_pos) / ring->sample_rate : 0.0);
    if (out_remaining) *out_remaining = (latest_w > next_r) ? (int)(latest_w - next_r) : 0;
    atomic_store_explicit(&ring->in_read, 0, memory_order_release);
    return to_read;
}

struct FFStreamRenderControl {
    atomic_int state;
    _Atomic uint32_t flags;
    _Atomic uint32_t pending_events;
    _Atomic uint32_t volume_bits;
    _Atomic uint64_t progress_bits;
    _Atomic uint64_t duration_bits;
    _Atomic uint64_t exact_end_host_time;
    _Atomic uint64_t estimated_end_host_time;
    _Atomic uint64_t finished_pts_bits;
};

FFStreamRenderControl *ff_render_control_create(void) {
    FFStreamRenderControl *ctrl = (FFStreamRenderControl *)calloc(1, sizeof(FFStreamRenderControl));
    if (!ctrl) return NULL;
    atomic_init(&ctrl->state, FF_RENDER_STATE_IDLE);
    atomic_init(&ctrl->flags, 0);
    atomic_init(&ctrl->pending_events, 0);
    atomic_init(&ctrl->volume_bits, ff_float_to_bits(1.0f));
    atomic_init(&ctrl->progress_bits, ff_double_to_bits(0.0));
    atomic_init(&ctrl->duration_bits, ff_double_to_bits(0.0));
    atomic_init(&ctrl->exact_end_host_time, 0);
    atomic_init(&ctrl->estimated_end_host_time, 0);
    atomic_init(&ctrl->finished_pts_bits, ff_double_to_bits(0.0));
    return ctrl;
}

void ff_render_control_destroy(FFStreamRenderControl *ctrl) {
    free(ctrl);
}

int ff_render_control_get_state(const FFStreamRenderControl *ctrl) {
    return ctrl ? atomic_load_explicit(&ctrl->state, memory_order_acquire) : FF_RENDER_STATE_IDLE;
}

void ff_render_control_set_state(FFStreamRenderControl *ctrl, int state) {
    if (!ctrl) return;
    atomic_store_explicit(&ctrl->state, state, memory_order_release);
}

bool ff_render_control_cas_state(FFStreamRenderControl *ctrl, int expected, int desired) {
    if (!ctrl) return false;
    return atomic_compare_exchange_strong_explicit(&ctrl->state, &expected, desired, memory_order_acq_rel, memory_order_acquire);
}

uint32_t ff_render_control_get_flags(const FFStreamRenderControl *ctrl) {
    return ctrl ? atomic_load_explicit(&ctrl->flags, memory_order_acquire) : 0;
}

void ff_render_control_set_flags(FFStreamRenderControl *ctrl, uint32_t mask, bool enabled) {
    if (!ctrl) return;
    if (enabled) {
        atomic_fetch_or_explicit(&ctrl->flags, mask, memory_order_acq_rel);
    } else {
        atomic_fetch_and_explicit(&ctrl->flags, ~mask, memory_order_acq_rel);
    }
}

void ff_render_control_replace_flags(FFStreamRenderControl *ctrl, uint32_t flags) {
    if (!ctrl) return;
    atomic_store_explicit(&ctrl->flags, flags, memory_order_release);
}

bool ff_render_control_test_and_set_flag(FFStreamRenderControl *ctrl, uint32_t bit) {
    if (!ctrl) return false;
    uint32_t prev = atomic_fetch_or_explicit(&ctrl->flags, bit, memory_order_acq_rel);
    return (prev & bit) == 0;
}

float ff_render_control_get_volume(const FFStreamRenderControl *ctrl) {
    return ctrl ? ff_bits_to_float(atomic_load_explicit(&ctrl->volume_bits, memory_order_acquire)) : 1.0f;
}

void ff_render_control_set_volume(FFStreamRenderControl *ctrl, float volume) {
    if (!ctrl) return;
    atomic_store_explicit(&ctrl->volume_bits, ff_float_to_bits(volume), memory_order_release);
}

double ff_render_control_get_progress(const FFStreamRenderControl *ctrl) {
    return ctrl ? ff_bits_to_double(atomic_load_explicit(&ctrl->progress_bits, memory_order_acquire)) : 0.0;
}

void ff_render_control_set_progress(FFStreamRenderControl *ctrl, double seconds) {
    if (!ctrl) return;
    atomic_store_explicit(&ctrl->progress_bits, ff_double_to_bits(seconds), memory_order_release);
}

double ff_render_control_get_duration(const FFStreamRenderControl *ctrl) {
    return ctrl ? ff_bits_to_double(atomic_load_explicit(&ctrl->duration_bits, memory_order_acquire)) : 0.0;
}

void ff_render_control_set_duration(FFStreamRenderControl *ctrl, double seconds) {
    if (!ctrl) return;
    atomic_store_explicit(&ctrl->duration_bits, ff_double_to_bits(seconds), memory_order_release);
}

uint64_t ff_render_control_get_exact_end_host_time(const FFStreamRenderControl *ctrl) {
    return ctrl ? atomic_load_explicit(&ctrl->exact_end_host_time, memory_order_acquire) : 0;
}

void ff_render_control_set_exact_end_host_time(FFStreamRenderControl *ctrl, uint64_t host_time) {
    if (!ctrl) return;
    atomic_store_explicit(&ctrl->exact_end_host_time, host_time, memory_order_release);
}

uint64_t ff_render_control_get_estimated_end_host_time(const FFStreamRenderControl *ctrl) {
    return ctrl ? atomic_load_explicit(&ctrl->estimated_end_host_time, memory_order_acquire) : 0;
}

void ff_render_control_set_estimated_end_host_time(FFStreamRenderControl *ctrl, uint64_t host_time) {
    if (!ctrl) return;
    atomic_store_explicit(&ctrl->estimated_end_host_time, host_time, memory_order_release);
}

void ff_render_control_post_events(FFStreamRenderControl *ctrl, uint32_t events, double finished_pts) {
    if (!ctrl) return;
    if ((events & FF_RENDER_EVENT_FINISHED) != 0) {
        atomic_store_explicit(&ctrl->finished_pts_bits, ff_double_to_bits(finished_pts), memory_order_release);
    }
    atomic_fetch_or_explicit(&ctrl->pending_events, events, memory_order_acq_rel);
}

uint32_t ff_render_control_take_events(FFStreamRenderControl *ctrl, double *out_finished_pts) {
    if (!ctrl) return 0;
    uint32_t events = atomic_exchange_explicit(&ctrl->pending_events, 0, memory_order_acq_rel);
    if ((events & FF_RENDER_EVENT_FINISHED) != 0 && out_finished_pts) {
        *out_finished_pts = ff_bits_to_double(atomic_load_explicit(&ctrl->finished_pts_bits, memory_order_acquire));
    }
    return events;
}

void ff_render_control_clear_events(FFStreamRenderControl *ctrl) {
    if (!ctrl) return;
    atomic_store_explicit(&ctrl->pending_events, 0, memory_order_release);
}

struct FFAtomicGateControl {
    atomic_int active;
    _Atomic uint64_t start_host_time;
};

FFAtomicGateControl *ff_atomic_gate_create(void) {
    FFAtomicGateControl *gate = (FFAtomicGateControl *)calloc(1, sizeof(FFAtomicGateControl));
    if (!gate) return NULL;
    atomic_init(&gate->active, 0);
    atomic_init(&gate->start_host_time, 0);
    return gate;
}

void ff_atomic_gate_destroy(FFAtomicGateControl *gate) {
    free(gate);
}

void ff_atomic_gate_activate(FFAtomicGateControl *gate, uint64_t start_host_time) {
    if (!gate) return;
    atomic_store_explicit(&gate->start_host_time, start_host_time, memory_order_release);
    atomic_store_explicit(&gate->active, 1, memory_order_release);
}

void ff_atomic_gate_deactivate(FFAtomicGateControl *gate) {
    if (!gate) return;
    atomic_store_explicit(&gate->active, 0, memory_order_release);
    atomic_store_explicit(&gate->start_host_time, 0, memory_order_release);
}

bool ff_atomic_gate_load(const FFAtomicGateControl *gate, uint64_t *out_start_host_time) {
    if (!gate) {
        if (out_start_host_time) *out_start_host_time = 0;
        return false;
    }
    bool is_active = atomic_load_explicit(&gate->active, memory_order_acquire) != 0;
    if (out_start_host_time) {
        *out_start_host_time = is_active ? atomic_load_explicit(&gate->start_host_time, memory_order_acquire) : 0;
    }
    return is_active;
}

void ff_atomic_gate_clear_start_time(FFAtomicGateControl *gate, uint64_t expected_host_time) {
    if (!gate) return;
    atomic_compare_exchange_strong_explicit(&gate->start_host_time, &expected_host_time, 0, memory_order_acq_rel, memory_order_acquire);
}

void ff_atomic_gate_clear_start_time_if_reached(FFAtomicGateControl *gate, uint64_t slice_end_host_time) {
    if (!gate) return;
    uint64_t current = atomic_load_explicit(&gate->start_host_time, memory_order_acquire);
    while (current != 0 && current <= slice_end_host_time) {
        if (atomic_compare_exchange_weak_explicit(
                &gate->start_host_time, &current, 0,
                memory_order_acq_rel, memory_order_acquire)) {
            break;
        }
    }
}

void ff_atomic_gate_update_start_time(FFAtomicGateControl *gate, uint64_t new_start_host_time) {
    if (!gate || new_start_host_time == 0) return;
    uint64_t current = atomic_load_explicit(&gate->start_host_time, memory_order_acquire);
    while (current != 0) {
        if (atomic_compare_exchange_weak_explicit(
                &gate->start_host_time, &current, new_start_host_time,
                memory_order_acq_rel, memory_order_acquire)) {
            break;
        }
    }
}
