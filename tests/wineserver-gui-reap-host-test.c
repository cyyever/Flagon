/*
 * tests/wineserver-gui-reap-host-test.c
 *
 * Host ASan+UBSan+LSan regression suite directly compiling and verifying the
 * extracted GUI-session background-helper auto-reap state machine from:
 *   - vendor/proton-wine/server/process.c
 *   - vendor/proton-wine/server/window.c
 */

#include <assert.h>
#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* =========================================================================
 * Minimal Wine server doubles matching server/object.h, process.h, window.c
 * ========================================================================= */

typedef int64_t timeout_t;
typedef uint32_t process_id_t;
typedef void (*timeout_callback)( void *private );

#define TICKS_PER_SEC     10000000LL
#define TIMEOUT_INFINITE  ((timeout_t)0x7fffffffffffffffLL)

#define WS_VISIBLE        0x10000000u
#define WS_EX_TOOLWINDOW  0x00000080u

struct list
{
    struct list *next;
    struct list *prev;
};

static inline void list_init( struct list *list )
{
    list->next = list->prev = list;
}

static inline void list_add_tail( struct list *list, struct list *elem )
{
    elem->next = list;
    elem->prev = list->prev;
    list->prev->next = elem;
    list->prev = elem;
}

static inline void list_remove( struct list *elem )
{
    elem->next->prev = elem->prev;
    elem->prev->next = elem->next;
    elem->next = elem->prev = NULL;
}

static inline struct list *list_head( const struct list *list )
{
    return (list->next == list) ? NULL : list->next;
}

#define LIST_ENTRY(elem, type, field) \
    ((type *)((char *)(elem) - offsetof(type, field)))

#define LIST_FOR_EACH_ENTRY(elem, list, type, field) \
    for ((elem) = LIST_ENTRY((list)->next, type, field); \
         &(elem)->field != (list); \
         (elem) = LIST_ENTRY((elem)->field.next, type, field))

struct rectangle
{
    int left;
    int top;
    int right;
    int bottom;
};

struct timeout_user
{
    timeout_t        when;
    timeout_callback callback;
    void            *private;
    int              freed;
};

struct event
{
    int signaled;
};

struct thread
{
    struct list     proc_entry;
    struct process *process;
};

struct process
{
    struct list  entry;
    struct list  thread_list;
    process_id_t id;
    int          running_threads;
    int          unix_pid;
    unsigned int is_system : 1;
    unsigned int is_terminating : 1;
    unsigned int is_gui_process : 1;
    int          terminated_count;
    int          released_count;
    int          sync_die_on_terminate;
};

struct desktop
{
    struct window *top_window;
    struct window *msg_window;
};

struct window
{
    struct window   *parent;
    struct thread   *thread;
    struct desktop  *desktop;
    struct rectangle visible_rect;
    unsigned int     style;
    unsigned int     ex_style;
    unsigned int     is_orphan : 1;
};

/* Global server state doubles */
static struct list process_list = { &process_list, &process_list };
static int running_processes, user_processes;
static int gui_processes, gui_session_active;
static struct event *shutdown_event;
static struct timeout_user *shutdown_timeout;
static struct timeout_user *gui_reap_timeout;
static int shutdown_stage;

static int debug_level = 0;
int reap_background_helpers = 0;
static timeout_t master_socket_timeout = 0;

/* Observable side-effect counters */
static int close_master_socket_calls;
static timeout_t last_close_master_socket_timeout;
static int active_timeouts;
static int released_desktop_threads;

static struct timeout_user *add_timeout_user( timeout_t when, timeout_callback func, void *private )
{
    struct timeout_user *t = calloc( 1, sizeof(*t) );
    assert( t != NULL );
    t->when = when;
    t->callback = func;
    t->private = private;
    active_timeouts++;
    return t;
}

static void remove_timeout_user( struct timeout_user *user )
{
    assert( user != NULL );
    assert( !user->freed );
    user->freed = 1;
    active_timeouts--;
    free( user );
}

static void fire_timeout( struct timeout_user **slot )
{
    struct timeout_user *t = *slot;
    assert( t != NULL );
    timeout_callback cb = t->callback;
    void *priv = t->private;
    active_timeouts--;
    free( t );
    /* Note: real wine server callbacks clear their own pointer slot */
    cb( priv );
}

