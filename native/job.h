/* Functions in this file run on the Perl thread except for the process-exit notification. */
typedef struct {
    HANDLE pipe;
    OVERLAPPED read;
    BOOL pending;
    BOOL ended;
    char bytes[65536];
} tm_stream;

typedef struct tm_process tm_process;

struct tm_process {
    HANDLE port;
    HANDLE job;
    HANDLE root;
    HANDLE root_wait;
    HANDLE unregister_event;
    tm_process *cleanup_next;
    DWORD pid;
    BOOL stopped;
    BOOL cleanup_deferred;
    tm_stream streams[2];
};

static tm_process *tm_cleanup_pending;
static tm_process *tm_cleanup_pending_tail;
static SRWLOCK tm_cleanup_lock = SRWLOCK_INIT;

#ifndef TM_STOP_TIMEOUT_MILLISECONDS
#define TM_STOP_TIMEOUT_MILLISECONDS 5000
#endif
#ifndef TM_DEFERRED_RETRY_LIMIT
#define TM_DEFERRED_RETRY_LIMIT 32
#endif

static VOID CALLBACK
tm_root_exited(PVOID port, BOOLEAN timed_out)
{
    PERL_UNUSED_ARG(timed_out);
    PostQueuedCompletionStatus((HANDLE)port, 0, 0, NULL);
}

static void
tm_close(HANDLE handle)
{
    if (handle && handle != INVALID_HANDLE_VALUE)
        CloseHandle(handle);
}

static DWORD
tm_release_handle(HANDLE *handle)
{
    if (!*handle || *handle == INVALID_HANDLE_VALUE) {
        *handle = NULL;
        return ERROR_SUCCESS;
    }
    if (!CloseHandle(*handle))
        return GetLastError();
    *handle = NULL;
    return ERROR_SUCCESS;
}

static DWORD
tm_arm(tm_process *process, tm_stream *stream)
{
    DWORD size, error;
    ResetEvent(stream->read.hEvent);
    if (ReadFile(stream->pipe, stream->bytes, sizeof(stream->bytes), &size, &stream->read)
        || (error = GetLastError()) == ERROR_IO_PENDING) {
        stream->pending = TRUE;
        return ERROR_SUCCESS;
    }
    if (error != ERROR_BROKEN_PIPE && error != ERROR_PIPE_NOT_CONNECTED)
        return error;
    stream->ended = TRUE;
    PostQueuedCompletionStatus(process->port, 0, 0, NULL);
    return ERROR_SUCCESS;
}

static DWORD
tm_pipe(tm_process *process, tm_stream *stream, HANDLE *writer, SECURITY_ATTRIBUTES *inherit)
{
    static volatile LONG sequence;
    WCHAR name[96];
    DWORD error;
    swprintf(name, sizeof(name) / sizeof(*name), L"\\\\.\\pipe\\Test-Mutation-%lu-%lu",
             (unsigned long)GetCurrentProcessId(), (unsigned long)InterlockedIncrement(&sequence));
    stream->pipe = CreateNamedPipeW(name, PIPE_ACCESS_INBOUND | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
                                    PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
                                    1, 0, sizeof(stream->bytes), 0, NULL);
    if (stream->pipe == INVALID_HANDLE_VALUE)
        return GetLastError();
    *writer = CreateFileW(name, GENERIC_WRITE, 0, inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (*writer == INVALID_HANDLE_VALUE)
        return GetLastError();
    if (!CreateIoCompletionPort(stream->pipe, process->port, 0, 0))
        return GetLastError();
    stream->read.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!stream->read.hEvent)
        return GetLastError();
    error = tm_arm(process, stream);
    return error;
}

static DWORD
tm_remaining(ULONGLONG started)
{
    ULONGLONG elapsed = GetTickCount64() - started;
    return elapsed >= TM_STOP_TIMEOUT_MILLISECONDS ? 0 : TM_STOP_TIMEOUT_MILLISECONDS - (DWORD)elapsed;
}

