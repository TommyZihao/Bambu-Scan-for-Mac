/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Compile the original and patched Wine functions with identical synthetic
 * Mach and sysctl inputs. No Wine processes, hardware probes or scanner data.
 */
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if !defined(__APPLE__) || !defined(__x86_64__)
#error Test the macOS x86_64 path
#endif

typedef unsigned long long ULONGLONG;
typedef struct {
    struct { uint64_t QuadPart; } IdleTime;
    uint32_t AvailablePages, TotalCommittedPages, TotalCommitLimit;
} SYSTEM_PERFORMANCE_INFORMATION;
typedef unsigned host_name_port_t, mach_msg_type_number_t;
typedef uint64_t vm_size_t;
typedef struct { uint32_t free_count, inactive_count; } vm_statistics64_data_t;
typedef struct { uint64_t max_mem; } host_basic_info_data_t;
struct xsw_usage { uint64_t xsu_total, xsu_avail; };
struct host_cpu_load_info { uint32_t cpu_ticks[1]; };
static const unsigned page_size = 4096;
#define GiB (1ULL << 30)
static uint64_t ram = 48 * GiB;
static uint64_t host_page = 16384;
static uint64_t free_bytes = 6 * GiB, inactive_bytes = 10 * GiB;
static int no_ram, no_stats, no_swap, no_page;
static struct xsw_usage swap_info = {16 * GiB, 4 * GiB};

#define HAVE_MACH_MACH_H 1
#define CTL_HW 1
#define CTL_VM 2
#define HW_MEMSIZE 3
#define HW_PHYSMEM 4
#define HW_USERMEM 5
#define VM_SWAPUSAGE 6
#define HOST_CPU_LOAD_INFO_COUNT 7
#define HOST_VM_INFO64_COUNT 8
#define HOST_BASIC_INFO_COUNT 9
#define KERN_SUCCESS 0
#define CPU_STATE_IDLE 0
#define mach_host_self() 1
#define mach_port_deallocate(task, host) ((void)(host))
#define WARN(...) ((void)0)
#define host_statistics(h, what, data, count) \
    ((void)(count), load_info.cpu_ticks[0] = 127, KERN_SUCCESS)
#define host_page_size(h, out) (*(out) = host_page, no_page)
#define sysconf(what) (host_page)
#define host_statistics64(h, what, data, count) \
    ((void)(count), vm_stat.free_count = free_bytes / host_page, \
     vm_stat.inactive_count = inactive_bytes / host_page, no_stats)
#define host_info(h, what, data, count) \
    ((void)(count), info.max_mem = ram, KERN_SUCCESS)
#define sysctl(mib, n, dst, size, unused, len) fake_sysctl(mib, dst, size)
static int fake_sysctl(const int *mib, void *dst, size_t *size)
{
    switch (mib[1]) {
    case HW_MEMSIZE:
        assert(mib[0] == CTL_HW && *size == sizeof(ram));
        memcpy(dst, &ram, sizeof(ram));
        return no_ram;
    case VM_SWAPUSAGE:
        assert(mib[0] == CTL_VM && *size == sizeof(swap_info));
        memcpy(dst, &swap_info, sizeof(swap_info));
        return no_swap;
    case HW_USERMEM:
        assert(mib[0] == CTL_HW && *size == sizeof(uint32_t));
        *(uint32_t *)dst = GiB;
        return 0;
    default:
        return -1;
    }
}
#define get_performance_info baseline
#include "before.inc"
#undef get_performance_info
#include "after.inc"

static unsigned cases;
static void check(const char *value, int active)
{
    SYSTEM_PERFORMANCE_INFORMATION old, now;
    if (value) assert(!setenv("S1_PHYSICAL_BUDGET", value, 1));
    else assert(!unsetenv("S1_PHYSICAL_BUDGET"));
    baseline(&old);
    get_performance_info(&now);
    assert(now.IdleTime.QuadPart == old.IdleTime.QuadPart);
    assert(now.IdleTime.QuadPart == 12700000ULL);
    if (active) {
        assert(now.AvailablePages == 12 * GiB / page_size);
        assert(now.TotalCommittedPages == 36 * GiB / page_size);
        assert(now.TotalCommitLimit == 48 * GiB / page_size + 1);
    } else {
        assert(!memcmp(&old, &now, sizeof(old)));
    }
    cases++;
}
int main(void)
{
    const char *off[] = {NULL, "", "0", "true", "01", "1 ", " 1", "11"};
    for (host_page = 4096; host_page <= 16384; host_page *= 4) {
        SYSTEM_PERFORMANCE_INFORMATION old;
        baseline(&old);
        assert(old.AvailablePages == 16 * GiB / page_size);
        assert(old.TotalCommittedPages == 44 * GiB / page_size);
        assert(old.TotalCommitLimit == 64 * GiB / page_size);
        for (unsigned i = 0; i < sizeof(off)/sizeof(*off); i++) check(off[i], 0);
        check("1", 1);
        no_ram = 1; check("1", 0); no_ram = 0;
        no_stats = 1; check("1", 0); no_stats = 0;
        no_swap = 1; check("1", 1); check(NULL, 0); no_swap = 0;
        no_page = 1; check("1", 1); no_page = 0;
        inactive_bytes = 43 * GiB; check("1", 0); inactive_bytes = 10 * GiB;
    }
    printf("Synthetic Wine system-information checks: %u passed.\n", cases);
    return 0;
}
