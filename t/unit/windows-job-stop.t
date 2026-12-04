use v5.36;
use Test2::V0;
use Cwd                ();
use ExtUtils::CBuilder ();
use File::Copy         ();
use File::Temp         ();
use lib 't/lib';
use Capability;

Capability::need( 'windows-native', $^O eq 'MSWin32', 'Windows job objects require native Windows' );

my $directory = File::Temp::tempdir( CLEANUP => 1 );
my $source    = "$directory/job-stop.c";
open my $file, '>', $source or die "create native stop policy: $!";
print {$file} <<'C' or die "write native stop policy: $!";
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <wchar.h>

#define PERL_UNUSED_ARG(value) ((void)(value))
#define TM_STOP_TIMEOUT_MILLISECONDS 50

static DWORD mode;
static DWORD last_wait;
static DWORD queries;
static ULONGLONG ticks;
static HANDLE unregister_completion;
static BOOL overlapped_wait;
static BOOL freed;
static BOOL job_closed;
static BOOL root_closed;
static BOOL stream_pipe_closed;
static BOOL stream_event_closed;
static BOOL callback_event_closed;
static BOOL callback_waited;
static BOOL stream_waited;
static DWORD callback_wait;
static DWORD stream_wait;
static DWORD callback_waits;
static DWORD waited_total;
static BOOL close_failed;
static BOOL free_failed;
static DWORD (WINAPI *real_wait)(HANDLE, DWORD) = WaitForSingleObject;
static HANDLE (WINAPI *real_event)(LPSECURITY_ATTRIBUTES, BOOL, BOOL, LPCWSTR) = CreateEventW;
static BOOL (WINAPI *real_close)(HANDLE) = CloseHandle;

static BOOL WINAPI
fake_terminate(HANDLE job, UINT code)
{
    (void)job;
    (void)code;
    return TRUE;
}

static DWORD WINAPI
fake_wait(HANDLE process, DWORD milliseconds)
{
    last_wait = milliseconds;
    if (process == (HANDLE)6) {
        callback_waited = TRUE;
        callback_wait = milliseconds;
        ++callback_waits;
        waited_total += milliseconds;
        return mode == 2 ? WAIT_TIMEOUT : WAIT_OBJECT_0;
    }
    if (process == (HANDLE)3) {
        stream_waited = TRUE;
        stream_wait = milliseconds;
        waited_total += milliseconds;
        return mode == 3 ? WAIT_TIMEOUT : WAIT_OBJECT_0;
    }
    return mode ? WAIT_OBJECT_0 : WAIT_TIMEOUT;
}

static BOOL WINAPI
fake_query(HANDLE job, JOBOBJECTINFOCLASS kind, LPVOID information, DWORD size, LPDWORD returned)
{
    JOBOBJECT_BASIC_ACCOUNTING_INFORMATION *accounting = information;
    (void)job;
    (void)kind;
    (void)size;
    (void)returned;
    ++queries;
    if (mode == 1 && queries > 4) {
        SetLastError(ERROR_GEN_FAILURE);
        return FALSE;
    }
    accounting->ActiveProcesses = mode == 1 ? 1 : 0;
    return TRUE;
}

static ULONGLONG WINAPI
fake_ticks(void)
{
    ticks += 20;
    return ticks;
}

static VOID WINAPI
fake_sleep(DWORD milliseconds)
{
    (void)milliseconds;
}

static BOOL WINAPI
fake_unregister(HANDLE wait, HANDLE completion)
{
    (void)wait;
    unregister_completion = completion;
    if (mode == 5) {
        SetLastError(ERROR_IO_PENDING);
        return FALSE;
    }
    if (mode == 6) {
        SetLastError(ERROR_GEN_FAILURE);
        return FALSE;
    }
    return TRUE;
}

static HANDLE WINAPI
fake_event(LPSECURITY_ATTRIBUTES attributes, BOOL manual, BOOL initial, LPCWSTR name)
{
    (void)attributes;
    (void)manual;
    (void)initial;
    (void)name;
    return (HANDLE)6;
}

