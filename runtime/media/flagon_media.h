/*
 * Flagon Media Engine — Pure C ABI for FFmpeg-backed video/audio transforms and decoders.
 *
 * This header has zero Wine or FFmpeg dependencies and can be included from
 * pure C or C++ callers.
 */

#ifndef FLAGON_MEDIA_H
#define FLAGON_MEDIA_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum flagon_status
{
    FLAGON_OK                   =  0,
    FLAGON_ERR_INVALID_ARG      = -1,
    FLAGON_ERR_NOT_SUPPORTED    = -2,
    FLAGON_ERR_NO_MEMORY        = -3,
    FLAGON_ERR_BUFFER_TOO_SMALL = -4,
    FLAGON_ERR_NEED_MORE_INPUT  = -5,
    FLAGON_ERR_BUSY             = -6,
    FLAGON_ERR_MEDIA_CHANGED    = -7,
    FLAGON_ERR_FAILED           = -8,
    FLAGON_ERR_EOF              = -9,
    FLAGON_ERR_NOT_FOUND        = -10,
} flagon_status_t;

typedef enum flagon_pix_fmt
{
    FLAGON_PIX_FMT_NONE   = 0,
    FLAGON_PIX_FMT_NV12   = 1,
    FLAGON_PIX_FMT_I420   = 2,
    FLAGON_PIX_FMT_YV12   = 3,
    FLAGON_PIX_FMT_YUY2   = 4,
    FLAGON_PIX_FMT_UYVY   = 5,
    FLAGON_PIX_FMT_YVYU   = 6,
    FLAGON_PIX_FMT_AYUV   = 7,
    FLAGON_PIX_FMT_BGRA   = 8,  /* RGB32 / ARGB32 */
    FLAGON_PIX_FMT_RGBA   = 9,  /* ABGR32 */
    FLAGON_PIX_FMT_BGR24  = 10, /* RGB24 */
    FLAGON_PIX_FMT_RGB565 = 11,
    FLAGON_PIX_FMT_RGB555 = 12,
    FLAGON_PIX_FMT_GRAY8  = 13, /* RGB8 */
} flagon_pix_fmt_t;

typedef enum flagon_sample_fmt
{
    FLAGON_SAMPLE_FMT_NONE = 0,
    FLAGON_SAMPLE_FMT_U8   = 1,
    FLAGON_SAMPLE_FMT_S16  = 2,
    FLAGON_SAMPLE_FMT_S24  = 3, /* packed 24-bit little-endian PCM */
    FLAGON_SAMPLE_FMT_S32  = 4,
    FLAGON_SAMPLE_FMT_F32  = 5,
    FLAGON_SAMPLE_FMT_F64  = 6,
} flagon_sample_fmt_t;

typedef enum flagon_audio_codec
{
    FLAGON_AUDIO_CODEC_NONE        = 0,
    FLAGON_AUDIO_CODEC_AAC         = 1,
    FLAGON_AUDIO_CODEC_AAC_LATM    = 2,
    FLAGON_AUDIO_CODEC_VORBIS      = 3,
    FLAGON_AUDIO_CODEC_OPUS        = 4,
    FLAGON_AUDIO_CODEC_WMAV1       = 5,
    FLAGON_AUDIO_CODEC_WMAV2       = 6,
    FLAGON_AUDIO_CODEC_WMAPRO      = 7,
    FLAGON_AUDIO_CODEC_WMALOSSLESS = 8,
    FLAGON_AUDIO_CODEC_XMA2        = 9,
    FLAGON_AUDIO_CODEC_MP3         = 10,
    FLAGON_AUDIO_CODEC_MP2         = 11,
    FLAGON_AUDIO_CODEC_ADPCM_MS    = 12,
} flagon_audio_codec_t;

