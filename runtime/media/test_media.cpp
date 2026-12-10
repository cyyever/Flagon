/*
 * Native macOS x86_64 ASan+UBSan unit test suite for Flagon Media Engine.
 * Exercises video converter, audio resampler, H.264, WMV1, AAC, and WMAv2
 * using real test vectors from vendor/proton-wine/dlls/mf/tests/.
 */

#include "ffmpeg_raii.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <pthread.h>
#include <sched.h>
#include <vector>

#ifndef MF_TEST_DIR
#define MF_TEST_DIR "../../vendor/proton-wine/dlls/mf/tests"
#endif

namespace {

int g_failures = 0;

#define CHECK(cond, msg, ...)                                                     \
    do {                                                                          \
        if (!(cond)) {                                                            \
            std::fprintf(stderr, "FAIL [%s:%d]: " msg "\n",                       \
                         __FILE__, __LINE__, ##__VA_ARGS__);                      \
            ++g_failures;                                                         \
            return;                                                               \
        }                                                                         \
    } while (0)

bool read_file(const char *rel_name, std::vector<uint8_t> &out) {
    char path[512];
    std::snprintf(path, sizeof(path), "%s/%s", MF_TEST_DIR, rel_name);
    FILE *f = std::fopen(path, "rb");
    if (!f) {
        std::fprintf(stderr, "Cannot open test vector: %s\n", path);
        return false;
    }
    std::fseek(f, 0, SEEK_END);
    const long sz = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    if (sz <= 0) {
        std::fclose(f);
        return false;
    }
    out.resize(static_cast<size_t>(sz));
    const size_t n = std::fread(out.data(), 1, out.size(), f);
    std::fclose(f);
    return n == out.size();
}

void test_audio_fifo() {
    using namespace flagon::media;
    std::printf("[TEST] audio_fifo...\n");
    ByteFifo fifo(8);
    CHECK(!fifo.reserve_tail(0) && fifo.commit_tail(0), "empty reservation failed");
    auto *tail = fifo.reserve_tail(6);
    CHECK(tail && fifo.empty(), "reserved data became visible before commit");
    std::memcpy(tail, "abcdef", 6);
    CHECK(!fifo.commit_tail(7) && fifo.empty(), "commit exceeded reservation");
    CHECK(fifo.commit_tail(6) && fifo.size() == 6, "initial commit failed");
    uint8_t out[32]{};
    CHECK(fifo.consume(out, 4) == 4 && !std::memcmp(out, "abcd", 4), "partial consume failed");
    tail = fifo.reserve_tail(5); // compaction while two committed bytes remain
    CHECK(tail && fifo.size() == 2, "compaction changed queued size");
    std::memcpy(tail, "ghijk", 5);
    CHECK(fifo.commit_tail(5) && fifo.size() == 7, "commit after compaction failed");
    CHECK(!fifo.reserve_tail(SIZE_MAX) && fifo.size() == 7, "overflow corrupted queued size");
    CHECK(!fifo.commit_tail(1), "failed reserve left a writable reservation");
    CHECK(fifo.consume(out, 7) == 7 && !std::memcmp(out, "efghijk", 7), "queued bytes changed");
    tail = fifo.reserve_tail(19); // growth
    CHECK(tail, "FIFO growth failed");
    std::memset(tail, 42, 19);
    CHECK(fifo.commit_tail(0) && fifo.empty(), "zero output published unused tail bytes");
    tail = fifo.reserve_tail(4);
    CHECK(tail, "reserve after zero output failed");
    std::memset(tail, 43, 4);
    fifo.clear();
    CHECK(fifo.empty() && !fifo.commit_tail(4), "clear retained a pending reservation");
    tail = fifo.reserve_tail(1);
    CHECK(tail, "reserve after clear failed");
    *tail = 44;
    CHECK(fifo.commit_tail(1), "commit after clear failed");
    CHECK(fifo.consume(out, sizeof(out)) == 1 && out[0] == 44, "clear exposed stale bytes");
    AudioScratchBuffer scratch;
    CHECK(scratch.reserve(32), "scratch allocation failed");
    auto *data = scratch.data();
    CHECK(scratch.reserve(16) && scratch.data() == data, "scratch was not reused");
    CHECK(!scratch.reserve(SIZE_MAX) && scratch.data() == data, "scratch overflow lost storage");
    std::puts("  PASS (reserve/commit, compaction, growth, overflow, clear, scratch reuse)");
}

/* 1. Video Converter: NV12 -> BGRA (top-down & bottom-up), scaling, YV12, error checks */
void test_video_converter() {
    std::printf("[TEST] video_converter...\n");

    const uint32_t w = 64, h = 48;
    const uint32_t nv12_size = w * h + w * (h / 2);
    std::vector<uint8_t> nv12(nv12_size, 128);
    /* Top half bright (Y=220), bottom half dark (Y=32) so bottom-up flip is distinguishable. */
    for (uint32_t y = 0; y < h; ++y) {
        std::memset(nv12.data() + y * w, y < h / 2 ? 220 : 32, w);
    }

    flagon_video_format in_fmt{};
    in_fmt.pix_fmt = FLAGON_PIX_FMT_NV12;
    in_fmt.width = w;
    in_fmt.height = h;

    flagon_video_format out_top{};
    out_top.pix_fmt = FLAGON_PIX_FMT_BGRA;
    out_top.width = w;
    out_top.height = h;
    out_top.stride = static_cast<int32_t>(w * 4);

    flagon_video_converter_t *conv = nullptr;
    CHECK(flagon_video_converter_create(&in_fmt, &out_top, &conv) == FLAGON_OK && conv != nullptr,
          "create NV12->BGRA top-down failed");

    std::vector<uint8_t> bgra_top(w * h * 4, 0);
    /* Buffer too small check */
    CHECK(flagon_video_converter_convert(conv, nv12.data(), nv12_size, bgra_top.data(), 16) ==
              FLAGON_ERR_BUFFER_TOO_SMALL,
          "expected BUFFER_TOO_SMALL");
    CHECK(flagon_video_converter_convert(conv, nv12.data(), nv12_size, bgra_top.data(),
                                         static_cast<uint32_t>(bgra_top.size())) == FLAGON_OK,
          "convert NV12->BGRA top-down failed");
    flagon_video_converter_destroy(conv);

    /* Bottom-up RGB (negative stride) */
    flagon_video_format out_bot = out_top;
    out_bot.stride = -static_cast<int32_t>(w * 4);
    conv = nullptr;
    CHECK(flagon_video_converter_create(&in_fmt, &out_bot, &conv) == FLAGON_OK && conv != nullptr,
          "create NV12->BGRA bottom-up failed");

    std::vector<uint8_t> bgra_bot(w * h * 4, 0);
    CHECK(flagon_video_converter_convert(conv, nv12.data(), nv12_size, bgra_bot.data(),
                                         static_cast<uint32_t>(bgra_bot.size())) == FLAGON_OK,
          "convert NV12->BGRA bottom-up failed");
    flagon_video_converter_destroy(conv);

    /* Top row of top-down should be bright (>200), bottom row dark (<50).
     * Bottom-up should have the exact opposite: row 0 dark, last row bright. */
    CHECK(bgra_top[0] > 200 && bgra_top[(h - 1) * w * 4] < 50,
          "top-down brightness mismatch: top=%u bot=%u", bgra_top[0], bgra_top[(h - 1) * w * 4]);
    CHECK(bgra_bot[0] < 50 && bgra_bot[(h - 1) * w * 4] > 200,
          "bottom-up brightness mismatch: row0=%u last=%u", bgra_bot[0], bgra_bot[(h - 1) * w * 4]);

    /* Scale down BGRA 64x48 -> YV12 32x24 */
    flagon_video_format out_yv12{};
    out_yv12.pix_fmt = FLAGON_PIX_FMT_YV12;
    out_yv12.width = 32;
    out_yv12.height = 24;
    conv = nullptr;
    CHECK(flagon_video_converter_create(&out_top, &out_yv12, &conv) == FLAGON_OK,
          "create BGRA->YV12 scaled failed");
    std::vector<uint8_t> yv12(32 * 24 * 3 / 2, 0);
    CHECK(flagon_video_converter_convert(conv, bgra_top.data(),
                                         static_cast<uint32_t>(bgra_top.size()),
                                         yv12.data(), static_cast<uint32_t>(yv12.size())) == FLAGON_OK,
          "convert BGRA->YV12 scaled failed");
    flagon_video_converter_destroy(conv);
    CHECK(yv12[0] > 190 && yv12[23 * 32] < 60,
          "YV12 scaled luma mismatch: top=%u bot=%u", yv12[0], yv12[23 * 32]);

    std::printf("  PASS (NV12->BGRA top-down/bottom-up, BGRA->YV12 2x downscale)\n");
}

/* 2. Audio Resampler: 44.1kHz S16 -> 48kHz F32 + drain + RMS + flush + S24 roundtrip */
void test_audio_resampler() {
    std::printf("[TEST] audio_resampler...\n");

    flagon_audio_format in_fmt{FLAGON_SAMPLE_FMT_S16, 2, 44100, 0};
    flagon_audio_format out_fmt{FLAGON_SAMPLE_FMT_F32, 2, 48000, 0};

    flagon_audio_resampler_t *r = nullptr;
    CHECK(flagon_audio_resampler_create(&in_fmt, &out_fmt, &r) == FLAGON_OK && r != nullptr,
          "resampler create failed");

    /* Generate 0.1s of 440Hz stereo sine wave (amplitude 0.5 -> RMS ~0.3535) */
    const uint32_t in_frames = 4410;
    std::vector<int16_t> in_pcm(in_frames * 2);
    for (uint32_t i = 0; i < in_frames; ++i) {
        const double s = 0.5 * std::sin(2.0 * 3.14159265358979323846 * 440.0 * i / 44100.0);
        const auto v = static_cast<int16_t>(s * 32767.0);
        in_pcm[i * 2 + 0] = v;
        in_pcm[i * 2 + 1] = v;
    }

    CHECK(flagon_audio_resampler_push(r, in_pcm.data(),
                                      static_cast<uint32_t>(in_pcm.size() * sizeof(int16_t))) == FLAGON_OK,
          "resampler push failed");
    CHECK(flagon_audio_resampler_drain(r) == FLAGON_OK, "resampler drain failed");

    std::vector<float> out_pcm;
    float chunk[1024];
    for (;;) {
        uint32_t got = 0, rem = 0;
        const flagon_status_t st =
            flagon_audio_resampler_pull(r, chunk, sizeof(chunk), &got, &rem);
        if (st == FLAGON_ERR_NEED_MORE_INPUT) break;
        CHECK(st == FLAGON_OK, "resampler pull failed: %d", st);
        const size_t n = got / sizeof(float);
        out_pcm.insert(out_pcm.end(), chunk, chunk + n);
    }

    const uint32_t out_frames = static_cast<uint32_t>(out_pcm.size() / 2);
    CHECK(out_frames >= 4700 && out_frames <= 4900,
          "unexpected resampled frame count: %u (expected ~4800)", out_frames);

    double sum_sq = 0.0;
    for (float v : out_pcm) sum_sq += static_cast<double>(v) * v;
    const double rms = std::sqrt(sum_sq / static_cast<double>(out_pcm.size()));
    CHECK(rms > 0.30 && rms < 0.40, "unexpected resampled RMS: %.4f (expected ~0.3535)", rms);

    /* Flush should clear buffered state cleanly */
    CHECK(flagon_audio_resampler_push(r, in_pcm.data(), 400) == FLAGON_OK, "push before flush failed");
    CHECK(flagon_audio_resampler_flush(r) == FLAGON_OK, "flush failed");
    uint32_t got = 0, rem = 0;
    CHECK(flagon_audio_resampler_pull(r, chunk, sizeof(chunk), &got, &rem) == FLAGON_ERR_NEED_MORE_INPUT,
          "expected empty FIFO after flush");
    flagon_audio_resampler_destroy(r);

    /* 24-bit packed PCM pass-through */
    flagon_audio_format s24_fmt{FLAGON_SAMPLE_FMT_S24, 1, 48000, 0};
    r = nullptr;
    CHECK(flagon_audio_resampler_create(&s24_fmt, &s24_fmt, &r) == FLAGON_OK, "s24 create failed");
    uint8_t s24_in[3 * 4] = {0x12, 0x34, 0x56, 0x00, 0x00, 0x7f, 0x00, 0x00, 0x80, 0xff, 0xff, 0x7f};
    uint8_t s24_out[3 * 4] = {};
    CHECK(flagon_audio_resampler_push(r, s24_in, sizeof(s24_in)) == FLAGON_OK, "s24 push failed");
    CHECK(flagon_audio_resampler_drain(r) == FLAGON_OK, "s24 drain failed");
    CHECK(flagon_audio_resampler_pull(r, s24_out, sizeof(s24_out), &got, &rem) == FLAGON_OK &&
              got == sizeof(s24_in),
          "s24 pull failed: got=%u", got);
    CHECK(std::memcmp(s24_in, s24_out, sizeof(s24_in)) == 0, "s24 round-trip mismatch");
    flagon_audio_resampler_destroy(r);

    std::printf("  PASS (44.1k->48k frames=%u RMS=%.4f, flush, S24 round-trip)\n", out_frames, rms);
}

/* Fragmented input and partial output must match one-shot conversion, including
 * a flush/replay with retained FIFO and S24 scratch capacity. */
void test_audio_resampler_fragments() {
    std::printf("[TEST] audio_resampler_fragments...\n");
    const flagon_sample_fmt_t formats[] = {FLAGON_SAMPLE_FMT_S16, FLAGON_SAMPLE_FMT_S24,
                                          FLAGON_SAMPLE_FMT_S32, FLAGON_SAMPLE_FMT_F32};
    for (const auto input_fmt : formats) {
        const uint32_t input_bytes = input_fmt == FLAGON_SAMPLE_FMT_S16 ? 2 :
                                     input_fmt == FLAGON_SAMPLE_FMT_S24 ? 3 : 4;
        constexpr size_t frames = 12017;
        std::vector<uint8_t> input(frames * 2 * input_bytes);
        for (size_t i = 0; i < frames * 2; ++i) {
            const int32_t value = static_cast<int32_t>((i * 17011) % 50001) - 25000;
            if (input_fmt == FLAGON_SAMPLE_FMT_F32) {
                const float sample = static_cast<float>(value) / 32768.0f;
                std::memcpy(input.data() + i * input_bytes, &sample, sizeof(sample));
            } else {
                const uint32_t sample = static_cast<uint32_t>(value) << (8 * (input_bytes - 2));
                for (uint32_t j = 0; j < input_bytes; ++j)
                    input[i * input_bytes + j] = static_cast<uint8_t>(sample >> (8 * j));
            }
        }
        for (const auto output_fmt : formats) {
            flagon_audio_format in_fmt{input_fmt, 2, 44100, 0};
            flagon_audio_format out_fmt{output_fmt, 2, 48000, 0};
            flagon_audio_resampler_t *raw = nullptr;
            CHECK(flagon_audio_resampler_create(&in_fmt, &out_fmt, &raw) == FLAGON_OK,
                  "fragment resampler create failed");
            std::unique_ptr<flagon_audio_resampler_t, decltype(&flagon_audio_resampler_destroy)>
                resampler(raw, flagon_audio_resampler_destroy);
            std::vector<uint8_t> reference;
            for (unsigned pass = 0; pass < 3; ++pass) {
                std::vector<uint8_t> output;
                uint8_t chunk[1013]; // deliberately not a multiple of any stereo block size
                auto pull = [&]() {
                    uint32_t got = 0, remaining = 0;
                    for (;;) {
                        const auto status = flagon_audio_resampler_pull(raw, chunk, sizeof(chunk), &got, &remaining);
                        if (status == FLAGON_ERR_NEED_MORE_INPUT) return true;
                        if (status != FLAGON_OK || !got) return false;
                        output.insert(output.end(), chunk, chunk + got);
                    }
                };
                CHECK(flagon_audio_resampler_flush(raw) == FLAGON_OK, "fragment flush failed");
                uint32_t got = 99, remaining = 99;
                CHECK(flagon_audio_resampler_pull(raw, chunk, sizeof(chunk), &got, &remaining) ==
                          FLAGON_ERR_NEED_MORE_INPUT && got == 0 && remaining == 0,
                      "flush exposed stale PCM");
                // Prime the stream, then discard both queued PCM and resampler delay.
                CHECK(flagon_audio_resampler_push(raw, input.data(), 91 * 2 * input_bytes) == FLAGON_OK,
                      "flush prime failed");
                CHECK(flagon_audio_resampler_flush(raw) == FLAGON_OK, "primed flush failed");
                size_t offset = 0;
                unsigned block = 0;
                const size_t fragments[] = {1, 17, 1001, 4097, 3, 257};
                while (offset < frames) {
                    const size_t wanted = pass == 0 ? frames : fragments[block++ % 6];
                    const size_t count = std::min(wanted, frames - offset);
                    CHECK(flagon_audio_resampler_push(raw, input.data() + offset * 2 * input_bytes,
                                                      static_cast<uint32_t>(count * 2 * input_bytes)) == FLAGON_OK,
                          "fragment push failed");
                    offset += count;
                    if (pass == 1) CHECK(pull(), "interleaved fragment pull failed");
                }
                CHECK(flagon_audio_resampler_drain(raw) == FLAGON_OK, "fragment drain failed");
                CHECK(pull(), "fragment final pull failed");
                CHECK(!output.empty(), "empty fragment output");
                if (pass == 0) reference = output;
                else CHECK(output == reference, "fragmented PCM differs: format %d -> %d pass %u",
                           input_fmt, output_fmt, pass);
                CHECK(flagon_audio_resampler_drain(raw) == FLAGON_OK, "repeated drain failed");
                CHECK(flagon_audio_resampler_pull(raw, chunk, sizeof(chunk), &got, &remaining) ==
                          FLAGON_ERR_NEED_MORE_INPUT, "repeated drain duplicated PCM");
            }
        }
    }
    std::printf("  PASS (16 format pairs, fragmented/pending output, flush/replay, repeated drain)\n");
}

/* 3. H.264 decoder + stream change + 16-byte align + edge replication */
void test_h264_decoder() {
    std::printf("[TEST] h264_decoder (h264data.bin + stream change)...\n");

    CHECK(flagon_video_decoder_check(FLAGON_VIDEO_CODEC_H264) == FLAGON_OK,
          "H.264 decoder not available");

    std::vector<uint8_t> data;
    CHECK(read_file("h264data.bin", data), "failed to read h264data.bin");

    flagon_video_decoder_config cfg{};
    cfg.codec = FLAGON_VIDEO_CODEC_H264;
    cfg.width = 32;  /* deliberately smaller to trigger MEDIA_CHANGED */
    cfg.height = 32;
    cfg.flags = FLAGON_VIDEO_DEC_FLAG_LOW_LATENCY |
                FLAGON_VIDEO_DEC_FLAG_ALIGN_16 |
                FLAGON_VIDEO_DEC_FLAG_EDGE_REPLICATE;
    cfg.output.pix_fmt = FLAGON_PIX_FMT_NV12;
    cfg.output.width = 32;
    cfg.output.height = 32;

    flagon_video_decoder_t *dec = nullptr;
    CHECK(flagon_video_decoder_create(&cfg, nullptr, 0, &dec) == FLAGON_OK && dec != nullptr,
          "H.264 create failed");

    flagon_packet pkt{};
    pkt.data = data.data();
    pkt.size = static_cast<uint32_t>(data.size());
    pkt.flags = FLAGON_PKT_FLAG_HAS_PTS;
    pkt.pts = 333667;
    pkt.duration = 333667;

    CHECK(flagon_video_decoder_process_input(dec, &pkt) == FLAGON_OK, "H.264 process_input failed");
    CHECK(flagon_video_decoder_drain(dec) == FLAGON_OK, "H.264 drain failed");

    std::vector<uint8_t> frame_buf(256 * 256 * 2, 0);
    flagon_video_out_info info{};
    flagon_status_t st = flagon_video_decoder_process_output(
        dec, frame_buf.data(), static_cast<uint32_t>(frame_buf.size()), 0, &info);
    CHECK(st == FLAGON_ERR_MEDIA_CHANGED, "expected MEDIA_CHANGED on first frame, got %d", st);
    CHECK(info.width > 32 && info.height > 32,
          "unexpected H.264 dimensions: %ux%u", info.width, info.height);

    const uint32_t dec_w = info.width;
    const uint32_t dec_h = info.height;
    const uint32_t aligned_w = (dec_w + 15u) & ~15u;
    const uint32_t aligned_h = (dec_h + 15u) & ~15u;
    flagon_video_format new_out{};
    new_out.pix_fmt = FLAGON_PIX_FMT_NV12;
    new_out.width = aligned_w;
    new_out.height = aligned_h;
    CHECK(flagon_video_decoder_set_output_format(dec, &new_out) == FLAGON_OK,
          "set_output_format failed");

    int decoded_frames = 0;
    uint64_t luma_sum = 0;
    for (;;) {
        st = flagon_video_decoder_process_output(
            dec, frame_buf.data(), static_cast<uint32_t>(frame_buf.size()), 0, &info);
        if (st == FLAGON_ERR_NEED_MORE_INPUT) break;
        CHECK(st == FLAGON_OK, "H.264 process_output failed: %d", st);
        CHECK(info.size == aligned_w * aligned_h * 3 / 2,
              "unexpected NV12 frame size: %u", info.size);
        if (aligned_w > dec_w) {
            CHECK(frame_buf[aligned_w - 1] == frame_buf[dec_w - 1],
                  "horizontal edge replication mismatch");
        }
        if (aligned_h > dec_h) {
            CHECK(frame_buf[(aligned_h - 1) * aligned_w] == frame_buf[(dec_h - 1) * aligned_w],
                  "vertical edge replication mismatch");
        }
        for (uint32_t i = 0; i < aligned_w * aligned_h; ++i) luma_sum += frame_buf[i];
        ++decoded_frames;
    }

    CHECK(decoded_frames >= 1, "expected >=1 decoded H.264 frames, got %d", decoded_frames);
    CHECK(luma_sum > 0, "decoded H.264 luma is all zero");
    flagon_video_decoder_destroy(dec);

    std::printf("  PASS (frames=%d dims=%ux%u aligned=%ux%u)\n",
                decoded_frames, dec_w, dec_h, aligned_w, aligned_h);
}

/* 4. WMV1 decoder using wmvencdata.bin */
void test_wmv1_decoder() {
    std::printf("[TEST] wmv1_decoder (wmvencdata.bin)...\n");

    CHECK(flagon_video_decoder_check(FLAGON_VIDEO_CODEC_WMV1) == FLAGON_OK,
          "WMV1 decoder not available");

    std::vector<uint8_t> data;
    CHECK(read_file("wmvencdata.bin", data), "failed to read wmvencdata.bin");

    flagon_video_decoder_config cfg{};
    cfg.codec = FLAGON_VIDEO_CODEC_WMV1;
    cfg.codec_tag = 0x31564d57u; /* 'WMV1' */
    cfg.width = 96;
    cfg.height = 96;
    cfg.output.pix_fmt = FLAGON_PIX_FMT_NV12;
    cfg.output.width = 96;
    cfg.output.height = 96;

    flagon_video_decoder_t *dec = nullptr;
    CHECK(flagon_video_decoder_create(&cfg, nullptr, 0, &dec) == FLAGON_OK && dec != nullptr,
          "WMV1 create failed");

    std::vector<uint8_t> frame_buf(96 * 96 * 4, 0);
    int decoded_frames = 0;
    uint64_t luma_sum = 0;
    size_t pos = 0;
    int64_t pts = 0;

    while (pos + 4 <= data.size()) {
        uint32_t pkt_len = 0;
        std::memcpy(&pkt_len, data.data() + pos, 4);
        pos += 4;
        if (pkt_len == 0 || pos + pkt_len > data.size()) break;

        flagon_packet pkt{};
        pkt.data = data.data() + pos;
        pkt.size = pkt_len;
        pkt.flags = FLAGON_PKT_FLAG_HAS_PTS;
        pkt.pts = pts;
        pkt.duration = 333333;
        pts += 333333;
        pos += pkt_len;

        CHECK(flagon_video_decoder_process_input(dec, &pkt) == FLAGON_OK, "WMV1 input failed");

        flagon_video_out_info info{};
        while (flagon_video_decoder_process_output(
                   dec, frame_buf.data(), static_cast<uint32_t>(frame_buf.size()), 0, &info) ==
               FLAGON_OK) {
            CHECK(info.width == 96 && info.height == 96,
                  "unexpected WMV1 dims: %ux%u", info.width, info.height);
            for (uint32_t i = 0; i < 96 * 96; ++i) luma_sum += frame_buf[i];
            ++decoded_frames;
        }
    }

    CHECK(flagon_video_decoder_drain(dec) == FLAGON_OK, "WMV1 drain failed");
    flagon_video_out_info info{};
    while (flagon_video_decoder_process_output(
               dec, frame_buf.data(), static_cast<uint32_t>(frame_buf.size()), 0, &info) ==
           FLAGON_OK) {
        for (uint32_t i = 0; i < 96 * 96; ++i) luma_sum += frame_buf[i];
        ++decoded_frames;
    }

    CHECK(decoded_frames >= 1, "expected >=1 decoded WMV1 frames, got %d", decoded_frames);
    CHECK(luma_sum > 0, "decoded WMV1 luma is all zero");
    flagon_video_decoder_destroy(dec);

    std::printf("  PASS (frames=%d 96x96 NV12)\n", decoded_frames);
}

/* 5. AAC decoder using aacencdata.bin */
void test_aac_decoder(flagon_sample_fmt_t sample_fmt = FLAGON_SAMPLE_FMT_S16) {
    std::printf("[TEST] aac_decoder (aacencdata.bin, format %d)...\n", sample_fmt);

    CHECK(flagon_audio_decoder_check(FLAGON_AUDIO_CODEC_AAC) == FLAGON_OK,
          "AAC decoder not available");

    std::vector<uint8_t> data;
    CHECK(read_file("aacencdata.bin", data), "failed to read aacencdata.bin");

    /* AudioSpecificConfig from test_aac_codec_data[12..13]: 44100 Hz mono AAC-LC */
    const uint8_t asc[2] = {0x12, 0x08};

    flagon_audio_decoder_config cfg{};
    cfg.codec = FLAGON_AUDIO_CODEC_AAC;
    cfg.channels = 1;
    cfg.sample_rate = 44100;
    cfg.bits_per_sample = 16;
    cfg.avg_bytes_per_sec = 12000;
    cfg.output.sample_fmt = sample_fmt;
    cfg.output.channels = 1;
    cfg.output.sample_rate = 44100;

    flagon_audio_decoder_t *dec = nullptr;
    CHECK(flagon_audio_decoder_create(&cfg, asc, sizeof(asc), &dec) == FLAGON_OK && dec != nullptr,
          "AAC create failed");

    const uint32_t sample_bytes = sample_fmt == FLAGON_SAMPLE_FMT_S24 ? 3 : 2;
    std::vector<uint8_t> pcm;
    uint8_t out_buf[1013];
    size_t pos = 0;
    int64_t pts = 0;

    while (pos + 4 <= data.size()) {
        uint32_t pkt_len = 0;
        std::memcpy(&pkt_len, data.data() + pos, 4);
        pos += 4;
        if (pkt_len == 0 || pos + pkt_len > data.size()) break;

        flagon_packet pkt{};
        pkt.data = data.data() + pos;
        pkt.size = pkt_len;
        pkt.flags = FLAGON_PKT_FLAG_HAS_PTS;
        pkt.pts = pts;
        pts += 232200;
        pos += pkt_len;

        CHECK(flagon_audio_decoder_process_input(dec, &pkt) == FLAGON_OK, "AAC input failed");

        flagon_audio_out_info info{};
        while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) ==
               FLAGON_OK) {
            pcm.insert(pcm.end(), out_buf, out_buf + info.size);
        }
    }