static BOOL WINAPI
fake_cancel(HANDLE pipe, LPOVERLAPPED read)
{
    (void)pipe;
    (void)read;
    return TRUE;
}

static BOOL WINAPI
fake_overlapped(HANDLE pipe, LPOVERLAPPED read, LPDWORD size, BOOL wait)
{
    (void)pipe;
    (void)read;
    *size = 0;
    overlapped_wait = wait;
    return TRUE;
}

static BOOL WINAPI
fake_close(HANDLE handle)
{
    if (mode == 7 && handle == (HANDLE)1 && !close_failed) {
        close_failed = TRUE;
        SetLastError(ERROR_ACCESS_DENIED);
        return FALSE;
    }
    if (handle == (HANDLE)1)
        job_closed = TRUE;
    if (handle == (HANDLE)2)
        root_closed = TRUE;
    if (handle == (HANDLE)3)
        stream_event_closed = TRUE;
    if (handle == (HANDLE)5)
        stream_pipe_closed = TRUE;
    if (handle == (HANDLE)6)
        callback_event_closed = TRUE;
    return TRUE;
}

static BOOL WINAPI
fake_free(HANDLE heap, DWORD flags, LPVOID memory)
{
    (void)heap;
    (void)flags;
    (void)memory;
    if (mode == 8 && !free_failed) {
        free_failed = TRUE;
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return FALSE;
    }
    freed = TRUE;
    return TRUE;
}

#define TerminateJobObject fake_terminate
#define WaitForSingleObject fake_wait
#define QueryInformationJobObject fake_query
#define GetTickCount64 fake_ticks
#define Sleep fake_sleep
#define UnregisterWaitEx fake_unregister
#define CreateEventW fake_event
#define CancelIoEx fake_cancel
#define GetOverlappedResult fake_overlapped
#define CloseHandle fake_close
#define HeapFree fake_free
#define TM_DEFERRED_RETRY_LIMIT 2
#ifdef TM_DISABLE_CLEANUP_LOCK
#define AcquireSRWLockExclusive(lock) ((void)(lock))
#define ReleaseSRWLockExclusive(lock) ((void)(lock))
#endif
#ifndef PROC_THREAD_ATTRIBUTE_JOB_LIST
#define PROC_THREAD_ATTRIBUTE_JOB_LIST ProcThreadAttributeValue(13, FALSE, TRUE, FALSE)
#endif
#include "native/job.h"

typedef struct {
    tm_process *process;
    HANDLE started;
} defer_context;

static DWORD WINAPI
defer_worker(LPVOID value)
{
    defer_context *context = value;
    SetEvent(context->started);
    tm_defer_release(context->process);
    return 0;
}

static void
reset_process(tm_process *process)
{
    ZeroMemory(process, sizeof(*process));
    process->job = (HANDLE)1;
    process->root = (HANDLE)2;
    last_wait = 0;
    queries = 0;
    ticks = 0;
    unregister_completion = INVALID_HANDLE_VALUE;
    overlapped_wait = FALSE;
    freed = FALSE;
    job_closed = FALSE;
    root_closed = FALSE;
    stream_pipe_closed = FALSE;
    stream_event_closed = FALSE;
    callback_event_closed = FALSE;
    callback_waited = FALSE;
    stream_waited = FALSE;
    callback_wait = 0;
    stream_wait = 0;
    callback_waits = 0;
    waited_total = 0;
    close_failed = FALSE;
    free_failed = FALSE;
}

static void
prepare_release(tm_process *process)
{
    reset_process(process);
    process->root_wait = (HANDLE)4;
    process->streams[0].pending = TRUE;
    process->streams[0].pipe = (HANDLE)5;
    process->streams[0].read.hEvent = (HANDLE)3;
}

