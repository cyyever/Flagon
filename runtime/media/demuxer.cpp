/*
 * Flagon Media Engine — C++26 RAII FFmpeg demuxer, bitstream filters,
 * big-endian PCM byte-swap, MP4 stream name parser, and log bridge.
 *
 * Built with -std=c++26 -fno-exceptions -fno-rtti.
 */

#include "ffmpeg_raii.hpp"

#include <atomic>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <new>

using namespace flagon::media;

namespace {

constexpr AVRational kUserTimeBase = {1, 10000000};
constexpr uint32_t kFourccRoot =
    static_cast<uint32_t>('r') | (static_cast<uint32_t>('o') << 8) |
    (static_cast<uint32_t>('o') << 16) | (static_cast<uint32_t>('t') << 24);
constexpr uint32_t kFourccMoov =
    static_cast<uint32_t>('m') | (static_cast<uint32_t>('o') << 8) |
    (static_cast<uint32_t>('o') << 16) | (static_cast<uint32_t>('v') << 24);
constexpr uint32_t kFourccTrak =
    static_cast<uint32_t>('t') | (static_cast<uint32_t>('r') << 8) |
    (static_cast<uint32_t>('a') << 16) | (static_cast<uint32_t>('k') << 24);
constexpr uint32_t kFourccUdta =
    static_cast<uint32_t>('u') | (static_cast<uint32_t>('d') << 8) |
    (static_cast<uint32_t>('t') << 16) | (static_cast<uint32_t>('a') << 24);
constexpr uint32_t kFourccName =
    static_cast<uint32_t>('n') | (static_cast<uint32_t>('a') << 8) |
    (static_cast<uint32_t>('m') << 16) | (static_cast<uint32_t>('e') << 24);

/* ---------------- Logging Bridge ---------------- */

std::atomic<flagon_log_fn_t> g_log_cb{nullptr};

void ffmpeg_log_bridge(void * /*ctx*/, int level, const char *fmt, va_list vl) noexcept
{
    auto cb = g_log_cb.load(std::memory_order_acquire);
    if (!cb)
        return;

    int mapped = 0;
    if (level <= AV_LOG_ERROR)
        mapped = 2;
    else if (level <= AV_LOG_WARNING)
        mapped = 1;

    char buf[1024];
    std::vsnprintf(buf, sizeof(buf), fmt, vl);
    cb(mapped, buf);
}

/* ---------------- Time Helpers ---------------- */

int64_t to_user_time(int64_t ts, AVRational tb) noexcept
{
    return av_rescale_q_rnd(ts, tb, kUserTimeBase, AV_ROUND_PASS_MINMAX);
}

int64_t to_stream_time(const AVStream *stream, int64_t ts) noexcept
{
    if (stream->time_base.num && stream->time_base.den)
        return to_user_time(ts, stream->time_base);
    return to_user_time(ts, AV_TIME_BASE_Q);
}

int64_t context_duration(const AVFormatContext *ctx) noexcept
{
    int64_t max_duration = AV_NOPTS_VALUE;
    for (unsigned i = 0; i < ctx->nb_streams; ++i) {
        const AVStream *stream = ctx->streams[i];
        const int64_t dur = to_stream_time(stream, stream->duration);
        if (dur == AV_NOPTS_VALUE)
            continue;
        if (max_duration == AV_NOPTS_VALUE || dur > max_duration)
            max_duration = dur;
    }
    if (max_duration == AV_NOPTS_VALUE)
        return to_user_time(ctx->duration, AV_TIME_BASE_Q);
    return max_duration;
}

/* ---------------- Big-Endian PCM Byte-Swap ---------------- */

bool is_big_endian_pcm(AVCodecID id) noexcept
{
    switch (id) {
    case AV_CODEC_ID_PCM_S16BE:
    case AV_CODEC_ID_PCM_S24BE:
    case AV_CODEC_ID_PCM_S32BE:
    case AV_CODEC_ID_PCM_S64BE:
    case AV_CODEC_ID_PCM_F32BE:
    case AV_CODEC_ID_PCM_F64BE:
        return true;
    default:
        return false;
    }
}

AVCodecID opposite_endian_pcm(AVCodecID id) noexcept
{
    switch (id) {
    case AV_CODEC_ID_PCM_S16BE: return AV_CODEC_ID_PCM_S16LE;
    case AV_CODEC_ID_PCM_S24BE: return AV_CODEC_ID_PCM_S24LE;
    case AV_CODEC_ID_PCM_S32BE: return AV_CODEC_ID_PCM_S32LE;
    case AV_CODEC_ID_PCM_S64BE: return AV_CODEC_ID_PCM_S64LE;
    case AV_CODEC_ID_PCM_F32BE: return AV_CODEC_ID_PCM_F32LE;
    case AV_CODEC_ID_PCM_F64BE: return AV_CODEC_ID_PCM_F64LE;
    default:                    return id;
    }
}

bool init_pcm_byte_swap(const AVCodecParameters *par_in, AVCodecParameters *par_out) noexcept
{
    if (par_in->ch_layout.nb_channels <= 0 || par_in->sample_rate <= 0)
        return false;
    if (par_in->bits_per_coded_sample < 16 || (par_in->bits_per_coded_sample % 8) != 0)
        return false;
    if (par_out)
        par_out->codec_id = opposite_endian_pcm(par_in->codec_id);
    return true;
}

int swap_pcm_packet_in_place(const AVCodecParameters *par_in, AVPacket *pkt) noexcept
{
    const unsigned bps = static_cast<unsigned>(par_in->bits_per_coded_sample) / 8u;
    if (bps < 2)
        return 0;

    const int ret = av_packet_make_writable(pkt);
    if (ret < 0)
        return ret;

    uint8_t *buf = pkt->data;
    uint8_t *end = pkt->data + pkt->size;
    while (buf + bps <= end) {
        for (unsigned i = 0; i < bps / 2u; ++i) {
            const uint8_t tmp = buf[i];
            buf[i] = buf[bps - 1 - i];
            buf[bps - 1 - i] = tmp;
        }
        buf += bps;
    }
    return 0;
}

/* ---------------- Codec & Format Metadata Mapping ---------------- */

uint32_t audio_riff_mov_tag(AVCodecID id) noexcept
{
    const AVCodecTag *table[] = {avformat_get_riff_audio_tags(), avformat_get_mov_audio_tags(), nullptr};
    return av_codec_get_tag(table, id);
}

uint32_t video_riff_mov_tag(AVCodecID id) noexcept
{
    const AVCodecTag *table[] = {avformat_get_riff_video_tags(), avformat_get_mov_video_tags(), nullptr};
    return av_codec_get_tag(table, id);
}

flagon_demux_codec_kind_t classify_codec(AVCodecID id) noexcept
{
    switch (id) {
    case AV_CODEC_ID_AAC:         return FLAGON_DEMUX_CODEC_AAC;
    case AV_CODEC_ID_MP1:         return FLAGON_DEMUX_CODEC_MP1;
    case AV_CODEC_ID_MP3:         return FLAGON_DEMUX_CODEC_MP3;
    case AV_CODEC_ID_WMAV1:       return FLAGON_DEMUX_CODEC_WMAV1;
    case AV_CODEC_ID_WMAV2:       return FLAGON_DEMUX_CODEC_WMAV2;
    case AV_CODEC_ID_WMAPRO:      return FLAGON_DEMUX_CODEC_WMAPRO;
    case AV_CODEC_ID_WMAVOICE:    return FLAGON_DEMUX_CODEC_WMAVOICE;
    case AV_CODEC_ID_WMALOSSLESS: return FLAGON_DEMUX_CODEC_WMALOSSLESS;
    case AV_CODEC_ID_OPUS:        return FLAGON_DEMUX_CODEC_OPUS;
    case AV_CODEC_ID_VORBIS:      return FLAGON_DEMUX_CODEC_VORBIS;
    case AV_CODEC_ID_RAWVIDEO:    return FLAGON_DEMUX_CODEC_RAWVIDEO;
    case AV_CODEC_ID_MPEG1VIDEO:  return FLAGON_DEMUX_CODEC_MPEG1VIDEO;
    case AV_CODEC_ID_H264:        return FLAGON_DEMUX_CODEC_H264;
    case AV_CODEC_ID_VP9:         return FLAGON_DEMUX_CODEC_VP9;
    case AV_CODEC_ID_AV1:         return FLAGON_DEMUX_CODEC_AV1;
    case AV_CODEC_ID_HEVC:        return FLAGON_DEMUX_CODEC_HEVC;
    default:                      return FLAGON_DEMUX_CODEC_GENERIC;
    }
}

flagon_demux_raw_pix_fmt_t map_raw_pix_fmt(AVPixelFormat fmt) noexcept
{
    switch (fmt) {
    case AV_PIX_FMT_YUV420P:
    case AV_PIX_FMT_YUVJ420P: return FLAGON_DEMUX_RAW_PIX_I420;
    case AV_PIX_FMT_YUYV422:  return FLAGON_DEMUX_RAW_PIX_YUY2;
    case AV_PIX_FMT_UYVY422:  return FLAGON_DEMUX_RAW_PIX_UYVY;
    case AV_PIX_FMT_BGR0:     return FLAGON_DEMUX_RAW_PIX_RGB32;
    case AV_PIX_FMT_RGBA:     return FLAGON_DEMUX_RAW_PIX_ABGR32;
    case AV_PIX_FMT_BGRA:     return FLAGON_DEMUX_RAW_PIX_ARGB32;
    case AV_PIX_FMT_BGR24:    return FLAGON_DEMUX_RAW_PIX_RGB24;
    case AV_PIX_FMT_NV12:     return FLAGON_DEMUX_RAW_PIX_NV12;
    case AV_PIX_FMT_NV21:     return FLAGON_DEMUX_RAW_PIX_NV21;
    case AV_PIX_FMT_P010:     return FLAGON_DEMUX_RAW_PIX_P010;
    case AV_PIX_FMT_RGB565:   return FLAGON_DEMUX_RAW_PIX_RGB565;
    case AV_PIX_FMT_RGB555:   return FLAGON_DEMUX_RAW_PIX_RGB555;
    case AV_PIX_FMT_RGB8:     return FLAGON_DEMUX_RAW_PIX_RGB8;
    default:                  return FLAGON_DEMUX_RAW_PIX_NONE;
    }
}

void detect_mime_type(const char *fmt_name, const char *url, char out[256]) noexcept
{
    const char *ext = url ? std::strrchr(url, '.') : nullptr;
    if (!ext)
        ext = "";

    const char *mime = "video/x-application";
    if (std::strstr(fmt_name, "mp4"))
        mime = "video/mp4";
    else if (std::strstr(fmt_name, "avi"))
        mime = "video/avi";
    else if (std::strstr(fmt_name, "mpeg"))
        mime = "video/mpeg";
    else if (std::strstr(fmt_name, "mp3"))
        mime = "audio/mp3";
    else if (std::strstr(fmt_name, "wav"))
        mime = "audio/wav";
    else if (std::strstr(fmt_name, "asf")) {
        if (!std::strcmp(ext, ".wma"))
            mime = "audio/x-ms-wma";
        else if (!std::strcmp(ext, ".wmv"))
            mime = "video/x-ms-wmv";
        else
            mime = "video/x-ms-asf";
    } else if (std::strstr(fmt_name, "ogg")) {
        if (!std::strcmp(ext, ".oga") || !std::strcmp(ext, ".opus"))
            mime = "audio/ogg";
        else
            mime = "video/ogg";
    }
    std::snprintf(out, 256, "%s", mime);
}

constexpr uint32_t read_be32(const uint8_t p[4]) noexcept
{
    return (static_cast<uint32_t>(p[0]) << 24) |
           (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8) |
           static_cast<uint32_t>(p[3]);
}

constexpr uint64_t read_be64(const uint8_t p[8]) noexcept
{
    return (static_cast<uint64_t>(read_be32(p)) << 32) | read_be32(p + 4);
}

struct DemuxStream {
    UniqueAVBSFContext filter;
    bool eos = false;
    bool reverse_pcm = false;
};

} /* namespace */

