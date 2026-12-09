/* Host-only Win32 substitutes. The production quit functions are included
 * verbatim; no Cocoa application, Wine process or window is created. */
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef int BOOL;
typedef unsigned int UINT, DWORD, ULONG;
typedef uintptr_t WPARAM, ULONG_PTR;
typedef intptr_t LPARAM, LRESULT;
typedef int32_t NTSTATUS;
typedef void *HANDLE;
struct test_window;
typedef struct test_window *HWND;
typedef void (*SENDASYNCPROC)(HWND, UINT, ULONG_PTR, LRESULT);

#define CALLBACK
#define WINAPI
#define TRUE 1
#define FALSE 0
#define STATUS_SUCCESS 0
#define WM_QUERYENDSESSION 0x0011
#define WM_ENDSESSION 0x0016
#define ERROR_ACCESS_DENIED 5
#define ERROR_INVALID_WINDOW_HANDLE 1400
#define TRACE(...) ((void)0)
#define WARN(...) ((void)0)
#define MACDRV_CALL(name, args) mock_##name(args)

struct app_quit_request_params { DWORD flags; };
struct quit_result_params { int result; };
struct test_window
{
    DWORD pid;
    BOOL exists, accept, deferred, vanish_on_query;
    DWORD query_error, end_error;
    unsigned queries, ends;
    WPARAM end_result;
};
struct pending_callback
{
    SENDASYNCPROC callback;
    HWND hwnd;
    UINT message;
    ULONG_PTR data;
    LRESULT result;
};

static struct test_window windows[40];
static UINT window_count, pending_count;
static struct pending_callback pending[80];
static unsigned allocations, alloc_calls, fail_alloc, replies, terminations, queries, ends;
static DWORD last_error;
static BOOL reply_value, fail_enumeration;

static HANDLE GetProcessHeap(void) { return (HANDLE)(uintptr_t)1; }
static HANDLE GetCurrentProcess(void) { return (HANDLE)(uintptr_t)2; }
static DWORD GetCurrentProcessId(void) { return 7; }
static DWORD RtlGetLastWin32Error(void) { return last_error; }
static BOOL IsWindow(HWND hwnd) { return hwnd->exists; }

static void *HeapAlloc(HANDLE heap, DWORD flags, size_t size)
{
    if (++alloc_calls == fail_alloc) return NULL;
    void *result = malloc(size);
    assert(result);
    ++allocations;
    return result;
}

static void *HeapReAlloc(HANDLE heap, DWORD flags, void *memory, size_t size)
{
    void *result = realloc(memory, size);
    assert(result);
    return result;
}

static BOOL HeapFree(HANDLE heap, DWORD flags, void *memory)
{
    if (memory)
    {
        assert(allocations);
        --allocations;
        free(memory);
    }
    return TRUE;
}

static DWORD NtUserGetWindowThread(HWND hwnd, DWORD *pid)
{
    *pid = hwnd->pid;
    return 1;
}

static BOOL EnumWindows(BOOL (*callback)(HWND, LPARAM), LPARAM parameter)
{
    if (fail_enumeration) return FALSE;
    for (UINT i = 0; i < window_count; ++i)
        if (!callback(&windows[i], parameter)) return FALSE;
    return TRUE; /* Empty EnumWindows succeeds, unlike EnumChildWindows. */
}

static void mock_quit_result(const struct quit_result_params *params)
{
    ++replies;
    reply_value = params->result;
}

static BOOL TerminateProcess(HANDLE process, UINT status)
{
    assert(process == GetCurrentProcess() && status == 0);
    ++terminations;
    return TRUE; /* Keep testing the caller's lifetime and cleanup. */
}

static BOOL SendMessageCallbackW(HWND hwnd, UINT message, WPARAM wp, LPARAM lp,
                                 SENDASYNCPROC callback, ULONG_PTR data)
{
    LRESULT result = 0;
    DWORD error;
    assert(lp == 0x1234);
    if (message == WM_QUERYENDSESSION)
    {
        assert(wp == 0);
        ++queries;
        ++hwnd->queries;
        error = hwnd->query_error;
        if (hwnd->vanish_on_query)
        {
            hwnd->exists = FALSE;
            error = ERROR_INVALID_WINDOW_HANDLE;
        }
        result = hwnd->accept;
    }
    else
    {
        assert(message == WM_ENDSESSION);
        ++ends;
        ++hwnd->ends;
        hwnd->end_result = wp;
        error = hwnd->exists ? hwnd->end_error : ERROR_INVALID_WINDOW_HANDLE;
    }
    if (error)
    {
        last_error = error;
        return FALSE; /* A failed send never also invokes its callback. */
    }
    if (hwnd->deferred)
    {
        assert(pending_count < sizeof(pending) / sizeof(pending[0]));
        pending[pending_count++] = (struct pending_callback){callback, hwnd, message, data, result};
    }
    else callback(hwnd, message, data, result); /* user32 executes same-thread callbacks inline. */
    return TRUE;
}