int
main(void)
{
    tm_process process;
    DWORD error;
    BOOL released;

    mode = 0;
    reset_process(&process);
    error = tm_stop(&process);
    if (error != ERROR_TIMEOUT || last_wait == INFINITE || last_wait > TM_STOP_TIMEOUT_MILLISECONDS)
        return 10;

    mode = 1;
    reset_process(&process);
    error = tm_stop(&process);
    if (error != ERROR_TIMEOUT || queries > 4 || process.stopped)
        return 20;

    mode = 2;
    prepare_release(&process);
    error = tm_release(&process, &released);
    if (error != ERROR_TIMEOUT || released || freed)
        return 31;
    if (unregister_completion != (HANDLE)6)
        return 32;
    if (!callback_waited || callback_wait == INFINITE || callback_wait > TM_STOP_TIMEOUT_MILLISECONDS)
        return 33;
    if (callback_event_closed || overlapped_wait || job_closed || root_closed || stream_pipe_closed
        || stream_event_closed || process.unregister_event != (HANDLE)6)
        return 34;
    tm_defer_release(&process);
    if (tm_cleanup_pending != &process)
        return 35;
    mode = 4;
    error = tm_retry_releases();
    if (error || tm_cleanup_pending || !freed || !callback_event_closed || !job_closed)
        return 36;

    mode = 3;
    prepare_release(&process);
    error = tm_release(&process, &released);
    if (error != ERROR_TIMEOUT || released || freed || unregister_completion != (HANDLE)6 || !callback_event_closed)
        return 40;
    if (!stream_waited || stream_wait == INFINITE || stream_wait > TM_STOP_TIMEOUT_MILLISECONDS)
        return 41;
    if (overlapped_wait || job_closed || root_closed || stream_pipe_closed || stream_event_closed
        || !process.streams[0].pending)
        return 42;
    mode = 4;
    error = tm_release(&process, &released);
    if (error || !released || !freed || !job_closed)
        return 43;

    mode = 4;
    prepare_release(&process);
    error = tm_release(&process, &released);
    if (error || !released || !freed || unregister_completion != (HANDLE)6 || !callback_event_closed)
        return 50;
    if (overlapped_wait || !callback_waited || !stream_waited)
        return 51;
    if (callback_wait == INFINITE || callback_wait > TM_STOP_TIMEOUT_MILLISECONDS
        || stream_wait == INFINITE || stream_wait > TM_STOP_TIMEOUT_MILLISECONDS)
        return 51;

    mode = 5;
    prepare_release(&process);
    error = tm_release(&process, &released);
    if (error || !released || !freed || unregister_completion != (HANDLE)6 || !callback_event_closed || !callback_waited)
        return 60;

    mode = 6;
    prepare_release(&process);
    error = tm_release(&process, &released);
    if (error != ERROR_GEN_FAILURE || released || freed || unregister_completion != (HANDLE)6 || !callback_event_closed)
        return 70;
    if (callback_waited || !stream_waited || job_closed)
        return 71;
    mode = 4;
    error = tm_release(&process, &released);
    if (error || !released || !freed || !job_closed)
        return 72;

    mode = 1;
    prepare_release(&process);
    error = tm_release(&process, &released);
    if (error == ERROR_SUCCESS || released || freed)
        return 80;

    {
        tm_process pending[3];
        size_t i;
        for (i = 0; i < 3; ++i) {
            prepare_release(&pending[i]);
            tm_defer_release(&pending[i]);
        }
        callback_waits = 0;
        waited_total = 0;
        ticks = 0;
        mode = 2;
        error = tm_retry_releases();
        if (error != ERROR_TIMEOUT || callback_waits > TM_DEFERRED_RETRY_LIMIT
            || waited_total > TM_STOP_TIMEOUT_MILLISECONDS)
            return 90;
        if (tm_cleanup_pending != &pending[2])
            return 91;
        mode = 4;
        error = tm_retry_releases();
        if (error || !freed || tm_cleanup_pending != &pending[1])
            return 92;
        freed = FALSE;
        error = tm_retry_releases();
        if (error || !freed || tm_cleanup_pending)
            return 93;
    }

    mode = 7;
    prepare_release(&process);
    error = tm_release(&process, &released);
    if (error != ERROR_ACCESS_DENIED || released || freed || process.job != (HANDLE)1)
        return 100;
    mode = 4;
    error = tm_release(&process, &released);
    if (error || !released || !freed)
        return 101;

    mode = 8;
    prepare_release(&process);
    error = tm_release(&process, &released);
    if (error != ERROR_NOT_ENOUGH_MEMORY || released || freed)
        return 110;
    mode = 4;
    error = tm_release(&process, &released);
    if (error || !released || !freed)
        return 111;

    {
        tm_process pending[2];
        defer_context context[2];
        HANDLE thread[2];
        tm_process *current;
        tm_process *last = NULL;
        BOOL seen[2] = {FALSE, FALSE};
        size_t count = 0;
        size_t i;

        ZeroMemory(pending, sizeof(pending));
        AcquireSRWLockExclusive(&tm_cleanup_lock);
        for (i = 0; i < 2; ++i) {
            context[i].process = &pending[i];
            context[i].started = real_event(NULL, TRUE, FALSE, NULL);
            if (!context[i].started)
                return 120;
            thread[i] = CreateThread(NULL, 0, defer_worker, &context[i], 0, NULL);
            if (!thread[i])
                return 121;
        }
        for (i = 0; i < 2; ++i) {
            if (real_wait(context[i].started, INFINITE) != WAIT_OBJECT_0)
                return 122;
        }
        for (i = 0; i < 2; ++i) {
            if (real_wait(thread[i], 100) != WAIT_TIMEOUT)
                return 123;
        }
        ReleaseSRWLockExclusive(&tm_cleanup_lock);
        for (i = 0; i < 2; ++i) {
            if (real_wait(thread[i], INFINITE) != WAIT_OBJECT_0)
                return 124;
            real_close(thread[i]);
            real_close(context[i].started);
        }
        for (current = tm_cleanup_pending; current && count < 3; current = current->cleanup_next) {
            last = current;
            if (current == &pending[0] && !seen[0])
                seen[0] = TRUE;
            else if (current == &pending[1] && !seen[1])
                seen[1] = TRUE;
            else
                return 125;
            ++count;
        }
        if (count != 2 || !seen[0] || !seen[1] || current || tm_cleanup_pending_tail != last)
            return 126;
    }
    return 0;
}
C
close $file or die "close native stop policy: $!";

