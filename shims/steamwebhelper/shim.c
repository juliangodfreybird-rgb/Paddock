/*
 * Paddock steamwebhelper shim.
 *
 * Steam's embedded Chromium (steamwebhelper.exe) paints a black window under
 * Wine on macOS: its renderer presents across process boundaries, which the
 * Wine Mac driver / DXMT cannot do (DXMT issue #141). Running Chromium as a
 * single CPU-rasterised process avoids that path.
 *
 * Install layout (done by BottleKit):
 *     steamwebhelper.exe       <- this shim
 *     steamwebhelper_real.exe  <- Valve's original
 *
 * The shim launches steamwebhelper_real.exe from its own directory with
 * PADDOCK_FLAGS inserted before Steam's original arguments, waits for it, and
 * returns its exit code.
 */
#define UNICODE
#define _UNICODE
#include <windows.h>
#include <wchar.h>

static const wchar_t PADDOCK_FLAGS[] = L"--disable-gpu --single-process";
static const char paddock_marker[] __attribute__((used)) = "PADDOCK-STEAMWEBHELPER-SHIM-v1";

/* Returns a pointer just past argv[0] in the raw command line. */
static const wchar_t *skip_program_name(const wchar_t *cmd) {
    if (*cmd == L'"') {
        cmd++;
        while (*cmd && *cmd != L'"') cmd++;
        if (*cmd == L'"') cmd++;
    } else {
        while (*cmd && *cmd != L' ' && *cmd != L'\t') cmd++;
    }
    while (*cmd == L' ' || *cmd == L'\t') cmd++;
    return cmd;
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, LPWSTR unused, int show) {
    (void)inst; (void)prev; (void)unused; (void)show;

    wchar_t self[MAX_PATH];
    DWORD n = GetModuleFileNameW(NULL, self, MAX_PATH);
    if (n == 0 || n >= MAX_PATH) return 1;
    wchar_t *slash = wcsrchr(self, L'\\');
    if (!slash) return 1;
    slash[1] = L'\0';

    wchar_t real[MAX_PATH];
    if (_snwprintf(real, MAX_PATH, L"%lssteamwebhelper_real.exe", self) < 0) return 1;

    const wchar_t *rest = skip_program_name(GetCommandLineW());
    size_t len = wcslen(real) + wcslen(PADDOCK_FLAGS) + wcslen(rest) + 8;
    wchar_t *cmdline = (wchar_t *)HeapAlloc(GetProcessHeap(), 0, len * sizeof(wchar_t));
    if (!cmdline) return 1;
    _snwprintf(cmdline, len, L"\"%ls\" %ls %ls", real, PADDOCK_FLAGS, rest);

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof si);
    si.cb = sizeof si;
    ZeroMemory(&pi, sizeof pi);

    if (!CreateProcessW(real, cmdline, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) {
        HeapFree(GetProcessHeap(), 0, cmdline);
        return (int)GetLastError();
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 1;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    HeapFree(GetProcessHeap(), 0, cmdline);
    return (int)code;
}
