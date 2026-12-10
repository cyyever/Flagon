/*
 * Flagon Media Engine — C++26 RAII unified demux -> decode/convert/resample -> FIFO
 * reader pipeline for wmvcore (and direct native host tests).
 *
 * Built with -std=c++26 -fno-exceptions -fno-rtti.
 */

#include "flagon_media.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <new>
#include <utility>
#include <vector>

namespace {

struct VideoDecDeleter {
    void operator()(flagon_video_decoder_t *p) const noexcept { flagon_video_decoder_destroy(p); }
};
struct AudioDecDeleter {
    void operator()(flagon_audio_decoder_t *p) const noexcept { flagon_audio_decoder_destroy(p); }
};
struct VideoConvDeleter {
    void operator()(flagon_video_converter_t *p) const noexcept { flagon_video_converter_destroy(p); }
};
struct AudioResampDeleter {
    void operator()(flagon_audio_resampler_t *p) const noexcept { flagon_audio_resampler_destroy(p); }
};

using UniqueVideoDec    = std::unique_ptr<flagon_video_decoder_t, VideoDecDeleter>;
using UniqueAudioDec    = std::unique_ptr<flagon_audio_decoder_t, AudioDecDeleter>;
using UniqueVideoConv   = std::unique_ptr<flagon_video_converter_t, VideoConvDeleter>;
using UniqueAudioResamp = std::unique_ptr<flagon_audio_resampler_t, AudioResampDeleter>;

uint32_t sample_bytes_for_fmt(flagon_sample_fmt_t fmt) noexcept {
    switch (fmt) {
    case FLAGON_SAMPLE_FMT_U8:  return 1;
    case FLAGON_SAMPLE_FMT_S16: return 2;
    case FLAGON_SAMPLE_FMT_S24: return 3;
    case FLAGON_SAMPLE_FMT_S32:
    case FLAGON_SAMPLE_FMT_F32: return 4;
    case FLAGON_SAMPLE_FMT_F64: return 8;
    default:                    return 2;
    }
}

uint32_t video_abs_stride_for_fmt(flagon_pix_fmt_t fmt, uint32_t width) noexcept {
    switch (fmt) {
    case FLAGON_PIX_FMT_NV12:
    case FLAGON_PIX_FMT_YV12:
    case FLAGON_PIX_FMT_I420:
        return width;
    case FLAGON_PIX_FMT_YUY2:
    case FLAGON_PIX_FMT_UYVY:
    case FLAGON_PIX_FMT_YVYU:
    case FLAGON_PIX_FMT_RGB565:
    case FLAGON_PIX_FMT_RGB555:
        return width * 2u;
    case FLAGON_PIX_FMT_BGR24:
        return (width * 3u + 3u) & ~3u;
    case FLAGON_PIX_FMT_GRAY8:
        return (width + 3u) & ~3u;
    case FLAGON_PIX_FMT_BGRA:
    case FLAGON_PIX_FMT_RGBA:
    case FLAGON_PIX_FMT_AYUV:
    default:
        return width * 4u;
    }
}

uint32_t video_frame_bytes_for_fmt(flagon_pix_fmt_t fmt, uint32_t width, uint32_t height) noexcept {
    const uint32_t stride = video_abs_stride_for_fmt(fmt, width);
    if (fmt == FLAGON_PIX_FMT_NV12)
        return stride * height + stride * ((height + 1u) / 2u);
    if (fmt == FLAGON_PIX_FMT_YV12 || fmt == FLAGON_PIX_FMT_I420) {
        const uint32_t uv_stride = (stride + 1u) / 2u;
        const uint32_t uv_height = (height + 1u) / 2u;
        return stride * height + 2u * uv_stride * uv_height;
    }
    return stride * height;
}

struct QueuedSample {
    std::vector<uint8_t> data;
    uint32_t offset = 0;
    uint64_t pts = 0;
    uint64_t duration = 0;
    uint32_t flags = 0;

    [[nodiscard]] uint64_t elapsed_at(uint32_t position) const noexcept {
        const uint32_t total = static_cast<uint32_t>(data.size());
        return total ? (duration / total) * position +
                           ((duration % total) * position) / total
                     : 0;
    }

    [[nodiscard]] uint64_t current_pts() const noexcept {
        return pts + elapsed_at(offset);
    }
};

struct SampleQueue {
    std::deque<QueuedSample> samples;
    uint64_t next_audio_pts = 0;

