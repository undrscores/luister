// FFmpeg: what files say about themselves, pictures, and the sound of the files that miniaudio cannot play (Opus, AAC and
// ALAC). PipeWire on NixOS brings the same FFmpeg, so it is there already.
#define LUISTER_ONLY_SOUND
#include "c.h"

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

// ---- files

// Only kinds that hold music, and nothing that they refer to elsewhere.
static int open_input(AVFormatContext **f, const char *path) {
    av_log_set_level(AV_LOG_QUIET);
    AVDictionary *options = NULL;
    av_dict_set(&options, "format_whitelist", "flac,mp3,wav,w64,ogg,mov,aiff", 0);
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    int result = avformat_open_input(f, path, NULL, &options);
    av_dict_free(&options);
    return result;
}

static AVStream *sound_of(AVFormatContext *f) {
    for (unsigned i = 0; i < f->nb_streams; i++)
        if (f->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) return f->streams[i];
    return NULL;
}

static char *tag(AVFormatContext *f, AVStream *s, const char *key) {
    AVDictionaryEntry *e = av_dict_get(f->metadata, key, NULL, 0);
    if (!e && s) e = av_dict_get(s->metadata, key, NULL, 0);
    return e && e->value[0] ? strdup(e->value) : NULL;
}

int luister_read(const char *path, int picture, luister_facts *out) {
    memset(out, 0, sizeof *out);
    AVFormatContext *f = NULL;
    if (open_input(&f, path) < 0) return 0;
    AVStream *s = sound_of(f);
    // (Most files say at their begin how long they are; the others have to be looked into.)
    if (!s || (s->duration <= 0 && f->duration <= 0)) {
        avformat_find_stream_info(f, NULL);
        s = sound_of(f);
    }
    if (s && s->duration > 0) out->seconds = s->duration * av_q2d(s->time_base);
    else if (f->duration > 0) out->seconds = (double)f->duration / AV_TIME_BASE;
    out->title = tag(f, s, "title");
    out->artist = tag(f, s, "artist");
    if (!out->artist) out->artist = tag(f, s, "album_artist");
    out->album = tag(f, s, "album");
    out->track_gain = tag(f, s, "REPLAYGAIN_TRACK_GAIN");
    out->album_gain = tag(f, s, "REPLAYGAIN_ALBUM_GAIN");
    out->track_peak = tag(f, s, "REPLAYGAIN_TRACK_PEAK");
    out->album_peak = tag(f, s, "REPLAYGAIN_ALBUM_PEAK");
    out->r128_track = tag(f, s, "R128_TRACK_GAIN");
    out->r128_album = tag(f, s, "R128_ALBUM_GAIN");
    for (unsigned i = 0; picture && i < f->nb_streams; i++) {
        const AVPacket *p = &f->streams[i]->attached_pic;
        if (!(f->streams[i]->disposition & AV_DISPOSITION_ATTACHED_PIC) || p->size <= 0) continue;
        if ((out->picture = malloc(p->size))) {
            memcpy(out->picture, p->data, p->size);
            out->picture_len = p->size;
        }
        break;
    }
    avformat_close_input(&f);
    return 1;
}

void luister_free(luister_facts *x) {
    free(x->title), free(x->artist), free(x->album);
    free(x->track_gain), free(x->album_gain), free(x->track_peak), free(x->album_peak);
    free(x->r128_track), free(x->r128_album), free(x->picture);
    memset(x, 0, sizeof *x);
}

// ---- pictures

int luister_scale(const uint32_t *from, int w, int h, uint32_t *to, int to_w, int to_h) {
    struct SwsContext *s = sws_getContext(w, h, AV_PIX_FMT_0RGB32, to_w, to_h, AV_PIX_FMT_0RGB32, SWS_AREA, NULL, NULL, NULL);
    if (!s) return 0;
    const uint8_t *in[4] = {(const uint8_t *)from};
    uint8_t *out[4] = {(uint8_t *)to};
    int done = sws_scale(s, in, (int[4]){w * 4}, 0, h, out, (int[4]){to_w * 4});
    sws_freeContext(s);
    return done == to_h;
}