struct flagon_demuxer {
    std::recursive_mutex mu;

    flagon_io_read_fn_t read_cb = nullptr;
    flagon_io_seek_fn_t seek_cb = nullptr;
    void *io_opaque = nullptr;

    /* Declaration order matters: ctx is destroyed BEFORE io and streams. */
    UniqueAVIOContext io;
    UniqueAVFormatContext ctx;
    std::unique_ptr<DemuxStream[]> streams;
    uint32_t stream_count = 0;

    UniqueAVPacket pkt;
    bool has_pending_packet = false;
    int32_t last_stream_idx = -1;

    static int avio_read_thunk(void *opaque, uint8_t *buf, int size) noexcept
    {
        auto *self = static_cast<flagon_demuxer *>(opaque);
        if (!self->read_cb)
            return AVERROR(EINVAL);
        const int r = self->read_cb(self->io_opaque, buf, size);
        if (r == 0)
            return AVERROR_EOF;
        if (r < 0)
            return AVERROR(EINVAL);
        return r;
    }

    static int64_t avio_seek_thunk(void *opaque, int64_t offset, int whence) noexcept
    {
        auto *self = static_cast<flagon_demuxer *>(opaque);
        if (!self->seek_cb)
            return AVERROR(EINVAL);
        int mapped = FLAGON_SEEK_SET;
        if (whence == AVSEEK_SIZE)
            mapped = FLAGON_SEEK_SIZE;
        else if (whence == SEEK_CUR)
            mapped = FLAGON_SEEK_CUR;
        else if (whence == SEEK_END)
            mapped = FLAGON_SEEK_END;
        else if (whence == SEEK_SET)
            mapped = FLAGON_SEEK_SET;
        else
            return AVERROR(EINVAL);
        const int64_t pos = self->seek_cb(self->io_opaque, offset, mapped);
        return pos < 0 ? AVERROR(EINVAL) : pos;
    }