static void set_event( struct event *ev )
{
    ev->signaled = 1;
}

static void close_master_socket( timeout_t timeout )
{
    close_master_socket_calls++;
    last_close_master_socket_timeout = timeout;
}

static void release_object( void *obj )
{
    struct process *p = obj;
    p->released_count++;
}

static void release_thread_desktop( struct thread *thread, int close )
{
    (void)thread;
    (void)close;
    released_desktop_threads++;
}

static void process_died( struct process *process );

static void terminate_process( struct process *process, struct thread *skip, int exit_code )
{
    (void)skip;
    (void)exit_code;
    process->is_terminating = 1;
    process->terminated_count++;
    process->running_threads = 0;
    if (process->entry.next)
        list_remove( &process->entry );
    if (process->sync_die_on_terminate)
        process_died( process );
}

static void kill_all_processes(void)
{
    struct list *ptr;
    while ((ptr = list_head( &process_list )))
    {
        struct process *process = LIST_ENTRY( ptr, struct process, entry );
        terminate_process( process, NULL, 1 );
    }
}

/* Include REAL production code extracted from server/process.c and server/window.c */
#include "process-reap.inc"
#include "window-gui-check.inc"

/* Wrapper executing the REAL extracted make_process_system transition block */
static void run_make_process_system( struct process *process )
{
    struct thread *thread;
#include "make-process-system.inc"
}

/* =========================================================================
 * Test harness helpers
 * ========================================================================= */

static struct event g_shutdown_event;

static void reset_state( int enable_reap, timeout_t socket_timeout )
{
    /* Ensure previous test leaked zero timeouts */
    assert( active_timeouts == 0 );
    assert( shutdown_timeout == NULL );
    assert( gui_reap_timeout == NULL );

    list_init( &process_list );
    running_processes = 0;
    user_processes = 0;
    gui_processes = 0;
    gui_session_active = 0;
    g_shutdown_event.signaled = 0;
    shutdown_event = &g_shutdown_event;
    shutdown_stage = 0;
    reap_background_helpers = enable_reap;
    master_socket_timeout = socket_timeout;
    close_master_socket_calls = 0;
    last_close_master_socket_timeout = -1;
    released_desktop_threads = 0;
}

static void cleanup_timeouts(void)
{
    if (shutdown_timeout)
    {
        remove_timeout_user( shutdown_timeout );
        shutdown_timeout = NULL;
    }
    if (gui_reap_timeout)
    {
        remove_timeout_user( gui_reap_timeout );
        gui_reap_timeout = NULL;
    }
    assert( active_timeouts == 0 );
}

static void start_proc( struct process *p, struct thread *t, process_id_t id, int is_system )
{
    memset( p, 0, sizeof(*p) );
    memset( t, 0, sizeof(*t) );
    p->id = id;
    p->is_system = is_system ? 1 : 0;
    p->running_threads = 1;
    p->unix_pid = 1000 + (int)id;
    list_init( &p->thread_list );
    t->process = p;
    list_add_tail( &p->thread_list, &t->proc_entry );
    list_add_tail( &process_list, &p->entry );
    running_processes++;
    if (!is_system)
    {
        if (!user_processes++ && shutdown_timeout)
        {
            remove_timeout_user( shutdown_timeout );
            shutdown_timeout = NULL;
        }
    }
}

static void exit_proc( struct process *p )
{
    p->running_threads = 0;
    if (p->entry.next)
        list_remove( &p->entry );
    process_died( p );
}

/* =========================================================================
 * Test cases
 * ========================================================================= */

