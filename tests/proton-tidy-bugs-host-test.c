/*
 * Native host ASan + UBSan + LSan regression harness directly compiling
 * extracted production code from vendor/proton-wine for the 12 most severe
 * upstream/fork bugs fixed by the clang-tidy Static Analyzer audit.
 *
 * Reverting any of these fixes causes an immediate ASan/UBSan/LSan crash
 * or assertion failure here.
 */

#include <CoreFoundation/CoreFoundation.h>
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* ---- Common Wine scalar/status stubs ---- */
typedef int32_t NTSTATUS;
typedef uint8_t BYTE;
typedef uint16_t WORD;
typedef uint16_t WCHAR;
typedef uint32_t UINT;
typedef uint32_t ULONG;
typedef int32_t INT32;
typedef uint32_t UINT32;
typedef uint64_t ULONG_PTR;
typedef uint64_t UINT64;
typedef int BOOL;
typedef void *HANDLE;
typedef void *HWND;

#ifndef TRUE
#define TRUE 1
#define FALSE 0
#endif

#define STATUS_SUCCESS            ((NTSTATUS)0x00000000)
#define STATUS_PENDING            ((NTSTATUS)0x00000103)
#define STATUS_ALERTED            ((NTSTATUS)0x00000101)
#define STATUS_BUFFER_OVERFLOW    ((NTSTATUS)0x80000005)
#define STATUS_NO_MEMORY          ((NTSTATUS)0xC0000017)
#define STATUS_ACCESS_DENIED      ((NTSTATUS)0xC0000022)
#define STATUS_BUFFER_TOO_SMALL   ((NTSTATUS)0xC0000023)
#define STATUS_OBJECT_NAME_NOT_FOUND ((NTSTATUS)0xC0000034)
#define STATUS_NOT_SUPPORTED      ((NTSTATUS)0xC00000BB)
#define STATUS_NOT_IMPLEMENTED    ((NTSTATUS)0xC0000002)
#define STATUS_DEVICE_NOT_READY   ((NTSTATUS)0xC00000A3)
#define STATUS_INVALID_CONNECTION ((NTSTATUS)0xC0000140)
#define NT_ERROR(s)               (((uint32_t)(s) >> 30) == 3)

#ifndef min
#define min(a, b) ((a) < (b) ? (a) : (b))
#endif
#ifndef max
#define max(a, b) ((a) > (b) ? (a) : (b))
#endif
#ifndef MIN
#define MIN(a, b) min(a, b)
#endif

#define TRACE(...) do { (void)0; } while (0)
#define WARN(...)  do { (void)0; } while (0)
#define ERR(...)   do { (void)0; } while (0)
#define FIXME(...) do { (void)0; } while (0)

static const char *stub_debugstr_a(const char *s) { return s ? s : "(null)"; }
#define debugstr_a stub_debugstr_a

/* =========================================================================
 * TEST 1: dlls/winebus.sys/bus_sdl.c — condition_count min(..., 3)
 * ========================================================================= */

enum {
    PID_USAGE_UNDEFINED = 0,
    PID_USAGE_ET_SINE,
    PID_USAGE_ET_SQUARE,
    PID_USAGE_ET_TRIANGLE,
    PID_USAGE_ET_SAWTOOTH_UP,
    PID_USAGE_ET_SAWTOOTH_DOWN,
    PID_USAGE_ET_SPRING,
    PID_USAGE_ET_DAMPER,
    PID_USAGE_ET_INERTIA,
    PID_USAGE_ET_FRICTION,
    PID_USAGE_ET_CONSTANT_FORCE,
    PID_USAGE_ET_RAMP,
    PID_USAGE_ET_CUSTOM_FORCE_DATA,
};

#define SDL_HAPTIC_INFINITY 0xffffffffu
#define SDL_HAPTIC_SPHERICAL 2
#define SDL_HAPTIC_SPRING 0x0080

typedef struct { uint8_t type; int32_t dir[3]; } SDL_HapticDirection;
typedef struct {
    uint16_t type;
    SDL_HapticDirection direction;
    uint32_t length;
    uint16_t delay, button, interval, period;
    int16_t magnitude, offset;
    uint16_t phase, attack_length, attack_level, fade_length, fade_level;
} SDL_HapticPeriodic;
typedef struct {
    uint16_t type;
    SDL_HapticDirection direction;
    uint32_t length;
    uint16_t delay, button, interval;
    uint16_t right_sat[3], left_sat[3];
    int16_t right_coeff[3], left_coeff[3];
    uint16_t deadband[3];
    int16_t center[3];
} SDL_HapticCondition;
typedef struct {
    uint16_t type;
    SDL_HapticDirection direction;
    uint32_t length;
    uint16_t delay, button, interval;
    int16_t level;
    uint16_t attack_length, attack_level, fade_length, fade_level;
} SDL_HapticConstant;
typedef struct {
    uint16_t type;
    SDL_HapticDirection direction;
    uint32_t length;
    uint16_t delay, button, interval;
    int16_t start, end;
    uint16_t attack_length, attack_level, fade_length, fade_level;
} SDL_HapticRamp;
typedef union {
    uint16_t type;
    SDL_HapticPeriodic periodic;
    SDL_HapticCondition condition;
    SDL_HapticConstant constant;
    SDL_HapticRamp ramp;
} SDL_HapticEffect;

struct effect_params {
    uint32_t effect_type;
    uint32_t duration, start_delay, trigger_button, trigger_repeat_interval;
    int32_t direction[2];
    uint32_t gain_percent;
    struct { uint32_t period; int32_t magnitude, offset; uint32_t phase; } periodic;
    struct { uint32_t attack_time, attack_level, fade_time, fade_level; } envelope;
    struct { int32_t magnitude; } constant_force;
    struct { int32_t ramp_start, ramp_end; } ramp_force;
    uint32_t condition_count;
    struct {
        uint16_t positive_saturation, negative_saturation;
        int16_t positive_coefficient, negative_coefficient;
        uint16_t dead_band;
        int16_t center_point_offset;
    } condition[3];
};

struct unix_device { int dummy; };
struct sdl_device {
    struct unix_device unix_device;
    BOOL started;
    void *sdl_haptic;
    int effect_ids[4];
};
static pthread_mutex_t sdl_cs = PTHREAD_MUTEX_INITIALIZER;
static SDL_HapticEffect g_last_haptic_effect;
static int g_haptic_updates = 0;