    void clear() noexcept {
        samples.clear();
        next_audio_pts = 0;
    }

    [[nodiscard]] bool empty() const noexcept { return samples.empty(); }

    [[nodiscard]] bool peek_pts(uint64_t &out_pts) const noexcept {
        if (samples.empty()) return false;
        out_pts = samples.front().current_pts();
        return true;
    }

    void push(std::vector<uint8_t> &&buf, uint64_t pts, uint64_t duration, uint32_t flags) noexcept {
        QueuedSample s;
        s.data = std::move(buf);
        s.pts = pts;
        s.duration = duration;
        s.flags = flags;
        samples.push_back(std::move(s));
    }

    void push_copy(const uint8_t *src, uint32_t size, uint64_t pts, uint64_t duration, uint32_t flags) noexcept {
        std::vector<uint8_t> buf;
        if (size > 0 && src) {
            buf.assign(src, src + size);
        }
        push(std::move(buf), pts, duration, flags);
    }

    void push_audio(std::vector<uint8_t> &&buf, bool has_pts, uint64_t pts, uint64_t duration, uint32_t flags) noexcept {
        const uint64_t effective_pts = (has_pts && (pts > 0 || next_audio_pts == 0))
                                           ? pts
                                           : next_audio_pts;
        push(std::move(buf), effective_pts, duration, flags);
        next_audio_pts = effective_pts + duration;
    }

    [[nodiscard]] uint32_t next_chunk_size(uint32_t max_chunk, uint32_t block_align) const noexcept {
        if (samples.empty()) return 0;
        const QueuedSample &s = samples.front();
        const uint32_t avail = static_cast<uint32_t>(s.data.size()) - s.offset;
        if (max_chunk > 0 && avail > max_chunk) {
            const uint32_t align = block_align ? block_align : 1u;
            uint32_t chunk = max_chunk - (max_chunk % align);
            if (chunk == 0) chunk = std::min(avail, max_chunk);
            return chunk;
        }
        return avail;
    }

    void pop_chunk(uint32_t chunk, void *dst, uint64_t &out_pts, uint64_t &out_dur, uint32_t &out_flags) noexcept {
        QueuedSample &s = samples.front();
        const uint32_t total = static_cast<uint32_t>(s.data.size());
        if (chunk > 0 && dst) {
            std::memcpy(dst, s.data.data() + s.offset, chunk);
        }
        if (total > 0) {
            out_pts = s.current_pts();
            out_dur = s.elapsed_at(s.offset + chunk) - s.elapsed_at(s.offset);
        } else {
            out_pts = s.pts;
            out_dur = s.duration;
        }
        out_flags = s.flags;
        s.offset += chunk;
        s.flags &= ~FLAGON_READER_SAMPLE_FLAG_DISCONTINUITY;
        if (s.offset >= total) {
            samples.pop_front();
        }
    }
};

struct ReaderStream {
    bool configured = false;
    bool is_video = false;
    bool is_raw = false;
    bool selected = false;
    bool read_compressed = false;
    bool eos = false;
    bool discontinuity = true;
    bool decoder_ready = false;
    bool decoder_failed = false;
    bool draining = false;

    /* Video config */
    flagon_video_decoder_config video_dec_cfg{};
    flagon_video_format video_raw_in_fmt{};
    uint64_t video_default_dur = 0;

    /* Audio config */
    flagon_audio_decoder_config audio_dec_cfg{};
    flagon_audio_format audio_raw_in_fmt{};
    uint32_t audio_max_chunk = 16384;

    std::vector<uint8_t> extradata;

    UniqueVideoDec video_dec;
    UniqueAudioDec audio_dec;
    UniqueVideoConv video_conv;
    UniqueAudioResamp audio_resamp;

    SampleQueue queue;

    uint32_t take_flags(uint32_t flags) noexcept {
        if (discontinuity) {
            flags |= FLAGON_READER_SAMPLE_FLAG_DISCONTINUITY;
            discontinuity = false;
        }
        return flags;
    }

    void destroy_decoders() noexcept {
        video_dec.reset();
        audio_dec.reset();
        video_conv.reset();
        audio_resamp.reset();
        decoder_ready = false;
        decoder_failed = false;
        draining = false;
    }

