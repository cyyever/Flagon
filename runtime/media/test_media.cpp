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
    constexpr uint8_t kFirst[] = {'a', 'b', 'c', 'd', 'e', 'f'};
    std::memcpy(tail, kFirst, sizeof(kFirst));
    CHECK(!fifo.commit_tail(7) && fifo.empty(), "commit exceeded reservation");
    CHECK(fifo.commit_tail(6) && fifo.size() == 6, "initial commit failed");
    uint8_t out[32]{};
    CHECK(fifo.consume(out, 4) == 4 && !std::memcmp(out, "abcd", 4), "partial consume failed");
    tail = fifo.reserve_tail(5); // compaction while two committed bytes remain
    CHECK(tail && fifo.size() == 2, "compaction changed queued size");
    constexpr uint8_t kSecond[] = {'g', 'h', 'i', 'j', 'k'};
    std::memcpy(tail, kSecond, sizeof(kSecond));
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

flagon_status_t push_pcm(flagon_audio_resampler_t *r, const void *src, uint32_t size) {
    const flagon_packet pkt{src, size, 0, 0, 0};
    return flagon_audio_resampler_push_packet(r, &pkt);
}

flagon_status_t pull_pcm(flagon_audio_resampler_t *r, void *dst, uint32_t cap,
                         uint32_t *got, uint32_t *rem) {
    flagon_audio_out_info info{};
    const flagon_status_t st = flagon_audio_resampler_pull_info(r, dst, cap, &info);
    *got = info.size;
    *rem = info.remaining;
    return st;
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

    CHECK(push_pcm(r, in_pcm.data(),
                   static_cast<uint32_t>(in_pcm.size() * sizeof(int16_t))) == FLAGON_OK,
          "resampler push failed");
    CHECK(flagon_audio_resampler_drain(r) == FLAGON_OK, "resampler drain failed");

    std::vector<float> out_pcm;
    float chunk[1024];
    for (;;) {
        uint32_t got = 0, rem = 0;
        const flagon_status_t st =
            pull_pcm(r, chunk, sizeof(chunk), &got, &rem);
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
    CHECK(push_pcm(r, in_pcm.data(), 400) == FLAGON_OK, "push before flush failed");
    CHECK(flagon_audio_resampler_flush(r) == FLAGON_OK, "flush failed");
    uint32_t got = 0, rem = 0;
    CHECK(pull_pcm(r, chunk, sizeof(chunk), &got, &rem) == FLAGON_ERR_NEED_MORE_INPUT,
          "expected empty FIFO after flush");
    flagon_audio_resampler_destroy(r);

    /* 24-bit packed PCM pass-through */
    flagon_audio_format s24_fmt{FLAGON_SAMPLE_FMT_S24, 1, 48000, 0};
    r = nullptr;
    CHECK(flagon_audio_resampler_create(&s24_fmt, &s24_fmt, &r) == FLAGON_OK, "s24 create failed");
    uint8_t s24_in[3 * 4] = {0x12, 0x34, 0x56, 0x00, 0x00, 0x7f, 0x00, 0x00, 0x80, 0xff, 0xff, 0x7f};
    uint8_t s24_out[3 * 4] = {};
    CHECK(push_pcm(r, s24_in, sizeof(s24_in)) == FLAGON_OK, "s24 push failed");
    CHECK(flagon_audio_resampler_drain(r) == FLAGON_OK, "s24 drain failed");
    CHECK(pull_pcm(r, s24_out, sizeof(s24_out), &got, &rem) == FLAGON_OK &&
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
                        const auto status = pull_pcm(raw, chunk, sizeof(chunk), &got, &remaining);
                        if (status == FLAGON_ERR_NEED_MORE_INPUT) return true;
                        if (status != FLAGON_OK || !got) return false;
                        output.insert(output.end(), chunk, chunk + got);
                    }
                };
                CHECK(flagon_audio_resampler_flush(raw) == FLAGON_OK, "fragment flush failed");
                uint32_t got = 99, remaining = 99;
                CHECK(pull_pcm(raw, chunk, sizeof(chunk), &got, &remaining) ==
                          FLAGON_ERR_NEED_MORE_INPUT && got == 0 && remaining == 0,
                      "flush exposed stale PCM");
                // Prime the stream, then discard both queued PCM and resampler delay.
                CHECK(push_pcm(raw, input.data(), 91 * 2 * input_bytes) == FLAGON_OK,
                      "flush prime failed");
                CHECK(flagon_audio_resampler_flush(raw) == FLAGON_OK, "primed flush failed");
                size_t offset = 0;
                unsigned block = 0;
                const size_t fragments[] = {1, 17, 1001, 4097, 3, 257};
                while (offset < frames) {
                    const size_t wanted = pass == 0 ? frames : fragments[block++ % 6];
                    const size_t count = std::min(wanted, frames - offset);
                    CHECK(push_pcm(raw, input.data() + offset * 2 * input_bytes,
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
                CHECK(pull_pcm(raw, chunk, sizeof(chunk), &got, &remaining) ==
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
        pkt.pts = static_cast<int64_t>(pos / block_size) * 928798;

        CHECK(flagon_audio_decoder_process_input(dec, &pkt) == FLAGON_OK, "WMAv2 input failed");

        flagon_audio_out_info info{};
        while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) ==
               FLAGON_OK) {
            const size_t n_samples = info.size / sizeof(int16_t);
            pcm.insert(pcm.end(), out_buf, out_buf + n_samples);
        }
    }

    CHECK(flagon_audio_decoder_drain(dec) == FLAGON_OK, "WMAv2 drain failed");
    flagon_audio_out_info info{};
    while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) == FLAGON_OK) {
        const size_t n_samples = info.size / sizeof(int16_t);
        pcm.insert(pcm.end(), out_buf, out_buf + n_samples);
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
    CHECK(push_pcm(
              rs, in_pcm.data(), static_cast<uint32_t>(in_pcm.size() * sizeof(int16_t))) == FLAGON_OK,
          "6ch->2ch resampler push failed");
    CHECK(flagon_audio_resampler_drain(rs) == FLAGON_OK, "6ch->2ch resampler drain failed");
    CHECK(pull_pcm(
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
            if (push_pcm(s->rs, s->pcm->data(),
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
            const auto st = pull_pcm(s->rs, buf, sizeof(buf), &got, &rem);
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
    CHECK(push_pcm(rs, pcm.data(), static_cast<uint32_t>(pcm.size())) == FLAGON_OK,
          "post-stress push failed");
    CHECK(flagon_audio_resampler_drain(rs) == FLAGON_OK, "post-stress drain failed");
    uint8_t out[4096];
    uint32_t got = 0, rem = 0;
    CHECK(pull_pcm(rs, out, sizeof(out), &got, &rem) == FLAGON_OK && got > 0,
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

/* ---------------- Test 15: Demuxer (WAV + seek + retry + error paths) ---------------- */

struct MemStream {
    const uint8_t *data = nullptr;
    size_t size = 0;
    size_t pos = 0;
};

int mem_read_cb(void *opaque, uint8_t *buf, int size) {
    auto *ms = static_cast<MemStream *>(opaque);
    if (!ms || size <= 0) return -1;
    if (ms->pos >= ms->size) return 0;
    const size_t avail = ms->size - ms->pos;
    const size_t n = static_cast<size_t>(size) < avail ? static_cast<size_t>(size) : avail;
    std::memcpy(buf, ms->data + ms->pos, n);
    ms->pos += n;
    return static_cast<int>(n);
}

int64_t mem_seek_cb(void *opaque, int64_t offset, int whence) {
    auto *ms = static_cast<MemStream *>(opaque);
    if (!ms) return -1;
    if (whence == FLAGON_SEEK_SIZE) return static_cast<int64_t>(ms->size);
    int64_t next = 0;
    if (whence == FLAGON_SEEK_SET) next = offset;
    else if (whence == FLAGON_SEEK_CUR) next = static_cast<int64_t>(ms->pos) + offset;
    else if (whence == FLAGON_SEEK_END) next = static_cast<int64_t>(ms->size) + offset;
    else return -1;
    if (next < 0) return -1;
    if (static_cast<size_t>(next) > ms->size) next = static_cast<int64_t>(ms->size);
    ms->pos = static_cast<size_t>(next);
    return next;
}

std::vector<uint8_t> build_test_wav(uint32_t sample_rate, uint16_t channels, uint32_t num_frames) {
    const uint32_t data_bytes = num_frames * channels * 2u;
    const uint32_t riff_size = 36u + data_bytes;
    const uint32_t byte_rate = sample_rate * channels * 2u;
    const uint16_t block_align = channels * 2u;
    std::vector<uint8_t> wav;
    wav.reserve(44u + data_bytes);

    auto push_u16 = [&](uint16_t v) {
        wav.push_back(static_cast<uint8_t>(v & 0xffu));
        wav.push_back(static_cast<uint8_t>((v >> 8) & 0xffu));
    };
    auto push_u32 = [&](uint32_t v) {
        wav.push_back(static_cast<uint8_t>(v & 0xffu));
        wav.push_back(static_cast<uint8_t>((v >> 8) & 0xffu));
        wav.push_back(static_cast<uint8_t>((v >> 16) & 0xffu));
        wav.push_back(static_cast<uint8_t>((v >> 24) & 0xffu));
    };
    auto push_tag = [&](const char t[4]) {
        wav.insert(wav.end(), t, t + 4);
    };

    push_tag("RIFF");
    push_u32(riff_size);
    push_tag("WAVE");
    push_tag("fmt ");
    push_u32(16u);
    push_u16(1u); /* PCM */
    push_u16(channels);
    push_u32(sample_rate);
    push_u32(byte_rate);
    push_u16(block_align);
    push_u16(16u);
    push_tag("data");
    push_u32(data_bytes);
    for (uint32_t i = 0; i < num_frames * channels; ++i) {
        push_u16(static_cast<uint16_t>(i & 0xffffu));
    }
    return wav;
}

void test_demuxer_wav_and_seek() {
    std::printf("[TEST] demuxer (WAV + seek + retry + invalid inputs)\n");

    CHECK(flagon_demuxer_check("audio/wav") == FLAGON_OK, "wav demuxer missing");
    CHECK(flagon_demuxer_check("video/mp4") == FLAGON_OK, "mp4 demuxer missing");
    CHECK(flagon_demuxer_check("video/x-ms-asf") == FLAGON_OK, "asf demuxer missing");
    CHECK(flagon_demuxer_check("application/x-not-a-format") == FLAGON_ERR_NOT_SUPPORTED,
          "unknown mime should return NOT_SUPPORTED");

    /* Verify log callback bridge installs and uninstalls cleanly */
    static std::atomic<int> log_calls{0};
    flagon_media_set_log_callback([](int /*level*/, const char * /*msg*/) {
        log_calls.fetch_add(1, std::memory_order_relaxed);
    });

    /* Garbage input must fail cleanly with zero leaks */
    const uint8_t garbage[16] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16};
    MemStream bad_ms{garbage, sizeof(garbage), 0};
    flagon_demux_open_info bad_info{};
    flagon_demuxer_t *bad_d = nullptr;
    CHECK(flagon_demuxer_create("bad.bin", mem_read_cb, mem_seek_cb, &bad_ms, &bad_info, &bad_d) != FLAGON_OK,
          "garbage input should fail");
    CHECK(bad_d == nullptr, "failed create should leave handle NULL");

    const auto wav = build_test_wav(48000, 2, 2400);
    MemStream ms{wav.data(), wav.size(), 0};
    flagon_demux_open_info open_info{};
    flagon_demuxer_t *d = nullptr;
    CHECK(flagon_demuxer_create("test.wav", mem_read_cb, mem_seek_cb, &ms, &open_info, &d) == FLAGON_OK && d,
          "WAV demuxer create failed");
    if (!d) {
        flagon_media_set_log_callback(nullptr);
        return;
    }

    CHECK(open_info.stream_count == 1, "expected 1 stream, got %u", open_info.stream_count);
    CHECK(std::strcmp(open_info.mime_type, "audio/wav") == 0, "unexpected mime '%s'", open_info.mime_type);

    flagon_stream_info sinfo{};
    CHECK(flagon_demuxer_stream_info(d, 0, &sinfo) == FLAGON_OK, "stream_info(0) failed");
    CHECK(sinfo.media_type == FLAGON_STREAM_TYPE_AUDIO, "expected audio stream");
    CHECK(sinfo.channels == 2 && sinfo.sample_rate == 48000 && sinfo.bits_per_sample == 16,
          "unexpected WAV params: ch=%u rate=%u bps=%u", sinfo.channels, sinfo.sample_rate, sinfo.bits_per_sample);
    CHECK(flagon_demuxer_stream_info(d, 1, &sinfo) == FLAGON_ERR_INVALID_ARG,
          "OOB stream_info(1) must return INVALID_ARG");
    char tmp_str[32];
    CHECK(flagon_demuxer_stream_lang(d, 1, tmp_str, sizeof(tmp_str)) == FLAGON_ERR_INVALID_ARG,
          "OOB stream_lang(1) must return INVALID_ARG");
    CHECK(flagon_demuxer_stream_name(d, 1, tmp_str, sizeof(tmp_str)) == FLAGON_ERR_INVALID_ARG,
          "OOB stream_name(1) must return INVALID_ARG");

    /* Buffer-too-small retry must preserve the pending packet */
    flagon_demux_packet_info pinfo{};
    uint8_t tiny[4];
    CHECK(flagon_demuxer_read(d, tiny, sizeof(tiny), &pinfo) == FLAGON_ERR_BUFFER_TOO_SMALL,
          "expected BUFFER_TOO_SMALL on tiny buffer");
    CHECK(pinfo.size > sizeof(tiny), "required size should exceed tiny buffer");

    std::vector<uint8_t> pkt_buf(pinfo.size);
    size_t total_bytes = 0;
    for (;;) {
        flagon_status_t st = flagon_demuxer_read(d, pkt_buf.data(), static_cast<uint32_t>(pkt_buf.size()), &pinfo);
        if (st == FLAGON_ERR_BUFFER_TOO_SMALL) {
            pkt_buf.resize(pinfo.size);
            continue;
        }
        if (st == FLAGON_ERR_EOF) break;
        CHECK(st == FLAGON_OK, "demuxer_read failed (%d)", st);
        total_bytes += pinfo.size;
    }
    CHECK(total_bytes == 2400u * 2u * 2u, "expected %u WAV bytes, got %zu", 2400u * 4u, total_bytes);

    /* Seek back to 0 and re-read */
    CHECK(flagon_demuxer_seek(d, 0) == FLAGON_OK, "demuxer_seek(0) failed");
    size_t reread_bytes = 0;
    for (;;) {
        flagon_status_t st = flagon_demuxer_read(d, pkt_buf.data(), static_cast<uint32_t>(pkt_buf.size()), &pinfo);
        if (st == FLAGON_ERR_BUFFER_TOO_SMALL) {
            pkt_buf.resize(pinfo.size);
            continue;
        }
        if (st == FLAGON_ERR_EOF) break;
        CHECK(st == FLAGON_OK, "re-read failed (%d)", st);
        reread_bytes += pinfo.size;
    }
    CHECK(reread_bytes == total_bytes, "re-read mismatch: %zu vs %zu", reread_bytes, total_bytes);

    flagon_demuxer_destroy(d);
    flagon_media_set_log_callback(nullptr);
    std::printf("  PASS (bytes=%zu reread=%zu)\n", total_bytes, reread_bytes);
}

/* ---------------- Test 16: Decoder dst == NULL Discard Mode ---------------- */

void test_decoder_discard_mode() {
    std::printf("[TEST] audio & video decoder dst==NULL discard mode\n");

    /* Audio (AAC) */
    std::vector<uint8_t> aac_raw;
    CHECK(read_file("aacencdata.bin", aac_raw), "failed to read aacencdata.bin");
    const auto aac_pkts = parse_length_prefixed_packets(aac_raw, 232200);
    CHECK(!aac_pkts.empty(), "no AAC packets parsed");
    if (!aac_pkts.empty()) {
        const uint8_t asc[2] = {0x12, 0x08};
        flagon_audio_decoder_config cfg{};
        cfg.codec = FLAGON_AUDIO_CODEC_AAC;
        cfg.channels = 1;
        cfg.sample_rate = 44100;
        cfg.bits_per_sample = 16;
        cfg.avg_bytes_per_sec = 12000;
        cfg.output = {FLAGON_SAMPLE_FMT_F32, 1, 44100, 0};
        flagon_audio_decoder_t *dec = nullptr;
        CHECK(flagon_audio_decoder_create(&cfg, asc, sizeof(asc), &dec) == FLAGON_OK && dec, "AAC create failed");
        if (dec) {
            for (size_t i = 0; i < aac_pkts.size() && i < 4; ++i) {
                const auto &p = aac_pkts[i];
                flagon_packet pkt{p.data, p.size, FLAGON_PKT_FLAG_HAS_PTS, p.pts, 232200};
                CHECK(flagon_audio_decoder_process_input(dec, &pkt) == FLAGON_OK, "AAC input failed");
            }
            CHECK(flagon_audio_decoder_drain(dec) == FLAGON_OK, "AAC drain failed");
            flagon_audio_out_info info{};
            CHECK(flagon_audio_decoder_process_output(dec, nullptr, 0, &info) == FLAGON_OK,
                  "AAC NULL discard failed");
            CHECK(info.size > 0 && info.remaining == 0,
                  "AAC NULL discard expected full flush (size=%u rem=%u)", info.size, info.remaining);
            CHECK(flagon_audio_decoder_process_output(dec, nullptr, 0, &info) == FLAGON_ERR_NEED_MORE_INPUT,
                  "AAC should be empty after NULL discard");
            flagon_audio_decoder_destroy(dec);
        }
    }

    /* Video (WMV1) */
    std::vector<uint8_t> wmv_raw;
    CHECK(read_file("wmvencdata.bin", wmv_raw), "failed to read wmvencdata.bin");
    const auto wmv_pkts = parse_length_prefixed_packets(wmv_raw, 333333);
    CHECK(!wmv_pkts.empty(), "no WMV1 packets parsed");
    if (!wmv_pkts.empty()) {
        flagon_video_decoder_config cfg{};
        cfg.codec = FLAGON_VIDEO_CODEC_WMV1;
        cfg.codec_tag = 0x31564d57u;
        cfg.width = 96;
        cfg.height = 96;
        cfg.flags = FLAGON_VIDEO_DEC_FLAG_LOW_LATENCY;
        cfg.output = {FLAGON_PIX_FMT_BGRA, 96, 96, 0, 0, 0};
        flagon_video_decoder_t *dec = nullptr;
        CHECK(flagon_video_decoder_create(&cfg, nullptr, 0, &dec) == FLAGON_OK && dec, "WMV1 create failed");
        if (dec) {
            int discarded = 0;
            for (const auto &p : wmv_pkts) {
                flagon_packet pkt{p.data, p.size, FLAGON_PKT_FLAG_HAS_PTS, p.pts, 333333};
                CHECK(flagon_video_decoder_process_input(dec, &pkt) == FLAGON_OK, "WMV1 input failed");
                flagon_video_out_info info{};
                while (flagon_video_decoder_process_output(dec, nullptr, 0, 0, &info) == FLAGON_OK) {
                    CHECK(info.width == 96 && info.height == 96 && info.size == 0,
                          "unexpected video discard info");
                    ++discarded;
                }
            }
            CHECK(flagon_video_decoder_drain(dec) == FLAGON_OK, "WMV1 drain failed");
            flagon_video_out_info info{};
            while (flagon_video_decoder_process_output(dec, nullptr, 0, 0, &info) == FLAGON_OK)
                ++discarded;
            CHECK(discarded >= 1, "expected >= 1 discarded video frame, got %d", discarded);
            flagon_video_decoder_destroy(dec);
        }
    }
    std::printf("  PASS\n");
}

/* ---------------- Test 17: Resampler Exact Sample-Clock PTS + Drain + Discard ---------------- */

void test_resampler_pts_clock() {
    std::printf("[TEST] resampler exact sample-clock PTS (44.1kHz zero-drift + drain + discard)\n");

    const flagon_audio_format in_fmt{FLAGON_SAMPLE_FMT_S16, 2, 48000, 0};
    const flagon_audio_format out_fmt{FLAGON_SAMPLE_FMT_S16, 2, 44100, 0};
    flagon_audio_resampler_t *r = nullptr;
    CHECK(flagon_audio_resampler_create(&in_fmt, &out_fmt, &r) == FLAGON_OK && r, "resampler create failed");
    if (!r) return;

    /* Push 1 second of 48kHz stereo S16 anchored at PTS = 5s */
    std::vector<int16_t> pcm(48000 * 2, 1000);
    const int64_t origin_pts = 50000000LL;
    flagon_packet pkt{pcm.data(), static_cast<uint32_t>(pcm.size() * sizeof(int16_t)),
                      FLAGON_PKT_FLAG_HAS_PTS, origin_pts, 10000000LL};
    CHECK(flagon_audio_resampler_push_packet(r, &pkt) == FLAGON_OK, "push_packet failed");
    CHECK(flagon_audio_resampler_drain(r) == FLAGON_OK, "drain failed");

    /* Pull in tiny 441-frame chunks (100 chunks = 1s at 44.1kHz) and verify zero drift */
    std::vector<uint8_t> chunk(441 * 4);
    int64_t expected_next_pts = origin_pts;
    int64_t total_dur = 0;
    size_t total_bytes = 0;
    for (;;) {
        flagon_audio_out_info info{};
        flagon_status_t st = flagon_audio_resampler_pull_info(
            r, chunk.data(), static_cast<uint32_t>(chunk.size()), &info);
        if (st == FLAGON_ERR_NEED_MORE_INPUT) break;
        CHECK(st == FLAGON_OK, "pull_info failed (%d)", st);
        CHECK((info.flags & FLAGON_OUT_FLAG_HAS_PTS) != 0, "expected HAS_PTS");
        CHECK(info.pts == expected_next_pts, "PTS gap/drift: got %lld expected %lld",
              (long long)info.pts, (long long)expected_next_pts);
        expected_next_pts += info.duration;
        total_dur += info.duration;
        total_bytes += info.size;
    }
    /* 1 second of 44.1kHz audio should have total_dur within 1ms of 10,000,000 (100ns) */
    CHECK(total_dur >= 9990000LL && total_dur <= 10010000LL,
          "unexpected total resampled duration: %lld", (long long)total_dur);

    /* Flush resets PTS anchor, and dst == NULL discards cleanly */
    CHECK(flagon_audio_resampler_flush(r) == FLAGON_OK, "flush failed");
    flagon_packet pkt2{pcm.data(), 4800 * 4, FLAGON_PKT_FLAG_HAS_PTS, 100000000LL, 1000000LL};
    CHECK(flagon_audio_resampler_push_packet(r, &pkt2) == FLAGON_OK, "post-flush push failed");
    flagon_audio_out_info disc{};
    CHECK(flagon_audio_resampler_pull_info(r, nullptr, 0, &disc) == FLAGON_OK, "NULL discard failed");
    CHECK(disc.size > 0 && disc.remaining == 0 && disc.pts == 100000000LL,
          "unexpected discard info: size=%u rem=%u pts=%lld",
          disc.size, disc.remaining, (long long)disc.pts);

    flagon_audio_resampler_destroy(r);
    std::printf("  PASS (bytes=%zu total_dur=%lld)\n", total_bytes, (long long)total_dur);
}

/* ---------------- Test 18: MP4 udta/name + extra trak OOB guard ---------------- */

static std::vector<uint8_t> mp4_box(const char fourcc[4], const std::vector<uint8_t> &payload) {
    std::vector<uint8_t> out(8u + payload.size());
    const uint32_t sz = static_cast<uint32_t>(out.size());
    out[0] = static_cast<uint8_t>((sz >> 24) & 0xffu);
    out[1] = static_cast<uint8_t>((sz >> 16) & 0xffu);
    out[2] = static_cast<uint8_t>((sz >> 8) & 0xffu);
    out[3] = static_cast<uint8_t>(sz & 0xffu);
    std::memcpy(out.data() + 4, fourcc, 4);
    if (!payload.empty()) std::memcpy(out.data() + 8, payload.data(), payload.size());
    return out;
}

static void append_vec(std::vector<uint8_t> &dst, const std::vector<uint8_t> &src) {
    dst.insert(dst.end(), src.begin(), src.end());
}

void test_demuxer_mp4_udta_names() {
    std::printf("[TEST] demuxer MP4 udta/name + extra trak OOB guard\n");

    /* Build a minimal valid MP4 with 1 real PCM audio trak (udta/name="MainAudio")
     * followed by a second dummy trak (udta/name="GhostExtraTrak") to verify that
     * parse_mp4_stream_names() extracts track 0's name cleanly and bounds-checks
     * any extra trak boxes past ctx->nb_streams. */
    std::vector<uint8_t> ftyp_p = {
        'i','s','o','m', 0,0,2,0, 'i','s','o','m','m','p','4','1'
    };

    /* mvhd (version 0, 100 bytes payload) */
    std::vector<uint8_t> mvhd_p(100, 0);
    mvhd_p[14] = 0x03; mvhd_p[15] = 0xe8; /* timescale = 1000 */
    mvhd_p[19] = 100;                     /* duration = 100 */
    mvhd_p[21] = 1;                       /* rate = 1.0 */
    mvhd_p[24] = 1;                       /* volume = 1.0 */
    mvhd_p[37] = 1; mvhd_p[53] = 1; mvhd_p[70] = 0x40; /* identity matrix */
    mvhd_p[99] = 2;                       /* next_track_ID = 2 */

    /* tkhd (version 0, 84 bytes payload) */
    std::vector<uint8_t> tkhd_p(84, 0);
    tkhd_p[3] = 0x03; /* flags: enabled | in_movie */
    tkhd_p[15] = 1;   /* track_ID = 1 */
    tkhd_p[23] = 100; /* duration */
    tkhd_p[36] = 1;   /* volume */
    tkhd_p[41] = 1; tkhd_p[57] = 1; tkhd_p[74] = 0x40;

    /* mdhd (version 0, 24 bytes payload) */
    std::vector<uint8_t> mdhd_p(24, 0);
    mdhd_p[14] = 0xbb; mdhd_p[15] = 0x80; /* timescale = 48000 */
    mdhd_p[19] = 4;                       /* duration = 4 samples */

    /* hdlr: soun */
    std::vector<uint8_t> hdlr_p(25, 0);
    hdlr_p[8] = 's'; hdlr_p[9] = 'o'; hdlr_p[10] = 'u'; hdlr_p[11] = 'n';

    /* smhd (8 bytes payload) */
    std::vector<uint8_t> smhd_p(8, 0);

    /* dinf -> dref -> url  */
    std::vector<uint8_t> url_p = {0, 0, 0, 1};
    std::vector<uint8_t> dref_p = {0, 0, 0, 0, 0, 0, 0, 1};
    append_vec(dref_p, mp4_box("url ", url_p));
    auto dinf = mp4_box("dinf", mp4_box("dref", dref_p));

    /* stsd -> sowt (16-bit LE PCM, 2 ch, 48000 Hz) */
    std::vector<uint8_t> sowt_p(28, 0);
    sowt_p[7] = 1;   /* data_reference_index = 1 */
    sowt_p[17] = 2;  /* channelcount = 2 */
    sowt_p[19] = 16; /* samplesize = 16 */
    sowt_p[24] = 0xbb; sowt_p[25] = 0x80; /* samplerate = 48000.0 */
    std::vector<uint8_t> stsd_p = {0, 0, 0, 0, 0, 0, 0, 1};
    append_vec(stsd_p, mp4_box("sowt", sowt_p));

    /* stts: 4 samples of delta 1 */
    std::vector<uint8_t> stts_p = {0,0,0,0, 0,0,0,1, 0,0,0,4, 0,0,0,1};
    /* stsc: 1 chunk of 4 samples */
    std::vector<uint8_t> stsc_p = {0,0,0,0, 0,0,0,1, 0,0,0,1, 0,0,0,4, 0,0,0,1};
    /* stsz: sample_size=4, count=4 */
    std::vector<uint8_t> stsz_p = {0,0,0,0, 0,0,0,4, 0,0,0,4};
    /* stco: 1 chunk offset (patched once mdat offset is known) */
    std::vector<uint8_t> stco_p = {0,0,0,0, 0,0,0,1, 0,0,0,0};

    auto build_mp4 = [&](uint32_t mdat_data_off) {
        stco_p[8]  = static_cast<uint8_t>((mdat_data_off >> 24) & 0xffu);
        stco_p[9]  = static_cast<uint8_t>((mdat_data_off >> 16) & 0xffu);
        stco_p[10] = static_cast<uint8_t>((mdat_data_off >> 8) & 0xffu);
        stco_p[11] = static_cast<uint8_t>(mdat_data_off & 0xffu);

        std::vector<uint8_t> stbl_p;
        append_vec(stbl_p, mp4_box("stsd", stsd_p));
        append_vec(stbl_p, mp4_box("stts", stts_p));
        append_vec(stbl_p, mp4_box("stsc", stsc_p));
        append_vec(stbl_p, mp4_box("stsz", stsz_p));
        append_vec(stbl_p, mp4_box("stco", stco_p));

        std::vector<uint8_t> minf_p;
        append_vec(minf_p, mp4_box("smhd", smhd_p));
        append_vec(minf_p, dinf);
        append_vec(minf_p, mp4_box("stbl", stbl_p));

        std::vector<uint8_t> mdia_p;
        append_vec(mdia_p, mp4_box("mdhd", mdhd_p));
        append_vec(mdia_p, mp4_box("hdlr", hdlr_p));
        append_vec(mdia_p, mp4_box("minf", minf_p));

        const char name0[] = "MainAudio";
        std::vector<uint8_t> udta0 = mp4_box("udta", mp4_box("name",
            std::vector<uint8_t>(name0, name0 + sizeof(name0) - 1)));

        std::vector<uint8_t> trak0_p;
        append_vec(trak0_p, mp4_box("tkhd", tkhd_p));
        append_vec(trak0_p, mp4_box("mdia", mdia_p));
        append_vec(trak0_p, udta0);

        /* Extra trak with no mdia (FFmpeg ignores it, nb_streams stays 1) but has udta/name */
        const char name1[] = "GhostExtraTrak";
        std::vector<uint8_t> trak1_p = mp4_box("udta", mp4_box("name",
            std::vector<uint8_t>(name1, name1 + sizeof(name1) - 1)));

        std::vector<uint8_t> moov_p;
        append_vec(moov_p, mp4_box("mvhd", mvhd_p));
        append_vec(moov_p, mp4_box("trak", trak0_p));
        append_vec(moov_p, mp4_box("trak", trak1_p));

        std::vector<uint8_t> file;
        append_vec(file, mp4_box("ftyp", ftyp_p));
        append_vec(file, mp4_box("moov", moov_p));
        const uint32_t data_off = static_cast<uint32_t>(file.size() + 8u);
        append_vec(file, mp4_box("mdat", std::vector<uint8_t>(16, 0x11)));
        return std::pair{file, data_off};
    };

    auto [tmp, data_off] = build_mp4(0);
    auto [mp4, _] = build_mp4(data_off);

    MemStream ms{mp4.data(), mp4.size(), 0};
    flagon_demux_open_info open_info{};
    flagon_demuxer_t *d = nullptr;
    CHECK(flagon_demuxer_create("test.mp4", mem_read_cb, mem_seek_cb, &ms, &open_info, &d) == FLAGON_OK && d,
          "synthetic MP4 demuxer create failed");
    if (!d) return;

    struct DemuxGuard {
        flagon_demuxer_t *ptr;
        ~DemuxGuard() { flagon_demuxer_destroy(ptr); }
    } guard{d};

    CHECK(open_info.stream_count == 2, "expected 2 MP4 streams, got %u", open_info.stream_count);
    char name_buf[64] = {};
    CHECK(flagon_demuxer_stream_name(d, 0, name_buf, sizeof(name_buf)) == FLAGON_OK,
          "stream_name(0) failed");
    CHECK(std::strcmp(name_buf, "MainAudio") == 0,
          "expected udta/name 'MainAudio', got '%s'", name_buf);
    char name_buf1[64] = {};
    CHECK(flagon_demuxer_stream_name(d, 1, name_buf1, sizeof(name_buf1)) == FLAGON_OK,
          "stream_name(1) failed");
    CHECK(std::strcmp(name_buf1, "GhostExtraTrak") == 0,
          "expected udta/name 'GhostExtraTrak', got '%s'", name_buf1);
    CHECK(flagon_demuxer_stream_name(d, 2, name_buf, sizeof(name_buf)) == FLAGON_ERR_INVALID_ARG,
          "OOB stream_name(2) must return INVALID_ARG");

    std::printf("  PASS (udta/name[0]='%s', udta/name[1]='%s')\n", name_buf, name_buf1);
}

/* ---------------- Test 19: Unframed MP3 parser + resample/downmix ---------------- */

void test_mp3_stream_parser_decoder() {
    std::printf("[TEST] MP3 stream parser (137B unaligned chunks, U8/S16/F32, 0.5x rate, mono, flush/replay)...\n");

    std::vector<uint8_t> mp3_raw;
    CHECK(read_file("mp3encdata.bin", mp3_raw) && !mp3_raw.empty(), "failed to read mp3encdata.bin");
    if (mp3_raw.empty()) return;

    struct Case {
        flagon_sample_fmt_t fmt;
        uint32_t channels;
        uint32_t rate;
        uint32_t bps;
    };
    const Case cases[] = {
        {FLAGON_SAMPLE_FMT_S16, 2, 48000, 2},
        {FLAGON_SAMPLE_FMT_U8,  1, 24000, 1},
        {FLAGON_SAMPLE_FMT_F32, 1, 12000, 4},
    };

    for (const auto &c : cases) {
        flagon_audio_decoder_config cfg{};
        cfg.codec = FLAGON_AUDIO_CODEC_MP3;
        cfg.channels = 2;
        cfg.sample_rate = 48000;
        cfg.flags = FLAGON_AUDIO_DEC_FLAG_PARSE_STREAM;
        cfg.output.sample_fmt = c.fmt;
        cfg.output.channels = c.channels;
        cfg.output.sample_rate = c.rate;

        flagon_audio_decoder_t *dec = nullptr;
        CHECK(flagon_audio_decoder_create(&cfg, nullptr, 0, &dec) == FLAGON_OK && dec,
              "MP3 parser decoder create failed");
        if (!dec) return;

        auto decode_pass = [&](size_t &total) {
            total = 0;
            std::vector<uint8_t> out(16384);
            /* Feed in prime-sized 137-byte unaligned chunks to force frame splits */
            for (size_t off = 0; off < mp3_raw.size(); off += 137) {
                const size_t n = std::min<size_t>(137, mp3_raw.size() - off);
                flagon_packet pkt{mp3_raw.data() + off, static_cast<uint32_t>(n),
                                  off == 0 ? FLAGON_PKT_FLAG_HAS_PTS : 0u, 1000000LL, 0};
                CHECK(flagon_audio_decoder_process_input(dec, &pkt) == FLAGON_OK,
                      "MP3 parser process_input failed");
                for (;;) {
                    flagon_audio_out_info info{};
                    const auto st = flagon_audio_decoder_process_output(
                        dec, out.data(), static_cast<uint32_t>(out.size()), &info);
                    if (st == FLAGON_ERR_NEED_MORE_INPUT) break;
                    CHECK(st == FLAGON_OK, "MP3 parser process_output failed (%d)", st);
                    total += info.size;
                }
            }
            CHECK(flagon_audio_decoder_drain(dec) == FLAGON_OK, "MP3 parser drain failed");
            for (;;) {
                flagon_audio_out_info info{};
                const auto st = flagon_audio_decoder_process_output(
                    dec, out.data(), static_cast<uint32_t>(out.size()), &info);
                if (st == FLAGON_ERR_NEED_MORE_INPUT) break;
                CHECK(st == FLAGON_OK, "MP3 parser post-drain output failed (%d)", st);
                total += info.size;
            }
        };

        size_t pass1 = 0, pass2 = 0;
        decode_pass(pass1);
        CHECK(pass1 > 1000, "MP3 pass1 decoded too few bytes: %zu", pass1);
        CHECK(flagon_audio_decoder_flush(dec) == FLAGON_OK, "MP3 flush failed");
        decode_pass(pass2);
        CHECK(pass2 == pass1, "MP3 flush/replay byte mismatch: pass1=%zu pass2=%zu", pass1, pass2);

        flagon_audio_decoder_destroy(dec);
    }

    std::printf("  PASS (all 3 MP3 parser modes + flush/replay clean)\n");
}

/* ---------------- Test 20: Unified Reader Pipeline (demux+resample+chunk+seek) ---------------- */

void test_reader_pipeline() {
    std::printf("[TEST] unified reader pipeline (WAV resample + chunk split + retry + seek + stop-time)...\n");

    const auto wav = build_test_wav(48000, 2, 4800); /* 100ms = 1,000,000 100ns */
    MemStream ms{wav.data(), wav.size(), 0};
    flagon_demux_open_info open_info{};
    flagon_demuxer_t *demux = nullptr;
    CHECK(flagon_demuxer_create("reader.wav", mem_read_cb, mem_seek_cb, &ms, &open_info, &demux) == FLAGON_OK && demux,
          "reader test WAV demuxer create failed");
    if (!demux) return;

    struct DemuxGuard {
        flagon_demuxer_t *p;
        ~DemuxGuard() { flagon_demuxer_destroy(p); }
    } dguard{demux};

    flagon_reader_t *reader = nullptr;
    CHECK(flagon_reader_create(demux, open_info.stream_count, &reader) == FLAGON_OK && reader,
          "flagon_reader_create failed");
    if (!reader) return;

    struct ReaderGuard {
        flagon_reader_t *p;
        ~ReaderGuard() { flagon_reader_destroy(p); }
    } rguard{reader};

    /* Configure raw PCM audio with resampling (48k S16 stereo -> 44.1k F32 stereo)
     * and small 1024-byte max_chunk to exercise aligned splitting & discontinuity clearing. */
    flagon_audio_decoder_config acfg{};
    acfg.output = {FLAGON_SAMPLE_FMT_F32, 2, 44100, 0};
    flagon_audio_format raw_in = {FLAGON_SAMPLE_FMT_S16, 2, 48000, 0};
    CHECK(flagon_reader_configure_audio(reader, 0, &acfg, nullptr, 0, 1, &raw_in, 1024, 0) == FLAGON_OK,
          "configure_audio failed");

    /* First call with tiny buffer must return BUFFER_TOO_SMALL without popping */
    flagon_reader_sample_info info{};
    uint8_t tiny[4];
    CHECK(flagon_reader_read_sample(reader, -1, tiny, sizeof(tiny), &info) == FLAGON_ERR_BUFFER_TOO_SMALL,
          "expected BUFFER_TOO_SMALL");
    CHECK(info.size > 0 && info.size <= 1024 && (info.size % 8) == 0,
          "unexpected chunk size %u", info.size);

    std::vector<uint8_t> buf(4096);
    size_t total_bytes = 0;
    size_t chunks = 0;
    uint64_t prev_pts = 0;
    for (;;) {
        const auto st = flagon_reader_read_sample(reader, -1, buf.data(), static_cast<uint32_t>(buf.size()), &info);
        if (st == FLAGON_ERR_EOF) break;
        CHECK(st == FLAGON_OK, "read_sample failed (%d)", st);
        CHECK(info.stream == 0 && info.size > 0 && info.size <= 1024 && (info.size % 8) == 0,
              "bad chunk: stream=%u size=%u", info.stream, info.size);
        if (chunks == 0) {
            CHECK((info.flags & FLAGON_READER_SAMPLE_FLAG_DISCONTINUITY) != 0,
                  "first chunk must carry DISCONTINUITY");
        } else {
            CHECK((info.flags & FLAGON_READER_SAMPLE_FLAG_DISCONTINUITY) == 0,
                  "subsequent chunk must clear DISCONTINUITY");
            CHECK(info.pts >= prev_pts, "non-monotonic PTS: %llu < %llu",
                  (unsigned long long)info.pts, (unsigned long long)prev_pts);
        }
        prev_pts = info.pts;
        total_bytes += info.size;
        chunks++;
    }
    /* ~100ms @ 44.1kHz * 2ch * 4B = ~35280 bytes */
    CHECK(chunks >= 30 && total_bytes >= 34000 && total_bytes <= 36500,
          "unexpected resampled total: chunks=%zu bytes=%zu", chunks, total_bytes);

    /* Seek back to 0 with compressed passthrough mode and stop_time=500000 (50ms) */
    CHECK(flagon_reader_set_stream_mode(reader, 0, 1, 1) == FLAGON_OK, "set_stream_mode failed");
    CHECK(flagon_reader_seek(reader, 0, 1, 500000) == FLAGON_OK, "reader seek failed");
    size_t comp_bytes = 0;
    size_t comp_chunks = 0;
    for (;;) {
        const auto st = flagon_reader_read_sample(reader, 0, buf.data(), static_cast<uint32_t>(buf.size()), &info);
        if (st == FLAGON_ERR_EOF) break;
        if (st == FLAGON_ERR_BUFFER_TOO_SMALL) {
            buf.resize(info.size);
            continue;
        }
        CHECK(st == FLAGON_OK, "compressed read_sample failed (%d)", st);
        if (comp_chunks == 0)
            CHECK((info.flags & FLAGON_READER_SAMPLE_FLAG_DISCONTINUITY) != 0, "post-seek discontinuity missing");
        comp_bytes += info.size;
        comp_chunks++;
    }
    CHECK(comp_bytes > 0 && comp_bytes < wav.size(),
          "stop_time did not cap compressed read: comp_bytes=%zu wav=%zu", comp_bytes, wav.size());

    std::printf("  PASS (resampled chunks=%zu bytes=%zu; post-seek stop_time comp_bytes=%zu)\n",
                chunks, total_bytes, comp_bytes);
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
    test_demuxer_wav_and_seek();
    test_decoder_discard_mode();
    test_resampler_pts_clock();
    test_demuxer_mp4_udta_names();
    test_mp3_stream_parser_decoder();
    test_reader_pipeline();

    if (g_failures > 0) {
        std::fprintf(stderr, "\nFAILED: %d test failure(s)\n", g_failures);
        return 1;
    }
    std::printf("\nALL TESTS PASSED (ASan + UBSan clean)\n");
    return 0;
}