static struct sdl_device *impl_from_unix_device(struct unix_device *iface)
{
    return (struct sdl_device *)iface;
}
static NTSTATUS set_effect_type_from_usage(SDL_HapticEffect *effect, uint32_t usage)
{
    if (usage == PID_USAGE_ET_SPRING) { effect->type = SDL_HAPTIC_SPRING; return STATUS_SUCCESS; }
    return STATUS_NOT_SUPPORTED;
}
static int pSDL_HapticNewEffect(void *h, SDL_HapticEffect *e)
{
    (void)h;
    g_last_haptic_effect = *e;
    g_haptic_updates++;
    return 1;
}
static int pSDL_HapticUpdateEffect(void *h, int id, SDL_HapticEffect *e)
{
    (void)h; (void)id;
    g_last_haptic_effect = *e;
    g_haptic_updates++;
    return 0;
}

#include "bus-sdl-update.inc"

static void test_bus_sdl_condition_bounds(void)
{
    struct sdl_device dev = { .started = TRUE, .sdl_haptic = (void *)1, .effect_ids = { -1, -1, -1, -1 } };
    /* Exact heap allocation catches any OOB read past condition[2] under ASan */
    struct effect_params *p = calloc(1, sizeof(*p));
    assert(p != NULL);
    p->effect_type = PID_USAGE_ET_SPRING;
    p->duration = 1000;
    for (int i = 0; i < 3; ++i) {
        p->condition[i].positive_saturation = (uint16_t)(1000 + i);
        p->condition[i].negative_saturation = (uint16_t)(2000 + i);
        p->condition[i].positive_coefficient = (int16_t)(100 + i);
        p->condition[i].negative_coefficient = (int16_t)(-100 - i);
        p->condition[i].dead_band = (uint16_t)(10 + i);
        p->condition[i].center_point_offset = (int16_t)(5 + i);
    }

    /* condition_count = 0..8: before fix, 0..2 read 3 elements, 4..8 overflowed stack effect.condition[3]! */
    const uint32_t counts[] = { 0, 1, 2, 3, 4, 8, 255 };
    for (size_t c = 0; c < sizeof(counts) / sizeof(counts[0]); ++c) {
        p->condition_count = counts[c];
        memset(&g_last_haptic_effect, 0, sizeof(g_last_haptic_effect));
        NTSTATUS st = sdl_device_physical_effect_update(&dev.unix_device, 0, p);
        assert(st == STATUS_SUCCESS);
        uint32_t expected_copied = counts[c] < 3 ? counts[c] : 3;
        for (uint32_t i = 0; i < expected_copied; ++i) {
            assert(g_last_haptic_effect.condition.right_sat[i] == (uint16_t)(1000 + i));
            assert(g_last_haptic_effect.condition.left_coeff[i] == (int16_t)(-100 - (int)i));
        }
        for (uint32_t i = expected_copied; i < 3; ++i) {
            assert(g_last_haptic_effect.condition.right_sat[i] == 65535);
            assert(g_last_haptic_effect.condition.right_coeff[i] == 32767);
        }
    }
    assert(g_haptic_updates == (int)(sizeof(counts) / sizeof(counts[0])));
    free(p);
    printf("  [PASS] 1. bus_sdl.c condition_count min(..., 3)\n");
}

/* =========================================================================
 * TEST 2: dlls/ntdll/unix/system.c — cf_to_string() 1-byte overflow & size==0
 * ========================================================================= */
#include "system-cf-to-string.inc"

static void test_system_cf_to_string(void)
{
    /* Exact 128-byte heap buffer: before fix, length=128 wrote buffer[128]=0 (ASan heap-buffer-overflow!) */
    char *buf = malloc(128);
    assert(buf != NULL);

    uint8_t raw128[128];
    memset(raw128, 'A', sizeof(raw128));
    CFDataRef d128 = CFDataCreate(kCFAllocatorDefault, raw128, sizeof(raw128));
    assert(d128 != NULL);
    cf_to_string(d128, buf, 128);
    assert(buf[127] == '\0');
    assert(strlen(buf) == 127);
    assert(buf[0] == 'A' && buf[126] == 'A');

    uint8_t raw256[256];
    memset(raw256, 'B', sizeof(raw256));
    CFDataRef d256 = CFDataCreate(kCFAllocatorDefault, raw256, sizeof(raw256));
    cf_to_string(d256, buf, 128);
    assert(buf[127] == '\0');
    assert(strlen(buf) == 127);
    assert(buf[0] == 'B');

    /* buffer_size == 0 must not write buffer[0] */
    cf_to_string(NULL, NULL, 0);

    /* CFStringRef path */
    CFStringRef s = CFStringCreateWithCString(kCFAllocatorDefault, "Apple Silicon Mac", kCFStringEncodingASCII);
    cf_to_string(s, buf, 128);
    assert(strcmp(buf, "Apple Silicon Mac") == 0);

    /* NULL type_ref path */
    cf_to_string(NULL, buf, 128);
    assert(buf[0] == '\0');

    free(buf);
    printf("  [PASS] 2. ntdll/unix/system.c cf_to_string() bounds & size==0\n");
}

/* =========================================================================
 * TEST 3: dlls/winemac.drv/clipboard.c — get_format_entries() CFDataRef leak & NULL
 * ========================================================================= */
struct format_entry {
    UINT format;
    UINT size;
    char data[];
};
typedef struct {
    UINT format_id;
    void *(*import_func)(CFDataRef data, size_t *size);
} WINE_CLIPFORMAT;

static int g_cfdata_live = 0;
static void *cf_track_alloc(CFIndex size, CFOptionFlags hint, void *info)
{
    (void)hint; (void)info;
    g_cfdata_live++;
    return malloc((size_t)size);
}
static void cf_track_dealloc(void *ptr, void *info)
{
    (void)info;
    if (ptr) {
        g_cfdata_live--;
        free(ptr);
    }
}
static CFAllocatorRef g_track_alloc = NULL;