    CHECK(flagon_audio_decoder_drain(dec) == FLAGON_OK, "AAC drain failed");
    flagon_audio_out_info info{};
    while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) == FLAGON_OK) {
        pcm.insert(pcm.end(), out_buf, out_buf + info.size);
    }

    const size_t samples = pcm.size() / sample_bytes;
    CHECK(samples > 10000, "unexpectedly few AAC decoded samples: %zu", samples);
    double sum_sq = 0.0;
    for (size_t i = 0; i < samples; ++i) {
        const uint8_t *sample = pcm.data() + i * sample_bytes;
        const uint32_t raw_sample = sample_bytes == 3
            ? sample[0] | (static_cast<uint32_t>(sample[1]) << 8) | (static_cast<uint32_t>(sample[2]) << 16)
            : sample[0] | (static_cast<uint32_t>(sample[1]) << 8);
        const int32_t signed_sample = sample_bytes == 3
            ? static_cast<int32_t>(raw_sample << 8) / 256
            : static_cast<int16_t>(raw_sample);
        const double v = static_cast<double>(signed_sample) / (sample_bytes == 3 ? 8388608.0 : 32768.0);
        sum_sq += v * v;
    }
    const double rms = std::sqrt(sum_sq / static_cast<double>(samples));
    CHECK(rms > 0.01, "AAC decoded audio is silent (RMS=%.6f)", rms);
    CHECK(flagon_audio_decoder_flush(dec) == FLAGON_OK, "AAC flush failed");
    CHECK(flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) ==
              FLAGON_ERR_NEED_MORE_INPUT, "AAC flush exposed stale PCM");
    flagon_audio_decoder_destroy(dec);

    std::printf("  PASS (samples=%zu RMS=%.4f)\n", samples, rms);
}

