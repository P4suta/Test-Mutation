#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <wchar.h>
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"
#ifndef PROC_THREAD_ATTRIBUTE_JOB_LIST
#define PROC_THREAD_ATTRIBUTE_JOB_LIST ProcThreadAttributeValue(13, FALSE, TRUE, FALSE)
#endif
#include "native/job.h"

static void *
tm_pointer(SV *object, const char *type)
{
    if (!sv_derived_from(object, type) || !SvROK(object))
        croak("Expected %s", type);
    return INT2PTR(void *, SvIV(SvRV(object)));
}

static void
tm_error(const char *operation, DWORD error)
{
    croak("%s failed with Windows error %lu", operation, (unsigned long)error);
}

#define TM_PORT "Test::Mutation::Pool::Windows::Port"
#define TM_PROCESS "Test::Mutation::Pool::Windows::Process"

MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows

PROTOTYPES: DISABLE

SV *
_new_port()
    PREINIT:
        HANDLE port;
    CODE:
        port = CreateIoCompletionPort(INVALID_HANDLE_VALUE, NULL, 0, 1);
        if (!port)
            tm_error("CreateIoCompletionPort", GetLastError());
        RETVAL = sv_setref_pv(newSV(0), TM_PORT, port);
    OUTPUT:
        RETVAL

void
_wait(port, milliseconds)
        SV *port
        unsigned long milliseconds
    PREINIT:
        HANDLE handle;
        DWORD transferred, error;
        ULONG_PTR key;
        OVERLAPPED *completion;
    CODE:
        handle = tm_pointer(port, TM_PORT);
        for (;;) {
            completion = NULL;
            if (!GetQueuedCompletionStatus(handle, &transferred, &key, &completion, milliseconds)
                && !completion) {
                error = GetLastError();
                if (error != WAIT_TIMEOUT)
                    tm_error("GetQueuedCompletionStatus", error);
                break;
            }
            milliseconds = 0;
        }

void
_launch(port, program, search, command, environment, cwd, witness, relay = 0)
        SV *port
        SV *program
        SV *search
        SV *command
        SV *environment
        SV *cwd
        UV witness
        int relay
    PREINIT:
        tm_process *process;
        HANDLE handle;
        DWORD error;
        BOOL command_failed = FALSE;
    PPCODE:
        handle = tm_pointer(port, TM_PORT);
        process = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*process));
        if (!process)
            tm_error("HeapAlloc", ERROR_NOT_ENOUGH_MEMORY);
        error = tm_spawn(process, handle, (WCHAR *)SvPVbyte_nolen(program), (WCHAR *)SvPVbyte_nolen(search),
                         (WCHAR *)SvPVbyte_nolen(command),
                         (WCHAR *)SvPVbyte_nolen(environment), (WCHAR *)SvPVbyte_nolen(cwd),
                         INT2PTR(HANDLE, witness), relay, &command_failed);
        if (error) {
            tm_release(process);
            if (!command_failed)
                tm_error("Starting test job", error);
            PostQueuedCompletionStatus(handle, 0, 0, NULL);
            XPUSHs(&PL_sv_undef);
            mXPUSHu(error);
        } else {
            XPUSHs(sv_2mortal(sv_setref_pv(newSV(0), TM_PROCESS, process)));
            mXPUSHu(process->pid);
        }

MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Process

int
CLONE_SKIP(class)
        SV *class
    ALIAS:
        Test::Mutation::Pool::Windows::Port::CLONE_SKIP = 1
    CODE:
        PERL_UNUSED_ARG(class);
        PERL_UNUSED_VAR(ix);
        RETVAL = 1;
    OUTPUT:
        RETVAL

void
read_stream(object, index)
        SV *object
        unsigned int index
    PREINIT:
        tm_process *process;
        tm_stream *stream;
        DWORD size, error;
    PPCODE:
        process = tm_pointer(object, TM_PROCESS);
        if (index >= 2)
            croak("Invalid test output stream");
        stream = &process->streams[index];
        if (stream->ended) {
            stream->ended = FALSE;
            XSRETURN_UNDEF;
        }
        if (!stream->pending)
            XSRETURN_EMPTY;
        if (!GetOverlappedResult(stream->pipe, &stream->read, &size, FALSE)) {
            error = GetLastError();
            if (error == ERROR_IO_INCOMPLETE)
                XSRETURN_EMPTY;
            stream->pending = FALSE;
            if (error != ERROR_BROKEN_PIPE && error != ERROR_PIPE_NOT_CONNECTED)
                tm_error("GetOverlappedResult", error);
            XSRETURN_UNDEF;
        }
        stream->pending = FALSE;
        if (!size)
            XSRETURN_UNDEF;
        XPUSHs(sv_2mortal(newSVpvn(stream->bytes, size)));
        error = tm_arm(process, stream);
        if (error)
            tm_error("ReadFile", error);

SV *
exit_code(object)
        SV *object
    PREINIT:
        tm_process *process;
        DWORD wait, code;
    CODE:
        process = tm_pointer(object, TM_PROCESS);
        wait = WaitForSingleObject(process->root, 0);
        if (wait == WAIT_TIMEOUT)
            XSRETURN_UNDEF;
        if (wait == WAIT_FAILED || !GetExitCodeProcess(process->root, &code))
            tm_error("Reading test exit code", GetLastError());
        RETVAL = newSVuv(code);
    OUTPUT:
        RETVAL

void
end_job(object)
        SV *object
    PREINIT:
        DWORD error;
    CODE:
        error = tm_stop(tm_pointer(object, TM_PROCESS));
        if (error)
            tm_error("Ending test job", error);

void
DESTROY(object)
        SV *object
    CODE:
        tm_release(tm_pointer(object, TM_PROCESS));
        sv_setiv(SvRV(object), 0);

MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Port

void
DESTROY(object)
        SV *object
    CODE:
        tm_close(tm_pointer(object, TM_PORT));
        sv_setiv(SvRV(object), 0);