typedef enum flagon_video_codec
{
    FLAGON_VIDEO_CODEC_NONE       = 0,
    FLAGON_VIDEO_CODEC_H264       = 1,
    FLAGON_VIDEO_CODEC_WMV1       = 2,
    FLAGON_VIDEO_CODEC_WMV2       = 3,
    FLAGON_VIDEO_CODEC_WMV3       = 4,
    FLAGON_VIDEO_CODEC_WMV3IMAGE  = 5,
    FLAGON_VIDEO_CODEC_VC1IMAGE   = 6,
    FLAGON_VIDEO_CODEC_VC1        = 7,
    FLAGON_VIDEO_CODEC_VP9        = 8,
    FLAGON_VIDEO_CODEC_AV1        = 9,
    FLAGON_VIDEO_CODEC_THEORA     = 10,
    FLAGON_VIDEO_CODEC_MPEG1VIDEO = 11,
    FLAGON_VIDEO_CODEC_INDEO5     = 12,
    FLAGON_VIDEO_CODEC_MSMPEG4V3  = 13,
    FLAGON_VIDEO_CODEC_MSMPEG4V2  = 14,
    FLAGON_VIDEO_CODEC_MPEG4      = 15,
} flagon_video_codec_t;

struct flagon_video_format
{
    flagon_pix_fmt_t pix_fmt;
    uint32_t width;
    uint32_t height;
    int32_t stride;       /* signed: negative = bottom-up RGB, 0 = default top-down */
    uint32_t color_range; /* 0 = limited (16-235), 1 = full (0-255) */
    uint32_t color_space; /* 0 = auto (BT.601 SD / BT.709 HD), 1 = BT.601, 2 = BT.709 */
};

struct flagon_audio_format
{
    flagon_sample_fmt_t sample_fmt;
    uint32_t channels;
    uint32_t sample_rate;
    uint32_t channel_mask; /* 0 = default layout for channel count */
};

#define FLAGON_PKT_FLAG_HAS_PTS          1u
#define FLAGON_PKT_FLAG_DISCONTINUITY    2u

#define FLAGON_OUT_FLAG_HAS_PTS          1u
#define FLAGON_OUT_FLAG_KEYFRAME         2u

#define FLAGON_VIDEO_DEC_FLAG_LOW_LATENCY    1u
#define FLAGON_VIDEO_DEC_FLAG_ALIGN_16       2u
#define FLAGON_VIDEO_DEC_FLAG_EDGE_REPLICATE 4u

struct flagon_packet
{
    const void *data;
    uint32_t size;
    uint32_t flags;
    int64_t pts;      /* 100ns units */
    int64_t duration; /* 100ns units */
};

struct flagon_audio_out_info
{
    uint32_t size;      /* bytes written to dst */
    uint32_t remaining; /* bytes still queued in FIFO */
    int64_t pts;        /* 100ns units */
    int64_t duration;   /* 100ns units */
    uint32_t flags;
};

struct flagon_video_out_info
{
    uint32_t size;   /* bytes written to dst */
    uint32_t width;  /* decoded frame width (also set on FLAGON_ERR_MEDIA_CHANGED) */
    uint32_t height; /* decoded frame height (also set on FLAGON_ERR_MEDIA_CHANGED) */
    uint32_t flags;
    int64_t pts;      /* 100ns units */
    int64_t duration; /* 100ns units */
};

#define FLAGON_AUDIO_DEC_FLAG_PARSE_STREAM 1u

struct flagon_audio_decoder_config
{
    flagon_audio_codec_t codec;
    uint32_t channels;
    uint32_t sample_rate;
    uint32_t bits_per_sample;
    uint32_t block_align;
    uint32_t avg_bytes_per_sec;
    uint32_t channel_mask;
    uint32_t flags;
    struct flagon_audio_format output;
};

struct flagon_video_decoder_config
{
    flagon_video_codec_t codec;
    uint32_t codec_tag; /* FourCC / GUID Data1 (required by VC-1 / WMV / etc.) */
    uint32_t width;
    uint32_t height;
    uint32_t flags;
    struct flagon_video_format output;
};

/* ---------------- Logging Bridge ---------------- */

/* level: 0 = trace/info, 1 = warning, 2 = error */
typedef void (*flagon_log_fn_t)(int level, const char *msg);
void flagon_media_set_log_callback(flagon_log_fn_t cb);

/* ---------------- Demuxer ---------------- */

#define FLAGON_SEEK_SET  0
#define FLAGON_SEEK_CUR  1
#define FLAGON_SEEK_END  2
#define FLAGON_SEEK_SIZE 0x10000