/* 6. WMAv2 decoder using wmaencdata.bin */
void test_wma2_decoder() {
    std::printf("[TEST] wma2_decoder (wmaencdata.bin)...\n");

    CHECK(flagon_audio_decoder_check(FLAGON_AUDIO_CODEC_WMAV2) == FLAGON_OK,
          "WMAv2 decoder not available");

    std::vector<uint8_t> data;
    CHECK(read_file("wmaencdata.bin", data), "failed to read wmaencdata.bin");

    const uint8_t wma_extradata[10] = {0, 0x44, 0, 0, 0x17, 0, 0, 0, 0, 0};
    const uint32_t block_size = 1487;
    CHECK(data.size() % block_size == 0, "wmaencdata.bin size %zu not multiple of %u",
          data.size(), block_size);

    flagon_audio_decoder_config cfg{};
    cfg.codec = FLAGON_AUDIO_CODEC_WMAV2;
    cfg.channels = 2;
    cfg.sample_rate = 22050;
    cfg.bits_per_sample = 16;
    cfg.block_align = block_size;
    cfg.avg_bytes_per_sec = 4003;
    cfg.output.sample_fmt = FLAGON_SAMPLE_FMT_S16;
    cfg.output.channels = 2;
    cfg.output.sample_rate = 22050;

    flagon_audio_decoder_t *dec = nullptr;
    CHECK(flagon_audio_decoder_create(&cfg, wma_extradata, sizeof(wma_extradata), &dec) ==
                  FLAGON_OK &&
              dec != nullptr,
          "WMAv2 create failed");

    std::vector<int16_t> pcm;
    int16_t out_buf[4096];
    for (size_t pos = 0; pos + block_size <= data.size(); pos += block_size) {
        flagon_packet pkt{};
        pkt.data = data.data() + pos;
        pkt.size = block_size;
        pkt.flags = FLAGON_PKT_FLAG_HAS_PTS;
        pkt.pts = static_cast<int64_t>((pos / block_size) * 928798);

        CHECK(flagon_audio_decoder_process_input(dec, &pkt) == FLAGON_OK, "WMAv2 input failed");

        flagon_audio_out_info info{};
        while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) ==
               FLAGON_OK) {
            pcm.insert(pcm.end(), out_buf, out_buf + info.size / sizeof(int16_t));
        }
    }

    CHECK(flagon_audio_decoder_drain(dec) == FLAGON_OK, "WMAv2 drain failed");
    flagon_audio_out_info info{};
    while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) == FLAGON_OK) {
        pcm.insert(pcm.end(), out_buf, out_buf + info.size / sizeof(int16_t));
    }

    CHECK(pcm.size() > 4000, "unexpectedly few WMAv2 decoded samples: %zu", pcm.size());
    double sum_sq = 0.0;
    for (int16_t s : pcm) {
        const double v = static_cast<double>(s) / 32768.0;
        sum_sq += v * v;
    }
    const double rms = std::sqrt(sum_sq / static_cast<double>(pcm.size()));
    CHECK(rms > 0.01, "WMAv2 decoded audio is silent (RMS=%.6f)", rms);
    flagon_audio_decoder_destroy(dec);

    std::printf("  PASS (samples=%zu RMS=%.4f)\n", pcm.size(), rms);
}

