// Host regression tests for ResourceInitializer flush-retry & Buffer 4 GiB texture-buffer window bytes_per_row.
// Directly exercises production mullion_resource_initializer.cpp and mullion_buffer.cpp under host sanitizers.

#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include <windows.h>

#ifndef E_PENDING
#define E_PENDING ((HRESULT)0x8000000AL)
#endif

// Minimal Win32 timer/thread shims required by mullion_diag.hpp on macOS host.
static inline BOOL QueryPerformanceFrequency(LARGE_INTEGER *freq) {
  if (freq)
    freq->QuadPart = 1000000000LL;
  return TRUE;
}
static inline DWORD GetCurrentThreadId(void) { return 1; }

#ifndef MULLION_PAGE_SIZE
#define MULLION_PAGE_SIZE 16384
#endif

// Include production sources directly in this host translation unit.
#include "mullion/mullion_allocation.cpp"
#include "mullion/mullion_resource_initializer.cpp"
#include "mullion/mullion_buffer.cpp"

namespace mullion {

// Minimal stubs for symbols referenced by mullion_buffer.cpp / mullion_resource_initializer.cpp
// that live in other translation units.
namespace wsi {
size_t page_size() { return MULLION_PAGE_SIZE; }
void *aligned_malloc(size_t size, size_t alignment) {
  void *p = nullptr;
  if (posix_memalign(&p, alignment, size) != 0)
    return nullptr;
  return p;
}
void aligned_free(void *ptr) { free(ptr); }
} // namespace wsi

namespace env {
std::string getEnvVar(const char *) { return {}; }
} // namespace env

namespace trace {
const Mask &Get() {
  static const Mask mask{};
  return mask;
}
std::string Directory() { return {}; }
} // namespace trace

namespace heartbeat {
void Kept::Keep(WMT::Allocation) {}
Kept::~Kept() = default;
} // namespace heartbeat

bool Logger::enabled(LogLevel) { return false; }
void Logger::warn(const std::string &) {}
void Logger::err(const std::string &) {}

uint32_t MTLGetTexelSize(WMTPixelFormat format) {
  switch (format) {
  case WMTPixelFormatRGBA32Float:
  case WMTPixelFormatRGBA32Uint:
  case WMTPixelFormatRGBA32Sint:
    return 16;
  case WMTPixelFormatBC4_RSnorm:
  case WMTPixelFormatDepth32Float_Stencil8:
    return 8;
  default:
    return 4;
  }
}

uint32_t BlockExtent(WMTPixelFormat format) { return format == WMTPixelFormatBC4_RSnorm ? 4 : 1; }

uint32_t DepthStencilPlanarFlags(WMTPixelFormat format) {
  return format == WMTPixelFormatDepth32Float_Stencil8 ? 3u : 0u;
}

void CopyRGB32(void *dst, const void *src, size_t width, bool) {
  std::memcpy(dst, src, width * 16);
}

Texture::Texture(const WMTTextureInfo &info, WMT::Device device, bool) : info_(info), device_(device) {}

TextureAllocation::TextureAllocation(
    Texture *desc, WMT::Reference<WMT::Texture> &&tex, const WMTTextureInfo &texDesc,
    Flags<TextureAllocationFlag> fl
) :
    descriptor(desc),
    mappedMemory(nullptr),
    gpuResourceID(texDesc.gpu_resource_id),
    machPort(0),
    formatView(false),
    obj_(std::move(tex)),
    flags_(fl) {}

void TextureAllocation::free() { delete this; }

Rc<TextureAllocation>
Texture::wrap(WMT::Reference<WMT::Texture> &&tex, const WMTTextureInfo &info, Flags<TextureAllocationFlag> flags) {
  return Rc<TextureAllocation>(new TextureAllocation(this, std::move(tex), info, flags));
}

namespace memory {
uint64_t Limit(WMT::Device) { return 1ull << 36; }
bool Governing() { return false; }
} // namespace memory

namespace workaround {
void Acted(Id, const char *) {}
} // namespace workaround

} // namespace mullion