#define FLAGON_STREAM_TYPE_UNKNOWN 0u
#define FLAGON_STREAM_TYPE_AUDIO   1u
#define FLAGON_STREAM_TYPE_VIDEO   2u

#define FLAGON_DEMUX_PKT_FLAG_SYNC_POINT 1u

typedef enum flagon_demux_codec_kind
{
    FLAGON_DEMUX_CODEC_GENERIC    = 0,
    FLAGON_DEMUX_CODEC_AAC        = 1,
    FLAGON_DEMUX_CODEC_MP1        = 2,
    FLAGON_DEMUX_CODEC_MP3        = 3,
    FLAGON_DEMUX_CODEC_WMAV1      = 4,
    FLAGON_DEMUX_CODEC_WMAV2      = 5,
    FLAGON_DEMUX_CODEC_WMAPRO     = 6,
    FLAGON_DEMUX_CODEC_WMAVOICE   = 7,
    FLAGON_DEMUX_CODEC_WMALOSSLESS = 8,
    FLAGON_DEMUX_CODEC_OPUS       = 9,
    FLAGON_DEMUX_CODEC_VORBIS     = 10,
    FLAGON_DEMUX_CODEC_RAWVIDEO   = 11,
    FLAGON_DEMUX_CODEC_MPEG1VIDEO = 12,
    FLAGON_DEMUX_CODEC_H264       = 13,
    FLAGON_DEMUX_CODEC_VP9        = 14,
    FLAGON_DEMUX_CODEC_AV1        = 15,
    FLAGON_DEMUX_CODEC_HEVC       = 16,
} flagon_demux_codec_kind_t;

typedef enum flagon_demux_raw_pix_fmt
{
    FLAGON_DEMUX_RAW_PIX_NONE   = 0,
    FLAGON_DEMUX_RAW_PIX_I420   = 1,
    FLAGON_DEMUX_RAW_PIX_YUY2   = 2,
    FLAGON_DEMUX_RAW_PIX_UYVY   = 3,
    FLAGON_DEMUX_RAW_PIX_RGB32  = 4,
    FLAGON_DEMUX_RAW_PIX_ABGR32 = 5,
    FLAGON_DEMUX_RAW_PIX_ARGB32 = 6,
    FLAGON_DEMUX_RAW_PIX_RGB24  = 7,
    FLAGON_DEMUX_RAW_PIX_NV12   = 8,
    FLAGON_DEMUX_RAW_PIX_NV21   = 9,
    FLAGON_DEMUX_RAW_PIX_P010   = 10,
    FLAGON_DEMUX_RAW_PIX_RGB565 = 11,
    FLAGON_DEMUX_RAW_PIX_RGB555 = 12,
    FLAGON_DEMUX_RAW_PIX_RGB8   = 13,
} flagon_demux_raw_pix_fmt_t;

typedef int (*flagon_io_read_fn_t)(void *opaque, uint8_t *buf, int size);
typedef int64_t (*flagon_io_seek_fn_t)(void *opaque, int64_t offset, int whence);

typedef struct flagon_demuxer flagon_demuxer_t;

struct flagon_demux_open_info
{
    uint32_t stream_count;
    int64_t duration; /* 100ns units (INT64_MIN if unknown) */
    char mime_type[256];
};

struct flagon_demux_packet_info
{
    uint32_t stream;
    uint32_t size;  /* bytes written, or required size on FLAGON_ERR_BUFFER_TOO_SMALL */
    uint32_t flags; /* FLAGON_DEMUX_PKT_FLAG_* */
    int64_t pts;      /* 100ns units (INT64_MIN if unknown) */
    int64_t dts;      /* 100ns units (INT64_MIN if unknown) */
    int64_t duration; /* 100ns units (INT64_MIN if unknown) */
};