/* 7. 6-channel (5.1) audio with unspecified channel_mask=0 -> 5.1 & stereo downmix */
void test_multichannel_audio_downmix() {
    std::printf("[TEST] multichannel_audio_downmix (6ch mask=0 -> 2ch stereo)...\n");

    flagon_audio_format in_fmt{};
    in_fmt.sample_fmt = FLAGON_SAMPLE_FMT_S16;
    in_fmt.channels = 6;
    in_fmt.sample_rate = 48000;
    in_fmt.channel_mask = 0; /* unspecified mask: must resolve via av_channel_layout_default */

    flagon_audio_format out_fmt{};
    out_fmt.sample_fmt = FLAGON_SAMPLE_FMT_S16;
    out_fmt.channels = 2;
    out_fmt.sample_rate = 48000;
    out_fmt.channel_mask = 0x3; /* stereo FL|FR */

    flagon_audio_resampler_t *rs = nullptr;
    CHECK(flagon_audio_resampler_create(&in_fmt, &out_fmt, &rs) == FLAGON_OK && rs != nullptr,
          "6ch->2ch resampler create failed");

    constexpr uint32_t kFrames = 1024;
    std::vector<int16_t> in_pcm(kFrames * 6, 0);
    for (uint32_t i = 0; i < kFrames; ++i) {
        const auto s = static_cast<int16_t>(
            16000.0 * std::sin(2.0 * 3.141592653589793 * 440.0 * i / 48000.0));
        in_pcm[i * 6 + 0] = s; /* FL */
        in_pcm[i * 6 + 1] = s; /* FR */
        in_pcm[i * 6 + 2] = s; /* FC */
    }

    std::vector<int16_t> out_pcm(kFrames * 2 * 2, 0);
    uint32_t out_bytes = 0, remaining = 0;
    CHECK(flagon_audio_resampler_push(
              rs, in_pcm.data(), static_cast<uint32_t>(in_pcm.size() * sizeof(int16_t))) == FLAGON_OK,
          "6ch->2ch resampler push failed");
    CHECK(flagon_audio_resampler_drain(rs) == FLAGON_OK, "6ch->2ch resampler drain failed");
    CHECK(flagon_audio_resampler_pull(
              rs, out_pcm.data(), static_cast<uint32_t>(out_pcm.size() * sizeof(int16_t)),
              &out_bytes, &remaining) == FLAGON_OK,
          "6ch->2ch resampler pull failed");
    CHECK(out_bytes >= kFrames * 2 * sizeof(int16_t) / 2,
          "unexpectedly small downmix output: %u bytes", out_bytes);

    double sum_sq = 0.0;
    const size_t n_samples = out_bytes / sizeof(int16_t);
    for (size_t i = 0; i < n_samples; ++i) {
        const double v = static_cast<double>(out_pcm[i]) / 32768.0;
        sum_sq += v * v;
    }
    const double rms = std::sqrt(sum_sq / static_cast<double>(n_samples));
    CHECK(rms > 0.1, "downmixed 6ch->2ch stereo is silent (RMS=%.6f)", rms);

    flagon_audio_resampler_destroy(rs);
    std::printf("  PASS (out_bytes=%u RMS=%.4f)\n", out_bytes, rms);
}