    bool read_exact(uint8_t *dst, size_t n) noexcept
    {
        size_t done = 0;
        while (done < n) {
            const int chunk = static_cast<int>(n - done > 65536 ? 65536 : n - done);
            const int r = read_cb(io_opaque, dst + done, chunk);
            if (r <= 0)
                return false;
            done += static_cast<size_t>(r);
        }
        return true;
    }

    bool next_mov_atom(uint32_t &type, uint64_t &payload_size) noexcept
    {
        uint8_t hdr[8];
        if (!read_exact(hdr, sizeof(hdr)))
            return false;
        const uint32_t sz32 = read_be32(hdr);
        uint32_t fourcc = 0;
        std::memcpy(&fourcc, hdr + 4, sizeof(fourcc));

        if (sz32 == 0)
            return false;
        if (sz32 == 1) {
            uint8_t ext[8];
            if (!read_exact(ext, sizeof(ext)))
                return false;
            const uint64_t sz64 = read_be64(ext);
            if (sz64 < 16)
                return false;
            payload_size = sz64 - 16;
        } else {
            if (sz32 < 8)
                return false;
            payload_size = sz32 - 8;
        }
        type = fourcc;
        return true;
    }

    void parse_mp4_stream_names(uint32_t root, uint64_t container_size, int track_index, int depth) noexcept
    {
        if (depth > 16 || !seek_cb || !read_cb)
            return;
        int64_t start_pos = seek_cb(io_opaque, 0, FLAGON_SEEK_CUR);
        if (start_pos < 0)
            return;
        const uint64_t end = static_cast<uint64_t>(start_pos) + container_size;

        for (;;) {
            const int64_t cur = seek_cb(io_opaque, 0, FLAGON_SEEK_CUR);
            if (cur < 0 || static_cast<uint64_t>(cur) >= end)
                break;

            uint32_t atom = 0;
            uint64_t atom_size = 0;
            if (!next_mov_atom(atom, atom_size))
                break;

            if (root == kFourccRoot && atom == kFourccMoov) {
                parse_mp4_stream_names(atom, atom_size, 0, depth + 1);
            } else if (root == kFourccMoov && atom == kFourccTrak) {
                parse_mp4_stream_names(atom, atom_size, track_index++, depth + 1);
            } else if (root == kFourccTrak && atom == kFourccUdta) {
                parse_mp4_stream_names(atom, atom_size, track_index, depth + 1);
            } else if (root == kFourccUdta && atom == kFourccName &&
                       track_index >= 0 && static_cast<uint32_t>(track_index) < stream_count &&
                       atom_size > 0 && atom_size <= 65536) {
                std::unique_ptr<char[]> name(new (std::nothrow) char[atom_size + 1]);
                if (name && read_exact(reinterpret_cast<uint8_t *>(name.get()), static_cast<size_t>(atom_size))) {
                    name[atom_size] = '\0';
                    av_dict_set(&ctx->streams[track_index]->metadata, "name", name.get(), 0);
                } else {
                    break;
                }
            } else {
                if (atom_size > static_cast<uint64_t>(INT64_MAX))
                    break;
                if (seek_cb(io_opaque, static_cast<int64_t>(atom_size), FLAGON_SEEK_CUR) < 0)
                    break;
            }

            /* Danganronpa V3: Killing Harmony uses a cycling IMFByteStream that wraps position to 0. */
            if (seek_cb(io_opaque, 0, FLAGON_SEEK_CUR) <= 0)
                break;
        }
    }