struct flagon_stream_info
{
    uint32_t media_type;              /* FLAGON_STREAM_TYPE_* */
    uint32_t codec_tag;               /* RIFF/MOV wave tag or FourCC */
    flagon_demux_codec_kind_t codec_kind;
    flagon_demux_raw_pix_fmt_t raw_pix_fmt;
    /* Audio fields */
    uint32_t channels;
    uint32_t sample_rate;
    uint32_t bits_per_sample;
    uint32_t block_align;
    uint32_t avg_bytes_per_sec;
    uint64_t channel_mask;
    /* Video fields */
    uint32_t width;
    uint32_t height;
    uint32_t sar_num;
    uint32_t sar_den;
    uint32_t fps_num;
    uint32_t fps_den;
    /* Extradata owned by the demuxer (valid until flagon_demuxer_destroy) */
    const uint8_t *extradata;
    uint32_t extradata_size;
};

flagon_status_t flagon_demuxer_check(const char *mime_type);
flagon_status_t flagon_demuxer_create(const char *url,
                                      flagon_io_read_fn_t read_cb,
                                      flagon_io_seek_fn_t seek_cb,
                                      void *io_opaque,
                                      struct flagon_demux_open_info *info,
                                      flagon_demuxer_t **out);
void flagon_demuxer_destroy(flagon_demuxer_t *demuxer);
flagon_status_t flagon_demuxer_read(flagon_demuxer_t *demuxer,
                                    void *dst, uint32_t capacity,
                                    struct flagon_demux_packet_info *info);
flagon_status_t flagon_demuxer_seek(flagon_demuxer_t *demuxer, int64_t timestamp_100ns);
flagon_status_t flagon_demuxer_stream_lang(flagon_demuxer_t *demuxer, uint32_t stream,
                                           char *buf, uint32_t buf_size);
flagon_status_t flagon_demuxer_stream_name(flagon_demuxer_t *demuxer, uint32_t stream,
                                           char *buf, uint32_t buf_size);
flagon_status_t flagon_demuxer_stream_info(flagon_demuxer_t *demuxer, uint32_t stream,
                                           struct flagon_stream_info *info);

/* ---------------- Video Converter ---------------- */

typedef struct flagon_video_converter flagon_video_converter_t;

flagon_status_t flagon_video_converter_create(const struct flagon_video_format *input,
                                              const struct flagon_video_format *output,
                                              flagon_video_converter_t **out);
void flagon_video_converter_destroy(flagon_video_converter_t *conv);
flagon_status_t flagon_video_converter_convert(flagon_video_converter_t *conv,
                                               const void *src, uint32_t src_size,
                                               void *dst, uint32_t dst_size);

/* ---------------- Audio Resampler ---------------- */

typedef struct flagon_audio_resampler flagon_audio_resampler_t;

flagon_status_t flagon_audio_resampler_create(const struct flagon_audio_format *input,
                                              const struct flagon_audio_format *output,
                                              flagon_audio_resampler_t **out);
void flagon_audio_resampler_destroy(flagon_audio_resampler_t *resampler);
flagon_status_t flagon_audio_resampler_push_packet(flagon_audio_resampler_t *resampler,
                                                   const struct flagon_packet *pkt);
flagon_status_t flagon_audio_resampler_pull_info(flagon_audio_resampler_t *resampler,
                                                 void *dst, uint32_t dst_capacity,
                                                 struct flagon_audio_out_info *info);
flagon_status_t flagon_audio_resampler_drain(flagon_audio_resampler_t *resampler);
flagon_status_t flagon_audio_resampler_flush(flagon_audio_resampler_t *resampler);

/* ---------------- Audio Decoder ---------------- */

typedef struct flagon_audio_decoder flagon_audio_decoder_t;

flagon_status_t flagon_audio_decoder_check(flagon_audio_codec_t codec);
flagon_status_t flagon_audio_decoder_create(const struct flagon_audio_decoder_config *cfg,
                                            const void *extradata, uint32_t extradata_size,
                                            flagon_audio_decoder_t **out);
void flagon_audio_decoder_destroy(flagon_audio_decoder_t *dec);
flagon_status_t flagon_audio_decoder_process_input(flagon_audio_decoder_t *dec,
                                                   const struct flagon_packet *pkt);
flagon_status_t flagon_audio_decoder_process_output(flagon_audio_decoder_t *dec,
                                                    void *dst, uint32_t dst_capacity,
                                                    struct flagon_audio_out_info *info);
flagon_status_t flagon_audio_decoder_drain(flagon_audio_decoder_t *dec);
flagon_status_t flagon_audio_decoder_flush(flagon_audio_decoder_t *dec);