/* 8. Multi-threaded concurrency stress tests (Wave 3 C4):
 *    Verify mutex serialization on shared video converter, audio resampler,
 *    audio decoder, and video decoder across concurrent streaming & flush threads. */

struct PacketSlice {
    const uint8_t *data;
    uint32_t size;
    int64_t pts;
};

std::vector<PacketSlice> parse_length_prefixed_packets(const std::vector<uint8_t> &raw, int64_t step_pts) {
    std::vector<PacketSlice> pkts;
    size_t pos = 0;
    int64_t pts = 0;
    while (pos + 4 <= raw.size()) {
        uint32_t len = 0;
        std::memcpy(&len, raw.data() + pos, 4);
        pos += 4;
        if (len == 0 || pos + len > raw.size()) break;
        pkts.push_back(PacketSlice{raw.data() + pos, len, pts});
        pos += len;
        pts += step_pts;
    }
    return pkts;
}

void test_concurrent_video_converter() {
    std::printf("[TEST] concurrent_video_converter (4 threads x 150 frames)...\n");

    constexpr uint32_t w = 64, h = 48;
    constexpr uint32_t nv12_size = w * h + w * (h / 2);
    flagon_video_format in_fmt{};
    in_fmt.pix_fmt = FLAGON_PIX_FMT_NV12;
    in_fmt.width = w;
    in_fmt.height = h;
    flagon_video_format out_fmt{};
    out_fmt.pix_fmt = FLAGON_PIX_FMT_BGRA;
    out_fmt.width = w;
    out_fmt.height = h;
    out_fmt.stride = static_cast<int32_t>(w * 4);

    flagon_video_converter_t *conv = nullptr;
    CHECK(flagon_video_converter_create(&in_fmt, &out_fmt, &conv) == FLAGON_OK && conv != nullptr,
          "concurrent video converter create failed");
    std::unique_ptr<flagon_video_converter_t, decltype(&flagon_video_converter_destroy)>
        guard(conv, flagon_video_converter_destroy);

    struct WorkerArg {
        flagon_video_converter_t *conv;
        uint8_t luma;
        std::atomic<int> *errors;
    };

    auto worker = [](void *raw) -> void * {
        auto *arg = static_cast<WorkerArg *>(raw);
        std::vector<uint8_t> src(nv12_size, 128);
        std::memset(src.data(), arg->luma, w * h);
        std::vector<uint8_t> dst(w * h * 4, 0);
        for (int i = 0; i < 150; ++i) {
            if (flagon_video_converter_convert(arg->conv, src.data(), nv12_size,
                                               dst.data(), static_cast<uint32_t>(dst.size())) != FLAGON_OK) {
                arg->errors->fetch_add(1, std::memory_order_relaxed);
                break;
            }
            /* Neutral UV=128 maps luma closely to B=G=R; verify no cross-thread scratch corruption. */
            const bool expect_bright = arg->luma >= 180;
            if ((expect_bright && dst[0] < 160) || (!expect_bright && dst[0] > 100)) {
                arg->errors->fetch_add(1, std::memory_order_relaxed);
                break;
            }
        }
        return nullptr;
    };

    std::atomic<int> errors{0};
    constexpr uint8_t lumas[4] = {32, 220, 40, 210};
    WorkerArg args[4];
    pthread_t th[4];
    for (int t = 0; t < 4; ++t) {
        args[t] = WorkerArg{conv, lumas[t], &errors};
        CHECK(pthread_create(&th[t], nullptr, worker, &args[t]) == 0, "pthread_create failed");
    }
    for (int t = 0; t < 4; ++t) pthread_join(th[t], nullptr);

    CHECK(errors.load() == 0, "concurrent video converter reported %d error(s)", errors.load());
    std::printf("  PASS (4 threads serialized cleanly with intact output)\n");
}