static DWORD
tm_stop_started(tm_process *process, ULONGLONG started)
{
    JOBOBJECT_BASIC_ACCOUNTING_INFORMATION accounting;
    DWORD waited;
    if (!process->root || process->stopped)
        return ERROR_SUCCESS;
    if (!TerminateJobObject(process->job, 1))
        return GetLastError();
    waited = WaitForSingleObject(process->root, tm_remaining(started));
    if (waited == WAIT_FAILED)
        return GetLastError();
    if (waited == WAIT_TIMEOUT)
        return ERROR_TIMEOUT;
    if (waited != WAIT_OBJECT_0)
        return ERROR_GEN_FAILURE;
    for (;;) {
        if (!QueryInformationJobObject(process->job, JobObjectBasicAccountingInformation,
                                       &accounting, sizeof(accounting), NULL))
            return GetLastError();
        if (!accounting.ActiveProcesses) {
            process->stopped = TRUE;
            return ERROR_SUCCESS;
        }
        if (!tm_remaining(started))
            return ERROR_TIMEOUT;
        Sleep(1);
    }
}

static DWORD
tm_stop(tm_process *process)
{
    return tm_stop_started(process, GetTickCount64());
}

/* The pool terminates a job without waiting and looks in later turns for the moment that the job holds no process. */
static DWORD
tm_terminate(tm_process *process)
{
    if (!process->root || process->stopped)
        return ERROR_SUCCESS;
    if (!TerminateJobObject(process->job, 1))
        return GetLastError();
    return ERROR_SUCCESS;
}

static DWORD
tm_drained(tm_process *process, BOOL *drained)
{
    JOBOBJECT_BASIC_ACCOUNTING_INFORMATION accounting;
    DWORD waited;
    *drained = FALSE;
    if (!process->root || process->stopped) {
        *drained = TRUE;
        return ERROR_SUCCESS;
    }
    waited = WaitForSingleObject(process->root, 0);
    if (waited == WAIT_FAILED)
        return GetLastError();
    if (waited == WAIT_TIMEOUT)
        return ERROR_SUCCESS;
    if (waited != WAIT_OBJECT_0)
        return ERROR_GEN_FAILURE;
    if (!QueryInformationJobObject(process->job, JobObjectBasicAccountingInformation,
                                   &accounting, sizeof(accounting), NULL))
        return GetLastError();
    if (accounting.ActiveProcesses)
        return ERROR_SUCCESS;
    process->stopped = TRUE;
    *drained = TRUE;
    return ERROR_SUCCESS;
}

static DWORD
tm_quiesce(tm_stream *stream, ULONGLONG started)
{
    DWORD size, error, waited;
    if (!stream->pending)
        return ERROR_SUCCESS;
    if (!CancelIoEx(stream->pipe, &stream->read)) {
        error = GetLastError();
        if (error != ERROR_NOT_FOUND)
            return error;
    }
    waited = WaitForSingleObject(stream->read.hEvent, tm_remaining(started));
    if (waited == WAIT_FAILED)
        return GetLastError();
    if (waited == WAIT_TIMEOUT)
        return ERROR_TIMEOUT;
    if (waited != WAIT_OBJECT_0)
        return ERROR_GEN_FAILURE;
    if (!GetOverlappedResult(stream->pipe, &stream->read, &size, FALSE)) {
        error = GetLastError();
        stream->pending = FALSE;
        if (error != ERROR_OPERATION_ABORTED && error != ERROR_BROKEN_PIPE && error != ERROR_PIPE_NOT_CONNECTED)
            return error;
    }
    stream->pending = FALSE;
    return ERROR_SUCCESS;
}