// Recording stubs for WineMetal C API.
namespace {

std::atomic<obj_handle_t> g_next_handle{100};
uint64_t g_flushes = 0;
uint64_t g_blit_encoders = 0;
uint64_t g_last_signaled = 0;
uint64_t g_fill_cmds = 0;
uint64_t g_texture_copies = 0;
uint64_t g_nop_cmds = 0;
uint64_t g_invalid_cmds = 0;
uint64_t g_dsv_clears = 0;
uint64_t g_rt_clears = 0;

struct RecordedBufferTexture {
  uint32_t width;
  uint64_t offset;
  uint64_t bytes_per_row;
};
std::vector<RecordedBufferTexture> g_buffer_textures;

obj_handle_t next_handle() { return g_next_handle.fetch_add(1, std::memory_order_relaxed); }

} // namespace

extern "C" {

void NSObject_retain(obj_handle_t) {}
void NSObject_release(obj_handle_t) {}
obj_handle_t NSAutoreleasePool_alloc_init() { return next_handle(); }

obj_handle_t MTLDevice_newCommandQueue(obj_handle_t, uint64_t) { return next_handle(); }
obj_handle_t MTLDevice_newSharedEvent(obj_handle_t) { return next_handle(); }
obj_handle_t MTLDevice_newBuffer(obj_handle_t, struct WMTBufferInfo *info) {
  if (info)
    info->gpu_address = 0x10000;
  return next_handle();
}
obj_handle_t MTLHeap_newBuffer(obj_handle_t, struct WMTBufferInfo *info, uint64_t) {
  if (info)
    info->gpu_address = 0x20000;
  return next_handle();
}
bool MTLDevice_supportsFamily(obj_handle_t, enum WMTGPUFamily) { return true; }

obj_handle_t MTLCommandQueue_commandBuffer(obj_handle_t) { return next_handle(); }
void MTLCommandBuffer_encodeSignalEvent(obj_handle_t, obj_handle_t, uint64_t value) { g_last_signaled = value; }
void MTLCommandBuffer_commit(obj_handle_t) { ++g_flushes; }
bool MTLSharedEvent_waitUntilSignaledValue(obj_handle_t, uint64_t, uint64_t) { return true; }
uint64_t MTLSharedEvent_signaledValue(obj_handle_t) { return g_last_signaled; }

obj_handle_t MTLCommandBuffer_renderCommandEncoder(obj_handle_t, struct WMTRenderPassInfo *info) {
  if (info) {
    if (info->depth.load_action == WMTLoadActionClear || info->stencil.load_action == WMTLoadActionClear)
      ++g_dsv_clears;
    if (info->colors[0].load_action == WMTLoadActionClear)
      ++g_rt_clears;
  }
  return next_handle();
}
obj_handle_t MTLCommandBuffer_blitCommandEncoder(obj_handle_t) {
  ++g_blit_encoders;
  return next_handle();
}
void MTLCommandEncoder_endEncoding(obj_handle_t) {}

void MTLBlitCommandEncoder_encodeCommands(obj_handle_t, const struct wmtcmd_base *cmd_head) {
  for (const struct wmtcmd_base *cmd = cmd_head; cmd; cmd = static_cast<const struct wmtcmd_base *>(cmd->next.ptr)) {
    switch (cmd->type) {
    case WMTBlitCommandNop:
      ++g_nop_cmds;
      break;
    case WMTBlitCommandFillBuffer:
      ++g_fill_cmds;
      break;
    case WMTBlitCommandCopyFromBufferToTexture:
      ++g_texture_copies;
      break;
    default:
      ++g_invalid_cmds;
      break;
    }
  }
}

void MTLBuffer_updateContents(obj_handle_t, uint64_t, struct WMTConstMemoryPointer, uint64_t) {}
void MTLBuffer_didModifyRange(obj_handle_t, uint64_t, uint64_t) {}

obj_handle_t MTLDevice_newPlacementSparseBuffer(
    obj_handle_t, uint64_t, enum WMTResourceOptions, enum WMTSparsePageSize, uint64_t *gpu_address
) {
  if (gpu_address)
    *gpu_address = 0x30000;
  return next_handle();
}
uint64_t MTLDevice_currentAllocatedSize(obj_handle_t) { return 0; }
obj_handle_t MTLDevice_newHeap(obj_handle_t, const struct WMTHeapInfo *) { return next_handle(); }
uint64_t MTLDevice_sparseTileSizeInBytes(obj_handle_t, enum WMTSparsePageSize) { return 65536; }
uint64_t WMTDiagNow() { return 1; }
uint32_t WMTDiagWrite(const char *, const char *, uint64_t) { return 0; }
void WMTDiagTimeCalls(void) {}

obj_handle_t MTLBuffer_newTexture(obj_handle_t, struct WMTTextureInfo *info, uint64_t offset, uint64_t bytes_per_row) {
  if (info) {
    info->gpu_resource_id = next_handle();
    g_buffer_textures.push_back({info->width, offset, bytes_per_row});
  }
  return next_handle();
}

} // extern "C"