    void parse_mp4_metadata() noexcept
    {
        if (!seek_cb || !read_cb)
            return;
        const int64_t length = seek_cb(io_opaque, 0, FLAGON_SEEK_SIZE);
        if (length <= 0)
            return;
        const int64_t saved_pos = seek_cb(io_opaque, 0, FLAGON_SEEK_CUR);
        if (saved_pos < 0)
            return;
        if (seek_cb(io_opaque, 0, FLAGON_SEEK_SET) >= 0)
            parse_mp4_stream_names(kFourccRoot, static_cast<uint64_t>(length), 0, 0);
        (void)seek_cb(io_opaque, saved_pos, FLAGON_SEEK_SET);
    }

    flagon_status_t init_streams() noexcept
    {
        stream_count = ctx->nb_streams;
        if (stream_count == 0)
            return FLAGON_OK;

        streams.reset(new (std::nothrow) DemuxStream[stream_count]);
        if (!streams)
            return FLAGON_ERR_NO_MEMORY;

        for (uint32_t i = 0; i < stream_count; ++i) {
            AVCodecParameters *par = ctx->streams[i]->codecpar;
            DemuxStream &st = streams[i];

            if (par->codec_id == AV_CODEC_ID_H264) {
                const AVBitStreamFilter *bsf = av_bsf_get_by_name("h264_mp4toannexb");
                if (bsf) {
                    AVBSFContext *raw = nullptr;
                    if (av_bsf_alloc(bsf, &raw) < 0)
                        return FLAGON_ERR_FAILED;
                    st.filter.reset(raw);
                    if (avcodec_parameters_copy(st.filter->par_in, par) < 0 ||
                        av_bsf_init(st.filter.get()) < 0)
                        return FLAGON_ERR_FAILED;
                    continue;
                }
            } else if (is_big_endian_pcm(par->codec_id)) {
                AVBSFContext *raw = nullptr;
                if (av_bsf_get_null_filter(&raw) < 0)
                    return FLAGON_ERR_FAILED;
                st.filter.reset(raw);
                if (avcodec_parameters_copy(st.filter->par_in, par) < 0 ||
                    avcodec_parameters_copy(st.filter->par_out, par) < 0)
                    return FLAGON_ERR_FAILED;
                st.reverse_pcm = init_pcm_byte_swap(par, st.filter->par_out);
                continue;
            }

            AVBSFContext *raw = nullptr;
            if (av_bsf_get_null_filter(&raw) < 0)
                return FLAGON_ERR_FAILED;
            st.filter.reset(raw);
            if (avcodec_parameters_copy(st.filter->par_in, par) < 0 ||
                avcodec_parameters_copy(st.filter->par_out, par) < 0)
                return FLAGON_ERR_FAILED;
        }
        return FLAGON_OK;
    }