/* ---------------- Video Decoder ---------------- */

typedef struct flagon_video_decoder flagon_video_decoder_t;

flagon_status_t flagon_video_decoder_check(flagon_video_codec_t codec);
flagon_status_t flagon_video_decoder_create(const struct flagon_video_decoder_config *cfg,
                                            const void *extradata, uint32_t extradata_size,
                                            flagon_video_decoder_t **out);
flagon_status_t flagon_video_decoder_set_output_format(flagon_video_decoder_t *dec,
                                                       const struct flagon_video_format *output);
void flagon_video_decoder_destroy(flagon_video_decoder_t *dec);
flagon_status_t flagon_video_decoder_process_input(flagon_video_decoder_t *dec,
                                                   const struct flagon_packet *pkt);
flagon_status_t flagon_video_decoder_process_output(flagon_video_decoder_t *dec,
                                                    void *dst, uint32_t dst_capacity,
                                                    int32_t dst_stride,
                                                    struct flagon_video_out_info *info);
flagon_status_t flagon_video_decoder_drain(flagon_video_decoder_t *dec);
flagon_status_t flagon_video_decoder_flush(flagon_video_decoder_t *dec);

/* ---------------- Unified Media Reader Pipeline ---------------- */

typedef struct flagon_reader flagon_reader_t;

#define FLAGON_READER_SAMPLE_FLAG_CLEANPOINT    0x1u
#define FLAGON_READER_SAMPLE_FLAG_DISCONTINUITY 0x2u

struct flagon_reader_sample_info
{
    uint32_t stream;       /* demuxer stream index */
    uint32_t size;         /* chunk bytes written (or required size on BUFFER_TOO_SMALL) */
    uint64_t pts;          /* 100ns units */
    uint64_t duration;     /* 100ns units */
    uint32_t flags;        /* FLAGON_READER_SAMPLE_FLAG_* */
    uint32_t video_width;  /* current decoded video width (0 for audio) */
    uint32_t video_height; /* current decoded video height (0 for audio) */
};

flagon_status_t flagon_reader_create(flagon_demuxer_t *demuxer,
                                     uint32_t stream_count,
                                     flagon_reader_t **out);
void flagon_reader_destroy(flagon_reader_t *reader);

flagon_status_t flagon_reader_configure_video(flagon_reader_t *reader,
                                              uint32_t stream_idx,
                                              const struct flagon_video_decoder_config *dec_cfg,
                                              const void *extradata,
                                              uint32_t extradata_size,
                                              uint32_t is_raw,
                                              const struct flagon_video_format *raw_in_fmt,
                                              uint64_t default_duration,
                                              uint32_t reset_if_started);

flagon_status_t flagon_reader_configure_audio(flagon_reader_t *reader,
                                              uint32_t stream_idx,
                                              const struct flagon_audio_decoder_config *dec_cfg,
                                              const void *extradata,
                                              uint32_t extradata_size,
                                              uint32_t is_raw,
                                              const struct flagon_audio_format *raw_in_fmt,
                                              uint32_t max_chunk_bytes,
                                              uint32_t reset_if_started);

/* Pass -1 for selected or read_compressed to leave unchanged. */
flagon_status_t flagon_reader_set_stream_mode(flagon_reader_t *reader,
                                              uint32_t stream_idx,
                                              int32_t selected,
                                              int32_t read_compressed);

flagon_status_t flagon_reader_seek(flagon_reader_t *reader,
                                   int64_t start_pts,
                                   uint32_t has_stop,
                                   int64_t stop_pts);

/* target_stream < 0 picks earliest-PTS ready selected stream.
 * Returns FLAGON_ERR_BUFFER_TOO_SMALL (setting info->size & info->stream) without popping
 * if dst == NULL or dst_cap < chunk size. */
flagon_status_t flagon_reader_read_sample(flagon_reader_t *reader,
                                          int32_t target_stream,
                                          void *dst,
                                          uint32_t dst_cap,
                                          struct flagon_reader_sample_info *info);

#ifdef __cplusplus
}
#endif

#endif /* FLAGON_MEDIA_H */