static int check(bool cond, const char *msg) {
  if (!cond) {
    std::fprintf(stderr, "FAIL: %s\n", msg);
    return 1;
  }
  return 0;
}

int main() {
  using namespace mullion;
  WMT::Device device(next_handle());

  // 1. ResourceInitializer flush-retry tests (Bug #1: do { ... } while (false) dropped commands on flush,
  //    and uninitialized blit nodes were flushed if a subsequent ALLOC_BLIT/ALLOC_GPU triggered flushInternal()).
  {
    ResourceInitializer init(device);

    // 1a. Buffer zero-init across multiple 1 MiB CPU command heap flushes.
    Rc<Buffer> buf = new Buffer(4096, device);
    WMTBufferInfo binfo{};
    binfo.length = 4096;
    auto buf_alloc = buf->wrap(WMT::Reference<WMT::Buffer>(next_handle()), binfo, {});

    constexpr uint64_t kBufFills = 25000;
    for (uint64_t i = 0; i < kBufFills; ++i)
      init.initWithZero(buf_alloc.ptr(), 0, 64);
    init.flushToWait();

    if (check(g_flushes >= 2, "initWithZero(BufferAllocation) did not trigger CPU heap flush"))
      return 1;
    if (check(g_fill_cmds == kBufFills, "initWithZero(BufferAllocation) dropped fill commands on flush"))
      return 1;
    if (check(g_invalid_cmds == 0, "initWithZero(BufferAllocation) encoded invalid/uninitialized blit command"))
      return 1;

    // 1b. Depth-stencil zero-init across multiple CPU command heap flushes.
    WMTTextureInfo ds_info{};
    ds_info.type = WMTTextureType2D;
    ds_info.pixel_format = WMTPixelFormatDepth32Float_Stencil8;
    ds_info.width = 4;
    ds_info.height = 4;
    ds_info.depth = 1;
    ds_info.mipmap_level_count = 1;
    ds_info.array_length = 1;
    ds_info.sample_count = 1;
    ds_info.usage = WMTTextureUsageRenderTarget;
    Rc<Texture> ds_tex = new Texture(ds_info, device);
    auto ds_alloc = ds_tex->wrap(WMT::Reference<WMT::Texture>(next_handle()), ds_info, {});

    constexpr uint64_t kDsClears = 2000;
    for (uint64_t i = 0; i < kDsClears; ++i)
      init.initWithZero(ds_tex.ptr(), ds_alloc.ptr(), 0, 0);
    init.flushToWait();

    if (check(g_dsv_clears == kDsClears, "initWithZero dropped depth-stencil clears on flush"))
      return 1;

    // 1c. Render-target zero-init across multiple CPU command heap flushes.
    WMTTextureInfo rt_info = ds_info;
    rt_info.pixel_format = WMTPixelFormatRGBA8Unorm;
    Rc<Texture> rt_tex = new Texture(rt_info, device);
    auto rt_alloc = rt_tex->wrap(WMT::Reference<WMT::Texture>(next_handle()), rt_info, {});

    constexpr uint64_t kRtClears = 2000;
    for (uint64_t i = 0; i < kRtClears; ++i)
      init.initWithZero(rt_tex.ptr(), rt_alloc.ptr(), 0, 0);
    init.flushToWait();

    if (check(g_rt_clears == kRtClears, "initWithZero dropped render-target clears on flush"))
      return 1;

    // 1d. Depth-stencil initial data upload across CPU heap flushes (with both even & odd pre-fill offsets
    //     to hit the exact boundary between depth_copy and stencil_copy!).
    uint32_t d24s8_pixels[4 * 4] = {};
    constexpr uint64_t kDsUploadsPerRound = 8000;
    uint64_t expected_ds_copies = 0;
    for (unsigned pad = 0; pad < 2; ++pad) {
      if (pad == 1) {
        init.initWithZero(buf_alloc.ptr(), 0, 64);
      }
      for (uint64_t i = 0; i < kDsUploadsPerRound; ++i) {
        init.initWithData(ds_tex.ptr(), ds_alloc.ptr(), 0, 0, d24s8_pixels, 16, 0, MTL_DXGI_FORMAT_EMULATED_D24);
        expected_ds_copies += 2;
      }
      init.flushToWait();
    }

    if (check(g_texture_copies == expected_ds_copies,
              "initDepthStencilWithData dropped depth/stencil copy commands on flush"))
      return 1;
    if (check(g_invalid_cmds == 0,
              "initDepthStencilWithData encoded uninitialized/garbage blit command node on flush"))
      return 1;
    if (check(g_nop_cmds == g_blit_encoders,
              "CommandTransaction left uncommitted blit command node in list on flush"))
      return 1;

    // Both the BC4 storage and its larger decoded sampling view need zeroes.
    // Growing the zero buffer after recording the first blit prevents the retry from succeeding.
    WMTTextureInfo bc_info = ds_info;
    bc_info.pixel_format = WMTPixelFormatBC4_RSnorm;
    bc_info.usage = WMTTextureUsageShaderRead;
    Rc<Texture> bc_tex = new Texture(bc_info, device);
    auto bc_alloc = bc_tex->wrap(WMT::Reference<WMT::Texture>(next_handle()), bc_info, {});
    bc_alloc->signedBC = WMT::Reference<WMT::Texture>(next_handle());
    init.initWithZero(bc_tex.ptr(), bc_alloc.ptr(), 0, 0);
    init.flushToWait();
    if (check(g_texture_copies == expected_ds_copies + 2, "BC4 clear must initialize both textures"))
      return 1;
  }

  // 2. Buffer::prepareAllocationViews >= 4 GiB texture-buffer window bytes_per_row (Bug #2: 32-bit overflow to 0).
  {
    constexpr uint64_t kTexelSize = 16; // WMTPixelFormatRGBA32Float
    constexpr uint64_t kTotalBytes = kTextureBufferWidth * kTexelSize + kTexelSize; // > 4 GiB
    Rc<Buffer> big_buf = new Buffer(kTotalBytes, device);
    WMTBufferInfo big_info{};
    big_info.length = kTotalBytes;
    auto big_alloc = big_buf->wrap(WMT::Reference<WMT::Buffer>(next_handle()), big_info, {});
    big_buf->rename(std::move(big_alloc));

    auto key = big_buf->createView({WMTPixelFormatRGBA32Float, false});
    (void)big_buf->view(key);

    if (check(g_buffer_textures.size() >= 2, "expected multiple texture-buffer windows for >4 GiB buffer"))
      return 1;
    if (check(g_buffer_textures[0].width == kTextureBufferWidth, "unexpected first window width"))
      return 1;
    if (check(g_buffer_textures[0].bytes_per_row == kTextureBufferWidth * kTexelSize,
              "first window bytes_per_row overflowed 32-bit unsigned (expected 4 GiB, not 0)"))
      return 1;
  }

  std::puts("passed");
  return 0;
}