    flagon_status_t next_filtered_packet() noexcept
    {
        if (has_pending_packet)
            return FLAGON_OK;

        int ret = 0;
        do {
            av_packet_unref(pkt.get());

            if (last_stream_idx >= 0 && static_cast<uint32_t>(last_stream_idx) < stream_count) {
                DemuxStream &st = streams[last_stream_idx];
                ret = av_bsf_receive_packet(st.filter.get(), pkt.get());
                if (ret == 0) {
                    if (st.reverse_pcm &&
                        swap_pcm_packet_in_place(st.filter->par_in, pkt.get()) < 0) {
                        av_packet_unref(pkt.get());
                        return FLAGON_ERR_FAILED;
                    }
                    if (pkt->stream_index < 0 ||
                        static_cast<uint32_t>(pkt->stream_index) >= stream_count) {
                        av_packet_unref(pkt.get());
                        continue;
                    }
                    has_pending_packet = true;
                    return FLAGON_OK;
                }
                if (ret == AVERROR_EOF)
                    st.eos = true;
                if (ret == AVERROR_EOF || ret == AVERROR(EAGAIN))
                    ret = 0;
                last_stream_idx = -1;
            }

            if (ret == 0) {
                ret = av_read_frame(ctx.get(), pkt.get());
                if (ret == 0) {
                    if (pkt->stream_index < 0 ||
                        static_cast<uint32_t>(pkt->stream_index) >= stream_count) {
                        av_packet_unref(pkt.get());
                        continue;
                    }
                    const int32_t sidx = pkt->stream_index;
                    ret = av_bsf_send_packet(streams[sidx].filter.get(), pkt.get());
                    if (ret >= 0)
                        last_stream_idx = sidx;
                }
            }
            av_packet_unref(pkt.get());

            if (ret == AVERROR_EOF) {
                for (uint32_t i = 0; ret == AVERROR_EOF && i < stream_count; ++i) {
                    if (streams[i].eos)
                        continue;
                    ret = av_bsf_send_packet(streams[i].filter.get(), nullptr);
                    if (ret >= 0)
                        last_stream_idx = static_cast<int32_t>(i);
                }
                if (ret == AVERROR_EOF)
                    return FLAGON_ERR_EOF;
            }
        } while (ret == 0 || ret == AVERROR(EAGAIN));

        return FLAGON_ERR_EOF;
    }
};