static void *import_ok(CFDataRef data, size_t *size)
{
    assert(data != NULL); /* Before fix, NULL data was passed here! */
    CFIndex len = CFDataGetLength(data);
    void *out = malloc((size_t)len);
    assert(out != NULL);
    CFDataGetBytes(data, CFRangeMake(0, len), out);
    *size = (size_t)len;
    return out;
}
static void *import_fail(CFDataRef data, size_t *size)
{
    assert(data != NULL);
    *size = 0;
    return NULL;
}

static WINE_CLIPFORMAT g_fmt_null_data = { .format_id = 1, .import_func = import_ok };
static WINE_CLIPFORMAT g_fmt_fail_imp  = { .format_id = 2, .import_func = import_fail };
static WINE_CLIPFORMAT g_fmt_ok        = { .format_id = 3, .import_func = import_ok };

static CFArrayRef macdrv_copy_pasteboard_types(CFTypeRef pb)
{
    (void)pb;
    const void *vals[3] = { CFSTR("type.null"), CFSTR("type.fail"), CFSTR("type.ok") };
    return CFArrayCreate(kCFAllocatorDefault, vals, 3, &kCFTypeArrayCallBacks);
}
static WINE_CLIPFORMAT *format_for_type(CFStringRef type)
{
    if (CFEqual(type, CFSTR("type.null"))) return &g_fmt_null_data;
    if (CFEqual(type, CFSTR("type.fail"))) return &g_fmt_fail_imp;
    if (CFEqual(type, CFSTR("type.ok")))   return &g_fmt_ok;
    return NULL;
}
static CFDataRef macdrv_copy_pasteboard_data(CFTypeRef pb, CFStringRef type)
{
    (void)pb;
    if (CFEqual(type, CFSTR("type.null"))) return NULL;
    static const uint8_t payload[] = "clipboard-payload-bytes";
    return CFDataCreate(g_track_alloc, payload, sizeof(payload));
}

#include "clipboard-entries.inc"

static void test_clipboard_get_format_entries(void)
{
    CFAllocatorContext ctx = { .version = 0, .allocate = cf_track_alloc, .deallocate = cf_track_dealloc };
    g_track_alloc = CFAllocatorCreate(kCFAllocatorDefault, &ctx);
    assert(g_track_alloc != NULL);

    g_cfdata_live = 0;
    UINT out_size = 0;
    struct format_entry *entries = get_format_entries((CFTypeRef)0x1, &out_size);
    assert(entries != NULL);
    assert(entries->format == 3);
    assert(entries->size == sizeof("clipboard-payload-bytes"));
    assert(strcmp(entries->data, "clipboard-payload-bytes") == 0);
    assert(out_size == sizeof(*entries) + entries->size);
    /* Every CFDataRef created by macdrv_copy_pasteboard_data MUST have been released */
    assert(g_cfdata_live == 0);

    free(entries);
    CFRelease(g_track_alloc);
    g_track_alloc = NULL;
    printf("  [PASS] 3. winemac.drv/clipboard.c get_format_entries() CFDataRef balance & NULL\n");
}

/* =========================================================================
 * TEST 4: dlls/winemac.drv/macdrv_main.c — load_strings() CFNumber/CFString leak
 * ========================================================================= */
struct localized_string {
    UINT id;
    UINT len;
    UINT64 str;
};
static CFMutableDictionaryRef localized_strings = NULL;
static const UniChar *param_ptr(UINT64 p) { return (const UniChar *)(uintptr_t)p; }
static const char *debugstr_wn(const void *s, size_t n) { (void)s; (void)n; return ""; }

static int g_str_cf_live = 0;
static int g_str_fail_value = 0;
static CFAllocatorRef g_str_alloc = NULL;

static void *str_track_alloc(CFIndex size, CFOptionFlags hint, void *info)
{
    (void)hint; (void)info;
    g_str_cf_live++;
    return malloc((size_t)size);
}
static void str_track_dealloc(void *ptr, void *info)
{
    (void)info;
    if (ptr) {
        g_str_cf_live--;
        free(ptr);
    }
}

/* Intercept CFNumberCreate / CFStringCreateWithCharacters inside load_strings so
 * every object uses g_str_alloc (preventing tagged pointers from hiding leaks)
 * and so we can inject partial allocation failure too. */
static CFNumberRef tracked_CFNumberCreate(CFAllocatorRef a, CFNumberType t, const void *v)
{
    (void)a;
    return CFNumberCreate(g_str_alloc, t, v);
}
static CFStringRef tracked_CFStringCreateWithCharacters(CFAllocatorRef a, const UniChar *chars, CFIndex n)
{
    (void)a;
    if (g_str_fail_value) return NULL;
    return CFStringCreateWithCharacters(g_str_alloc, chars, n);
}

#define CFNumberCreate tracked_CFNumberCreate
#define CFStringCreateWithCharacters tracked_CFStringCreateWithCharacters
#include "macdrv-load-strings.inc"
#undef CFNumberCreate
#undef CFStringCreateWithCharacters

static void test_macdrv_load_strings(void)
{
    CFAllocatorContext ctx = { .version = 0, .allocate = str_track_alloc, .deallocate = str_track_dealloc };
    g_str_alloc = CFAllocatorCreate(kCFAllocatorDefault, &ctx);
    assert(g_str_alloc != NULL);

    static const UniChar s1[] = { 'H','e','l','l','o',' ','L','o','n','g',' ','M','a','c',' ','S','t','r','i','n','g',' ','1' };
    static const UniChar s2[] = { 'W','o','r','l','d',' ','L','o','n','g',' ','M','a','c',' ','S','t','r','i','n','g',' ','2' };
    struct localized_string items[3] = {
        { .id = 0x1001, .len = (UINT)(sizeof(s1) / sizeof(s1[0])), .str = (UINT64)(uintptr_t)s1 },
        { .id = 0x1002, .len = (UINT)(sizeof(s2) / sizeof(s2[0])), .str = (UINT64)(uintptr_t)s2 },
        { .id = 0, .len = 0, .str = 0 },
    };

    /* 1) Normal load: after releasing localized_strings, ALL keys/values must be freed */
    g_str_cf_live = 0;
    g_str_fail_value = 0;
    load_strings(items);
    assert(localized_strings != NULL);
    assert(CFDictionaryGetCount(localized_strings) == 2);
    CFRelease(localized_strings);
    localized_strings = NULL;
    assert(g_str_cf_live == 0); /* Before fix, keys and values remained at refcount 1 -> leaked! */

    /* 2) Partial allocation failure (key succeeds, value returns NULL): key must be released */
    g_str_fail_value = 1;
    load_strings(items);
    assert(localized_strings != NULL);
    assert(CFDictionaryGetCount(localized_strings) == 0);
    CFRelease(localized_strings);
    localized_strings = NULL;
    assert(g_str_cf_live == 0);

    CFRelease(g_str_alloc);
    g_str_alloc = NULL;
    printf("  [PASS] 4. winemac.drv/macdrv_main.c load_strings() CF key/value balance\n");
}

