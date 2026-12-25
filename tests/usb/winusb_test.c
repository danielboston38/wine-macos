/* Tests Wine's WinUSB support. Usage: winusb_test.exe <case>
 *
 * Runs against tests/usb/fake_libusb.c or, with USB_HW=1, a real XGecu T48
 * (only the cases that read or do the handshake; see tests/test_usb.sh). */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <initguid.h>
#include <setupapi.h>
#include <winusb.h>
#include <winusbio.h>
#include <stdio.h>

DEFINE_GUID(GUID_XGECU, 0xe7e8ba13, 0x2a81, 0x446e, 0xa1, 0x1e, 0x72, 0x39, 0x8f, 0xbd, 0xa8, 0x2f);

static const char *case_name;
static char device_path[512];
static HANDLE device = INVALID_HANDLE_VALUE;
static WINUSB_INTERFACE_HANDLE usb;
static BOOL hardware;

static void finish(int failed)
{
    fflush(stdout);
    TerminateProcess(GetCurrentProcess(), failed);
}

static void check_(BOOL ok, int line, const char *what)
{
    DWORD error = GetLastError();
    if (ok) return;
    printf("FAIL - %s: line %d: %s (error %lu)\n", case_name, line, what, error);
    finish(1);
}
#define check(cond) check_(!!(cond), __LINE__, #cond)

static DWORD CALLBACK watchdog(void *arg)
{
    Sleep(20000);
    printf("FAIL - %s: hang\n", case_name);
    finish(1);
    return 0;
}

/* The fake libusb's log, seen through drive Z:. */
static const char *log_path(const char *suffix)
{
    static char path[MAX_PATH];
    char unix_path[MAX_PATH - 16] = "";
    GetEnvironmentVariableA("FAKE_USB_LOG", unix_path, sizeof(unix_path));
    snprintf(path, sizeof(path), "Z:%s%s", unix_path, suffix);
    return path;
}

static int count_log(const char *word)
{
    char line[64];
    int count = 0;
    FILE *file = fopen(log_path(""), "r");

    if (!file) return 0;
    while (fgets(line, sizeof(line), file))
        if (!strncmp(line, word, strlen(word))) ++count;
    fclose(file);
    return count;
}

static BOOL wait_log(const char *word, int count)
{
    int i;
    for (i = 0; i < 20 && count_log(word) < count; ++i) Sleep(100);
    return count_log(word) == count;
}