/* ---------------- Public C API ---------------- */

extern "C" void flagon_media_set_log_callback(flagon_log_fn_t cb)
{
    g_log_cb.store(cb, std::memory_order_release);
    av_log_set_callback(cb ? ffmpeg_log_bridge : av_log_default_callback);
}

extern "C" flagon_status_t flagon_demuxer_check(const char *mime_type)
{
    if (!mime_type)
        return FLAGON_ERR_INVALID_ARG;

    const AVInputFormat *fmt = nullptr;
    if (!std::strcmp(mime_type, "video/mp4"))             fmt = av_find_input_format("mp4");
    else if (!std::strcmp(mime_type, "video/avi"))        fmt = av_find_input_format("avi");
    else if (!std::strcmp(mime_type, "audio/wav"))        fmt = av_find_input_format("wav");
    else if (!std::strcmp(mime_type, "audio/x-ms-wma"))   fmt = av_find_input_format("asf");
    else if (!std::strcmp(mime_type, "video/x-ms-wmv"))   fmt = av_find_input_format("asf");
    else if (!std::strcmp(mime_type, "video/x-ms-asf"))   fmt = av_find_input_format("asf");
    else if (!std::strcmp(mime_type, "video/mpeg"))       fmt = av_find_input_format("mpeg");
    else if (!std::strcmp(mime_type, "audio/mp3"))        fmt = av_find_input_format("mp3");

    return fmt ? FLAGON_OK : FLAGON_ERR_NOT_SUPPORTED;
}

extern "C" flagon_status_t flagon_demuxer_create(const char *url,
                                                 flagon_io_read_fn_t read_cb,
                                                 flagon_io_seek_fn_t seek_cb,
                                                 void *io_opaque,
                                                 struct flagon_demux_open_info *info,
                                                 flagon_demuxer_t **out)
{
    if (!read_cb || !seek_cb || !info || !out)
        return FLAGON_ERR_INVALID_ARG;
    *out = nullptr;
    std::memset(info, 0, sizeof(*info));

    std::unique_ptr<flagon_demuxer> d(new (std::nothrow) flagon_demuxer());
    if (!d)
        return FLAGON_ERR_NO_MEMORY;

    d->read_cb = read_cb;
    d->seek_cb = seek_cb;
    d->io_opaque = io_opaque;

    d->pkt.reset(av_packet_alloc());
    if (!d->pkt)
        return FLAGON_ERR_NO_MEMORY;

    d->io.reset(avio_alloc_context(nullptr, 0, 0, d.get(),
                                   &flagon_demuxer::avio_read_thunk, nullptr,
                                   &flagon_demuxer::avio_seek_thunk));
    if (!d->io)
        return FLAGON_ERR_NO_MEMORY;

    AVFormatContext *raw_ctx = avformat_alloc_context();
    if (!raw_ctx)
        return FLAGON_ERR_NO_MEMORY;

    raw_ctx->pb = d->io.get();
    raw_ctx->flags |= AVFMT_FLAG_CUSTOM_IO;

    if (avformat_open_input(&raw_ctx, nullptr, nullptr, nullptr) < 0) {
        /* avformat_open_input frees raw_ctx on failure; d->io is cleaned by RAII. */
        return FLAGON_ERR_FAILED;
    }
    d->ctx.reset(raw_ctx);

    const AVInputFormat *fmt = d->ctx->iformat;
    int64_t dur = context_duration(d->ctx.get());
    if (dur == AV_NOPTS_VALUE || (fmt && fmt->name && std::strstr(fmt->name, "mp3"))) {
        if (avformat_find_stream_info(d->ctx.get(), nullptr) < 0)
            return FLAGON_ERR_FAILED;
        dur = context_duration(d->ctx.get());
    }

    const flagon_status_t st = d->init_streams();
    if (st != FLAGON_OK)
        return st;

    info->duration = dur;
    info->stream_count = d->stream_count;
    detect_mime_type(fmt && fmt->name ? fmt->name : "", url, info->mime_type);

    if (fmt && fmt->name && std::strstr(fmt->name, "mp4"))
        d->parse_mp4_metadata();

    *out = d.release();
    return FLAGON_OK;
}