/* =========================================================================
 * TEST 5: dlls/ntdll/unix/loadorder.c — EAC heap UAF + 3 module leaks
 * ========================================================================= */
enum loadorder { LO_INVALID = 0, LO_DISABLED, LO_NATIVE, LO_BUILTIN };
typedef struct { WORD Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
typedef struct { ULONG Length; HANDLE RootDirectory; UNICODE_STRING *ObjectName; ULONG Attributes; void *SecurityDescriptor, *SecurityQualityOfService; } OBJECT_ATTRIBUTES;
#define FILE_OPEN 1
#define InitializeObjectAttributes(p, n, a, r, s) do { (p)->ObjectName = (n); (p)->Attributes = (a); (p)->RootDirectory = (r); } while (0)

static const WCHAR easyanticheat_x86W[] = { 'e','a','s','y','a','n','t','i','c','h','e','a','t','_','x','8','6',0 };
static const WCHAR easyanticheat_x64W[] = { 'e','a','s','y','a','n','t','i','c','h','e','a','t','_','x','6','4',0 };
static const WCHAR easyanticheatW[]     = { 'e','a','s','y','a','n','t','i','c','h','e','a','t',0 };
static const WCHAR prefixW[]            = { '\\','?','?','\\' };
static const WCHAR soW[]                = { '.','s','o',0 };

static BOOL eac_launcher_process = FALSE;
static NTSTATUS g_eac_lookup_status = STATUS_SUCCESS;

static size_t wine_wcslen(const WCHAR *s) { size_t n = 0; while (s[n]) n++; return n; }
static WCHAR *wine_wcscpy(WCHAR *d, const WCHAR *s) { WCHAR *r = d; while ((*d++ = *s++)) {} return r; }
static WCHAR *wine_wcscat(WCHAR *d, const WCHAR *s) { wine_wcscpy(d + wine_wcslen(d), s); return d; }
static int wine_wcsicmp(const WCHAR *a, const WCHAR *b)
{
    while (*a && *b) {
        WCHAR ca = (*a >= 'A' && *a <= 'Z') ? (*a + 32) : *a;
        WCHAR cb = (*b >= 'A' && *b <= 'Z') ? (*b + 32) : *b;
        if (ca != cb) return ca - cb;
        a++; b++;
    }
    return *a - *b;
}
static void remove_dll_ext(WCHAR *name)
{
    size_t l = wine_wcslen(name);
    if (l >= 4 && name[l - 4] == '.' && (name[l - 3] == 'd' || name[l - 3] == 'D'))
        name[l - 4] = 0;
}
static WCHAR *get_basename(WCHAR *name)
{
    WCHAR *p = name, *last = name;
    while (*p) { if (*p == '\\' || *p == '/') last = p + 1; p++; }
    return last;
}
static const char *debugstr_loadorder(enum loadorder lo) { return lo == LO_BUILTIN ? "b" : "n"; }
/* Crucial: actually dereference the WCHAR buffer inside TRACE so any UAF is caught immediately by ASan! */
static size_t g_debugstr_w_seen = 0;
static const char *debugstr_w(const WCHAR *s)
{
    if (s) g_debugstr_w_seen += wine_wcslen(s);
    return "";
}
static NTSTATUS get_nt_and_unix_names(OBJECT_ATTRIBUTES *attr, UNICODE_STRING *out_nt, char **unix_path, ULONG disp, BOOL create)
{
    (void)attr; (void)disp; (void)create;
    out_nt->Buffer = calloc(8, sizeof(WCHAR));
    *unix_path = strdup("/tmp/eac.so");
    return g_eac_lookup_status;
}

/* Override TRACE for loadorder.c so arguments are ALWAYS evaluated (catching UAF on eac_unix_name.Buffer) */
#undef TRACE
#define TRACE(fmt, ...) do { (void)snprintf(NULL, 0, fmt, __VA_ARGS__); } while (0)
#define wcslen wine_wcslen
#define wcscpy wine_wcscpy
#define wcscat wine_wcscat
#define wcsicmp wine_wcsicmp

static enum loadorder run_eac_loadorder_block(const WCHAR *path, size_t len, const UNICODE_STRING *nt_name)
{
    enum loadorder ret = LO_INVALID;
    WCHAR *module, *basename;
#include "loadorder-eac.inc"
    free(module);
    return ret;
}

#undef wcslen
#undef wcscpy
#undef wcscat
#undef wcsicmp
#undef TRACE
#define TRACE(...) do { (void)0; } while (0)

static void test_loadorder_eac(void)
{
    const WCHAR path[] = { 'C',':','\\','g','a','m','e','\\','e','a','s','y','a','n','t','i','c','h','e','a','t','_','x','6','4','.','d','l','l',0 };
    size_t len = wine_wcslen(path);
    UNICODE_STRING nt_name = { .Length = (WORD)(len * sizeof(WCHAR)), .MaximumLength = (WORD)(len * sizeof(WCHAR)), .Buffer = (WCHAR *)path };

    /* Branch 1: launcher process -> LO_NATIVE, zero leak */
    eac_launcher_process = TRUE;
    assert(run_eac_loadorder_block(path, len, &nt_name) == LO_NATIVE);

    /* Branch 2: unix library present -> TRACE reads eac_unix_name.Buffer BEFORE free (no UAF!), zero leak */
    eac_launcher_process = FALSE;
    g_eac_lookup_status = STATUS_SUCCESS;
    g_debugstr_w_seen = 0;
    assert(run_eac_loadorder_block(path, len, &nt_name) == LO_BUILTIN);
    assert(g_debugstr_w_seen > 0);

    /* Branch 3: unix library missing -> LO_NATIVE, zero leak */
    g_eac_lookup_status = STATUS_OBJECT_NAME_NOT_FOUND;
    assert(run_eac_loadorder_block(path, len, &nt_name) == LO_NATIVE);

    printf("  [PASS] 5. ntdll/unix/loadorder.c EAC UAF & module leaks\n");
}

/* =========================================================================
 * TEST 6: dlls/ntdll/unix/file.c — resolve_reparse_point() collapsed_len==0
 * ========================================================================= */
static void run_reparse_join(WCHAR *new_nt_name, size_t collapsed_len, const WCHAR *remainder, size_t remainder_len)
{
#include "file-reparse-join.inc"
}

static void test_file_reparse_underflow(void)
{
    const WCHAR rem[] = { 'f','o','o' };
    /* Exact heap allocation: before fix, collapsed_len == 0 accessed new_nt_name[(size_t)-1] -> ASan crash! */
    WCHAR *buf0 = calloc(5, sizeof(WCHAR));
    assert(buf0 != NULL);
    run_reparse_join(buf0, 0, rem, 3);
    assert(buf0[0] == 'f' && buf0[1] == 'o' && buf0[2] == 'o' && buf0[3] == 0);
    free(buf0);

    /* Non-empty prefix without trailing backslash: inserts '\\' */
    WCHAR *buf1 = calloc(8, sizeof(WCHAR));
    assert(buf1 != NULL);
    buf1[0] = 'a'; buf1[1] = 'b';
    run_reparse_join(buf1, 2, rem, 3);
    assert(buf1[0] == 'a' && buf1[1] == 'b' && buf1[2] == '\\' && buf1[3] == 'f' && buf1[5] == 'o' && buf1[6] == 0);
    free(buf1);

    printf("  [PASS] 6. ntdll/unix/file.c resolve_reparse_point() collapsed_len==0\n");
}

/* =========================================================================
 * TEST 7: dlls/ntdll/unix/socket.c — sock_transmit() uninit file_fd & premature close
 * ========================================================================= */
enum server_fd_type { FD_TYPE_FILE = 1, FD_TYPE_SOCKET = 2 };
typedef void (*PIO_APC_ROUTINE)(void *, void *, ULONG);
typedef struct { NTSTATUS Status; ULONG_PTR Information; } IO_STATUS_BLOCK;
union unix_sockaddr { struct sockaddr addr; struct sockaddr_storage storage; };
struct afd_transmit_params {
    UINT file;
    UINT buffer_size;
    UINT64 file_len;
    UINT flags;
    UINT64 head_ptr;
    UINT head_len;
    UINT64 tail_ptr;
    UINT tail_len;
    UINT64 offset;
};
struct async_fileio { int dummy; };
struct async_transmit_ioctl {
    struct async_fileio io;
    HANDLE file;
    UINT buffer_size;
    void *buffer;
    UINT read_len, head_cursor, file_cursor, buffer_cursor, tail_cursor;
    UINT64 file_len;
    UINT flags;
    void *head;
    UINT head_len;
    void *tail;
    UINT tail_len;
    UINT64 offset;
};
#define SERVER_SOCKET_IO_FORCE_ASYNC 1
#define FILE_SYNCHRONOUS_IO_ALERT    0x10
#define FILE_SYNCHRONOUS_IO_NONALERT 0x20

static HANDLE ULongToHandle(UINT v) { return (HANDLE)(uintptr_t)v; }
static void *u64_to_user_ptr(UINT64 v) { return (void *)(uintptr_t)v; }
static int g_stub_file_fd = -1;
static int g_stub_file_needs_close = FALSE;
static enum server_fd_type g_stub_file_type = FD_TYPE_FILE;
static NTSTATUS g_stub_server_status = STATUS_ALERTED;
static int g_try_transmit_saw_fd = -999;
static int g_try_transmit_fd_was_open = -1;

static NTSTATUS server_get_unix_fd(HANDLE h, ULONG access, int *fd, int *needs_close, enum server_fd_type *type, ULONG *opts)
{
    (void)h; (void)access; (void)opts;
    *fd = g_stub_file_fd;
    *needs_close = g_stub_file_needs_close;
    *type = g_stub_file_type;
    return STATUS_SUCCESS;
}
static void async_transmit_proc(void) {}
static struct async_fileio *alloc_fileio(size_t sz, void (*proc)(void), HANDLE h)
{
    (void)proc; (void)h;
    return calloc(1, sz);
}
static void release_fileio(struct async_fileio *io)
{
    struct async_transmit_ioctl *a = (struct async_transmit_ioctl *)io;
    free(a->buffer);
    free(a);
}
static ULONG server_async(HANDLE h, struct async_fileio *io, HANDLE e, PIO_APC_ROUTINE a, void *u, void *iosb)
{
    (void)h; (void)io; (void)e; (void)a; (void)u; (void)iosb;
    return 0;
}
static void *iosb_client_ptr(IO_STATUS_BLOCK *io) { return io; }
static HANDLE wine_server_ptr_handle(ULONG h) { return (HANDLE)(uintptr_t)h; }
static NTSTATUS wait_async(HANDLE h, BOOL alert) { (void)h; (void)alert; return STATUS_SUCCESS; }
static void set_async_direct_result(HANDLE *wh, ULONG opts, IO_STATUS_BLOCK *io, NTSTATUS st, ULONG_PTR info, BOOL b)
{
    (void)wh; (void)opts; (void)b;
    io->Status = st;
    io->Information = info;
}
static NTSTATUS try_transmit(int sock_fd, int file_fd, struct async_transmit_ioctl *async)
{
    (void)sock_fd; (void)async;
    g_try_transmit_saw_fd = file_fd;
    g_try_transmit_fd_was_open = (file_fd >= 0 && fcntl(file_fd, F_GETFD) != -1) ? 1 : 0;
    return STATUS_SUCCESS;
}

struct mock_send_socket_req { ULONG flags; ULONG async; };
struct mock_send_socket_reply { ULONG wait; ULONG options; };
#define SERVER_START_REQ(name) do { \
    struct mock_send_socket_req _req_val = {0}, *req = &_req_val; \
    struct mock_send_socket_reply _reply_val = {0, FILE_SYNCHRONOUS_IO_NONALERT}, *reply = &_reply_val; \
    (void)req; (void)reply;
#define SERVER_END_REQ } while (0)
static NTSTATUS wine_server_call(void *req) { (void)req; return g_stub_server_status; }

#include "socket-transmit.inc"
#undef SERVER_START_REQ
#undef SERVER_END_REQ

static void test_sock_transmit(void)
{
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    IO_STATUS_BLOCK io = {0};

    /* Case A: params->file == 0 -> file_fd MUST be -1 (not uninitialized stack garbage!) */
    struct afd_transmit_params p0 = { .file = 0, .buffer_size = 256 };
    g_stub_server_status = STATUS_ALERTED;
    g_try_transmit_saw_fd = -999;
    NTSTATUS st = sock_transmit(NULL, NULL, NULL, NULL, &io, sv[0], &p0);
    assert(st == STATUS_SUCCESS);
    assert(g_try_transmit_saw_fd == -1);

    /* Case B: params->file != 0 with file_needs_close == TRUE:
     * file_fd MUST still be open inside try_transmit(), and MUST be closed after sock_transmit() returns! */
    int pfd[2];
    assert(pipe(pfd) == 0);
    g_stub_file_fd = pfd[0];
    g_stub_file_needs_close = TRUE;
    g_stub_file_type = FD_TYPE_FILE;
    g_try_transmit_saw_fd = -999;
    g_try_transmit_fd_was_open = -1;
    struct afd_transmit_params p1 = { .file = 42, .buffer_size = 256 };
    st = sock_transmit(NULL, NULL, NULL, NULL, &io, sv[0], &p1);
    assert(st == STATUS_SUCCESS);
    assert(g_try_transmit_saw_fd == pfd[0]);
    assert(g_try_transmit_fd_was_open == 1); /* Before fix, close(file_fd) ran BEFORE try_transmit()! */
    assert(fcntl(pfd[0], F_GETFD) == -1 && errno == EBADF);
    close(pfd[1]);

    /* Case C: unsupported file_type -> returns STATUS_NOT_IMPLEMENTED AND closes file_fd */
    assert(pipe(pfd) == 0);
    g_stub_file_fd = pfd[0];
    g_stub_file_needs_close = TRUE;
    g_stub_file_type = FD_TYPE_SOCKET;
    st = sock_transmit(NULL, NULL, NULL, NULL, &io, sv[0], &p1);
    assert(st == STATUS_NOT_IMPLEMENTED);
    assert(fcntl(pfd[0], F_GETFD) == -1 && errno == EBADF);
    close(pfd[1]);

    close(sv[0]);
    close(sv[1]);
    printf("  [PASS] 7. ntdll/unix/socket.c sock_transmit() file_fd lifecycle\n");
}

/* =========================================================================
 * TEST 8: server/sock.c — IOCTL_AFD_WINE_MESSAGE_SELECT sizeof(*params)
 * ========================================================================= */
#define IOCTL_AFD_WINE_MESSAGE_SELECT 0x1234
struct afd_message_select_params {
    UINT handle;
    UINT window;
    UINT message;
    UINT mask;
};
struct mock_sock {
    void *event;
    UINT pending_events, reported_events, mask, window, message, wparam;
    int nonblocking;
};
static const void *g_req_data = NULL;
static size_t g_req_data_size = 0;
static NTSTATUS g_server_err = STATUS_SUCCESS;
static int g_reselect_called = 0;
static const void *get_req_data(void) { return g_req_data; }
static size_t get_req_data_size(void) { return g_req_data_size; }
static void set_error(NTSTATUS err) { g_server_err = err; }
static void release_object(void *o) { (void)o; }
static void sock_reselect(struct mock_sock *s) { (void)s; g_reselect_called++; }

static void dispatch_msg_select(struct mock_sock *sock, UINT code)
{
    switch (code) {
#include "server-sock-msg-select.inc"
    default: break;
    }
}

static void test_server_sock_msg_select(void)
{
    assert(sizeof(struct afd_message_select_params) == 16);
    assert(sizeof(struct afd_message_select_params *) == 8);

    /* Short buffers of size 0, 8 (== sizeof(params)!), and 15 MUST return STATUS_BUFFER_TOO_SMALL
     * without reading past the exact heap allocation under ASan! */
    const size_t short_sizes[] = { 0, sizeof(void *), sizeof(struct afd_message_select_params) - 1 };
    for (size_t i = 0; i < sizeof(short_sizes) / sizeof(short_sizes[0]); ++i) {
        void *buf = short_sizes[i] ? calloc(1, short_sizes[i]) : NULL;
        struct mock_sock s = {0};
        g_req_data = buf;
        g_req_data_size = short_sizes[i];
        g_server_err = STATUS_SUCCESS;
        g_reselect_called = 0;
        dispatch_msg_select(&s, IOCTL_AFD_WINE_MESSAGE_SELECT);
        assert(g_server_err == STATUS_BUFFER_TOO_SMALL);
        assert(g_reselect_called == 0);
        free(buf);
    }

    /* Full 16-byte struct succeeds */
    struct afd_message_select_params *full = calloc(1, sizeof(*full));
    full->handle = 0x11; full->window = 0x22; full->message = 0x33; full->mask = 0x44;
    struct mock_sock s = { .pending_events = 9, .reported_events = 9 };
    g_req_data = full;
    g_req_data_size = sizeof(*full);
    g_server_err = STATUS_SUCCESS;
    g_reselect_called = 0;
    dispatch_msg_select(&s, IOCTL_AFD_WINE_MESSAGE_SELECT);
    assert(g_server_err == STATUS_SUCCESS);
    assert(g_reselect_called == 1);
    assert(s.window == 0x22 && s.message == 0x33 && s.mask == 0x44 && s.wparam == 0x11 && s.pending_events == 0);
    free(full);
    printf("  [PASS] 8. server/sock.c IOCTL_AFD_WINE_MESSAGE_SELECT sizeof(*params)\n");
}

/* =========================================================================
 * TEST 9: dlls/win32u/vulkan.c — parse_instance_extensions(NULL)
 * ========================================================================= */
struct vulkan_instance_extensions { int count; char last[64]; };
static void add_instance_extension(const char *ext, size_t len, struct vulkan_instance_extensions *e)
{
    if (len >= sizeof(e->last)) len = sizeof(e->last) - 1;
    memcpy(e->last, ext, len);
    e->last[len] = 0;
    e->count++;
}

#include "vulkan-parse-ext.inc"

static void test_vulkan_parse_instance_extensions(void)
{
    struct vulkan_instance_extensions exts = {0};
    /* Before fix: NULL deref on *next! */
    parse_instance_extensions(&exts, NULL);
    assert(exts.count == 0);

    parse_instance_extensions(&exts, "VK_KHR_surface VK_EXT_debug_utils");
    assert(exts.count == 2);
    assert(strcmp(exts.last, "VK_EXT_debug_utils") == 0);
    printf("  [PASS] 9. win32u/vulkan.c parse_instance_extensions(NULL)\n");
}

/* =========================================================================
 * TEST 10: dlls/opengl32/unix_wgl.c — flush_context() swapped &draw/&read + NULL draw
 * ========================================================================= */
typedef uint32_t GLenum;
typedef uint32_t GLuint;
typedef int32_t GLint;
#define GL_FLUSH_PRESENT     0x1
#define GL_FLUSH_FORCE_SWAP  0x2
#define GL_BACK_LEFT         0x0402
#define GL_FRONT_LEFT        0x0400
#define GL_COLOR_BUFFER_BIT  0x4000
#define GL_DEPTH_BUFFER_BIT  0x0100
#define GL_STENCIL_BUFFER_BIT 0x0400
#define GL_READ_FRAMEBUFFER  0x8CA8
#define GL_NEAREST           0x2600

typedef struct { int left, top, right, bottom; } RECT;
struct opengl_client_surface { HWND hwnd; };
struct opengl_drawable {
    struct opengl_client_surface *client;
    GLenum buffer_map[1];
};
struct context {
    int base;
    GLuint draw_fbo, read_fbo;
    struct { GLenum read_buffer; } pixel_mode;
};
struct opengl_funcs {
    BOOL (*p_wgl_context_flush)(int *base, void (*flush)(void), UINT flags);
    void (*p_glBindFramebuffer)(GLenum target, GLuint fbo);
    void (*p_glReadBuffer)(GLenum mode);
    void (*p_glBlitFramebuffer)(GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLenum, GLenum);
};
typedef struct { const struct opengl_funcs *glTable; } TEB;

static struct context *g_gl_ctx = NULL;
static struct opengl_drawable *g_gl_draw = NULL;
static struct opengl_drawable *g_gl_read = NULL;
static UINT g_gl_flush_flags = 0;
static int g_gl_blit_called = 0;

static struct context *get_current_context(TEB *teb, struct opengl_drawable **draw, struct opengl_drawable **read)
{
    (void)teb;
    if (draw) *draw = g_gl_draw;
    if (read) *read = g_gl_read;
    return g_gl_ctx;
}
static BOOL context_draws_front(const struct context *c) { (void)c; return TRUE; }
static void pop_default_fbo(TEB *t) { (void)t; }
static void pop_default_fbo_buffers(TEB *t) { (void)t; }
static UINT NtUserGetDpiForWindow(HWND h) { (void)h; return 96; }
static void NtUserGetClientRect(HWND h, RECT *r, UINT dpi) { (void)h; (void)dpi; r->left = r->top = 0; r->right = 640; r->bottom = 480; }
static GLenum drawable_buffer_from_buffer(struct opengl_drawable *d, GLenum b) { return d ? b : 0; }

static BOOL mock_wgl_context_flush(int *base, void (*flush)(void), UINT flags)
{
    (void)base; (void)flush;
    g_gl_flush_flags = flags;
    return TRUE;
}
static void mock_glBindFramebuffer(GLenum t, GLuint f) { (void)t; (void)f; }
static void mock_glReadBuffer(GLenum m) { (void)m; }
static void mock_glBlitFramebuffer(GLint a, GLint b, GLint c, GLint d, GLint e, GLint f, GLint g, GLint h, GLenum i, GLenum j)
{
    (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; (void)g; (void)h; (void)i; (void)j;
    g_gl_blit_called++;
}
static void dummy_flush_fn(void) {}

#include "opengl-flush-context.inc"

static void test_opengl_flush_context(void)
{
    struct opengl_funcs funcs = {
        .p_wgl_context_flush = mock_wgl_context_flush,
        .p_glBindFramebuffer = mock_glBindFramebuffer,
        .p_glReadBuffer = mock_glReadBuffer,
        .p_glBlitFramebuffer = mock_glBlitFramebuffer,
    };
    TEB teb = { .glTable = &funcs };
    struct context ctx = { .draw_fbo = 0, .read_fbo = 0, .pixel_mode = { GL_FRONT_LEFT } };
    struct opengl_client_surface surf = { .hwnd = (HWND)0x1234 };
    struct opengl_drawable draw_d = { .client = &surf, .buffer_map = { GL_BACK_LEFT } };
    struct opengl_drawable read_d = { .client = NULL, .buffer_map = { GL_FRONT_LEFT } };

    /* Case A: distinct draw & read -> before fix, swapped &read/&draw saw draw==read_d (client==NULL)! */
    g_gl_ctx = &ctx; g_gl_draw = &draw_d; g_gl_read = &read_d;
    g_gl_flush_flags = 0; g_gl_blit_called = 0;
    flush_context(&teb, dummy_flush_fn);
    assert((g_gl_flush_flags & (GL_FLUSH_PRESENT | GL_FLUSH_FORCE_SWAP)) == (GL_FLUSH_PRESENT | GL_FLUSH_FORCE_SWAP));
    assert(g_gl_blit_called == 1);

    /* Case B: draw == NULL, read != NULL -> must NOT dereference NULL draw! */
    g_gl_draw = NULL; g_gl_read = &draw_d;
    g_gl_flush_flags = 0; g_gl_blit_called = 0;
    flush_context(&teb, dummy_flush_fn);
    assert(g_gl_flush_flags == 0);
    assert(g_gl_blit_called == 0);
    printf("  [PASS] 10. opengl32/unix_wgl.c flush_context() &draw/&read order & NULL guard\n");
}

/* =========================================================================
 * TEST 11: dlls/win32u/path.c — PATH_WidenPath malformed stroke & OOM leak
 * ========================================================================= */
#define PT_CLOSEFIGURE 0x01
#define PT_LINETO      0x02
#define PT_BEZIERTO    0x04
#define PT_MOVETO      0x06

typedef struct { int x, y; } POINT;
struct gdi_path {
    int count;
    POINT *points;
    BYTE *flags;
};
static int g_path_fail_realloc_at = -1;
static int g_path_realloc_calls = 0;
static struct gdi_path *alloc_gdi_path(int n)
{
    struct gdi_path *p = calloc(1, sizeof(*p));
    p->count = n;
    return p;
}
static void free_gdi_path(struct gdi_path *p)
{
    if (!p) return;
    free(p->points);
    free(p->flags);
    free(p);
}
static void PATH_AddEntry(struct gdi_path *p, const POINT *pt, BYTE flag) { (void)p; (void)pt; (void)flag; }
static void *path_realloc(void *ptr, size_t sz)
{
    g_path_realloc_calls++;
    if (g_path_fail_realloc_at == g_path_realloc_calls) return NULL;
    return realloc(ptr, sz);
}

#define realloc path_realloc
static struct gdi_path *run_path_widen_loop(struct gdi_path *flat_path)
{
    struct gdi_path **pStrokes = NULL, **new_strokes;
    int i, j, numStrokes = 0;
#include "path-widen-loop.inc"
    for (i = 0; i < numStrokes; i++) free_gdi_path(pStrokes[i]);
    free(pStrokes);
    free_gdi_path(flat_path);
    return (struct gdi_path *)1;
}
#undef realloc

static void test_path_widen_leaks(void)
{
    /* Case A: valid first stroke ending with PT_CLOSEFIGURE, followed by malformed PT_LINETO
     * Before fix: pStrokes[0] and pStrokes leaked! */
    struct gdi_path *p1 = alloc_gdi_path(3);
    p1->points = calloc(3, sizeof(POINT));
    p1->flags = calloc(3, sizeof(BYTE));
    p1->flags[0] = PT_MOVETO;
    p1->flags[1] = PT_LINETO | PT_CLOSEFIGURE;
    p1->flags[2] = PT_LINETO; /* malformed: expected PT_MOVETO after PT_CLOSEFIGURE */
    g_path_fail_realloc_at = -1; g_path_realloc_calls = 0;
    assert(run_path_widen_loop(p1) == NULL);

    /* Case B: 2nd stroke realloc fails -> before fix, pStrokes[0] leaked! */
    struct gdi_path *p2 = alloc_gdi_path(3);
    p2->points = calloc(3, sizeof(POINT));
    p2->flags = calloc(3, sizeof(BYTE));
    p2->flags[0] = PT_MOVETO;
    p2->flags[1] = PT_LINETO | PT_CLOSEFIGURE;
    p2->flags[2] = PT_MOVETO;
    g_path_fail_realloc_at = 2; g_path_realloc_calls = 0;
    assert(run_path_widen_loop(p2) == NULL);

    printf("  [PASS] 11. win32u/path.c PATH_WidenPath malformed/OOM cleanup (LSan clean)\n");
}

/* =========================================================================
 * TEST 12: dlls/nsiproxy.sys/tcp.c — server error leak & return
 * ========================================================================= */
union tcp_connection { struct { UINT family; } common; };
struct mock_tcp_req { UINT state_filter; };
struct mock_tcp_reply { UINT count; };
static NTSTATUS g_tcp_server_ret = STATUS_SUCCESS;
static void wine_server_set_reply(void *req, void *buf, size_t sz) { (void)req; (void)buf; (void)sz; }
static NTSTATUS tcp_server_call(void *req) { (void)req; return g_tcp_server_ret; }

#define SERVER_START_REQ(name) do { \
    struct mock_tcp_req _req_val = {0}, *req = &_req_val; \
    struct mock_tcp_reply _reply_val = { 7 }, *reply = &_reply_val; \
    (void)req; (void)reply;
#define SERVER_END_REQ } while (0)
#define wine_server_call tcp_server_call

static NTSTATUS run_nsiproxy_tcp_req(UINT filter, BOOL want_data, UINT *count)
{
    union tcp_connection *connections = want_data ? calloc(*count, sizeof(*connections)) : NULL;
    NTSTATUS ret;
#include "nsiproxy-tcp-req.inc"
    free(connections);
    return STATUS_SUCCESS;
}
#undef wine_server_call
#undef SERVER_START_REQ
#undef SERVER_END_REQ

static void test_nsiproxy_tcp_error_cleanup(void)
{
    UINT cnt = 4;
    /* Before fix: non-overflow error fell out of SERVER_START_REQ without freeing connections or returning ret! */
    g_tcp_server_ret = STATUS_ACCESS_DENIED;
    assert(run_nsiproxy_tcp_req(0, TRUE, &cnt) == STATUS_ACCESS_DENIED);

    g_tcp_server_ret = STATUS_BUFFER_TOO_SMALL;
    assert(run_nsiproxy_tcp_req(0, TRUE, &cnt) == STATUS_BUFFER_OVERFLOW);

    g_tcp_server_ret = STATUS_BUFFER_TOO_SMALL;
    assert(run_nsiproxy_tcp_req(0, FALSE, &cnt) == STATUS_SUCCESS);
    assert(cnt == 7);

    printf("  [PASS] 12. nsiproxy.sys/tcp.c server error cleanup & return (LSan clean)\n");
}

int main(void)
{
    printf("=== Proton clang-tidy Bug Reproduction Suite (ASan + UBSan + LSan) ===\n");
    test_bus_sdl_condition_bounds();
    test_system_cf_to_string();
    test_clipboard_get_format_entries();
    test_macdrv_load_strings();
    test_loadorder_eac();
    test_file_reparse_underflow();
    test_sock_transmit();
    test_server_sock_msg_select();
    test_vulkan_parse_instance_extensions();
    test_opengl_flush_context();
    test_path_widen_leaks();
    test_nsiproxy_tcp_error_cleanup();
    printf("ALL 12 PROTON TIDY-BUG REPRODUCTION TESTS PASSED!\n");
    return 0;
}