void test_concurrent_audio_resampler() {
    std::printf("[TEST] concurrent_audio_resampler (push/pull/drain/flush)...\n");

    flagon_audio_format in_fmt{FLAGON_SAMPLE_FMT_S24, 2, 44100, 0};
    flagon_audio_format out_fmt{FLAGON_SAMPLE_FMT_S24, 2, 48000, 0};
    flagon_audio_resampler_t *rs = nullptr;
    CHECK(flagon_audio_resampler_create(&in_fmt, &out_fmt, &rs) == FLAGON_OK && rs != nullptr,
          "concurrent resampler create failed");
    std::unique_ptr<flagon_audio_resampler_t, decltype(&flagon_audio_resampler_destroy)>
        guard(rs, flagon_audio_resampler_destroy);

    constexpr uint32_t kChunkFrames = 240;
    std::vector<uint8_t> pcm(kChunkFrames * 2 * 3, 0);
    for (size_t i = 0; i < kChunkFrames * 2; ++i) {
        pcm[i * 3 + 0] = static_cast<uint8_t>(i & 0xff);
        pcm[i * 3 + 1] = static_cast<uint8_t>((i * 7) & 0xff);
        pcm[i * 3 + 2] = 0x20;
    }

    struct Shared {
        flagon_audio_resampler_t *rs;
        const std::vector<uint8_t> *pcm;
        std::atomic<bool> stop{false};
        std::atomic<int> errors{0};
        std::atomic<int> flushes{0};
        std::atomic<int> pulls{0};
    } shared{rs, &pcm};

    auto producer = [](void *raw) -> void * {
        auto *s = static_cast<Shared *>(raw);
        for (int i = 0; i < 200; ++i) {
            if (flagon_audio_resampler_push(s->rs, s->pcm->data(),
                                            static_cast<uint32_t>(s->pcm->size())) != FLAGON_OK) {
                s->errors.fetch_add(1, std::memory_order_relaxed);
                break;
            }
            if ((i & 15) == 15) {
                if (flagon_audio_resampler_drain(s->rs) != FLAGON_OK) {
                    s->errors.fetch_add(1, std::memory_order_relaxed);
                    break;
                }
            }
        }
        return nullptr;
    };

    auto consumer = [](void *raw) -> void * {
        auto *s = static_cast<Shared *>(raw);
        uint8_t buf[1024];
        while (!s->stop.load(std::memory_order_acquire)) {
            uint32_t got = 0, rem = 0;
            const auto st = flagon_audio_resampler_pull(s->rs, buf, sizeof(buf), &got, &rem);
            if (st == FLAGON_OK) {
                s->pulls.fetch_add(1, std::memory_order_relaxed);
            } else if (st != FLAGON_ERR_NEED_MORE_INPUT) {
                s->errors.fetch_add(1, std::memory_order_relaxed);
                break;
            } else {
                sched_yield();
            }
        }
        return nullptr;
    };

    auto flusher = [](void *raw) -> void * {
        auto *s = static_cast<Shared *>(raw);
        while (!s->stop.load(std::memory_order_acquire)) {
            if (flagon_audio_resampler_flush(s->rs) != FLAGON_OK) {
                s->errors.fetch_add(1, std::memory_order_relaxed);
                break;
            }
            s->flushes.fetch_add(1, std::memory_order_relaxed);
            sched_yield();
        }
        return nullptr;
    };

    pthread_t t_prod, t_cons, t_flush;
    CHECK(pthread_create(&t_cons, nullptr, consumer, &shared) == 0, "consumer thread failed");
    CHECK(pthread_create(&t_flush, nullptr, flusher, &shared) == 0, "flusher thread failed");
    CHECK(pthread_create(&t_prod, nullptr, producer, &shared) == 0, "producer thread failed");
    pthread_join(t_prod, nullptr);
    shared.stop.store(true, std::memory_order_release);
    pthread_join(t_cons, nullptr);
    pthread_join(t_flush, nullptr);

    CHECK(shared.errors.load() == 0, "concurrent resampler reported %d error(s)", shared.errors.load());

    /* Verify resampler remains completely functional after concurrent flush storm */
    CHECK(flagon_audio_resampler_flush(rs) == FLAGON_OK, "post-stress flush failed");
    CHECK(flagon_audio_resampler_push(rs, pcm.data(), static_cast<uint32_t>(pcm.size())) == FLAGON_OK,
          "post-stress push failed");
    CHECK(flagon_audio_resampler_drain(rs) == FLAGON_OK, "post-stress drain failed");
    uint8_t out[4096];
    uint32_t got = 0, rem = 0;
    CHECK(flagon_audio_resampler_pull(rs, out, sizeof(out), &got, &rem) == FLAGON_OK && got > 0,
          "post-stress pull produced no data");
    std::printf("  PASS (pulls=%d flushes=%d, post-stress replay clean)\n",
                shared.pulls.load(), shared.flushes.load());
}