    void flush_decoders() noexcept {
        if (video_dec) flagon_video_decoder_flush(video_dec.get());
        if (audio_dec) flagon_audio_decoder_flush(audio_dec.get());
        if (audio_resamp) flagon_audio_resampler_flush(audio_resamp.get());
        draining = false;
    }

    [[nodiscard]] uint32_t audio_out_block_align() const noexcept {
        const uint32_t ch = audio_dec_cfg.output.channels ? audio_dec_cfg.output.channels : 1u;
        return std::max(1u, ch * sample_bytes_for_fmt(audio_dec_cfg.output.sample_fmt));
    }

    bool ensure_decoder() noexcept {
        if (decoder_ready) return true;
        if (decoder_failed) return false;

        if (is_video) {
            if (is_raw) {
                if (video_raw_in_fmt.pix_fmt != video_dec_cfg.output.pix_fmt ||
                    video_raw_in_fmt.width != video_dec_cfg.output.width ||
                    video_raw_in_fmt.height != video_dec_cfg.output.height ||
                    video_raw_in_fmt.stride != video_dec_cfg.output.stride) {
                    flagon_video_converter_t *conv = nullptr;
                    if (flagon_video_converter_create(&video_raw_in_fmt, &video_dec_cfg.output, &conv) != FLAGON_OK) {
                        decoder_failed = true;
                        return false;
                    }
                    video_conv.reset(conv);
                }
                decoder_ready = true;
                return true;
            }
            flagon_video_decoder_t *dec = nullptr;
            if (flagon_video_decoder_create(&video_dec_cfg,
                                            extradata.empty() ? nullptr : extradata.data(),
                                            static_cast<uint32_t>(extradata.size()),
                                            &dec) != FLAGON_OK) {
                decoder_failed = true;
                return false;
            }
            video_dec.reset(dec);
            decoder_ready = true;
            return true;
        }

        /* Audio */
        if (is_raw) {
            if (audio_raw_in_fmt.sample_fmt != audio_dec_cfg.output.sample_fmt ||
                audio_raw_in_fmt.channels != audio_dec_cfg.output.channels ||
                audio_raw_in_fmt.sample_rate != audio_dec_cfg.output.sample_rate) {
                flagon_audio_resampler_t *res = nullptr;
                if (flagon_audio_resampler_create(&audio_raw_in_fmt, &audio_dec_cfg.output, &res) != FLAGON_OK) {
                    decoder_failed = true;
                    return false;
                }
                audio_resamp.reset(res);
            }
            decoder_ready = true;
            return true;
        }

        flagon_audio_decoder_t *dec = nullptr;
        if (flagon_audio_decoder_create(&audio_dec_cfg,
                                        extradata.empty() ? nullptr : extradata.data(),
                                        static_cast<uint32_t>(extradata.size()),
                                        &dec) != FLAGON_OK) {
            decoder_failed = true;
            return false;
        }
        audio_dec.reset(dec);
        decoder_ready = true;
        return true;
    }

    void pull_video_frames() noexcept {
        if (!video_dec) return;
        uint32_t frame_size = video_frame_bytes_for_fmt(
            video_dec_cfg.output.pix_fmt, video_dec_cfg.output.width, video_dec_cfg.output.height);
        int32_t out_stride = video_dec_cfg.output.stride;

        for (;;) {
            flagon_video_out_info info{};
            std::vector<uint8_t> buf(frame_size ? frame_size : 1u);
            const flagon_status_t st = flagon_video_decoder_process_output(
                video_dec.get(), buf.data(), frame_size, out_stride, &info);
            if (st == FLAGON_ERR_MEDIA_CHANGED) {
                if (info.width && info.height) {
                    const bool bottom_up = video_dec_cfg.output.stride < 0;
                    video_dec_cfg.width = info.width;
                    video_dec_cfg.height = info.height;
                    video_dec_cfg.output.width = info.width;
                    video_dec_cfg.output.height = info.height;
                    const uint32_t abs_s = video_abs_stride_for_fmt(video_dec_cfg.output.pix_fmt, info.width);
                    video_dec_cfg.output.stride = bottom_up ? -static_cast<int32_t>(abs_s)
                                                            : static_cast<int32_t>(abs_s);
                }
                frame_size = video_frame_bytes_for_fmt(
                    video_dec_cfg.output.pix_fmt, video_dec_cfg.output.width, video_dec_cfg.output.height);
                out_stride = video_dec_cfg.output.stride;
                flagon_video_decoder_set_output_format(video_dec.get(), &video_dec_cfg.output);
                continue;
            }
            if (st != FLAGON_OK)
                break;

            buf.resize(info.size);
            const uint64_t pts = ((info.flags & FLAGON_OUT_FLAG_HAS_PTS) && info.pts >= 0)
                                     ? static_cast<uint64_t>(info.pts) : 0;
            const uint64_t dur = info.duration > 0 ? static_cast<uint64_t>(info.duration) : video_default_dur;
            const uint32_t flags = take_flags(
                (info.flags & FLAGON_OUT_FLAG_KEYFRAME) ? FLAGON_READER_SAMPLE_FLAG_CLEANPOINT : 0u);
            queue.push(std::move(buf), pts, dur, flags);
        }
    }