uint32_t *luister_picture(const uint8_t *data, size_t len, int box, int *w, int *h) {
    av_log_set_level(AV_LOG_QUIET);
    enum AVCodecID id;
    if (len < 16 || len > 64 << 20) return NULL;
    else if (!memcmp(data, "\xff\xd8\xff", 3)) id = AV_CODEC_ID_MJPEG;
    else if (!memcmp(data, "\x89PNG", 4)) id = AV_CODEC_ID_PNG;
    else if (!memcmp(data, "RIFF", 4) && !memcmp(data + 8, "WEBP", 4)) id = AV_CODEC_ID_WEBP;
    else return NULL;

    uint32_t *pixels = NULL;
    const AVCodec *codec = avcodec_find_decoder(id);
    AVCodecContext *dec = codec ? avcodec_alloc_context3(codec) : NULL;
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    if (!dec || !packet || !frame) goto end;
    dec->max_pixels = 100 * 1000 * 1000;
    dec->thread_count = 1;
    if (avcodec_open2(dec, codec, NULL) < 0 || av_new_packet(packet, len) < 0) goto end;
    memcpy(packet->data, data, len);
    if (avcodec_send_packet(dec, packet) < 0) goto end;
    avcodec_send_packet(dec, NULL);
    if (avcodec_receive_frame(dec, frame) < 0 || frame->width <= 0 || frame->height <= 0) goto end;

    double by = (double)box / FFMAX(frame->width, frame->height);
    if (by > 1) by = 1;
    *w = FFMAX(1, (int)(frame->width * by + .5));
    *h = FFMAX(1, (int)(frame->height * by + .5));
    struct SwsContext *s = sws_getContext(frame->width, frame->height, frame->format, *w, *h, AV_PIX_FMT_0RGB32,
                                          SWS_AREA, NULL, NULL, NULL);
    if (!s) goto end;
    // (Some bytes more: swscale writes in steps.)
    if (!posix_memalign((void **)&pixels, 64, (size_t)*w * *h * 4 + 64)) {
        uint8_t *out[4] = {(uint8_t *)pixels};
        if (sws_scale(s, (const uint8_t *const *)frame->data, frame->linesize, 0, frame->height, out, (int[4]){*w * 4}) != *h) {
            free(pixels);
            pixels = NULL;
        }
    } else pixels = NULL;
    sws_freeContext(s);
end:
    av_frame_free(&frame);
    av_packet_free(&packet);
    avcodec_free_context(&dec);
    return pixels;
}

// ---- sound: a decoder for miniaudio

typedef struct {
    ma_data_source_base base; // must be first
    ma_read_proc read;
    ma_seek_proc seek;
    ma_tell_proc tell;
    void *user;
    AVIOContext *io;
    AVFormatContext *f;
    AVStream *s;
    AVCodecContext *dec;
    SwrContext *swr;
    AVPacket *packet;
    AVFrame *frame;
    // What swr is set up for.
    AVChannelLayout in_layout;
    int in_format, in_rate;
    int rate, channels;
    AVChannelLayout layout;
    int64_t start, length, cursor;
    // Before this one, in samples from the begin, nothing is wanted.
    int64_t want;
    float *ready;
    int ready_cap, have, at;
    int ended;
} Decoder;

static int io_read(void *user, uint8_t *to, int len) {
    Decoder *d = user;
    size_t n = 0;
    d->read(d->user, to, len, &n);
    return n > 0 ? (int)n : AVERROR_EOF;
}

static int64_t io_seek(void *user, int64_t to, int whence) {
    Decoder *d = user;
    ma_int64 now = 0, size = -1;
    if (whence == AVSEEK_SIZE) {
        if (d->tell(d->user, &now) != MA_SUCCESS || d->seek(d->user, 0, ma_seek_origin_end) != MA_SUCCESS) return -1;
        if (d->tell(d->user, &size) != MA_SUCCESS) size = -1;
        return d->seek(d->user, now, ma_seek_origin_start) == MA_SUCCESS ? size : -1;
    }
    whence &= ~AVSEEK_FORCE;
    if (whence != SEEK_SET && whence != SEEK_CUR) return -1;
    if (d->seek(d->user, to, whence == SEEK_SET ? ma_seek_origin_start : ma_seek_origin_current) != MA_SUCCESS) return -1;
    return d->tell(d->user, &now) == MA_SUCCESS ? now : -1;
}