static void test_window_classification(void)
{
    struct desktop desk;
    struct window top_win, msg_win, other_win, w;
    struct process p;
    struct thread t;

    reset_state( 1, 0 );
    start_proc( &p, &t, 1, 0 );

    memset( &top_win, 0, sizeof(top_win) );
    memset( &msg_win, 0, sizeof(msg_win) );
    memset( &other_win, 0, sizeof(other_win) );
    desk.top_window = &top_win;
    desk.msg_window = &msg_win;

    /* Helper to build a candidate window */
    memset( &w, 0, sizeof(w) );
    w.parent = &top_win;
    w.thread = &t;
    w.desktop = &desk;
    w.style = WS_VISIBLE;
    w.ex_style = 0;
    w.visible_rect = (struct rectangle){ 0, 0, 64, 48 };

    /* 1. Hidden window -> ignored */
    w.style = 0;
    check_window_gui_process( &w );
    assert( !p.is_gui_process && gui_processes == 0 && !gui_session_active );
    w.style = WS_VISIBLE;

    /* 2. Tool window -> ignored */
    w.ex_style = WS_EX_TOOLWINDOW;
    check_window_gui_process( &w );
    assert( !p.is_gui_process );
    w.ex_style = 0;

    /* 3. Too narrow (63x48) or too short (64x47) or empty -> ignored */
    w.visible_rect = (struct rectangle){ 10, 10, 73, 58 };
    check_window_gui_process( &w );
    assert( !p.is_gui_process );
    w.visible_rect = (struct rectangle){ 10, 10, 74, 57 };
    check_window_gui_process( &w );
    assert( !p.is_gui_process );
    w.visible_rect = (struct rectangle){ 0, 0, 1, 1 };
    check_window_gui_process( &w );
    assert( !p.is_gui_process );

    /* 4. Message-only window -> ignored */
    w.visible_rect = (struct rectangle){ 0, 0, 800, 600 };
    w.parent = &msg_win;
    check_window_gui_process( &w );
    assert( !p.is_gui_process );

    /* 5. Desktop window itself (parent == NULL) -> ignored */
    w.parent = NULL;
    check_window_gui_process( &w );
    assert( !p.is_gui_process );

    /* 6. Child window -> ignored */
    w.parent = &other_win;
    check_window_gui_process( &w );
    assert( !p.is_gui_process );

    /* 7. Orphan window -> ignored */
    w.parent = &top_win;
    w.is_orphan = 1;
    check_window_gui_process( &w );
    assert( !p.is_gui_process );
    w.is_orphan = 0;

    /* 8. Detached thread -> ignored */
    w.thread = NULL;
    check_window_gui_process( &w );
    assert( !p.is_gui_process );
    w.thread = &t;

    /* 9. Extreme signed coordinates (UBSan signed overflow guard) */
    w.visible_rect = (struct rectangle){ INT_MIN, INT_MIN, INT_MAX, INT_MAX };
    check_window_gui_process( &w );
    assert( p.is_gui_process && gui_processes == 1 && gui_session_active == 1 );

    /* Calling again is idempotent */
    check_window_gui_process( &w );
    assert( gui_processes == 1 );

    exit_proc( &p );
    assert( gui_processes == 0 && user_processes == 0 && !gui_session_active );
    cleanup_timeouts();

    /* Exact minimum boundary 64x48 */
    reset_state( 1, 0 );
    start_proc( &p, &t, 2, 0 );
    w.thread = &t;
    w.visible_rect = (struct rectangle){ 100, 200, 164, 248 };
    check_window_gui_process( &w );
    assert( p.is_gui_process && gui_processes == 1 && gui_session_active == 1 );
    exit_proc( &p );
    cleanup_timeouts();
}

static void test_disabled_by_default(void)
{
    struct process gui, helper;
    struct thread t1, t2;

    reset_state( 0, 0 );
    start_proc( &gui, &t1, 1, 0 );
    start_proc( &helper, &t2, 2, 0 );

    mark_process_gui( &gui );
    assert( !gui.is_gui_process && gui_processes == 0 && !gui_session_active );

    exit_proc( &gui );
    assert( gui_reap_timeout == NULL );
    assert( user_processes == 1 );

    exit_proc( &helper );
    assert( shutdown_timeout != NULL );
    cleanup_timeouts();
}

static void test_silent_installer_untouched(void)
{
    struct process installer, child_helper;
    struct thread t1, t2;

    reset_state( 1, 0 );
    start_proc( &installer, &t1, 1, 0 );
    start_proc( &child_helper, &t2, 2, 0 );

    /* No GUI window ever shown -> gui_session_active remains 0 */
    exit_proc( &installer );
    assert( !gui_session_active );
    assert( gui_reap_timeout == NULL );
    assert( user_processes == 1 );

    exit_proc( &child_helper );
    assert( user_processes == 0 );
    assert( shutdown_timeout != NULL );
    cleanup_timeouts();
}