static DWORD
tm_unregister(tm_process *process, ULONGLONG started)
{
    DWORD error, waited;
    if (!process->root_wait)
        return ERROR_SUCCESS;
    if (!process->unregister_event) {
        process->unregister_event = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!process->unregister_event)
            return GetLastError();
        if (!UnregisterWaitEx(process->root_wait, process->unregister_event)) {
            error = GetLastError();
            if (error != ERROR_IO_PENDING) {
                tm_close(process->unregister_event);
                process->unregister_event = NULL;
                return error;
            }
        }
    }
    waited = WaitForSingleObject(process->unregister_event, tm_remaining(started));
    if (waited == WAIT_FAILED)
        return GetLastError();
    if (waited == WAIT_TIMEOUT)
        return ERROR_TIMEOUT;
    if (waited != WAIT_OBJECT_0)
        return ERROR_GEN_FAILURE;
    tm_close(process->unregister_event);
    process->unregister_event = NULL;
    process->root_wait = NULL;
    return ERROR_SUCCESS;
}

static DWORD
tm_release_started(tm_process *process, BOOL *released, ULONGLONG started)
{
    DWORD error = ERROR_SUCCESS;
    DWORD current;
    BOOL quiescent = TRUE;
    size_t i;
    *released = FALSE;
    if (!process) {
        *released = TRUE;
        return ERROR_SUCCESS;
    }
    current = tm_stop_started(process, started);
    if (current) {
        error = current;
        quiescent = FALSE;
    }
    current = tm_unregister(process, started);
    if (current) {
        if (!error)
            error = current;
        quiescent = FALSE;
    }
    for (i = 0; i < 2; ++i) {
        current = tm_quiesce(&process->streams[i], started);
        if (current) {
            if (!error)
                error = current;
            quiescent = FALSE;
        }
    }
    if (!quiescent)
        return error;
    for (i = 0; i < 2; ++i) {
        tm_stream *stream = &process->streams[i];
        current = tm_release_handle(&stream->pipe);
        if (current && !error)
            error = current;
        current = tm_release_handle(&stream->read.hEvent);
        if (current && !error)
            error = current;
    }
    current = tm_release_handle(&process->root);
    if (current && !error)
        error = current;
    current = tm_release_handle(&process->job);
    if (current && !error)
        error = current;
    current = tm_release_handle(&process->port);
    if (current && !error)
        error = current;
    if (error)
        return error;
    if (!HeapFree(GetProcessHeap(), 0, process))
        return GetLastError();
    *released = TRUE;
    return error;
}

static DWORD
tm_release(tm_process *process, BOOL *released)
{
    return tm_release_started(process, released, GetTickCount64());
}

static void
tm_defer_release(tm_process *process)
{
    if (!process)
        return;
    AcquireSRWLockExclusive(&tm_cleanup_lock);
    if (process->cleanup_deferred) {
        ReleaseSRWLockExclusive(&tm_cleanup_lock);
        return;
    }
    process->cleanup_deferred = TRUE;
    process->cleanup_next = NULL;
    if (tm_cleanup_pending_tail)
        tm_cleanup_pending_tail->cleanup_next = process;
    else
        tm_cleanup_pending = process;
    tm_cleanup_pending_tail = process;
    ReleaseSRWLockExclusive(&tm_cleanup_lock);
}