extern "C" void flagon_demuxer_destroy(flagon_demuxer_t *demuxer)
{
    delete demuxer;
}

extern "C" flagon_status_t flagon_demuxer_read(flagon_demuxer_t *demuxer,
                                               void *dst, uint32_t capacity,
                                               struct flagon_demux_packet_info *info)
{
    if (!demuxer || !info)
        return FLAGON_ERR_INVALID_ARG;
    std::memset(info, 0, sizeof(*info));

    std::scoped_lock lock(demuxer->mu);

    const flagon_status_t st = demuxer->next_filtered_packet();
    if (st != FLAGON_OK)
        return st;

    AVPacket *pkt = demuxer->pkt.get();
    const uint32_t pkt_size = pkt->size > 0 ? static_cast<uint32_t>(pkt->size) : 0u;
    info->stream = static_cast<uint32_t>(pkt->stream_index);
    info->size = pkt_size;

    if (capacity < pkt_size || (pkt_size > 0 && !dst))
        return FLAGON_ERR_BUFFER_TOO_SMALL;

    const AVStream *stream = demuxer->ctx->streams[pkt->stream_index];
    info->pts = to_stream_time(stream, pkt->pts);
    info->dts = to_stream_time(stream, pkt->dts);
    info->duration = to_stream_time(stream, pkt->duration);
    if (pkt->flags & AV_PKT_FLAG_KEY)
        info->flags |= FLAGON_DEMUX_PKT_FLAG_SYNC_POINT;

    if (pkt_size > 0)
        std::memcpy(dst, pkt->data, pkt_size);

