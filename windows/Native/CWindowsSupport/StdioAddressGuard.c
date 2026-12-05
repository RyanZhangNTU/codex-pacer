#include "CWindowsSupport.h"
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <stdlib.h>
#include <wchar.h>

// Match EngineLaunch's reservation before the first thread creates the CRT heap.
static int reserve_low_addresses(HANDLE process) {
    const uintptr_t limit = (uintptr_t)1 << 31;
    for (uintptr_t address = 65536; address < limit;) {
        MEMORY_BASIC_INFORMATION region;
        if (!VirtualQueryEx(process, (void *)address, &region, sizeof(region))) return 0;
        uintptr_t base = (uintptr_t)region.BaseAddress, end = base + region.RegionSize;
        if (end <= address) return 0;
        uintptr_t low = (base + 65535) & ~(uintptr_t)65535, high = end < limit ? end : limit;
        if (region.State == MEM_FREE && low < high &&
            !VirtualAllocEx(process, (void *)low, high - low, MEM_RESERVE, PAGE_NOACCESS)) return 0;
        address = end;
    }
    return 1;
}

static HANDLE inherited_stream(DWORD id) {
    HANDLE source = GetStdHandle(id), copy = NULL;
    if (source && source != INVALID_HANDLE_VALUE && DuplicateHandle(GetCurrentProcess(), source,
        GetCurrentProcess(), &copy, 0, TRUE, DUPLICATE_SAME_ACCESS)) return copy;
    SECURITY_ATTRIBUTES attributes = {sizeof(attributes), NULL, TRUE};
    return CreateFileW(L"NUL", id == STD_INPUT_HANDLE ? GENERIC_READ : GENERIC_WRITE,
                       FILE_SHARE_READ | FILE_SHARE_WRITE, &attributes, OPEN_EXISTING, 0, NULL);
}

// Called only by the standalone stdin modes. A normal or already guarded heap continues in place.
int pacer_stdio_needs_guard(void) {
    void *sample = malloc(32);
    int low = (uintptr_t)sample <= INT32_MAX;
    free(sample);
    return low;
}

int pacer_run_guarded_stdio(void) {
    WCHAR image[32768];
    DWORD length = GetModuleFileNameW(NULL, image, ARRAYSIZE(image));
    if (!length || length >= ARRAYSIZE(image)) return 1;
    WCHAR *command = _wcsdup(GetCommandLineW());
    if (!command) return 1;
    STARTUPINFOEXW startup = {0};
    startup.StartupInfo.cb = sizeof(startup);
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    HANDLE handles[] = {inherited_stream(STD_INPUT_HANDLE), inherited_stream(STD_OUTPUT_HANDLE), inherited_stream(STD_ERROR_HANDLE)};
    startup.StartupInfo.hStdInput = handles[0];
    startup.StartupInfo.hStdOutput = handles[1];
    startup.StartupInfo.hStdError = handles[2];
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(NULL, 2, 0, &size);
    startup.lpAttributeList = size ? malloc(size) : NULL;
    int ready = startup.lpAttributeList && InitializeProcThreadAttributeList(startup.lpAttributeList, 2, 0, &size);
    DWORD result = 1;
    PROCESS_INFORMATION child = {0};
    // Assign the job at creation. Killing the wrapper between CreateProcess
    // and a later assignment would otherwise orphan a suspended engine.
    HANDLE job = CreateJobObjectW(NULL, NULL);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (job && SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)) &&
        ready && UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
        &job, sizeof(job), NULL, NULL) && UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
        handles, sizeof(handles), NULL, NULL) && CreateProcessW(image, command, NULL, NULL, TRUE,
        CREATE_SUSPENDED | CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT, NULL, NULL, &startup.StartupInfo, &child)) {
        if (reserve_low_addresses(child.hProcess) && ResumeThread(child.hThread) != (DWORD)-1) {
            WaitForSingleObject(child.hProcess, INFINITE);
            GetExitCodeProcess(child.hProcess, &result);
        } else {
            TerminateProcess(child.hProcess, 1);
        }
        CloseHandle(child.hThread);
        CloseHandle(child.hProcess);
    }
    if (job) CloseHandle(job);
    if (ready) DeleteProcThreadAttributeList(startup.lpAttributeList);
    free(startup.lpAttributeList);
    for (int i = 0; i < 3; ++i) if (handles[i] != INVALID_HANDLE_VALUE) CloseHandle(handles[i]);
    free(command);
    return (int)result;
}
