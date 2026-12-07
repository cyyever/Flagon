/*
 * Flagon Media Engine — C++26 + RAII per-stream sample queue for wmvcore.
 *
 * Uses a malloc-backed C++26 allocator and placement-new so the compiled static
 * library links into pure C Wine PE DLLs with zero C++ runtime dependencies,
 * while remaining fully checked by ASan/UBSan under native host tests.
 */

#if defined(_WIN32) && !defined(_LIBCPP_VERBOSE_ABORT)
#define _LIBCPP_VERBOSE_ABORT(...) __builtin_trap()
#endif

#include "wm_queue.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <new>

namespace {

template <typename T>
struct MallocAllocator {
    using value_type = T;

    constexpr MallocAllocator() noexcept = default;
    template <typename U>
    constexpr MallocAllocator(const MallocAllocator<U> &) noexcept {}

    [[nodiscard]] T *allocate(std::size_t n) noexcept {
        if (n > static_cast<std::size_t>(-1) / sizeof(T)) {
            __builtin_trap();
        }
        const std::size_t bytes = n ? n * sizeof(T) : sizeof(T);
        void *p = std::malloc(bytes);
        if (!p) {
            __builtin_trap();
        }
        return static_cast<T *>(p);
    }

    void deallocate(T *p, std::size_t) noexcept {
        std::free(p);
    }

    template <typename U>
    bool operator==(const MallocAllocator<U> &) const noexcept {
        return true;
    }
};

struct FreeBuffer {
    void operator()(uint8_t *data) const noexcept { std::free(data); }
};

struct WmSample {
    std::unique_ptr<uint8_t, FreeBuffer> data;
    uint32_t size = 0;
    uint32_t offset = 0;
    uint64_t pts = 0;
    uint64_t duration = 0;
    uint32_t flags = 0;

    [[nodiscard]] uint64_t elapsed_at(uint32_t position) const noexcept {
        /* Divide first so even long durations cannot overflow during scaling. */
        return size ? (duration / size) * position +
                          ((duration % size) * position) / size : 0;
    }

    [[nodiscard]] uint64_t current_pts() const noexcept {
        return pts + elapsed_at(offset);
    }
};

using SampleDeque = std::deque<WmSample, MallocAllocator<WmSample>>;

}  // namespace

struct flagon_wm_queue {
    SampleDeque samples;
    uint64_t next_audio_pts = 0;
};

#define FLAGON_WM_API __attribute__((visibility("default")))