    void pull_audio_frames() noexcept {
        if (!audio_dec) return;
        const uint32_t block_align = audio_out_block_align();
        const uint32_t rate = audio_dec_cfg.output.sample_rate ? audio_dec_cfg.output.sample_rate : 44100u;
        const uint32_t avg_bytes = std::max(1u, rate * block_align);
        uint32_t chunk_cap = audio_max_chunk - (audio_max_chunk % block_align);
        if (!chunk_cap) chunk_cap = block_align;

        for (;;) {
            flagon_audio_out_info info{};
            std::vector<uint8_t> buf(chunk_cap);
            const flagon_status_t st = flagon_audio_decoder_process_output(
                audio_dec.get(), buf.data(), chunk_cap, &info);
            if (st != FLAGON_OK || !info.size)
                break;

            buf.resize(info.size);
            const uint64_t dur = info.duration > 0
                                     ? static_cast<uint64_t>(info.duration)
                                     : (static_cast<uint64_t>(info.size) * 10000000ULL / avg_bytes);
            const bool has_pts = (info.flags & FLAGON_OUT_FLAG_HAS_PTS) && info.pts >= 0;
            const uint64_t pts = has_pts ? static_cast<uint64_t>(info.pts) : 0;
            queue.push_audio(std::move(buf), has_pts, pts, dur,
                             take_flags(FLAGON_READER_SAMPLE_FLAG_CLEANPOINT));
        }
    }

    void pull_resampler_frames() noexcept {
        if (!audio_resamp) return;
        const uint32_t block_align = audio_out_block_align();
        uint32_t chunk_cap = audio_max_chunk - (audio_max_chunk % block_align);
        if (!chunk_cap) chunk_cap = block_align;

        for (;;) {
            flagon_audio_out_info info{};
            std::vector<uint8_t> buf(chunk_cap);
            const flagon_status_t st = flagon_audio_resampler_pull_info(
                audio_resamp.get(), buf.data(), chunk_cap, &info);
            if (st != FLAGON_OK || !info.size)
                break;

            buf.resize(info.size);
            const uint64_t pts = ((info.flags & FLAGON_OUT_FLAG_HAS_PTS) && info.pts >= 0)
                                     ? static_cast<uint64_t>(info.pts) : 0;
            const uint64_t dur = info.duration > 0 ? static_cast<uint64_t>(info.duration) : 0;
            queue.push(std::move(buf), pts, dur, take_flags(FLAGON_READER_SAMPLE_FLAG_CLEANPOINT));
            if (!info.remaining)
                break;
        }
    }

