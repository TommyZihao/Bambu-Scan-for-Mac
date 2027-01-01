/* Offline benchmark only. Compile with macport's vcomp140.c and redirect
 * only omp_set_num_threads in vcomp140.def. Explicit parallel regions use
 * _vcomp_set_num_threads, which continues to go directly to Wine. */
#include "vcomp140.c"
__declspec(dllimport) void __cdecl omp_set_num_threads(int n);

/* An optional one-shot plan covers exactly eight calls in the test process.
 * A new trial needs a new nonzero four-digit identifier. Never wrap around. */
static int planned(const char *buf, int fallback)
{
    static volatile LONG state;
    unsigned id = 0;
    for (int i = 0; i < 4; i++) {
        if (buf[i] < '0' || buf[i] > '9') return fallback;
        id = id * 10 + buf[i] - '0';
    }
    if (!id) return fallback;
    int limits[8];
    for (unsigned i = 0; i < 8; i++) {
        char a = buf[4 + 2*i], b = buf[5 + 2*i];
        if (a < '1' || a > '3' || b < '0' || b > '9') return fallback;
        limits[i] = 10*(a-'0') + b-'0';
        if (limits[i] != 12 && limits[i] != 16 && limits[i] != 24 && limits[i] != 30)
            return fallback;
    }
    LONG old = InterlockedCompareExchange(&state, 0, 0);
    unsigned index = ((unsigned)old >> 4) == id ? old & 15 : 0;
    if (index >= 8 || id < ((unsigned)old >> 4)) return fallback;
    LONG next = (LONG)((id << 4) | (index + 1));
    return InterlockedCompareExchange(&state, next, old) == old ? limits[index] : fallback;
}

static int lab_request(int requested)
{
    if (requested != 30) return requested;
    HANDLE h = CreateFileW(L"D:\\phase.txt", GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return requested;
    char buf[21];
    DWORD n = 0;
    BOOL ok = ReadFile(h, buf, sizeof(buf), &n, NULL);
    CloseHandle(h);
    if (ok && n == 20) return planned(buf, requested);
    if (!ok || n != 2 || buf[0] != '1') return requested;
    if (buf[1] == '2') return 12;
    if (buf[1] == '6') return 16;
    return requested;
}

void __cdecl team_default(int requested)
{
    DWORD saved = GetLastError();
    int applied = lab_request(requested);
    SYSTEMTIME t;
    GetLocalTime(&t);
    HANDLE h = CreateFileW(L"D:\\omp.tsv", FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h != INVALID_HANDLE_VALUE) {
        char buf[128];
        DWORD written;
        int len = wsprintfA(buf, "%02d:%02d:%02d.%03d set %lu %d %d\n",
            t.wHour, t.wMinute, t.wSecond, t.wMilliseconds, GetCurrentThreadId(), requested, applied);
        WriteFile(h, buf, len, &written, NULL);
        CloseHandle(h);
    }
    SetLastError(saved);
    omp_set_num_threads(applied);
}
