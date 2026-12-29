// Function-level tests of the x86_64 Unix side. All IPC stays in a temporary
// directory and one test process. No Wine, device, or graphics workload.
#include <dlfcn.h>
#include <stdatomic.h>
#include <time.h>
#include "cudart_unixlib.h"
#include "bambuscan_unix_ipc.h"

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "line %d: %s failed\n", __LINE__, #x); exit(1); } } while (0)
enum { N_STREAMS = 3, WORKERS = N_STREAMS + 2, REQUESTS = 256, BATCHES = 12, IPC_REPS = 500, CACHE_REPS = 50000 };
typedef int (*entry)(void *);
static const entry *api;
static int listener;
static atomic_int ready, start, testing;
static unsigned per_stream[N_STREAMS], devices, queries;
static unsigned uncontended_device, uncontended_stream, inits;
static const uint32_t outcomes[] = {
    BS_OK, BS_ERR_INVALID_ARGUMENT, BS_ERR_OUT_OF_MEMORY, BS_ERR_NOT_FOUND,
    BS_ERR_NOT_SUPPORTED, BS_ERR_UNSUPPORTED_PTX, BS_ERR_COMPILE_FAILED, BS_ERR_IO
};
static const int cuda_codes[] = {0, 1, 2, 600, 801, 98, 98, 999};
static const BsInitResp profile = {
    .total_unified_mem_bytes = 4096, .free_unified_mem_bytes = 2048,
    .max_threadgroup_mem_bytes = 16384, .max_threads_per_threadgroup = 512,
    .simd_width = 32, .supports_metal3 = 1, .gpu_core_count = 8,
    .device_name = "offline-bridge-test"
};

static void *respond(void *unused) {
    (void)unused;
    int fd = accept(listener, NULL, NULL);
    CHECK(fd >= 0);
    uint64_t serial = 0;
    for (;;) {
        BsMsgHeader h;
        CHECK(!bs_ipc_read_exact(fd, &h, sizeof h));
        CHECK(h.magic == BAMBUSCAN_PROTOCOL_MAGIC && h.version == BAMBUSCAN_PROTOCOL_VERSION);
        CHECK(h.request_id == ++serial && !h.flags && !h.status);
        BsInitResp reply = profile;
        int stress = atomic_load(&testing);
        if (h.cmd == BS_CMD_INIT) {
            CHECK(!h.payload_size);
            // First init fails. The third request tests cached memory-info fallback.
            inits++;
            if (inits == 1 || inits == 3) {
                h.status = BS_ERR_IO;
            } else {
                if (inits > 3) reply.free_unified_mem_bytes = 1024;
                h.payload_size = sizeof reply;
            }
            if (stress) queries++;
        } else if (h.cmd == BS_CMD_DEVICE_SYNC) {
            CHECK(!h.payload_size);
            if (stress) h.status = outcomes[devices++ % 8];
            else uncontended_device++;
        } else if (h.cmd == BS_CMD_STREAM_SYNC) {
            BsStreamOpReq req;
            CHECK(h.payload_size == sizeof req && !bs_ipc_read_exact(fd, &req, sizeof req));
            h.payload_size = 0;
            if (stress) {
                unsigned slot = (unsigned)(req.stream_id >> 32);
                unsigned seq = (unsigned)req.stream_id;
                CHECK(slot >= 1 && slot <= N_STREAMS && seq == per_stream[slot-1]++);
                h.status = outcomes[(slot + seq) % 8];
            } else {
                CHECK(req.stream_id == 17);
                uncontended_stream++;
            }
        } else {
            BsClientResetReq end;
            CHECK(h.cmd == BS_CMD_CLIENT_RESET && h.payload_size == sizeof end);
            CHECK(!bs_ipc_read_exact(fd, &end, sizeof end));
            CHECK(end.reset_modules == 1 && end.reserved == 0);
            h.payload_size = 0;
        }
        CHECK(!bs_ipc_write_full(fd, &h, sizeof h));
        if (h.payload_size) CHECK(!bs_ipc_write_full(fd, &reply, sizeof reply));
        if (h.cmd == BS_CMD_CLIENT_RESET) break;
    }
    close(fd);
    return NULL;
}

static void init_client(int status) {
    CudartInitArgs a = {.cuda_err = -1};
    CHECK(!api[CUDART_UNIX_INIT](&a) && a.cuda_err == status);
    if (status) return;
    CHECK(a.total_global_mem == 4096 && a.free_global_mem == 2048);
    CHECK(a.mp_count == 8 && a.simd_width == 32 && a.supports_metal3 == 1);
    CHECK(a.max_threads_per_block == 512 && a.max_threadgroup_mem == 16384);
    CHECK(!strcmp(a.device_name, profile.device_name));
}