static int find_devices(void)
{
    char buffer[sizeof(device_path) + 16];
    SP_DEVICE_INTERFACE_DETAIL_DATA_A *detail = (void *)buffer;
    SP_DEVICE_INTERFACE_DATA iface = {sizeof(iface)};
    HDEVINFO set = SetupDiGetClassDevsA(&GUID_XGECU, NULL, NULL, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
    int count = 0;

    check(set != INVALID_HANDLE_VALUE);
    while (SetupDiEnumDeviceInterfaces(set, NULL, &GUID_XGECU, count, &iface))
    {
        detail->cbSize = sizeof(*detail);
        check(SetupDiGetDeviceInterfaceDetailA(set, &iface, detail, sizeof(buffer), NULL, NULL));
        strcpy(device_path, detail->DevicePath);
        ++count;
    }
    SetupDiDestroyDeviceInfoList(set);
    return count;
}

static void wait_device(void)
{
    int i;
    for (i = 0; i < 100 && !find_devices(); ++i) Sleep(100);
    check(find_devices() == 1);
}

static BOOL try_open(void)
{
    device = CreateFileA(device_path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
            NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED, NULL);
    if (device == INVALID_HANDLE_VALUE) return FALSE;
    if (WinUsb_Initialize(device, &usb)) return TRUE;
    CloseHandle(device);
    return FALSE;
}

static void open_device(void)
{
    wait_device();
    check(try_open());
}

static void close_device(void)
{
    check(WinUsb_Free(usb));
    check(CloseHandle(device));
}

static void set_timeout(UCHAR pipe, ULONG timeout)
{
    check(WinUsb_SetPipePolicy(usb, pipe, PIPE_TRANSFER_TIMEOUT, sizeof(timeout), &timeout));
}

static void set_auto_flush(UCHAR pipe, UCHAR value)
{
    check(WinUsb_SetPipePolicy(usb, pipe, AUTO_FLUSH, sizeof(value), &value));
}

static void write_pipe(UCHAR pipe, const void *data, ULONG len)
{
    ULONG done = 0;
    check(WinUsb_WritePipe(usb, pipe, (void *)data, len, &done, NULL));
    check(done == len);
}

static ULONG read_pipe(UCHAR pipe, void *data, ULONG len)
{
    ULONG done = 0xdeadbeef;
    check(WinUsb_ReadPipe(usb, pipe, data, len, &done, NULL));
    return done;
}

static void start_read(UCHAR pipe, void *data, ULONG len, OVERLAPPED *ov)
{
    memset(ov, 0, sizeof(*ov));
    ov->hEvent = CreateEventA(NULL, TRUE, FALSE, NULL);
    SetLastError(0xdeadbeef);
    check(!WinUsb_ReadPipe(usb, pipe, data, len, NULL, ov));
    check(GetLastError() == ERROR_IO_PENDING);
}

static void fill(BYTE *data, int len, int seed)
{
    int i;
    for (i = 0; i < len; ++i) data[i] = i * 7 + (i >> 8) + seed;
}

static BOOL try_handshake(void)
{
    BYTE out[8] = {0}, in[64] = {0};
    ULONG done = 0;

    if (!WinUsb_WritePipe(usb, 0x01, out, sizeof(out), &done, NULL) || done != 8) return FALSE;
    if (!WinUsb_ReadPipe(usb, 0x81, in, sizeof(in), &done, NULL)) return FALSE;
    return done >= 8 && in[6] >= 5 && in[6] <= 7;
}

/* a pipe that has nothing to send */
static UCHAR quiet_pipe(void)
{
    return hardware ? 0x81 : 0x83;
}

static void test_find(void)
{
    wait_device();
}

static void test_open_close(void)
{
    int claims = count_log("claim"), releases = count_log("release");

    open_device();
    if (!hardware) check(wait_log("claim", claims + 1));
    close_device();
    if (!hardware) check(wait_log("release", releases + 1));
}

static void test_busy(void)
{
    DWORD start;
    BOOL opened;
    HANDLE file;

    wait_device();
    file = CreateFileA(log_path(".busy"), GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, 0, NULL);
    check(file != INVALID_HANDLE_VALUE);
    CloseHandle(file);
    start = GetTickCount();
    opened = try_open();
    DeleteFileA(log_path(".busy"));
    check(!opened);
    check(GetTickCount() - start < 2000);
    check(try_open());
    close_device();
}

static void test_exclusive(void)
{
    HANDLE second;

    open_device();
    second = CreateFileA(device_path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
            NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED, NULL);
    check(second == INVALID_HANDLE_VALUE && GetLastError() == ERROR_ACCESS_DENIED);
    check(try_handshake());
    close_device();
    open_device();
    close_device();
}

static void test_short_write(void)
{
    ULONG done;

    open_device();
    check(!WinUsb_WritePipe(usb, 0x03, (void *)"SHORT", 5, &done, NULL));
    close_device();
}

static void test_handshake(void)
{
    open_device();
    set_timeout(0x01, 5000);
    set_timeout(0x81, 5000);
    set_auto_flush(0x81, 1);
    check(try_handshake());
    close_device();
}

static void test_loopback(void)
{
    static const int sizes[] = {1, 63, 64, 65, 65536};
    static BYTE out[65536], in[65536];
    int i;

    open_device();
    for (i = 0; i < ARRAYSIZE(sizes); ++i)
    {
        fill(out, sizes[i], i);
        memset(in, 0xcc, sizeof(in));
        write_pipe(0x02, out, sizes[i]);
        check(read_pipe(0x82, in, sizes[i]) == sizes[i]);
        check(!memcmp(in, out, sizes[i]));
    }
    close_device();
}

static void test_write_const(void)
{
    static const BYTE out[16] = {1, 2, 3, 4, 5, 6, 7, 8};
    BYTE in[16];

    open_device();
    write_pipe(0x02, out, sizeof(out));
    check(read_pipe(0x82, in, sizeof(in)) == sizeof(in) && !memcmp(in, out, sizeof(in)));
    close_device();
}

static void test_overlapped(void)
{
    BYTE out[200], in[256] = {0};
    OVERLAPPED read, write = {0};
    DWORD done = 0;

    open_device();
    fill(out, sizeof(out), 3);
    start_read(0x82, in, sizeof(in), &read);
    write.hEvent = CreateEventA(NULL, TRUE, FALSE, NULL);
    check(!WinUsb_WritePipe(usb, 0x02, out, sizeof(out), NULL, &write));
    check(GetLastError() == ERROR_IO_PENDING);
    check(!WaitForSingleObject(write.hEvent, 5000));
    check(GetOverlappedResult(device, &write, &done, FALSE) && done == sizeof(out));
    check(!WaitForSingleObject(read.hEvent, 5000));
    check(GetOverlappedResult(device, &read, &done, FALSE) && done == sizeof(out));
    check(!memcmp(in, out, sizeof(out)));
    close_device();
}

static void test_short_read_keep(void)
{
    BYTE out[64], in[8];

    open_device();
    fill(out, sizeof(out), 0);
    set_auto_flush(0x82, 0);
    write_pipe(0x02, out, sizeof(out));
    check(read_pipe(0x82, in, 8) == 8 && !memcmp(in, out, 8));
    check(read_pipe(0x82, in, 8) == 8 && !memcmp(in, out + 8, 8));
    close_device();
}

static void test_short_read_flush(void)
{
    BYTE out[128], in[8];

    open_device();
    fill(out, sizeof(out), 0);
    set_auto_flush(0x82, 1);
    write_pipe(0x02, out, sizeof(out));
    check(read_pipe(0x82, in, 8) == 8 && !memcmp(in, out, 8));
    check(read_pipe(0x82, in, 8) == 8 && !memcmp(in, out + 64, 8));
    close_device();
}

static void test_flush_pipe(void)
{
    BYTE out[128], in[8];

    open_device();
    fill(out, sizeof(out), 0);
    set_auto_flush(0x82, 0);
    write_pipe(0x02, out, sizeof(out));
    check(read_pipe(0x82, in, 8) == 8 && !memcmp(in, out, 8));
    check(WinUsb_FlushPipe(usb, 0x82));
    check(read_pipe(0x82, in, 8) == 8 && !memcmp(in, out + 64, 8));
    close_device();
}

static void test_bad_pipe(void)
{
    BYTE data[8] = {0};
    ULONG done;

    open_device();
    SetLastError(0xdeadbeef);
    check(!WinUsb_WritePipe(usb, 0x05, data, sizeof(data), &done, NULL));
    check(GetLastError() == ERROR_INVALID_PARAMETER);
    close_device();
}

static void test_bad_policy(void)
{
    UCHAR value = 1;

    open_device();
    check(!WinUsb_SetPipePolicy(usb, 0x82, RAW_IO, sizeof(value), &value));
    close_device();
}

static void test_timeout(void)
{
    UCHAR pipe = quiet_pipe();
    BYTE data[64];
    DWORD start, elapsed;
    ULONG done;

    open_device();
    set_timeout(pipe, 1000);
    start = GetTickCount();
    SetLastError(0xdeadbeef);
    check(!WinUsb_ReadPipe(usb, pipe, data, sizeof(data), &done, NULL));
    check(GetLastError() == ERROR_SEM_TIMEOUT);
    elapsed = GetTickCount() - start;
    check(elapsed >= 900 && elapsed < 3000);
    close_device();
}

static void test_timeout_other_pipe(void)
{
    BYTE out[64], in[64] = {0}, data[64];
    OVERLAPPED read;
    ULONG done;

    open_device();
    fill(out, sizeof(out), 9);
    start_read(0x82, in, sizeof(in), &read);
    set_timeout(0x83, 1000);
    check(!WinUsb_ReadPipe(usb, 0x83, data, sizeof(data), &done, NULL));
    check(GetLastError() == ERROR_SEM_TIMEOUT);
    check(WaitForSingleObject(read.hEvent, 300) == WAIT_TIMEOUT);
    write_pipe(0x02, out, sizeof(out));
    check(!WaitForSingleObject(read.hEvent, 5000));
    check(GetOverlappedResult(device, &read, &done, FALSE) && done == 64 && !memcmp(in, out, 64));
    close_device();
}

static void test_abort(void)
{
    UCHAR pipe = quiet_pipe();
    BYTE data[64], data2[64];
    OVERLAPPED read, queued;
    DWORD done;

    open_device();
    start_read(pipe, data, sizeof(data), &read);
    start_read(pipe, data2, sizeof(data2), &queued);
    Sleep(200);
    check(WinUsb_AbortPipe(usb, pipe));
    /* the program may free the buffer and the OVERLAPPED now */
    check(HasOverlappedIoCompleted(&read));
    check(HasOverlappedIoCompleted(&queued));
    check(!WaitForSingleObject(read.hEvent, 2000));
    check(!GetOverlappedResult(device, &read, &done, FALSE) && GetLastError() == ERROR_OPERATION_ABORTED);
    check(!WaitForSingleObject(queued.hEvent, 2000));
    check(!GetOverlappedResult(device, &queued, &done, FALSE) && GetLastError() == ERROR_OPERATION_ABORTED);
    close_device();
}

static DWORD CALLBACK sync_read(void *arg)
{
    BYTE data[64];
    ULONG done;

    if (WinUsb_ReadPipe(usb, 0x83, data, sizeof(data), &done, NULL)) return 0;
    return GetLastError();
}

static void test_abort_sync(void)
{
    HANDLE thread;
    DWORD error;

    open_device();
    thread = CreateThread(NULL, 0, sync_read, NULL, 0, NULL);
    check(WaitForSingleObject(thread, 500) == WAIT_TIMEOUT);
    check(WinUsb_AbortPipe(usb, 0x83));
    check(!WaitForSingleObject(thread, 2000));
    check(GetExitCodeThread(thread, &error) && error == ERROR_OPERATION_ABORTED);
    close_device();
}

static void test_unplug(void)
{
    BYTE data[64];
    OVERLAPPED read;
    ULONG done;
    int i;

    open_device();
    start_read(0x83, data, sizeof(data), &read);
    WinUsb_WritePipe(usb, 0x03, (void *)"UNPLUG", 6, &done, NULL);
    check(!WaitForSingleObject(read.hEvent, 2000));
    check(!GetOverlappedResult(device, &read, &done, FALSE));
    close_device();
    for (i = 0; i < 100; ++i)
    {
        Sleep(100);
        if (find_devices() != 1 || !try_open()) continue;
        if (try_handshake()) break;
        close_device();
    }
    check(i < 100);
    close_device();
}

static void crash_child(void)
{
    BYTE data[64];
    OVERLAPPED read;

    open_device();
    start_read(0x83, data, sizeof(data), &read);
    SetEvent(OpenEventA(EVENT_MODIFY_STATE, FALSE, "winusb_test_crash"));
    Sleep(INFINITE);
}

static void test_crash(void)
{
    HANDLE ready = CreateEventA(NULL, TRUE, FALSE, "winusb_test_crash");
    int releases = count_log("release");
    STARTUPINFOA startup = {sizeof(startup)};
    PROCESS_INFORMATION process;
    char cmdline[MAX_PATH + 32], exe[MAX_PATH];

    GetModuleFileNameA(NULL, exe, sizeof(exe));
    snprintf(cmdline, sizeof(cmdline), "\"%s\" crash_child", exe);
    check(CreateProcessA(NULL, cmdline, NULL, NULL, FALSE, 0, NULL, NULL, &startup, &process));
    check(!WaitForSingleObject(ready, 12000));
    TerminateProcess(process.hProcess, 0);
    check(!WaitForSingleObject(process.hProcess, 2000));
    check(wait_log("release", releases + 1));
    test_handshake();
}

static const struct { const char *name; void (*func)(void); } cases[] =
{
#define X(name) {#name, test_##name}
    X(find), X(open_close), X(busy), X(exclusive), X(short_write), X(handshake), X(loopback), X(write_const), X(overlapped), X(short_read_keep),
    X(short_read_flush), X(flush_pipe), X(bad_pipe), X(bad_policy), X(timeout), X(timeout_other_pipe),
    X(abort), X(abort_sync), X(unplug), X(crash),
#undef X
    {"crash_child", crash_child},
};

int main(int argc, char **argv)
{
    int i;

    case_name = argc > 1 ? argv[1] : "(none)";
    hardware = GetEnvironmentVariableA("USB_HW", NULL, 0) != 0;
    CreateThread(NULL, 0, watchdog, NULL, 0, NULL);
    for (i = 0; i < ARRAYSIZE(cases); ++i)
    {
        if (strcmp(cases[i].name, case_name)) continue;
        cases[i].func();
        printf("ok - %s\n", case_name);
        finish(0);
    }
    printf("FAIL - %s: no such case\n", case_name);
    return 1;
}