static DWORD
tm_retry_releases(void)
{
    tm_process *batch = NULL;
    tm_process *batch_tail = NULL;
    tm_process *retry = NULL;
    tm_process *retry_tail = NULL;
    tm_process *process;
    ULONGLONG started = GetTickCount64();
    DWORD error = ERROR_SUCCESS;
    size_t count = 0;

    AcquireSRWLockExclusive(&tm_cleanup_lock);
    while (tm_cleanup_pending && count < TM_DEFERRED_RETRY_LIMIT) {
        process = tm_cleanup_pending;
        tm_cleanup_pending = process->cleanup_next;
        if (!tm_cleanup_pending)
            tm_cleanup_pending_tail = NULL;
        process->cleanup_next = NULL;
        if (batch_tail)
            batch_tail->cleanup_next = process;
        else
            batch = process;
        batch_tail = process;
        ++count;
    }
    ReleaseSRWLockExclusive(&tm_cleanup_lock);

    process = batch;
    while (process) {
        tm_process *next = process->cleanup_next;
        DWORD current;
        BOOL released;
        process->cleanup_next = NULL;
        current = tm_release_started(process, &released, started);
        if (current && !error)
            error = current;
        if (!released) {
            if (retry_tail)
                retry_tail->cleanup_next = process;
            else
                retry = process;
            retry_tail = process;
        }
        process = next;
    }

    if (retry) {
        AcquireSRWLockExclusive(&tm_cleanup_lock);
        if (tm_cleanup_pending_tail)
            tm_cleanup_pending_tail->cleanup_next = retry;
        else
            tm_cleanup_pending = retry;
        tm_cleanup_pending_tail = retry_tail;
        ReleaseSRWLockExclusive(&tm_cleanup_lock);
    }
    return error;
}

static DWORD
tm_standard(size_t index, HANDLE *copy, SECURITY_ATTRIBUTES *inherit)
{
    static const DWORD identifiers[] = {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE};
    HANDLE source = GetStdHandle(identifiers[index]);
    if (source && source != INVALID_HANDLE_VALUE) {
        if (!DuplicateHandle(GetCurrentProcess(), source, GetCurrentProcess(), copy, 0, TRUE, DUPLICATE_SAME_ACCESS))
            return GetLastError();
    } else {
        *copy = CreateFileW(L"NUL", index == 0 ? GENERIC_READ : GENERIC_WRITE,
                            FILE_SHARE_READ | FILE_SHARE_WRITE, inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        if (*copy == INVALID_HANDLE_VALUE)
            return GetLastError();
    }
    return ERROR_SUCCESS;
}

static DWORD
tm_input(HANDLE *handle, SECURITY_ATTRIBUTES *inherit, const char *bytes, size_t length)
{
    WCHAR directory[MAX_PATH + 1];
    WCHAR path[MAX_PATH + 1];
    LARGE_INTEGER start = {0};
    DWORD size, error;

    if (!bytes) {
        *handle = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                              inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        return *handle == INVALID_HANDLE_VALUE ? GetLastError() : ERROR_SUCCESS;
    }
    size = GetTempPathW(sizeof(directory) / sizeof(*directory), directory);
    if (!size)
        return GetLastError();
    if (size >= sizeof(directory) / sizeof(*directory))
        return ERROR_INSUFFICIENT_BUFFER;
    if (!GetTempFileNameW(directory, L"TMC", 0, path))
        return GetLastError();
    *handle = CreateFileW(path, GENERIC_READ | GENERIC_WRITE,
                          FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, inherit, OPEN_EXISTING,
                          FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, NULL);
    if (*handle == INVALID_HANDLE_VALUE) {
        error = GetLastError();
        DeleteFileW(path);
        return error;
    }
    while (length) {
        DWORD written;
        DWORD chunk = length > MAXDWORD ? MAXDWORD : (DWORD)length;
        if (!WriteFile(*handle, bytes, chunk, &written, NULL))
            return GetLastError();
        if (!written)
            return ERROR_WRITE_FAULT;
        bytes += written;
        length -= written;
    }
    if (!SetFilePointerEx(*handle, start, NULL, FILE_BEGIN))
        return GetLastError();
    return ERROR_SUCCESS;
}

static DWORD
tm_application(WCHAR *program, WCHAR *search, WCHAR **application)
{
    DWORD needed = SearchPathW(search, program, L".exe", 0, NULL, NULL);
    DWORD size;
    if (!needed) {
        DWORD error = GetLastError();
        DWORD attributes = GetFileAttributesW(program);
        if (attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY))
            return ERROR_ACCESS_DENIED;
        return error;
    }
    *application = HeapAlloc(GetProcessHeap(), 0, needed * sizeof(WCHAR));
    if (!*application)
        return ERROR_NOT_ENOUGH_MEMORY;
    size = SearchPathW(search, program, L".exe", needed, *application, NULL);
    if (!size)
        return GetLastError();
    return size < needed ? ERROR_SUCCESS : ERROR_INSUFFICIENT_BUFFER;
}