static void test_launcher_quit_reaps_orphaned_helpers(void)
{
    struct process launcher, helper1, helper2, services;
    struct thread t1, t2, t3, t4;

    reset_state( 1, 0 );
    start_proc( &services, &t4, 4, 1 );
    start_proc( &launcher, &t1, 1, 0 );
    start_proc( &helper1, &t2, 2, 0 );
    start_proc( &helper2, &t3, 3, 0 );

    mark_process_gui( &launcher );
    assert( gui_processes == 1 && gui_session_active == 1 );

    /* Launcher exits while helpers + services remain */
    exit_proc( &launcher );
    assert( gui_processes == 0 );
    assert( user_processes == 2 );
    assert( gui_reap_timeout != NULL );
    assert( gui_reap_timeout->when == 3 * -TICKS_PER_SEC );
    assert( shutdown_stage == 0 );

    /* Fire 3s grace timer */
    fire_timeout( &gui_reap_timeout );
    assert( gui_reap_timeout == NULL );
    assert( !gui_session_active );
    assert( helper1.terminated_count == 1 );
    assert( helper2.terminated_count == 1 );
    assert( services.terminated_count == 0 ); /* system daemon gets graceful shutdown_event first */
    assert( shutdown_stage == 1 );
    assert( g_shutdown_event.signaled == 1 );
    assert( shutdown_timeout != NULL );
    assert( close_master_socket_calls == 1 );
    assert( last_close_master_socket_timeout == 4 * -TICKS_PER_SEC );

    /* Killed helpers finish exiting via sigkill timer, then services exits cleanly */
    process_died( &helper1 );
    process_died( &helper2 );
    assert( user_processes == 0 );
    assert( running_processes == 1 );
    exit_proc( &services );
    assert( running_processes == 0 );
    assert( close_master_socket_calls == 2 );
    assert( last_close_master_socket_timeout == 0 );

    cleanup_timeouts();
}

static void test_launcher_self_restart_cancels_reap(void)
{
    struct process launcher1, launcher2, helper;
    struct thread t1, t2, t3;

    reset_state( 1, 0 );
    start_proc( &launcher1, &t1, 1, 0 );
    start_proc( &helper, &t2, 2, 0 );
    mark_process_gui( &launcher1 );

    /* Launcher1 spawns launcher2 (-ForcedRestart) and exits */
    start_proc( &launcher2, &t3, 3, 0 );
    exit_proc( &launcher1 );
    assert( gui_processes == 0 );
    assert( gui_reap_timeout != NULL );

    /* Launcher2 shows its window within 3s grace period */
    mark_process_gui( &launcher2 );
    assert( gui_processes == 1 );
    assert( gui_reap_timeout == NULL );
    assert( helper.terminated_count == 0 );
    assert( shutdown_stage == 0 );

    exit_proc( &launcher2 );
    assert( gui_reap_timeout != NULL );
    exit_proc( &helper );
    assert( gui_reap_timeout == NULL );
    assert( !gui_session_active );
    cleanup_timeouts();
}

static void test_game_keeps_session_alive_after_launcher_closes(void)
{
    struct process launcher, game, overlay_helper;
    struct thread t1, t2, t3;

    reset_state( 1, 0 );
    start_proc( &launcher, &t1, 1, 0 );
    start_proc( &game, &t2, 2, 0 );
    start_proc( &overlay_helper, &t3, 3, 0 );

    mark_process_gui( &launcher );
    mark_process_gui( &game );
    assert( gui_processes == 2 );

    /* Launcher closes while game is running */
    exit_proc( &launcher );
    assert( gui_processes == 1 );
    assert( gui_reap_timeout == NULL );

    /* Game eventually exits -> reap timer scheduled */
    exit_proc( &game );
    assert( gui_processes == 0 );
    assert( gui_reap_timeout != NULL );

    fire_timeout( &gui_reap_timeout );
    assert( overlay_helper.terminated_count == 1 );
    process_died( &overlay_helper );
    assert( running_processes == 0 );
    cleanup_timeouts();
}

