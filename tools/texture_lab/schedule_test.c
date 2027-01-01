/* Test Wine's dynamic scheduler inside an isolated x64 Wine prefix.
 * Link with kernel32 and user32. No Bambu Scan data, devices or network required. */
#include <windows.h>

static void (__cdecl *fork_team)(BOOL, int, void (__cdecl *)(void), ...);
static void (__cdecl *init_loop)(unsigned, unsigned, unsigned, int, unsigned);
static int (__cdecl *next_chunk)(unsigned *, unsigned *);
static void (__cdecl *set_threads)(int);
static int (__cdecl *get_threads)(void);
static int (__cdecl *get_id)(void);

enum { N = 521, ROUNDS = 128, TASKS = 178615 };
static LONG seen[ROUNDS][N], errors;
static int workers;
static unsigned totals[32][16];

static void __cdecl serial_child(void)
{
    unsigned a, b, i = 0;
    init_loop(0x42, 0, 6, 1, 1);
    while (next_chunk(&a, &b))
        if (a != b || a != i++) ExitProcess(11);
    if (i != 7) ExitProcess(12);
}

/* Deliberately leave out barriers. A late worker may observe a newer generation. */
static void __cdecl verify(void)
{
    if (get_threads() != workers) ExitProcess(13);
    for (unsigned r = 0; r < ROUNDS; ++r) {
        unsigned count = 1 + (r * 173u + 520u) % N;
        unsigned chunk = 1 + r % 9, step = 2 + r % 5, last = (count - 1) * step + 1;
        unsigned down = r & 1, guided = r & 2, a, b;
        if (!get_id() && r % 17 == 0) Sleep(1);
        init_loop((down ? 0 : 0x40) | (guided ? 3 : 2),
                  down ? last : 0, down ? 0 : last, step, chunk);
        while (next_chunk(&a, &b)) {
            if (a > last || b > last) ExitProcess(14);
            unsigned start = down ? last - a : a, end = down ? last - b : b;
            if (start > end || start % step || (end != last && end % step)) ExitProcess(15);
            unsigned n = (end - start) / step + 1;
            if (!guided && (n > chunk || (n < chunk && end != last))) ExitProcess(16);
            if (!start && r % 13 == 0) fork_team(FALSE, 0, serial_child);
            for (unsigned i = start / step; i <= end / step; ++i)
                if (InterlockedIncrement(&seen[r][i]) != 1) InterlockedIncrement(&errors);
        }
    }
}

static void __cdecl measure(void)
{
    unsigned a, b, sum = 0;
    init_loop(0x42, 0, TASKS - 1, 1, 1);
    while (next_chunk(&a, &b)) {
        if (a != b) ExitProcess(17);
        sum += a;
    }
    totals[get_id()][0] = sum;
}

void mainCRTStartup(void)
{
    HMODULE m = LoadLibraryW(L"vcomp.dll");
    if (!m) ExitProcess(1);
#define RESOLVE(var, name) do { var = (__typeof__(var))GetProcAddress(m, name); if (!var) ExitProcess(2); } while (0)
    RESOLVE(fork_team, "_vcomp_fork");
    RESOLVE(init_loop, "_vcomp_for_dynamic_init");
    RESOLVE(next_chunk, "_vcomp_for_dynamic_next");
    RESOLVE(set_threads, "omp_set_num_threads");
    RESOLVE(get_threads, "omp_get_num_threads");
    RESOLVE(get_id, "omp_get_thread_num");
    const int team_sizes[] = {1, 2, 12, 30};
    LARGE_INTEGER freq, start, end;
    QueryPerformanceFrequency(&freq);
    for (unsigned k = 0; k < sizeof(team_sizes) / sizeof(team_sizes[0]); ++k) {
        set_threads(workers = team_sizes[k]);
        fork_team(TRUE, 0, verify);
        for (unsigned r = 0; r < ROUNDS; ++r) {
            unsigned count = 1 + (r * 173u + 520u) % N;
            for (unsigned i = 0; i < N; ++i) {
                if (seen[r][i] != (LONG)(i < count)) ExitProcess(18);
                seen[r][i] = 0;
            }
        }
        if (errors) ExitProcess(19);
        for (int j = 0; j < 4; ++j) {
            QueryPerformanceCounter(&start);
            fork_team(TRUE, 0, measure);
            QueryPerformanceCounter(&end);
            unsigned sum = 0;
            for (int i = 0; i < workers; ++i) sum += totals[i][0];
            if (sum != (unsigned)((ULONGLONG)TASKS * (TASKS - 1) / 2)) ExitProcess(20);
            if (j) {
                char buf[128];
                DWORD written;
                int n = wsprintfA(buf, "%d,%d,%lu\n", workers, j,
                                  (DWORD)((end.QuadPart - start.QuadPart) * 1000000 / freq.QuadPart));
                if (!WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), buf, n, &written, NULL)) ExitProcess(21);
            }
        }
    }
    ExitProcess(0);
}