    void process_packet(const uint8_t *data, uint32_t size,
                        bool has_pts, int64_t pts, int64_t duration, bool is_keyframe) noexcept {
        const uint64_t qpts = (has_pts && pts >= 0) ? static_cast<uint64_t>(pts) : 0;
        const uint64_t qdur = duration > 0 ? static_cast<uint64_t>(duration) : 0;
        const uint32_t flags = is_keyframe ? FLAGON_READER_SAMPLE_FLAG_CLEANPOINT : 0u;

        if (read_compressed) {
            queue.push_copy(data, size, qpts, qdur, take_flags(flags));
            return;
        }
        if (!ensure_decoder())
            return;

        if (is_video) {
            if (is_raw) {
                if (video_conv) {
                    const uint32_t dst_size = video_frame_bytes_for_fmt(
                        video_dec_cfg.output.pix_fmt, video_dec_cfg.output.width, video_dec_cfg.output.height);
                    std::vector<uint8_t> dst(dst_size ? dst_size : 1u);
                    if (flagon_video_converter_convert(video_conv.get(), data, size, dst.data(), dst_size) == FLAGON_OK) {
                        dst.resize(dst_size);
                        queue.push(std::move(dst), qpts, qdur, take_flags(flags));
                    }
                } else {
                    queue.push_copy(data, size, qpts, qdur, take_flags(flags));
                }
            } else {
                flagon_packet pkt{data, size, has_pts ? FLAGON_PKT_FLAG_HAS_PTS : 0u,
                                  has_pts ? pts : 0, duration > 0 ? duration : 0};
                flagon_status_t st = flagon_video_decoder_process_input(video_dec.get(), &pkt);
                if (st == FLAGON_ERR_BUSY) {
                    pull_video_frames();
                    (void)flagon_video_decoder_process_input(video_dec.get(), &pkt);
                }
                pull_video_frames();
            }
            return;
        }

        /* Audio */
        if (is_raw) {
            if (audio_resamp) {
                flagon_packet pkt{data, size, has_pts ? FLAGON_PKT_FLAG_HAS_PTS : 0u,
                                  has_pts ? pts : 0, duration > 0 ? duration : 0};
                if (flagon_audio_resampler_push_packet(audio_resamp.get(), &pkt) == FLAGON_OK)
                    pull_resampler_frames();
            } else {
                queue.push_copy(data, size, qpts, qdur, take_flags(FLAGON_READER_SAMPLE_FLAG_CLEANPOINT));
            }
        } else {
            flagon_packet pkt{data, size, has_pts ? FLAGON_PKT_FLAG_HAS_PTS : 0u,
                              has_pts ? pts : 0, duration > 0 ? duration : 0};
            if (flagon_audio_decoder_process_input(audio_dec.get(), &pkt) == FLAGON_OK)
                pull_audio_frames();
        }
    }

    void drain() noexcept {
        if (draining || read_compressed || !decoder_ready)
            return;
        draining = true;
        if (is_video && video_dec) {
            flagon_video_decoder_drain(video_dec.get());
            pull_video_frames();
        } else if (!is_video) {
            if (audio_dec) {
                flagon_audio_decoder_drain(audio_dec.get());
                pull_audio_frames();
            } else if (audio_resamp) {
                flagon_audio_resampler_drain(audio_resamp.get());
                pull_resampler_frames();
            }
        }
    }
};

} /* namespace */

struct flagon_reader {
    std::mutex mu;
    flagon_demuxer_t *demuxer = nullptr;
    std::vector<ReaderStream> streams;
    std::vector<uint8_t> demux_buf;

    int64_t start_pts = 0;
    int64_t stop_pts = 0;
    bool has_stop = false;
    bool demuxer_eos = false;
    bool started = false;

    void reset_all_and_seek(int64_t ts) noexcept {
        for (auto &s : streams) {
            s.queue.clear();
            s.flush_decoders();
            s.eos = false;
            s.discontinuity = true;
        }
        (void)flagon_demuxer_seek(demuxer, ts);
        demuxer_eos = false;
        started = false;
    }

    int32_t pick_ready_stream(int32_t target) const noexcept {
        if (target >= 0) {
            const auto idx = static_cast<size_t>(target);
            if (idx < streams.size() && !streams[idx].queue.empty())
                return target;
            return -1;
        }
        int32_t best = -1;
        uint64_t best_pts = 0;
        for (size_t i = 0; i < streams.size(); ++i) {
            const auto &s = streams[i];
            uint64_t head_pts = 0;
            if (!s.configured || !s.selected || !s.queue.peek_pts(head_pts))
                continue;
            if (best < 0 || head_pts < best_pts) {
                best = static_cast<int32_t>(i);
                best_pts = head_pts;
            }
        }
        return best;
    }