static void memory_info(uint64_t expected) {
    CudartMemInfoArgs a = {.cuda_err = -1};
    CHECK(!api[CUDART_UNIX_MEM_INFO](&a));
    CHECK(a.cuda_err == 0 && a.free_bytes == expected && a.total_bytes == 4096);
}

static void sync_check(int method, uint64_t stream, int expected) {
    CudartStreamArgs a = {.stream_handle = stream, .cuda_err = -1};
    CHECK(!api[method](&a));
    CHECK(a.cuda_err == expected && a.stream_handle == stream);
}

static void *worker(void *arg) {
    const unsigned id = *(unsigned *)arg;
    atomic_fetch_add(&ready, 1);
    while (!atomic_load(&start)) usleep(50);
    for (unsigned i = 0; i < REQUESTS; i++) {
        if (id == 0) sync_check(CUDART_UNIX_DEVICE_SYNC, 0, cuda_codes[i % 8]);
        else if (id <= N_STREAMS) {
            uint64_t tag = ((uint64_t)id << 32) | i;
            sync_check(CUDART_UNIX_STREAM_SYNC, tag, cuda_codes[(id + i) % 8]);
        } else memory_info(1024);
    }
    return NULL;
}

static void check_concurrent(void) {
    pthread_t handles[WORKERS];
    unsigned ids[WORKERS];
    atomic_store(&testing, 1);
    for (unsigned w = 0; w < WORKERS; w++) {
        ids[w] = w;
        CHECK(!pthread_create(&handles[w], NULL, worker, &ids[w]));
    }
    while (atomic_load(&ready) < WORKERS) usleep(50);
    atomic_store(&start, 1);
    for (unsigned w = 0; w < WORKERS; w++) CHECK(!pthread_join(handles[w], NULL));
    atomic_store(&testing, 0);
}

static void time_uncontended(void) {
    const char *names[] = {"init_cached", "device", "stream", "memory"};
    // Exclude batch zero from the samples. Rotate the four cases between batches.
    for (int batch = 0; batch <= BATCHES; batch++) {
        for (int offset = 0; offset < 4; offset++) {
            int op = (batch + offset) % 4, count = op ? IPC_REPS : CACHE_REPS;
            uint64_t before = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            for (int i = 0; i < count; i++) {
                switch (op) {
                    case 0: init_client(0); break;
                    case 1: sync_check(CUDART_UNIX_DEVICE_SYNC, 0, 0); break;
                    case 2: sync_check(CUDART_UNIX_STREAM_SYNC, 17, 0); break;
                    case 3: memory_info(1024); break;
                }
            }
            double elapsed = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - before);
            if (batch) printf("%s,%d,%d,%.3f\n", names[op], batch, count, elapsed / count);
        }
    }
}

int main(int argc, char **argv) {
    CHECK(argc == 2);
    alarm(35);
    struct sockaddr_un addr = { .sun_family = AF_UNIX, .sun_path = "./regression.sock" };
    CHECK(!setenv("BAMBUSCAN_ENGINE_SOCK", addr.sun_path, 1));
    CHECK(!setenv("BAMBUSCAN_REQUIRE_PRECOMPILED", "1", 1));
    CHECK(!unsetenv("BAMBUSCAN_ENGINE_BIN"));
    listener = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(listener >= 0 && !bind(listener, (struct sockaddr *)&addr, sizeof addr) && !listen(listener, 1));
    void *library = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!library) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    api = (const entry *)dlsym(library, "__wine_unix_call_funcs");
    CHECK(api);
    for (int i = 0; i <= CUDART_UNIX_ARRAY_GET_INFO; i++) CHECK(api[i]);
    pthread_t service;
    CHECK(!pthread_create(&service, NULL, respond, NULL));
    init_client(3);     // failed connection to the simulated device
    init_client(0);     // retry succeeds
    init_client(0);     // cached
    memory_info(2048);  // transient IPC error, returns initial values
    memory_info(1024);  // first fresh response
    check_concurrent();
    time_uncontended();
    CHECK(!api[CUDART_UNIX_SHUTDOWN](NULL));
    CHECK(!pthread_join(service, NULL));
    CHECK(devices == REQUESTS && queries == REQUESTS);
    for (unsigned i = 0; i < N_STREAMS; i++) CHECK(per_stream[i] == REQUESTS);
    CHECK(inits == 4 + REQUESTS + (BATCHES + 1) * IPC_REPS);
    CHECK(uncontended_device == 1 + (BATCHES + 1) * IPC_REPS);
    CHECK(uncontended_stream == (BATCHES + 1) * IPC_REPS);
    CHECK(!close(listener) && !unlink(addr.sun_path));
    CHECK(!dlclose(library));
    return 0;
}