void test_concurrent_audio_decoder() {
    std::printf("[TEST] concurrent_audio_decoder (AAC process_input/output/drain/flush)...\n");

    std::vector<uint8_t> raw;
    CHECK(read_file("aacencdata.bin", raw), "failed to read aacencdata.bin");
    const auto pkts = parse_length_prefixed_packets(raw, 232200);
    CHECK(!pkts.empty(), "no AAC packets parsed");

    const uint8_t asc[2] = {0x12, 0x08};
    flagon_audio_decoder_config cfg{};
    cfg.codec = FLAGON_AUDIO_CODEC_AAC;
    cfg.channels = 1;
    cfg.sample_rate = 44100;
    cfg.bits_per_sample = 16;
    cfg.avg_bytes_per_sec = 12000;
    cfg.output.sample_fmt = FLAGON_SAMPLE_FMT_S24;
    cfg.output.channels = 1;
    cfg.output.sample_rate = 44100;

    flagon_audio_decoder_t *dec = nullptr;
    CHECK(flagon_audio_decoder_create(&cfg, asc, sizeof(asc), &dec) == FLAGON_OK && dec != nullptr,
          "concurrent AAC create failed");
    std::unique_ptr<flagon_audio_decoder_t, decltype(&flagon_audio_decoder_destroy)>
        guard(dec, flagon_audio_decoder_destroy);

    struct Shared {
        flagon_audio_decoder_t *dec;
        const std::vector<PacketSlice> *pkts;
        std::atomic<bool> stop{false};
        std::atomic<int> errors{0};
        std::atomic<int> outputs{0};
        std::atomic<int> flushes{0};
    } shared{dec, &pkts};

    auto feeder = [](void *raw_arg) -> void * {
        auto *s = static_cast<Shared *>(raw_arg);
        for (int pass = 0; pass < 3; ++pass) {
            for (size_t i = 0; i < s->pkts->size(); ++i) {
                const auto &p = (*s->pkts)[i];
                flagon_packet pkt{p.data, p.size, FLAGON_PKT_FLAG_HAS_PTS, p.pts, 232200};
                const auto st = flagon_audio_decoder_process_input(s->dec, &pkt);
                if (st != FLAGON_OK) {
                    s->errors.fetch_add(1, std::memory_order_relaxed);
                    return nullptr;
                }
            }
            if (flagon_audio_decoder_drain(s->dec) != FLAGON_OK) {
                s->errors.fetch_add(1, std::memory_order_relaxed);
                return nullptr;
            }
        }
        return nullptr;
    };

    auto reader = [](void *raw_arg) -> void * {
        auto *s = static_cast<Shared *>(raw_arg);
        uint8_t buf[2048];
        while (!s->stop.load(std::memory_order_acquire)) {
            flagon_audio_out_info info{};
            const auto st = flagon_audio_decoder_process_output(s->dec, buf, sizeof(buf), &info);
            if (st == FLAGON_OK) {
                s->outputs.fetch_add(1, std::memory_order_relaxed);
            } else if (st != FLAGON_ERR_NEED_MORE_INPUT) {
                s->errors.fetch_add(1, std::memory_order_relaxed);
                break;
            } else {
                sched_yield();
            }
        }
        return nullptr;
    };

    auto flusher = [](void *raw_arg) -> void * {
        auto *s = static_cast<Shared *>(raw_arg);
        while (!s->stop.load(std::memory_order_acquire)) {
            if (flagon_audio_decoder_flush(s->dec) != FLAGON_OK) {
                s->errors.fetch_add(1, std::memory_order_relaxed);
                break;
            }
            s->flushes.fetch_add(1, std::memory_order_relaxed);
            sched_yield();
        }
        return nullptr;
    };

    pthread_t t_feed, t_read, t_flush;
    CHECK(pthread_create(&t_read, nullptr, reader, &shared) == 0, "AAC reader thread failed");
    CHECK(pthread_create(&t_flush, nullptr, flusher, &shared) == 0, "AAC flusher thread failed");
    CHECK(pthread_create(&t_feed, nullptr, feeder, &shared) == 0, "AAC feeder thread failed");
    pthread_join(t_feed, nullptr);
    shared.stop.store(true, std::memory_order_release);
    pthread_join(t_read, nullptr);
    pthread_join(t_flush, nullptr);

    CHECK(shared.errors.load() == 0, "concurrent AAC decoder reported %d error(s)", shared.errors.load());

    /* Post-stress sanity check: clean flush + full decode must still succeed */
    CHECK(flagon_audio_decoder_flush(dec) == FLAGON_OK, "post-stress AAC flush failed");
    uint8_t buf[4096];
    size_t total_bytes = 0;
    for (const auto &p : pkts) {
        flagon_packet pkt{p.data, p.size, FLAGON_PKT_FLAG_HAS_PTS, p.pts, 232200};
        CHECK(flagon_audio_decoder_process_input(dec, &pkt) == FLAGON_OK, "post-stress AAC input failed");
        flagon_audio_out_info info{};
        while (flagon_audio_decoder_process_output(dec, buf, sizeof(buf), &info) == FLAGON_OK)
            total_bytes += info.size;
    }
    CHECK(flagon_audio_decoder_drain(dec) == FLAGON_OK, "post-stress AAC drain failed");
    flagon_audio_out_info info{};
    while (flagon_audio_decoder_process_output(dec, buf, sizeof(buf), &info) == FLAGON_OK)
        total_bytes += info.size;
    CHECK(total_bytes > 0, "post-stress AAC produced zero PCM");
    std::printf("  PASS (outputs=%d flushes=%d post_bytes=%zu)\n",
                shared.outputs.load(), shared.flushes.load(), total_bytes);
}