    flagon_status_t demux_one_packet() noexcept {
        if (demux_buf.size() < 65536)
            demux_buf.resize(65536);

        flagon_demux_packet_info pkt{};
        flagon_status_t st = FLAGON_OK;
        for (;;) {
            st = flagon_demuxer_read(demuxer, demux_buf.data(),
                                     static_cast<uint32_t>(demux_buf.size()), &pkt);
            if (st == FLAGON_ERR_BUFFER_TOO_SMALL) {
                size_t cap = demux_buf.size();
                while (cap < pkt.size) cap *= 2;
                demux_buf.resize(cap);
                continue;
            }
            break;
        }
        if (st == FLAGON_ERR_EOF || st != FLAGON_OK) {
            demuxer_eos = true;
            return FLAGON_ERR_EOF;
        }

        started = true;
        if (pkt.stream >= streams.size())
            return FLAGON_OK;

        ReaderStream &s = streams[pkt.stream];
        if (!s.configured || !s.selected)
            return FLAGON_OK;

        const bool has_pts = (pkt.pts != INT64_MIN);
        const bool has_dur = (pkt.duration != INT64_MIN);

        if (has_stop && has_pts && pkt.pts >= stop_pts) {
            s.eos = true;
            bool all_eos = true;
            for (const auto &other : streams) {
                if (other.configured && other.selected && !other.eos) {
                    all_eos = false;
                    break;
                }
            }
            if (all_eos) {
                demuxer_eos = true;
                return FLAGON_ERR_EOF;
            }
            return FLAGON_OK;
        }

        s.process_packet(demux_buf.data(), pkt.size,
                         has_pts,
                         has_pts ? pkt.pts : 0,
                         has_dur ? pkt.duration : 0,
                         (pkt.flags & FLAGON_DEMUX_PKT_FLAG_SYNC_POINT) != 0);
        return FLAGON_OK;
    }
};

extern "C" flagon_status_t flagon_reader_create(
    flagon_demuxer_t *demuxer,
    uint32_t stream_count,
    flagon_reader_t **out)
{
    if (!demuxer || !stream_count || !out)
        return FLAGON_ERR_INVALID_ARG;
    *out = nullptr;

    std::unique_ptr<flagon_reader> r(new (std::nothrow) flagon_reader());
    if (!r)
        return FLAGON_ERR_NO_MEMORY;

    r->demuxer = demuxer;
    r->streams.resize(stream_count);
    *out = r.release();
    return FLAGON_OK;
}

extern "C" void flagon_reader_destroy(flagon_reader_t *reader)
{
    delete reader;
}

