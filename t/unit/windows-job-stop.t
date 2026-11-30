use v5.36;
use Test2::V0;
use Cwd                ();
use ExtUtils::CBuilder ();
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
    (void)process;
    last_wait = milliseconds;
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
    if (mode && queries > 4) {
        SetLastError(ERROR_GEN_FAILURE);
        return FALSE;
    }
    accounting->ActiveProcesses = mode ? 1 : 0;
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

#define TerminateJobObject fake_terminate
#define WaitForSingleObject fake_wait
#define QueryInformationJobObject fake_query
#define GetTickCount64 fake_ticks
#define Sleep fake_sleep
#ifndef PROC_THREAD_ATTRIBUTE_JOB_LIST
#define PROC_THREAD_ATTRIBUTE_JOB_LIST ProcThreadAttributeValue(13, FALSE, TRUE, FALSE)
#endif
#include "native/job.h"

static void
reset_process(tm_process *process)
{
    ZeroMemory(process, sizeof(*process));
    process->job = (HANDLE)1;
    process->root = (HANDLE)2;
    last_wait = 0;
    queries = 0;
    ticks = 0;
}

int
main(void)
{
    tm_process process;
    DWORD error;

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
    return 0;
}
C
close $file or die "close native stop policy: $!";

my $builder = ExtUtils::CBuilder->new( quiet => 1 );
my $object  = $builder->compile( source => $source, include_dirs => [ Cwd::getcwd() ] );
my $program = $builder->link_executable( objects => $object );
my $status  = system $program;

is $status, 0, 'native Job cleanup bounds root waits and active-process polling';
done_testing;