    av_packet_unref(pkt);
    demuxer->has_pending_packet = false;
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_demuxer_seek(flagon_demuxer_t *demuxer, int64_t timestamp_100ns)
{
    if (!demuxer)
        return FLAGON_ERR_INVALID_ARG;

    std::scoped_lock lock(demuxer->mu);

    const int64_t ts = av_rescale_q(timestamp_100ns, kUserTimeBase, AV_TIME_BASE_Q);
    if (avformat_seek_file(demuxer->ctx.get(), -1, 0, ts, ts, 0) < 0)
        return FLAGON_ERR_FAILED;

    for (uint32_t i = 0; i < demuxer->stream_count; ++i) {
        av_bsf_flush(demuxer->streams[i].filter.get());
        demuxer->streams[i].eos = false;
    }
    av_packet_unref(demuxer->pkt.get());
    demuxer->has_pending_packet = false;
    demuxer->last_stream_idx = -1;
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_demuxer_stream_lang(flagon_demuxer_t *demuxer, uint32_t stream,
                                                      char *buf, uint32_t buf_size)
{
    if (!demuxer || !buf || buf_size == 0)
        return FLAGON_ERR_INVALID_ARG;

    std::scoped_lock lock(demuxer->mu);
    if (stream >= demuxer->stream_count)
        return FLAGON_ERR_INVALID_ARG;

    const AVDictionaryEntry *tag =
        av_dict_get(demuxer->ctx->streams[stream]->metadata, "language", nullptr, AV_DICT_IGNORE_SUFFIX);
    if (!tag || !tag->value)
        return FLAGON_ERR_NOT_FOUND;

    std::snprintf(buf, buf_size, "%s", tag->value);
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_demuxer_stream_name(flagon_demuxer_t *demuxer, uint32_t stream,
                                                      char *buf, uint32_t buf_size)
{
    if (!demuxer || !buf || buf_size == 0)
        return FLAGON_ERR_INVALID_ARG;

    std::scoped_lock lock(demuxer->mu);
    if (stream >= demuxer->stream_count)
        return FLAGON_ERR_INVALID_ARG;

    const AVDictionary *meta = demuxer->ctx->streams[stream]->metadata;
    const AVDictionaryEntry *tag = av_dict_get(meta, "title", nullptr, AV_DICT_IGNORE_SUFFIX);
    if (!tag)
        tag = av_dict_get(meta, "name", nullptr, AV_DICT_IGNORE_SUFFIX);
    if (!tag || !tag->value)
        return FLAGON_ERR_NOT_FOUND;

    std::snprintf(buf, buf_size, "%s", tag->value);
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_demuxer_stream_info(flagon_demuxer_t *demuxer, uint32_t stream,
                                                      struct flagon_stream_info *info)
{
    if (!demuxer || !info)
        return FLAGON_ERR_INVALID_ARG;
    std::memset(info, 0, sizeof(*info));

    std::scoped_lock lock(demuxer->mu);
    if (stream >= demuxer->stream_count)
        return FLAGON_ERR_INVALID_ARG;

    const AVStream *avst = demuxer->ctx->streams[stream];
    const AVCodecParameters *par = demuxer->streams[stream].filter->par_out;

    info->codec_kind = classify_codec(par->codec_id);
    if (par->extradata && par->extradata_size > 0) {
        info->extradata = par->extradata;
        info->extradata_size = static_cast<uint32_t>(par->extradata_size);
    }

    if (par->codec_type == AVMEDIA_TYPE_AUDIO) {
        info->media_type = FLAGON_STREAM_TYPE_AUDIO;
        const int raw_ch = par->ch_layout.nb_channels;
        const uint32_t channels = raw_ch > 0 ? static_cast<uint32_t>(raw_ch) : 1u;
        info->channels = static_cast<uint32_t>(raw_ch > 0 ? raw_ch : 0);
        info->sample_rate = par->sample_rate > 0 ? static_cast<uint32_t>(par->sample_rate) : 0u;

        int bps = av_get_bits_per_sample(par->codec_id);
        if (!bps)
            bps = par->bits_per_coded_sample;
        if (!bps && (par->codec_id == AV_CODEC_ID_OPUS || par->codec_id == AV_CODEC_ID_VORBIS)) {
            const char *sgi = std::getenv("SteamGameId");
            if (sgi && (!std::strcmp(sgi, "287700") || !std::strcmp(sgi, "543900"))) {
                /* Metal Gear Solid V: The Phantom Pain divides by wBitsPerSample. */
                bps = 16;
            }
        }
        info->bits_per_sample = bps > 0 ? static_cast<uint32_t>(bps) : 0u;
        info->block_align = par->block_align > 0
                                ? static_cast<uint32_t>(par->block_align)
                                : (info->bits_per_sample * info->channels / 8u);
        info->avg_bytes_per_sec = par->bit_rate >= 8
                                      ? static_cast<uint32_t>(par->bit_rate / 8)
                                      : (info->sample_rate * info->block_align);

        if (par->ch_layout.order == AV_CHANNEL_ORDER_NATIVE && par->ch_layout.u.mask) {
            info->channel_mask = par->ch_layout.u.mask;
        } else if (channels > 2) {
            ScopedChannelLayout def_layout;
            def_layout.init_from_mask_or_default(channels, 0);
            if (def_layout.ref().order == AV_CHANNEL_ORDER_NATIVE)
                info->channel_mask = def_layout.ref().u.mask;
        }

        uint32_t tag = audio_riff_mov_tag(par->codec_id);
        if (par->codec_id == AV_CODEC_ID_OPUS)
            tag = 0x704fu; /* WAVE_FORMAT_OPUS */
        else if (par->codec_id == AV_CODEC_ID_PCM_S16BE)
            tag = 0x0001u; /* WAVE_FORMAT_PCM */
        info->codec_tag = tag;
        return FLAGON_OK;
    }

    if (par->codec_type == AVMEDIA_TYPE_VIDEO) {
        info->media_type = FLAGON_STREAM_TYPE_VIDEO;
        info->width = par->width > 0 ? static_cast<uint32_t>(par->width) : 0u;
        info->height = par->height > 0 ? static_cast<uint32_t>(par->height) : 0u;
        info->sar_num = avst->sample_aspect_ratio.num > 0
                            ? static_cast<uint32_t>(avst->sample_aspect_ratio.num) : 0u;
        info->sar_den = avst->sample_aspect_ratio.den > 0
                            ? static_cast<uint32_t>(avst->sample_aspect_ratio.den) : 0u;
        info->fps_num = avst->avg_frame_rate.num > 0
                            ? static_cast<uint32_t>(avst->avg_frame_rate.num) : 0u;
        info->fps_den = avst->avg_frame_rate.den > 0
                            ? static_cast<uint32_t>(avst->avg_frame_rate.den) : 0u;
        if (par->codec_id == AV_CODEC_ID_RAWVIDEO && par->format != AV_PIX_FMT_NONE)
            info->raw_pix_fmt = map_raw_pix_fmt(static_cast<AVPixelFormat>(par->format));
        info->codec_tag = par->codec_tag ? par->codec_tag : video_riff_mov_tag(par->codec_id);
        return FLAGON_OK;
    }

    return FLAGON_ERR_NOT_SUPPORTED;
}