static DWORD
tm_spawn(tm_process *process, HANDLE port, WCHAR *program, WCHAR *search, WCHAR *command, WCHAR *environment, WCHAR *cwd,
         HANDLE witness, BOOL relay, const char *input, size_t input_length, BOOL *command_failed)
{
    STARTUPINFOEXW startup = {0};
    PROCESS_INFORMATION child = {0};
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    SECURITY_ATTRIBUTES inherit = {sizeof(SECURITY_ATTRIBUTES), NULL, TRUE};
    HANDLE handles[4] = {NULL, NULL, NULL, witness};
    SIZE_T attribute_size = 0;
    BOOL attributes_ready = FALSE;
    WCHAR *application = NULL;
    DWORD error = ERROR_SUCCESS;
    size_t i;

    if (!DuplicateHandle(GetCurrentProcess(), port, GetCurrentProcess(), &process->port, 0, FALSE,
                         DUPLICATE_SAME_ACCESS))
        return GetLastError();
    process->job = CreateJobObjectW(NULL, NULL);
    if (!process->job)
        return GetLastError();
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(process->job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)))
        return GetLastError();
    if (relay) {
        for (i = 0; i < 3; ++i) {
            error = tm_standard(i, &handles[i], &inherit);
            if (error)
                goto done;
        }
    } else {
        error = tm_input(&handles[0], &inherit, input, input_length);
        if (error)
            goto done;
        for (i = 0; i < 2; ++i) {
            error = tm_pipe(process, &process->streams[i], &handles[i + 1], &inherit);
            if (error)
                goto done;
        }
    }
    InitializeProcThreadAttributeList(NULL, 2, 0, &attribute_size);
    startup.lpAttributeList = HeapAlloc(GetProcessHeap(), 0, attribute_size);
    if (!startup.lpAttributeList) {
        error = ERROR_NOT_ENOUGH_MEMORY;
        goto done;
    }
    if (!InitializeProcThreadAttributeList(startup.lpAttributeList, 2, 0, &attribute_size)) {
        error = GetLastError();
        goto done;
    }
    attributes_ready = TRUE;
    if (!UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                   handles, (witness ? 4 : 3) * sizeof(HANDLE), NULL, NULL)
        || !UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
                                      &process->job, sizeof(HANDLE), NULL, NULL)) {
        error = GetLastError();
        goto done;
    }
    startup.StartupInfo.cb = sizeof(startup);
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = handles[0];
    startup.StartupInfo.hStdOutput = handles[1];
    startup.StartupInfo.hStdError = handles[2];
    error = tm_application(program, search, &application);
    if (error) {
        *command_failed = TRUE;
        goto done;
    }
    if (!CreateProcessW(application, command, NULL, NULL, TRUE,
                        EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | (relay ? 0 : CREATE_NEW_PROCESS_GROUP),
                        environment, cwd, &startup.StartupInfo, &child)) {
        error = GetLastError();
        *command_failed = TRUE;
        goto done;
    }
    process->root = child.hProcess;
    process->pid = child.dwProcessId;
    tm_close(child.hThread);
    if (!RegisterWaitForSingleObject(&process->root_wait, process->root, tm_root_exited, process->port,
                                     INFINITE, WT_EXECUTEONLYONCE))
        error = GetLastError();
done:
    if (application)
        HeapFree(GetProcessHeap(), 0, application);
    if (attributes_ready)
        DeleteProcThreadAttributeList(startup.lpAttributeList);
    if (startup.lpAttributeList)
        HeapFree(GetProcessHeap(), 0, startup.lpAttributeList);
    for (i = 0; i < 3; ++i)
        tm_close(handles[i]);
    return error;
}
