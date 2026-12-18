// SnoopCast's live streamer: reads a file (or web address) with FFmpeg and
// writes MPEG-TS for the TV while it plays. Video is copied untouched; the
// chosen audio track is copied or mixed down to stereo AAC on the fly.

#include "SnoopStream.h"

#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/opt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void snoop_stream_free(char *p) { free(p); }

static void json_escape(char *out, size_t n, const char *s) {
    size_t o = 0;
    for (; s && *s && o + 7 < n; s++) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') { out[o++] = '\\'; out[o++] = (char)c; }
        else if (c < 0x20) o += (size_t)snprintf(out + o, n - o, "\\u%04x", c);
        else out[o++] = (char)c;
    }
    out[o] = 0;
}

static AVDictionary *input_options(const char *headers) {
    AVDictionary *d = NULL;
    if (headers && *headers) av_dict_set(&d, "headers", headers, 0);
    av_dict_set(&d, "reconnect", "1", 0);
    av_dict_set(&d, "reconnect_streamed", "1", 0);
    av_dict_set(&d, "user_agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", 0);
    return d;
}

char *snoop_probe(const char *input, const char *headers) {
    av_log_set_level(AV_LOG_ERROR);
    AVFormatContext *ic = NULL;
    AVDictionary *opts = input_options(headers);
    int r = avformat_open_input(&ic, input, NULL, &opts);
    av_dict_free(&opts);
    if (r < 0) return NULL;
    if (avformat_find_stream_info(ic, NULL) < 0) { avformat_close_input(&ic); return NULL; }

    size_t cap = 8192, len = 0;
    char *out = malloc(cap);
    if (!out) { avformat_close_input(&ic); return NULL; }
#define PUT(...) do { int w = snprintf(out + len, cap - len, __VA_ARGS__); if (w > 0) len += (size_t)w < cap - len ? (size_t)w : cap - len - 1; } while (0)
    PUT("{\"format\":\"%s\",\"duration\":%.3f,\"bitrate\":%lld",
        ic->iformat->name, ic->duration > 0 ? ic->duration / (double)AV_TIME_BASE : 0.0, (long long)ic->bit_rate);
    int vi = av_find_best_stream(ic, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (vi >= 0 && !(ic->streams[vi]->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
        AVStream *st = ic->streams[vi];
        AVRational fr = av_guess_frame_rate(ic, st, NULL);
        const char *prof = avcodec_profile_name(st->codecpar->codec_id, st->codecpar->profile);
        PUT(",\"video\":{\"codec\":\"%s\",\"profile\":\"%s\",\"width\":%d,\"height\":%d,\"fps\":%.3f,\"bits\":%d}",
            avcodec_get_name(st->codecpar->codec_id), prof ? prof : "", st->codecpar->width, st->codecpar->height,
            fr.den ? av_q2d(fr) : 0.0, st->codecpar->bits_per_raw_sample);
    }
    PUT(",\"audio\":[");
    int first = 1, subs = 0;
    for (unsigned i = 0; i < ic->nb_streams; i++) {
        AVStream *st = ic->streams[i];
        if (st->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE) subs++;
        if (st->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) continue;
        AVDictionaryEntry *lang = av_dict_get(st->metadata, "language", NULL, 0);
        AVDictionaryEntry *title = av_dict_get(st->metadata, "title", NULL, 0);
        char l[64], t[256];
        json_escape(l, sizeof l, lang ? lang->value : "");
        json_escape(t, sizeof t, title ? title->value : "");
        const char *prof = avcodec_profile_name(st->codecpar->codec_id, st->codecpar->profile);
        if (len + 600 > cap) break;
        PUT("%s{\"codec\":\"%s\",\"profile\":\"%s\",\"channels\":%d,\"rate\":%d,\"lang\":\"%s\",\"title\":\"%s\",\"default\":%d}",
            first ? "" : ",", avcodec_get_name(st->codecpar->codec_id), prof ? prof : "",
            st->codecpar->ch_layout.nb_channels, st->codecpar->sample_rate, l, t,
            (st->disposition & AV_DISPOSITION_DEFAULT) ? 1 : 0);
        first = 0;
    }
    PUT("],\"subtitles\":%d}", subs);
#undef PUT
    avformat_close_input(&ic);
    return out;
}

// MARK: - Streaming

typedef struct {
    SnoopWriteFn write;
    void *ctx;
    volatile int *cancel;
    int stopped;
} Sink;

#if LIBAVFORMAT_VERSION_MAJOR >= 61
static int sink_write(void *opaque, const uint8_t *buf, int size) {
#else
static int sink_write(void *opaque, uint8_t *buf, int size) {
#endif
    Sink *s = opaque;
    if (s->stopped || (s->cancel && *s->cancel)) { s->stopped = 1; return AVERROR_EXIT; }
    int n = s->write(s->ctx, buf, size);
    if (n < 0) { s->stopped = 1; return AVERROR_EXIT; }
    return size;
}

typedef struct {
    AVFormatContext *ic, *oc;
    AVIOContext *pb;
    Sink sink;
    int vin, ain, vout, aout;
    AVCodecContext *dec, *enc;
    AVFilterGraph *graph;
    AVFilterContext *src, *buffersink;
    int g_rate, g_fmt;
    AVChannelLayout g_layout;
    AVFrame *frame, *filtered;
    AVPacket *pkt, *opkt;
    int64_t next_pts;
    int64_t base_us;            // first timestamp sent: output starts at 0 from here
    char *err;
    int err_size;
} Live;

static int lfail(Live *l, const char *what, int code) {
    char buf[128] = "";
    if (code < 0) av_strerror(code, buf, sizeof buf);
    if (l->err && l->err_size > 0)
        snprintf(l->err, (size_t)l->err_size, "%s%s%s", what, code < 0 ? ": " : "", buf);
    return code < 0 ? code : AVERROR_UNKNOWN;
}

static int write_out(Live *l, AVPacket *p, AVRational from, int out_index) {
    av_packet_rescale_ts(p, from, l->oc->streams[out_index]->time_base);
    p->stream_index = out_index;
    p->pos = -1;
    int r = av_interleaved_write_frame(l->oc, p);
    if (r < 0 && !l->sink.stopped) return lfail(l, "Couldn't send to the TV", r);
    return r < 0 ? AVERROR_EXIT : 0;
}

static int encode_audio(Live *l, AVFrame *f) {
    int r = avcodec_send_frame(l->enc, f);
    if (r < 0 && r != AVERROR_EOF) return lfail(l, "Audio encoder error", r);
    for (;;) {
        r = avcodec_receive_packet(l->enc, l->opkt);
        if (r == AVERROR(EAGAIN) || r == AVERROR_EOF) return 0;
        if (r < 0) return lfail(l, "Audio encoder error", r);
        r = write_out(l, l->opkt, l->enc->time_base, l->aout);
        av_packet_unref(l->opkt);
        if (r < 0) return r;
    }
}

static int build_graph(Live *l, AVFrame *f) {
    avfilter_graph_free(&l->graph);
    l->graph = avfilter_graph_alloc();
    if (!l->graph) return AVERROR(ENOMEM);
    char args[512], lay[128];
    AVChannelLayout in;
    if (f->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC || !f->ch_layout.nb_channels)
        av_channel_layout_default(&in, f->ch_layout.nb_channels ? f->ch_layout.nb_channels : 2);
    else
        av_channel_layout_copy(&in, &f->ch_layout);
    av_channel_layout_describe(&in, lay, sizeof lay);
    av_channel_layout_uninit(&in);
    snprintf(args, sizeof args, "time_base=1/%d:sample_rate=%d:sample_fmt=%s:channel_layout=%s",
             f->sample_rate, f->sample_rate, av_get_sample_fmt_name(f->format), lay);
    int r = avfilter_graph_create_filter(&l->src, avfilter_get_by_name("abuffer"), "in", args, NULL, l->graph);
    if (r < 0) return lfail(l, "Audio mixer error", r);
    r = avfilter_graph_create_filter(&l->buffersink, avfilter_get_by_name("abuffersink"), "out", NULL, NULL, l->graph);
    if (r < 0) return lfail(l, "Audio mixer error", r);
    // Stereo downmix that keeps dialogue clear: centre and surrounds folded in at -3 dB.
    char chain[256];
    snprintf(chain, sizeof chain,
             "aresample=%d:matrix_encoding=none:center_mix_level=0.707:surround_mix_level=0.707:lfe_mix_level=0,"
             "aformat=sample_fmts=fltp:sample_rates=%d:channel_layouts=stereo",
             l->enc->sample_rate, l->enc->sample_rate);
    AVFilterInOut *outputs = avfilter_inout_alloc(), *inputs = avfilter_inout_alloc();
    outputs->name = av_strdup("in"); outputs->filter_ctx = l->src; outputs->pad_idx = 0; outputs->next = NULL;
    inputs->name = av_strdup("out"); inputs->filter_ctx = l->buffersink; inputs->pad_idx = 0; inputs->next = NULL;
    r = avfilter_graph_parse_ptr(l->graph, chain, &inputs, &outputs, NULL);
    avfilter_inout_free(&inputs);
    avfilter_inout_free(&outputs);
    if (r < 0) return lfail(l, "Audio mixer error", r);
    if ((r = avfilter_graph_config(l->graph, NULL)) < 0) return lfail(l, "Audio mixer error", r);
    av_buffersink_set_frame_size(l->buffersink, (unsigned)l->enc->frame_size);
    l->g_rate = f->sample_rate;
    l->g_fmt = f->format;
    av_channel_layout_uninit(&l->g_layout);
    av_channel_layout_copy(&l->g_layout, &f->ch_layout);
    return 0;
}

static int drain_graph(Live *l) {
    for (;;) {
        int r = av_buffersink_get_frame(l->buffersink, l->filtered);
        if (r == AVERROR(EAGAIN) || r == AVERROR_EOF) return 0;
        if (r < 0) return lfail(l, "Audio mixer error", r);
        AVRational tb = av_buffersink_get_time_base(l->buffersink);
        int64_t pts = l->filtered->pts == AV_NOPTS_VALUE ? l->next_pts
                    : av_rescale_q(l->filtered->pts, tb, l->enc->time_base);
        if (l->next_pts != AV_NOPTS_VALUE && pts < l->next_pts) pts = l->next_pts;
        l->filtered->pts = pts;
        l->next_pts = pts + l->filtered->nb_samples;
        r = encode_audio(l, l->filtered);
        av_frame_unref(l->filtered);
        if (r < 0) return r;
    }
}

static int push_audio(Live *l, AVFrame *f) {
    int r;
    if (f) {
        if (!l->graph || f->sample_rate != l->g_rate || f->format != l->g_fmt ||
            av_channel_layout_compare(&f->ch_layout, &l->g_layout)) {
            if (l->graph) {
                if ((r = av_buffersrc_add_frame(l->src, NULL)) < 0) return lfail(l, "Audio mixer error", r);
                if ((r = drain_graph(l)) < 0) return r;
            }
            if ((r = build_graph(l, f)) < 0) return r;
        }
        AVRational in_tb = l->ic->streams[l->ain]->time_base;
        if (f->pts != AV_NOPTS_VALUE) f->pts = av_rescale_q(f->pts, in_tb, (AVRational){1, f->sample_rate});
        if (l->next_pts == AV_NOPTS_VALUE && f->pts != AV_NOPTS_VALUE)
            l->next_pts = av_rescale_q(f->pts, (AVRational){1, f->sample_rate}, l->enc->time_base);
    } else if (!l->graph) {
        return 0;
    }
    r = av_buffersrc_add_frame_flags(l->src, f, AV_BUFFERSRC_FLAG_KEEP_REF);
    if (r < 0) return lfail(l, "Audio mixer error", r);
    return drain_graph(l);
}

static int decode_audio(Live *l, AVPacket *p) {
    int r = avcodec_send_packet(l->dec, p);
    if (r < 0 && r != AVERROR_EOF) return r == AVERROR_INVALIDDATA ? 0 : lfail(l, "Audio decoder error", r);
    for (;;) {
        r = avcodec_receive_frame(l->dec, l->frame);
        if (r == AVERROR(EAGAIN) || r == AVERROR_EOF) return 0;
        if (r == AVERROR_INVALIDDATA) continue;
        if (r < 0) return lfail(l, "Audio decoder error", r);
        l->frame->pts = l->frame->best_effort_timestamp;
        r = push_audio(l, l->frame);
        av_frame_unref(l->frame);
        if (r < 0) return r;
    }
}

static int setup_audio_encoder(Live *l, AVStream *ist, int bitrate) {
    const AVCodec *dc = avcodec_find_decoder(ist->codecpar->codec_id);
    if (!dc) return lfail(l, "SnoopCast can't decode this audio", 0);
    l->dec = avcodec_alloc_context3(dc);
    if (!l->dec) return AVERROR(ENOMEM);
    avcodec_parameters_to_context(l->dec, ist->codecpar);
    l->dec->pkt_timebase = ist->time_base;
    // Ask DTS/AC-3/TrueHD decoders for stereo where they can do it themselves.
    int r = avcodec_open2(l->dec, dc, NULL);
    if (r < 0) return lfail(l, "Couldn't open the audio", r);

    const AVCodec *ec = avcodec_find_encoder_by_name("aac");
    if (!ec) return lfail(l, "No AAC encoder", 0);
    l->enc = avcodec_alloc_context3(ec);
    if (!l->enc) return AVERROR(ENOMEM);
    int sr = ist->codecpar->sample_rate;
    if (sr != 48000 && sr != 44100) sr = 48000;
    l->enc->sample_rate = sr;
    l->enc->sample_fmt = AV_SAMPLE_FMT_FLTP;
    av_channel_layout_default(&l->enc->ch_layout, 2);
    l->enc->bit_rate = bitrate > 0 ? bitrate : 192000;
    l->enc->time_base = (AVRational){1, sr};
    if ((r = avcodec_open2(l->enc, ec, NULL)) < 0) return lfail(l, "Couldn't start the stereo mixer", r);
    AVStream *os = l->oc->streams[l->aout];
    avcodec_parameters_from_context(os->codecpar, l->enc);
    os->time_base = l->enc->time_base;
    av_dict_copy(&os->metadata, ist->metadata, 0);
    l->next_pts = AV_NOPTS_VALUE;
    return 0;
}

int snoop_stream(const SnoopStreamOptions *o, SnoopWriteFn write, void *ctx,
                 volatile int *cancel, char *error, int error_size) {
    av_log_set_level(AV_LOG_ERROR);
    Live live = {0};
    Live *l = &live;
    l->err = error; l->err_size = error_size;
    l->vin = l->ain = l->vout = l->aout = -1;
    l->base_us = AV_NOPTS_VALUE;
    l->sink.write = write; l->sink.ctx = ctx; l->sink.cancel = cancel;
    if (error && error_size) error[0] = 0;
    int r, header = 0;
    uint8_t *iobuf = NULL;

    AVDictionary *opts = input_options(o->headers);
    r = avformat_open_input(&l->ic, o->input, NULL, &opts);
    av_dict_free(&opts);
    if (r < 0) { lfail(l, "Couldn't open the video", r); goto done; }
    if ((r = avformat_find_stream_info(l->ic, NULL)) < 0) { lfail(l, "Couldn't read the video", r); goto done; }

    l->vin = av_find_best_stream(l->ic, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (l->vin >= 0 && (l->ic->streams[l->vin]->disposition & AV_DISPOSITION_ATTACHED_PIC)) l->vin = -1;
    if (o->audio_number >= 0) {
        int seen = 0;
        for (unsigned i = 0; i < l->ic->nb_streams; i++)
            if (l->ic->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO && seen++ == o->audio_number) { l->ain = (int)i; break; }
        if (l->ain < 0) l->ain = av_find_best_stream(l->ic, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    }

    if ((r = avformat_alloc_output_context2(&l->oc, NULL, "mpegts", NULL)) < 0) { lfail(l, "Output error", r); goto done; }
    iobuf = av_malloc(64 * 1024);
    l->pb = avio_alloc_context(iobuf, 64 * 1024, 1, &l->sink, NULL, sink_write, NULL);
    if (!iobuf || !l->pb) { r = AVERROR(ENOMEM); lfail(l, "Out of memory", r); goto done; }
    iobuf = NULL;   // owned by pb now
    l->oc->pb = l->pb;
    l->oc->flags |= AVFMT_FLAG_CUSTOM_IO;

    if (l->vin >= 0) {
        AVStream *ist = l->ic->streams[l->vin], *os = avformat_new_stream(l->oc, NULL);
        if (!os) { r = AVERROR(ENOMEM); goto done; }
        avcodec_parameters_copy(os->codecpar, ist->codecpar);
        os->codecpar->codec_tag = 0;
        os->time_base = ist->time_base;
        os->avg_frame_rate = ist->avg_frame_rate;
        l->vout = os->index;
    }
    if (l->ain >= 0) {
        AVStream *ist = l->ic->streams[l->ain], *os = avformat_new_stream(l->oc, NULL);
        if (!os) { r = AVERROR(ENOMEM); goto done; }
        l->aout = os->index;
        if (o->audio_mode == SNOOP_AUDIO_STEREO) {
            if ((r = setup_audio_encoder(l, ist, o->audio_bitrate)) < 0) goto done;
        } else {
            avcodec_parameters_copy(os->codecpar, ist->codecpar);
            os->codecpar->codec_tag = 0;
            os->time_base = ist->time_base;
            av_dict_copy(&os->metadata, ist->metadata, 0);
        }
    }
    if (l->oc->nb_streams == 0) { r = AVERROR(EINVAL); lfail(l, "Nothing to play in this file", 0); goto done; }

    if (o->start > 0.5) {
        int64_t ts = (int64_t)(o->start * AV_TIME_BASE);
        if (l->ic->start_time != AV_NOPTS_VALUE) ts += l->ic->start_time;
        avformat_seek_file(l->ic, -1, INT64_MIN, ts, ts, 0);
    }

    AVDictionary *mux = NULL;
    av_dict_set(&mux, "mpegts_flags", "resend_headers", 0);
    r = avformat_write_header(l->oc, &mux);
    av_dict_free(&mux);
    if (r < 0) { if (!l->sink.stopped) lfail(l, "Couldn't start the stream", r); goto done; }
    header = 1;

    l->frame = av_frame_alloc(); l->filtered = av_frame_alloc();
    l->pkt = av_packet_alloc(); l->opkt = av_packet_alloc();
    if (!l->frame || !l->filtered || !l->pkt || !l->opkt) { r = AVERROR(ENOMEM); goto done; }

    for (;;) {
        if (cancel && *cancel) { r = 1; goto done; }
        r = av_read_frame(l->ic, l->pkt);
        if (r == AVERROR_EOF || (r < 0 && avio_feof(l->ic->pb))) break;
        if (r < 0) { lfail(l, "Couldn't read the video", r); goto done; }
        int idx = l->pkt->stream_index;
        if (idx != l->vin && idx != l->ain) { av_packet_unref(l->pkt); continue; }
        // Start the output clock at 0 from the first packet (the keyframe at or before `start`).
        AVRational tb = l->ic->streams[idx]->time_base;
        int64_t t = l->pkt->dts != AV_NOPTS_VALUE ? l->pkt->dts : l->pkt->pts;
        if (l->base_us == AV_NOPTS_VALUE && t != AV_NOPTS_VALUE && (idx == l->vin || l->vin < 0)) {
            l->base_us = av_rescale_q(t, tb, AV_TIME_BASE_Q);
            if (o->actual_start) {
                int64_t zero = l->ic->start_time != AV_NOPTS_VALUE ? l->ic->start_time : 0;
                *o->actual_start = (l->base_us - zero) / (double)AV_TIME_BASE;
            }
        }
        if (l->base_us == AV_NOPTS_VALUE) { av_packet_unref(l->pkt); continue; }   // audio before the first video frame
        int64_t shift = av_rescale_q(l->base_us, AV_TIME_BASE_Q, tb);
        if (l->pkt->pts != AV_NOPTS_VALUE) l->pkt->pts -= shift;
        if (l->pkt->dts != AV_NOPTS_VALUE) l->pkt->dts -= shift;
        if ((l->pkt->dts != AV_NOPTS_VALUE && l->pkt->dts < 0 && idx == l->ain)) { av_packet_unref(l->pkt); continue; }
        if (idx == l->vin) {
            r = write_out(l, l->pkt, l->ic->streams[idx]->time_base, l->vout);
        } else if (idx == l->ain) {
            if (l->enc) r = decode_audio(l, l->pkt);
            else r = write_out(l, l->pkt, l->ic->streams[idx]->time_base, l->aout);
        } else {
            r = 0;
        }
        av_packet_unref(l->pkt);
        if (r < 0) { if (l->sink.stopped) r = 1; goto done; }
    }
    if (l->enc) {
        decode_audio(l, NULL);
        push_audio(l, NULL);
        encode_audio(l, NULL);
    }
    av_write_trailer(l->oc);
    header = 0;
    avio_flush(l->pb);
    r = l->sink.stopped ? 1 : 0;

done:
    if (header) av_write_trailer(l->oc);
    if (r < 0 && l->sink.stopped) r = 1;
    avcodec_free_context(&l->dec);
    avcodec_free_context(&l->enc);
    avfilter_graph_free(&l->graph);
    av_channel_layout_uninit(&l->g_layout);
    av_frame_free(&l->frame);
    av_frame_free(&l->filtered);
    av_packet_free(&l->pkt);
    av_packet_free(&l->opkt);
    if (l->pb) { av_freep(&l->pb->buffer); avio_context_free(&l->pb); }
    av_free(iobuf);
    if (l->oc) avformat_free_context(l->oc);
    avformat_close_input(&l->ic);
    return r;
}