extern "C" {

FLAGON_WM_API flagon_wm_queue_t *flagon_wm_queue_create(void) {
    void *mem = std::malloc(sizeof(flagon_wm_queue));
    if (!mem) {
        return nullptr;
    }
    return ::new (mem) flagon_wm_queue{};
}

FLAGON_WM_API void flagon_wm_queue_destroy(flagon_wm_queue_t *q) {
    if (!q) {
        return;
    }
    q->~flagon_wm_queue();
    std::free(q);
}

FLAGON_WM_API int flagon_wm_queue_push(flagon_wm_queue_t *q, const void *data,
                                       uint32_t size, uint64_t pts,
                                       uint64_t duration, uint32_t flags) {
    if (!q || (size > 0 && !data)) {
        return 0;
    }

    void *copy = nullptr;
    if (size > 0) {
        copy = std::malloc(size);
        if (!copy) {
            return 0;
        }
        std::memcpy(copy, data, size);
    }
    return flagon_wm_queue_push_owned(q, copy, size, pts, duration, flags);
}

FLAGON_WM_API int flagon_wm_queue_push_owned(flagon_wm_queue_t *q, void *data,
                                             uint32_t size, uint64_t pts,
                                             uint64_t duration, uint32_t flags) {
    if (!q || (size > 0 && !data)) {
        return 0;
    }

    WmSample sample;
    sample.data.reset(static_cast<uint8_t *>(data));
    sample.size = size;
    sample.pts = pts;
    sample.duration = duration;
    sample.flags = flags;
    q->samples.push_back(std::move(sample));
    return 1;
}

FLAGON_WM_API int flagon_wm_queue_push_audio(flagon_wm_queue_t *q,
                                             const void *data, uint32_t size,
                                             int has_pts, uint64_t pts,
                                             uint64_t duration,
                                             uint32_t flags) {
    if (!q || (size > 0 && !data)) {
        return 0;
    }

    uint64_t effective_pts;
    if (has_pts && (pts > 0 || q->next_audio_pts == 0)) {
        effective_pts = pts;
    } else {
        effective_pts = q->next_audio_pts;
    }
    if (!flagon_wm_queue_push(q, data, size, effective_pts, duration, flags)) {
        return 0;
    }
    q->next_audio_pts = effective_pts + duration;
    return 1;
}

FLAGON_WM_API int flagon_wm_queue_push_audio_owned(flagon_wm_queue_t *q,
                                                   void *data, uint32_t size,
                                                   int has_pts, uint64_t pts,
                                                   uint64_t duration,
                                                   uint32_t flags) {
    if (!q || (size > 0 && !data)) {
        return 0;
    }

    const uint64_t effective_pts = has_pts && (pts > 0 || q->next_audio_pts == 0)
                                      ? pts : q->next_audio_pts;
    if (!flagon_wm_queue_push_owned(q, data, size, effective_pts, duration, flags)) {
        return 0;
    }
    q->next_audio_pts = effective_pts + duration;
    return 1;
}

FLAGON_WM_API void flagon_wm_queue_clear(flagon_wm_queue_t *q) {
    if (!q) {
        return;
    }
    q->samples.clear();
    q->next_audio_pts = 0;
}

FLAGON_WM_API int flagon_wm_queue_empty(const flagon_wm_queue_t *q) {
    return (!q || q->samples.empty()) ? 1 : 0;
}

FLAGON_WM_API int flagon_wm_queue_peek_pts(const flagon_wm_queue_t *q,
                                           uint64_t *out_pts) {
    if (!q || q->samples.empty()) {
        return 0;
    }
    if (out_pts) {
        *out_pts = q->samples.front().current_pts();
    }
    return 1;
}

FLAGON_WM_API int flagon_wm_queue_detach_head(flagon_wm_queue_t *q,
                                              uint32_t max_chunk,
                                              uint32_t block_align,
                                              flagon_wm_chunk_t *out_chunk) {
    if (!q || !out_chunk) {
        return -1;
    }
    std::memset(out_chunk, 0, sizeof(*out_chunk));

    if (q->samples.empty()) {
        return 0;
    }

    WmSample &s = q->samples.front();
    const uint32_t total = s.size;
    const uint32_t avail = total - s.offset;
    uint32_t chunk = avail;

    if (max_chunk > 0 && chunk > max_chunk) {
        const uint32_t align = block_align ? block_align : 1u;
        chunk = max_chunk - (max_chunk % align);
        if (chunk == 0) {
            chunk = std::min(avail, max_chunk);
        }
    }

    uint8_t *buf = nullptr;
    if (s.offset == 0 && chunk == total) {
        buf = s.data.release();
    } else if (chunk > 0) {
        buf = static_cast<uint8_t *>(std::malloc(chunk));
        if (!buf) {
            return -1;
        }
        std::memcpy(buf, s.data.get() + s.offset, chunk);
    }

    out_chunk->data = buf;
    out_chunk->size = chunk;
    if (total > 0) {
        out_chunk->pts = s.current_pts();
        out_chunk->duration = s.elapsed_at(s.offset + chunk) - s.elapsed_at(s.offset);
    } else {
        out_chunk->pts = s.pts;
        out_chunk->duration = s.duration;
    }
    out_chunk->flags = s.flags;

    s.offset += chunk;
    s.flags &= ~FLAGON_WM_SF_DISCONTINUITY;
    if (s.offset >= total) {
        q->samples.pop_front();
    }

    return 1;
}

FLAGON_WM_API void flagon_wm_chunk_free(flagon_wm_chunk_t *chunk) {
    if (!chunk) {
        return;
    }
    std::free(chunk->data);
    std::memset(chunk, 0, sizeof(*chunk));
}

}  // extern "C"
