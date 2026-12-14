/*
 * Host ASan/UBSan/TSan regression test for winemac.drv cursor deduplication.
 *
 * Reproduces the WM_MOUSEMOVE -> WM_SETCURSOR storm where macdrv_SetCursor
 * repeatedly dispatched OnMainThreadAsync + NSSelectorFromString even when
 * the cursor handle had not changed, and verifies handle destruction/reuse
 * invalidates the deduplication state safely under concurrency.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

typedef int BOOL;
typedef int INT;
typedef uint32_t DWORD;
typedef uint16_t WORD;
typedef void *HWND;
typedef void *HCURSOR;
typedef void *HICON;
typedef void *HBITMAP;
typedef void *HDC;
typedef struct {
    DWORD cbSize;
    BOOL fIcon;
    DWORD xHotspot;
    DWORD yHotspot;
    HBITMAP hbmMask;
    HBITMAP hbmColor;
    WORD wResID;
} ICONINFOEXW;
typedef struct {
    INT bmWidth;
    INT bmHeight;
} BITMAP;

#define TRUE 1
#define FALSE 0
#define max(a, b) ((a) > (b) ? (a) : (b))
#define TRACE(...) do { if (0) printf(__VA_ARGS__); } while (0)
#define WARN(...) do { if (0) printf(__VA_ARGS__); } while (0)
static const char *debugstr_cf(CFTypeRef ref) { (void)ref; return ""; }

static pthread_mutex_t cursor_cache_mutex = PTHREAD_MUTEX_INITIALIZER;
static CFMutableDictionaryRef cursor_cache;
static CFTypeRef last_dispatched_cursor;
static BOOL last_dispatched_valid;

static atomic_int g_dispatch_count;
static atomic_int g_get_icon_count;
static pthread_mutex_t g_last_mutex = PTHREAD_MUTEX_INITIALIZER;
static CFStringRef g_last_name;
static CFArrayRef g_last_frames;

static BOOL get_icon_info(HICON handle, ICONINFOEXW *ret)
{
    atomic_fetch_add(&g_get_icon_count, 1);
    ret->fIcon = FALSE;
    ret->xHotspot = 1;
    ret->yHotspot = 1;
    ret->hbmMask = (HBITMAP)(uintptr_t)0x10;
    ret->hbmColor = ((uintptr_t)handle & 1) ? (HBITMAP)(uintptr_t)0x20 : NULL;
    ret->wResID = (WORD)(uintptr_t)handle;
    return TRUE;
}

static CFStringRef copy_system_cursor_name(ICONINFOEXW *info)
{
    if (info->wResID == 100) return CFRetain(CFSTR("arrowCursor"));
    if (info->wResID == 200) return CFRetain(CFSTR("pointingHandCursor"));
    return NULL;
}

static void NtGdiDeleteObjectApp(void *obj) { (void)obj; }
static int NtGdiExtGetObjectW(HBITMAP bm, int size, BITMAP *out)
{
    (void)bm;
    (void)size;
    out->bmWidth = 32;
    out->bmHeight = 32;
    return sizeof(*out);
}
static HDC NtGdiCreateCompatibleDC(int unused) { (void)unused; return (HDC)(uintptr_t)0x30; }

static CFArrayRef create_color_cursor(HDC hdc, ICONINFOEXW *info, HCURSOR cursor, int w, int h)
{
    (void)hdc; (void)info; (void)w; (void)h;
    const void *vals[1] = { CFNumberCreate(NULL, kCFNumberLongType, &cursor) };
    CFArrayRef arr = CFArrayCreate(NULL, vals, 1, &kCFTypeArrayCallBacks);
    CFRelease(vals[0]);
    return arr;
}

static CFArrayRef create_monochrome_cursor(HDC hdc, ICONINFOEXW *info, int w, int h)
{
    (void)hdc; (void)info; (void)w; (void)h;
    int zero = 0;
    const void *vals[1] = { CFNumberCreate(NULL, kCFNumberIntType, &zero) };
    CFArrayRef arr = CFArrayCreate(NULL, vals, 1, &kCFTypeArrayCallBacks);
    CFRelease(vals[0]);
    return arr;
}

static void macdrv_set_cursor(CFStringRef name, CFArrayRef frames)
{
    atomic_fetch_add(&g_dispatch_count, 1);
    pthread_mutex_lock(&g_last_mutex);
    if (g_last_name) CFRelease(g_last_name);
    if (g_last_frames) CFRelease(g_last_frames);
    g_last_name = name ? CFRetain(name) : NULL;
    g_last_frames = frames ? CFRetain(frames) : NULL;
    pthread_mutex_unlock(&g_last_mutex);
}

#include "cursor-destroy.inc"
#include "cursor-set.inc"

static void *worker_thread(void *arg)
{
    uintptr_t id = (uintptr_t)arg;
    HCURSOR h1 = (HCURSOR)(uintptr_t)100;
    HCURSOR h2 = (HCURSOR)(uintptr_t)101;
    for (int i = 0; i < 400; i++)
    {
        macdrv_SetCursor(NULL, (i + id) % 3 == 0 ? NULL : ((i + id) & 1 ? h1 : h2));
        if (i % 40 == 0)
            macdrv_DestroyCursorIcon(h2);
    }
    return NULL;
}

int main(void)
{
    HCURSOR hArrow = (HCURSOR)(uintptr_t)100;
    HCURSOR hHand = (HCURSOR)(uintptr_t)200;
    HCURSOR hCustom = (HCURSOR)(uintptr_t)301;

    /* 1. Repeated WM_MOUSEMOVE -> WM_SETCURSOR with identical cursor dispatches once. */
    for (int i = 0; i < 1000; i++)
        macdrv_SetCursor(NULL, hArrow);
    assert(atomic_load(&g_dispatch_count) == 1);
    assert(atomic_load(&g_get_icon_count) == 1);

    /* 2. Repeated NULL (hidden cursor) dispatches once. */
    for (int i = 0; i < 100; i++)
        macdrv_SetCursor(NULL, NULL);
    assert(atomic_load(&g_dispatch_count) == 2);

    /* 3. Switching between distinct cursors dispatches each real transition. */
    macdrv_SetCursor(NULL, hCustom);
    macdrv_SetCursor(NULL, hCustom);
    macdrv_SetCursor(NULL, hHand);
    macdrv_SetCursor(NULL, hHand);
    macdrv_SetCursor(NULL, hCustom);
    assert(atomic_load(&g_dispatch_count) == 5);
    assert(atomic_load(&g_get_icon_count) == 3);

    /* 4. Destroying the active cursor handle invalidates dedup so handle reuse dispatches. */
    macdrv_DestroyCursorIcon(hCustom);
    macdrv_SetCursor(NULL, hCustom);
    assert(atomic_load(&g_dispatch_count) == 6);
    assert(atomic_load(&g_get_icon_count) == 4);

    /* 5. Concurrent SetCursor + DestroyCursorIcon is race- and leak-free. */
    pthread_t threads[4];
    for (uintptr_t i = 0; i < 4; i++)
        assert(pthread_create(&threads[i], NULL, worker_thread, (void *)i) == 0);
    for (int i = 0; i < 4; i++)
        assert(pthread_join(threads[i], NULL) == 0);

    pthread_mutex_lock(&cursor_cache_mutex);
    if (cursor_cache) { CFRelease(cursor_cache); cursor_cache = NULL; }
    last_dispatched_cursor = NULL;
    last_dispatched_valid = FALSE;
    pthread_mutex_unlock(&cursor_cache_mutex);
    pthread_mutex_lock(&g_last_mutex);
    if (g_last_name) { CFRelease(g_last_name); g_last_name = NULL; }
    if (g_last_frames) { CFRelease(g_last_frames); g_last_frames = NULL; }
    pthread_mutex_unlock(&g_last_mutex);

    puts("PASS: macdrv_SetCursor deduplicates repeated moves, invalidates on destroy, and is thread-safe");
    return 0;
}