// Makes the next samples ready. Returns 0 at the end.
static int fill(Decoder *d) {
    d->have = d->at = 0;
    while (!d->ended) {
        int r = avcodec_receive_frame(d->dec, d->frame);
        if (r == AVERROR(EAGAIN)) {
            r = av_read_frame(d->f, d->packet);
            if (r < 0) avcodec_send_packet(d->dec, NULL);
            else {
                // (Something damaged is left out.)
                if (d->packet->stream_index == d->s->index) avcodec_send_packet(d->dec, d->packet);
                av_packet_unref(d->packet);
            }
            continue;
        }
        if (r < 0) break;
        AVFrame *x = d->frame;
        if (x->nb_samples <= 0 || x->sample_rate <= 0 || x->ch_layout.nb_channels <= 0) continue;
        if (!d->rate) {
            d->rate = x->sample_rate;
            d->channels = x->ch_layout.nb_channels;
            if (av_channel_layout_copy(&d->layout, &x->ch_layout) < 0) break;
        }
        if (!d->swr || x->format != d->in_format || x->sample_rate != d->in_rate ||
            av_channel_layout_compare(&x->ch_layout, &d->in_layout)) {
            swr_free(&d->swr);
            av_channel_layout_uninit(&d->in_layout);
            if (av_channel_layout_copy(&d->in_layout, &x->ch_layout) < 0) break;
            d->in_format = x->format;
            d->in_rate = x->sample_rate;
            if (swr_alloc_set_opts2(&d->swr, &d->layout, AV_SAMPLE_FMT_FLT, d->rate, &x->ch_layout, x->format,
                                    x->sample_rate, 0, NULL) < 0 || swr_init(d->swr) < 0) break;
        }
        int room = swr_get_out_samples(d->swr, x->nb_samples);
        if (room < 0) break;
        if (room > d->ready_cap) {
            float *more = realloc(d->ready, (size_t)room * d->channels * sizeof(float));
            if (!more) break;
            d->ready = more;
            d->ready_cap = room;
        }
        uint8_t *out[1] = {(uint8_t *)d->ready};
        int n = swr_convert(d->swr, out, room, (const uint8_t **)x->extended_data, x->nb_samples);
        if (n < 0) break;
        int skip = 0;
        if (d->want >= 0) {
            int64_t pts = x->best_effort_timestamp;
            int64_t first = pts == AV_NOPTS_VALUE ? d->want : av_rescale_q(pts - d->start, d->s->time_base, (AVRational){1, d->rate});
            if (first + n <= d->want) continue;
            if (d->want > first) skip = d->want - first;
            d->want = -1;
        }
        d->at = skip;
        d->have = n - skip;
        if (d->have > 0) return 1;
    }
    d->ended = 1;
    return 0;
}

static ma_result on_read(ma_data_source *source, void *to, ma_uint64 count, ma_uint64 *done) {
    Decoder *d = (Decoder *)source;
    float *out = to;
    ma_uint64 n = 0;
    while (n < count) {
        if (d->have == 0 && !fill(d)) break;
        int now = (int)FFMIN((ma_uint64)d->have, count - n);
        if (out) memcpy(out + n * d->channels, d->ready + (size_t)d->at * d->channels, (size_t)now * d->channels * sizeof(float));
        d->at += now;
        d->have -= now;
        n += now;
    }
    d->cursor += n;
    if (done) *done = n;
    return n > 0 ? MA_SUCCESS : MA_AT_END;
}

static ma_result on_seek(ma_data_source *source, ma_uint64 to) {
    Decoder *d = (Decoder *)source;
    if (d->length > 0 && (int64_t)to > d->length) to = d->length;
    // From a bit before it: these decoders need some sound to get going. (For that, some files have a bit before the begin.)
    int64_t ts = av_rescale_q((int64_t)to - d->rate / 10, (AVRational){1, d->rate}, d->s->time_base) + d->start;
    if (av_seek_frame(d->f, d->s->index, ts, AVSEEK_FLAG_BACKWARD) < 0) return MA_BAD_SEEK;
    avcodec_flush_buffers(d->dec);
    swr_free(&d->swr);
    d->have = d->at = d->ended = 0;
    d->want = d->cursor = to;
    return MA_SUCCESS;
}

static ma_result on_format(ma_data_source *source, ma_format *format, ma_uint32 *channels, ma_uint32 *rate, ma_channel *map, size_t cap) {
    Decoder *d = (Decoder *)source;
    if (format) *format = ma_format_f32;
    if (channels) *channels = d->channels;
    if (rate) *rate = d->rate;
    if (map) ma_channel_map_init_standard(ma_standard_channel_map_default, map, cap, d->channels);
    return MA_SUCCESS;
}

static ma_result on_cursor(ma_data_source *source, ma_uint64 *at) {
    *at = ((Decoder *)source)->cursor;
    return MA_SUCCESS;
}