void test_concurrent_video_decoder() {
    std::printf("[TEST] concurrent_video_decoder (WMV1 process_input/output/drain/flush)...\n");

    std::vector<uint8_t> raw;
    CHECK(read_file("wmvencdata.bin", raw), "failed to read wmvencdata.bin");
    const auto pkts = parse_length_prefixed_packets(raw, 333333);
    CHECK(!pkts.empty(), "no WMV1 packets parsed");

    flagon_video_decoder_config cfg{};
    cfg.codec = FLAGON_VIDEO_CODEC_WMV1;
    cfg.codec_tag = 0x31564d57u;
    cfg.width = 96;
    cfg.height = 96;
    cfg.flags = FLAGON_VIDEO_DEC_FLAG_LOW_LATENCY;
    cfg.output.pix_fmt = FLAGON_PIX_FMT_NV12;
    cfg.output.width = 96;
    cfg.output.height = 96;

    flagon_video_decoder_t *dec = nullptr;
    CHECK(flagon_video_decoder_create(&cfg, nullptr, 0, &dec) == FLAGON_OK && dec != nullptr,
          "concurrent WMV1 create failed");
    std::unique_ptr<flagon_video_decoder_t, decltype(&flagon_video_decoder_destroy)>
        guard(dec, flagon_video_decoder_destroy);

    struct Shared {
        flagon_video_decoder_t *dec;
        const std::vector<PacketSlice> *pkts;
        flagon_video_format out_fmt;
        std::atomic<bool> stop{false};
        std::atomic<int> errors{0};
        std::atomic<int> frames{0};
        std::atomic<int> flushes{0};
    } shared{dec, &pkts, cfg.output};

    auto feeder = [](void *raw_arg) -> void * {
        auto *s = static_cast<Shared *>(raw_arg);
        for (int pass = 0; pass < 4; ++pass) {
            for (const auto &p : *s->pkts) {
                flagon_packet pkt{p.data, p.size, FLAGON_PKT_FLAG_HAS_PTS, p.pts, 333333};
                const auto st = flagon_video_decoder_process_input(s->dec, &pkt);
                if (st != FLAGON_OK && st != FLAGON_ERR_BUSY) {
                    s->errors.fetch_add(1, std::memory_order_relaxed);
                    return nullptr;
                }
            }
            if (flagon_video_decoder_drain(s->dec) != FLAGON_OK) {
                s->errors.fetch_add(1, std::memory_order_relaxed);
                return nullptr;
            }
        }
        return nullptr;
    };

    auto reader = [](void *raw_arg) -> void * {
        auto *s = static_cast<Shared *>(raw_arg);
        std::vector<uint8_t> buf(96 * 96 * 4, 0);
        while (!s->stop.load(std::memory_order_acquire)) {
            flagon_video_out_info info{};
            const auto st = flagon_video_decoder_process_output(
                s->dec, buf.data(), static_cast<uint32_t>(buf.size()), 0, &info);
            if (st == FLAGON_OK) {
                s->frames.fetch_add(1, std::memory_order_relaxed);
            } else if (st != FLAGON_ERR_NEED_MORE_INPUT && st != FLAGON_ERR_MEDIA_CHANGED) {
                s->errors.fetch_add(1, std::memory_order_relaxed);
                break;
            } else {
                sched_yield();
            }
        }
        return nullptr;
    };

    auto flusher = [](void *raw_arg) -> void * {
        auto *s = static_cast<Shared *>(raw_arg);
        int i = 0;
        while (!s->stop.load(std::memory_order_acquire)) {
            if (flagon_video_decoder_flush(s->dec) != FLAGON_OK) {
                s->errors.fetch_add(1, std::memory_order_relaxed);
                break;
            }
            if ((i++ & 3) == 0) {
                if (flagon_video_decoder_set_output_format(s->dec, &s->out_fmt) != FLAGON_OK) {
                    s->errors.fetch_add(1, std::memory_order_relaxed);
                    break;
                }
            }
            s->flushes.fetch_add(1, std::memory_order_relaxed);
            sched_yield();
        }
        return nullptr;
    };

    pthread_t t_feed, t_read, t_flush;
    CHECK(pthread_create(&t_read, nullptr, reader, &shared) == 0, "WMV1 reader thread failed");
    CHECK(pthread_create(&t_flush, nullptr, flusher, &shared) == 0, "WMV1 flusher thread failed");
    CHECK(pthread_create(&t_feed, nullptr, feeder, &shared) == 0, "WMV1 feeder thread failed");
    pthread_join(t_feed, nullptr);
    shared.stop.store(true, std::memory_order_release);
    pthread_join(t_read, nullptr);
    pthread_join(t_flush, nullptr);

    CHECK(shared.errors.load() == 0, "concurrent WMV1 decoder reported %d error(s)", shared.errors.load());

    /* Post-stress sanity check: clean flush + decode produces valid frames */
    CHECK(flagon_video_decoder_flush(dec) == FLAGON_OK, "post-stress WMV1 flush failed");
    std::vector<uint8_t> buf(96 * 96 * 4, 0);
    int post_frames = 0;
    for (const auto &p : pkts) {
        flagon_packet pkt{p.data, p.size, FLAGON_PKT_FLAG_HAS_PTS, p.pts, 333333};
        CHECK(flagon_video_decoder_process_input(dec, &pkt) == FLAGON_OK, "post-stress WMV1 input failed");
        flagon_video_out_info info{};
        while (flagon_video_decoder_process_output(dec, buf.data(), static_cast<uint32_t>(buf.size()), 0, &info) ==
               FLAGON_OK) {
            ++post_frames;
        }
    }
    CHECK(flagon_video_decoder_drain(dec) == FLAGON_OK, "post-stress WMV1 drain failed");
    flagon_video_out_info info{};
    while (flagon_video_decoder_process_output(dec, buf.data(), static_cast<uint32_t>(buf.size()), 0, &info) ==
           FLAGON_OK) {
        ++post_frames;
    }
    CHECK(post_frames >= 1, "post-stress WMV1 produced zero frames");
    std::printf("  PASS (frames=%d flushes=%d post_frames=%d)\n",
                shared.frames.load(), shared.flushes.load(), post_frames);
}

} /* namespace */

int main() {
    test_audio_fifo();
    test_video_converter();
    test_audio_resampler();
    test_audio_resampler_fragments();
    test_h264_decoder();
    test_wmv1_decoder();
    test_aac_decoder();
    test_aac_decoder(FLAGON_SAMPLE_FMT_S24);
    test_wma2_decoder();
    test_multichannel_audio_downmix();
    test_concurrent_video_converter();
    test_concurrent_audio_resampler();
    test_concurrent_audio_decoder();
    test_concurrent_video_decoder();

    if (g_failures > 0) {
        std::fprintf(stderr, "\nFAILED: %d test failure(s)\n", g_failures);
        return 1;
    }
    std::printf("\nALL TESTS PASSED (ASan + UBSan clean)\n");
    return 0;
}