my $builder = ExtUtils::CBuilder->new( quiet => 1 );
my $object  = $builder->compile( source => $source, include_dirs => [ Cwd::getcwd() ] );
my $program = $builder->link_executable( objects => $object );
my $status  = system $program;

is $status, 0, 'native Job cleanup bounds root waits and active-process polling';

my $unlocked_source = "$directory/job-stop-unlocked.c";
File::Copy::copy( $source, $unlocked_source ) or die "copy unlocked cleanup mutant: $!";
open my $unlocked, '<', $unlocked_source or die "read unlocked cleanup mutant: $!";
my $mutant = do { local $/ = undef; readline $unlocked };
close $unlocked or die "close unlocked cleanup mutant: $!";
open $unlocked, '>', $unlocked_source or die "rewrite unlocked cleanup mutant: $!";
print {$unlocked} "#define TM_DISABLE_CLEANUP_LOCK\n", $mutant or die "write unlocked cleanup mutant: $!";
close $unlocked or die "close unlocked cleanup mutant: $!";
my $unlocked_object  = $builder->compile( source => $unlocked_source, include_dirs => [ Cwd::getcwd() ] );
my $unlocked_program = $builder->link_executable( objects => $unlocked_object );
my $unlocked_status  = system $unlocked_program;
isnt $unlocked_status, 0, 'the test rejects an unlocked deferred cleanup queue';
done_testing;