static void test_cli_after_clean_gui_session_not_reaped(void)
{
    struct process gui, cli1, cli2;
    struct thread t1, t2, t3;

    /* Persistent for 10s (not infinite) so server stays alive between sessions */
    reset_state( 1, -10 * TICKS_PER_SEC );
    start_proc( &gui, &t1, 1, 0 );
    mark_process_gui( &gui );
    exit_proc( &gui );
    assert( user_processes == 0 );
    assert( !gui_session_active );
    assert( shutdown_timeout != NULL );

    /* New CLI-only command starts before 10s shutdown_timeout expires */
    start_proc( &cli1, &t2, 2, 0 );
    assert( shutdown_timeout == NULL );
    start_proc( &cli2, &t3, 3, 0 );

    /* cli1 exits while cli2 keeps running -> must NOT schedule gui_reap_timeout */
    exit_proc( &cli1 );
    assert( !gui_session_active );
    assert( gui_reap_timeout == NULL );

    exit_proc( &cli2 );
    cleanup_timeouts();
}

static void test_make_process_system_updates_gui_count(void)
{
    struct process p_gui, helper;
    struct thread t1, t2;

    reset_state( 1, 0 );
    start_proc( &p_gui, &t1, 1, 0 );
    start_proc( &helper, &t2, 2, 0 );
    mark_process_gui( &p_gui );
    assert( gui_processes == 1 );

    run_make_process_system( &p_gui );
    assert( released_desktop_threads == 1 );
    assert( p_gui.is_system == 1 );
    assert( p_gui.is_gui_process == 0 );
    assert( gui_processes == 0 );
    assert( user_processes == 1 );
    assert( gui_reap_timeout != NULL );

    exit_proc( &helper );
    assert( gui_reap_timeout == NULL );
    assert( !gui_session_active );
    assert( shutdown_timeout != NULL );

    exit_proc( &p_gui );
    cleanup_timeouts();
}

static void test_persistent_infinite_never_reaps(void)
{
    struct process gui, helper;
    struct thread t1, t2;

    reset_state( 1, TIMEOUT_INFINITE );
    start_proc( &gui, &t1, 1, 0 );
    start_proc( &helper, &t2, 2, 0 );
    mark_process_gui( &gui );

    exit_proc( &gui );
    assert( gui_processes == 0 );
    assert( gui_reap_timeout == NULL );

    exit_proc( &helper );
    assert( shutdown_timeout == NULL );
    cleanup_timeouts();
}

static void test_shutdown_master_socket_cancels_reap_timeout(void)
{
    struct process gui, helper;
    struct thread t1, t2;

    reset_state( 1, 0 );
    start_proc( &gui, &t1, 1, 0 );
    start_proc( &helper, &t2, 2, 0 );
    mark_process_gui( &gui );
    exit_proc( &gui );
    assert( gui_reap_timeout != NULL );

    /* wineserver -k cancels gui_reap_timeout without leaking */
    shutdown_master_socket();
    assert( gui_reap_timeout == NULL );
    assert( shutdown_timeout == NULL );
    assert( shutdown_stage == 2 );
    assert( helper.terminated_count == 1 );
    process_died( &helper );
    cleanup_timeouts();
}

static void test_sync_process_died_during_reap(void)
{
    struct process gui, helper;
    struct thread t1, t2;

    reset_state( 1, 0 );
    start_proc( &gui, &t1, 1, 0 );
    start_proc( &helper, &t2, 2, 0 );
    helper.sync_die_on_terminate = 1; /* simulates unix_pid == -1 synchronous process_died */
    mark_process_gui( &gui );

    exit_proc( &gui );
    assert( gui_reap_timeout != NULL );

    fire_timeout( &gui_reap_timeout );
    assert( helper.terminated_count == 1 );
    assert( user_processes == 0 );
    assert( running_processes == 0 );
    assert( shutdown_timeout == NULL );
    assert( close_master_socket_calls == 1 );
    assert( last_close_master_socket_timeout == 0 );
    cleanup_timeouts();
}

int main(void)
{
    test_window_classification();
    test_disabled_by_default();
    test_silent_installer_untouched();
    test_launcher_quit_reaps_orphaned_helpers();
    test_launcher_self_restart_cancels_reap();
    test_game_keeps_session_alive_after_launcher_closes();
    test_cli_after_clean_gui_session_not_reaped();
    test_make_process_system_updates_gui_count();
    test_persistent_infinite_never_reaps();
    test_shutdown_master_socket_cancels_reap_timeout();
    test_sync_process_died_during_reap();
    printf( "ALL 11 wineserver GUI-session background-helper reap tests passed!\n" );
    return 0;
}