extern "C" flagon_status_t flagon_reader_configure_video(
    flagon_reader_t *reader,
    uint32_t stream_idx,
    const struct flagon_video_decoder_config *dec_cfg,
    const void *extradata,
    uint32_t extradata_size,
    uint32_t is_raw,
    const struct flagon_video_format *raw_in_fmt,
    uint64_t default_duration,
    uint32_t reset_if_started)
{
    if (!reader || !dec_cfg || stream_idx >= reader->streams.size() || (!extradata && extradata_size))
        return FLAGON_ERR_INVALID_ARG;
    if (is_raw && !raw_in_fmt)
        return FLAGON_ERR_INVALID_ARG;

    std::scoped_lock lock(reader->mu);
    ReaderStream &s = reader->streams[stream_idx];
    const bool was_configured = s.configured;

    s.destroy_decoders();
    s.queue.clear();
    s.configured = true;
    s.is_video = true;
    s.is_raw = is_raw != 0;
    if (!was_configured) {
        s.selected = true;
        s.discontinuity = true;
    }
    s.video_dec_cfg = *dec_cfg;
    if (raw_in_fmt)
        s.video_raw_in_fmt = *raw_in_fmt;
    s.video_default_dur = default_duration;
    s.extradata.clear();
    if (extradata_size) {
        const auto *p = static_cast<const uint8_t *>(extradata);
        s.extradata.assign(p, p + extradata_size);
    }

    if (reset_if_started && reader->started)
        reader->reset_all_and_seek(reader->start_pts);

    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_reader_configure_audio(
    flagon_reader_t *reader,
    uint32_t stream_idx,
    const struct flagon_audio_decoder_config *dec_cfg,
    const void *extradata,
    uint32_t extradata_size,
    uint32_t is_raw,
    const struct flagon_audio_format *raw_in_fmt,
    uint32_t max_chunk_bytes,
    uint32_t reset_if_started)
{
    if (!reader || !dec_cfg || stream_idx >= reader->streams.size() || (!extradata && extradata_size))
        return FLAGON_ERR_INVALID_ARG;
    if (is_raw && !raw_in_fmt)
        return FLAGON_ERR_INVALID_ARG;

    std::scoped_lock lock(reader->mu);
    ReaderStream &s = reader->streams[stream_idx];
    const bool was_configured = s.configured;

    s.destroy_decoders();
    s.queue.clear();
    s.configured = true;
    s.is_video = false;
    s.is_raw = is_raw != 0;
    if (!was_configured) {
        s.selected = true;
        s.discontinuity = true;
    }
    s.audio_dec_cfg = *dec_cfg;
    if (raw_in_fmt)
        s.audio_raw_in_fmt = *raw_in_fmt;
    s.audio_max_chunk = max_chunk_bytes ? max_chunk_bytes : 16384u;
    s.extradata.clear();
    if (extradata_size) {
        const auto *p = static_cast<const uint8_t *>(extradata);
        s.extradata.assign(p, p + extradata_size);
    }

    if (reset_if_started && reader->started)
        reader->reset_all_and_seek(reader->start_pts);

    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_reader_set_stream_mode(
    flagon_reader_t *reader,
    uint32_t stream_idx,
    int32_t selected,
    int32_t read_compressed)
{
    if (!reader || stream_idx >= reader->streams.size())
        return FLAGON_ERR_INVALID_ARG;

    std::scoped_lock lock(reader->mu);
    ReaderStream &s = reader->streams[stream_idx];

    if (selected >= 0) {
        s.selected = (selected != 0);
        if (!s.selected)
            s.queue.clear();
    }
    if (read_compressed >= 0) {
        const bool want = (read_compressed != 0);
        if (s.read_compressed != want) {
            s.read_compressed = want;
            s.queue.clear();
            s.flush_decoders();
        }
    }
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_reader_seek(
    flagon_reader_t *reader,
    int64_t start_pts,
    uint32_t has_stop,
    int64_t stop_pts)
{
    if (!reader)
        return FLAGON_ERR_INVALID_ARG;

    std::scoped_lock lock(reader->mu);
    reader->start_pts = start_pts;
    reader->has_stop = has_stop != 0;
    reader->stop_pts = has_stop ? stop_pts : 0;
    reader->reset_all_and_seek(start_pts);
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_reader_read_sample(
    flagon_reader_t *reader,
    int32_t target_stream,
    void *dst,
    uint32_t dst_cap,
    struct flagon_reader_sample_info *info)
{
    if (info)
        std::memset(info, 0, sizeof(*info));
    if (!reader || !info)
        return FLAGON_ERR_INVALID_ARG;

    std::scoped_lock lock(reader->mu);

    if (target_stream >= 0) {
        if (static_cast<size_t>(target_stream) >= reader->streams.size())
            return FLAGON_ERR_INVALID_ARG;
        const ReaderStream &t = reader->streams[static_cast<size_t>(target_stream)];
        if (!t.configured || !t.selected)
            return FLAGON_ERR_INVALID_ARG;
        if (t.eos && t.queue.empty())
            return FLAGON_ERR_EOF;
    }

    int32_t ready_idx = -1;
    while ((ready_idx = reader->pick_ready_stream(target_stream)) < 0) {
        if (reader->demuxer_eos) {
            if (target_stream >= 0) {
                reader->streams[static_cast<size_t>(target_stream)].drain();
            } else {
                for (auto &s : reader->streams) {
                    if (s.configured && s.selected)
                        s.drain();
                }
            }
            ready_idx = reader->pick_ready_stream(target_stream);
            if (ready_idx < 0) {
                if (target_stream >= 0)
                    reader->streams[static_cast<size_t>(target_stream)].eos = true;
                return FLAGON_ERR_EOF;
            }
            break;
        }
        (void)reader->demux_one_packet();
    }

    ReaderStream &ready = reader->streams[static_cast<size_t>(ready_idx)];
    const uint32_t max_chunk = (!ready.is_video && !ready.read_compressed) ? ready.audio_max_chunk : 0u;
    const uint32_t block_align = (!ready.is_video && !ready.read_compressed) ? ready.audio_out_block_align() : 1u;
    const uint32_t chunk_size = ready.queue.next_chunk_size(max_chunk, block_align);

    info->stream = static_cast<uint32_t>(ready_idx);
    info->size = chunk_size;
    if (ready.is_video) {
        info->video_width = ready.video_dec_cfg.output.width;
        info->video_height = ready.video_dec_cfg.output.height;
    }

    if (chunk_size > 0 && (!dst || dst_cap < chunk_size))
        return FLAGON_ERR_BUFFER_TOO_SMALL;

    ready.queue.pop_chunk(chunk_size, dst, info->pts, info->duration, info->flags);
    return FLAGON_OK;
}