#include "quit-state.inc"

static void reset(UINT count)
{
    assert(!allocations && !pending_count);
    memset(windows, 0, sizeof(windows));
    window_count = count;
    alloc_calls = fail_alloc = replies = terminations = queries = ends = 0;
    last_error = 0;
    reply_value = fail_enumeration = FALSE;
    for (UINT i = 0; i < count; ++i)
        windows[i] = (struct test_window){.pid = 7, .exists = TRUE, .accept = TRUE};
}

static void start(void)
{
    struct app_quit_request_params params = {.flags = 0x1234};
    assert(macdrv_app_quit_request(&params, sizeof(params)) == STATUS_SUCCESS);
}

static void deliver(void)
{
    assert(pending_count);
    /* Reverse completion order exercises mixed synchronous/asynchronous sends. */
    struct pending_callback call = pending[--pending_count];
    call.callback(call.hwnd, call.message, call.data, call.result);
}

static void finished(BOOL accepted)
{
    assert(pending_count == 0);
    assert(replies == 1 && reply_value == accepted);
    assert(terminations == (unsigned)accepted);
    assert(allocations == 0);
    for (UINT i = 0; i < window_count; ++i)
    {
        if (windows[i].pid != GetCurrentProcessId()) continue;
        assert(windows[i].queries == 1 && windows[i].ends == 1);
        assert(windows[i].end_result == (WPARAM)accepted);
    }
}

static void zero_windows(void)
{
    reset(0);
    start();
    assert(queries == 0 && ends == 0);
    finished(TRUE);
}

static void other_process_windows(void)
{
    reset(1);
    windows[0].pid = 8;
    start();
    assert(queries == 0 && ends == 0);
    finished(TRUE);
}

static void sync_accept(void) { reset(1); start(); finished(TRUE); }
static void sync_veto(void) { reset(1); windows[0].accept = FALSE; start(); finished(FALSE); }

static void mixed(BOOL accepted)
{
    reset(3);
    windows[1].deferred = windows[2].deferred = TRUE;
    windows[1].accept = accepted;
    start();
    assert(queries == 3 && ends == 0 && pending_count == 2 && allocations == 2);
    deliver();
    assert(ends == 0 && allocations == 2 && replies == 0);
    deliver();
    assert(ends == 3 && pending_count == 2 && allocations == 2);
    assert(replies == (accepted ? 0u : 1u));
    if (!accepted) assert(reply_value == FALSE);
    deliver();
    assert(allocations == 2 && terminations == 0);
    deliver();
    finished(accepted);
}

static void async_accept(void) { mixed(TRUE); }
static void async_veto(void) { mixed(FALSE); }

static void query_send_failure(void)
{
    reset(1);
    windows[0].query_error = ERROR_ACCESS_DENIED;
    start();
    finished(FALSE);
}

static void end_send_failure(void)
{
    reset(1);
    windows[0].accept = FALSE;
    windows[0].end_error = ERROR_ACCESS_DENIED;
    start();
    finished(FALSE);
}

static void vanished_window(void)
{
    reset(1);
    windows[0].vanish_on_query = TRUE;
    start();
    finished(TRUE);
}

static void allocation_failure(void)
{
    for (unsigned attempt = 1; attempt <= 2; ++attempt)
    {
        reset(0);
        fail_alloc = attempt;
        start();
        finished(FALSE);
    }
}

static void enumeration_failure(void)
{
    reset(0);
    fail_enumeration = TRUE;
    start();
    finished(FALSE);
}

static void grown_window_list(void) { reset(40); start(); finished(TRUE); }

int main(int argc, char **argv)
{
    const struct { const char *name; void (*run)(void); } cases[] = {
        {"zero", zero_windows}, {"foreign-only", other_process_windows},
        {"sync-accept", sync_accept}, {"sync-veto", sync_veto},
        {"async-accept", async_accept}, {"async-veto", async_veto},
        {"query-send-failure", query_send_failure}, {"end-send-failure", end_send_failure},
        {"vanished-window", vanished_window}, {"allocation-failure", allocation_failure},
        {"enumeration-failure", enumeration_failure}, {"grown-window-list", grown_window_list},
    };
    unsigned ran = 0;
    alarm(15);
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i)
    {
        if (argc > 1 && strcmp(argv[1], cases[i].name)) continue;
        cases[i].run();
        printf("PASS: macdriver quit %s\n", cases[i].name);
        ++ran;
    }
    assert(ran);
    return 0;
}
