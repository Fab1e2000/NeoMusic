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

    atomic_int interrupted;
};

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
    decoder->time_base = stream->time_base;

    double dur = 0.0;
    if (stream->duration != AV_NOPTS_VALUE && stream->duration > 0) {
        dur = (double)stream->duration * av_q2d(stream->time_base);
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

    decoder->codec_ctx->pkt_timebase = stream->time_base;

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
    int64_t start_pts = (stream->start_time != AV_NOPTS_VALUE) ? stream->start_time : 0;
    int64_t target_ts = start_pts + (int64_t)llround(target_seconds / av_q2d(decoder->time_base));

    int ret = av_seek_frame(decoder->fmt_ctx, decoder->audio_stream_index, target_ts, AVSEEK_FLAG_BACKWARD);
    if (ret < 0 && target_seconds > 0.0) {
        // Fallback to AV_TIME_BASE seek if stream-indexed seek fails.
        int64_t fallback_ts = (int64_t)llround(target_seconds * (double)AV_TIME_BASE);
        ret = av_seek_frame(decoder->fmt_ctx, -1, fallback_ts, AVSEEK_FLAG_BACKWARD);
    }
    if (ret < 0) {
        return ret;
    }

    avcodec_flush_buffers(decoder->codec_ctx);
    // Reset resampler internal delay buffer
    swr_init(decoder->swr_ctx);

    decoder->staging_head_frame = 0;
    decoder->staging_frame_count = 0;
    decoder->eof_reached = false;
    decoder->draining_codec = false;
    decoder->has_seek_target = target_seconds > 0.0;
    decoder->target_seek_seconds = target_seconds;
    decoder->current_pts_seconds = target_seconds;

    return 0;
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
            if (best_ts != AV_NOPTS_VALUE) {
                AVStream *stream = decoder->fmt_ctx->streams[decoder->audio_stream_index];
                int64_t start_pts = (stream->start_time != AV_NOPTS_VALUE) ? stream->start_time : 0;
                frame_pts = (double)(best_ts - start_pts) * av_q2d(decoder->time_base);
                if (frame_pts < 0.0) frame_pts = 0.0;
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
            decoder->eof_reached = true;
            return FF_AUDIO_EOF;
        }
        if (ret != AVERROR(EAGAIN)) {
            return FF_AUDIO_ERROR;
        }

        if (decoder->draining_codec) {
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
            av_packet_unref(decoder->packet);
            if (send_ret < 0 && send_ret != AVERROR(EAGAIN)) {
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