static ma_result on_length(ma_data_source *source, ma_uint64 *length) {
    Decoder *d = (Decoder *)source;
    *length = d->length;
    return d->length > 0 ? MA_SUCCESS : MA_NOT_IMPLEMENTED;
}

static ma_data_source_vtable source_vtable = {on_read, on_seek, on_format, on_cursor, on_length, NULL, 0};

static void on_uninit(void *user, ma_data_source *source, const ma_allocation_callbacks *callbacks) {
    Decoder *d = (Decoder *)source;
    av_frame_free(&d->frame);
    av_packet_free(&d->packet);
    avcodec_free_context(&d->dec);
    swr_free(&d->swr);
    avformat_close_input(&d->f);
    if (d->io) av_freep(&d->io->buffer);
    avio_context_free(&d->io);
    av_channel_layout_uninit(&d->layout);
    av_channel_layout_uninit(&d->in_layout);
    free(d->ready);
    ma_data_source_uninit(&d->base);
    free(d);
}

static ma_result on_init(void *user, ma_read_proc read, ma_seek_proc seek, ma_tell_proc tell, void *file,
                         const ma_decoding_backend_config *backend, const ma_allocation_callbacks *callbacks, ma_data_source **out) {
    // What miniaudio plays itself is not for us. (An .ogg may hold either.)
    uint8_t head[64] = {0};
    size_t n = 0;
    read(file, head, sizeof head, &n);
    if (seek(file, 0, ma_seek_origin_start) != MA_SUCCESS) return MA_ERROR;
    if (memcmp(head + 4, "ftyp", 4) && (memcmp(head, "OggS", 4) || memcmp(head + 28, "OpusHead", 8))) return MA_NO_BACKEND;

    av_log_set_level(AV_LOG_QUIET);
    Decoder *d = calloc(1, sizeof *d);
    if (!d) return MA_OUT_OF_MEMORY;
    ma_data_source_config config = ma_data_source_config_init();
    config.vtable = &source_vtable;
    ma_data_source_init(&config, &d->base);
    d->read = read, d->seek = seek, d->tell = tell, d->user = file;
    d->want = -1;

    const int size = 32768;
    uint8_t *buffer = av_malloc(size);
    d->io = buffer ? avio_alloc_context(buffer, size, 0, d, io_read, NULL, io_seek) : NULL;
    if (!d->io) av_free(buffer);
    d->f = avformat_alloc_context();
    d->packet = av_packet_alloc();
    d->frame = av_frame_alloc();
    if (!d->io || !d->f || !d->packet || !d->frame) goto no;
    d->f->pb = d->io;
    AVDictionary *options = NULL;
    av_dict_set(&options, "format_whitelist", "ogg,mov", 0);
    int r = avformat_open_input(&d->f, NULL, NULL, &options);
    av_dict_free(&options);
    if (r < 0 || avformat_find_stream_info(d->f, NULL) < 0 || !(d->s = sound_of(d->f))) goto no;
    for (unsigned i = 0; i < d->f->nb_streams; i++)
        if (d->f->streams[i] != d->s) d->f->streams[i]->discard = AVDISCARD_ALL;
    const AVCodec *codec = avcodec_find_decoder(d->s->codecpar->codec_id);
    if (!codec || !(d->dec = avcodec_alloc_context3(codec))) goto no;
    if (avcodec_parameters_to_context(d->dec, d->s->codecpar) < 0) goto no;
    d->dec->pkt_timebase = d->s->time_base;
    d->dec->thread_count = 1;
    if (avcodec_open2(d->dec, codec, NULL) < 0) goto no;
    d->start = d->s->start_time == AV_NOPTS_VALUE ? 0 : d->s->start_time;
    // The first sound tells what it is like.
    if (!fill(d)) goto no;
    if (d->s->duration > 0) d->length = av_rescale_q(d->s->duration, d->s->time_base, (AVRational){1, d->rate});
    // (In Opus what comes before the begin is counted too.)
    if (codec->id == AV_CODEC_ID_OPUS && d->length > d->s->codecpar->initial_padding) d->length -= d->s->codecpar->initial_padding;
    *out = &d->base;
    return MA_SUCCESS;
no:
    on_uninit(NULL, &d->base, NULL);
    return MA_NO_BACKEND;
}

ma_decoding_backend_vtable luister_ffmpeg = {on_init, NULL, NULL, NULL, on_uninit};
