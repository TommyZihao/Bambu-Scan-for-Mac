// Synthetic competition between two calls through the published Unix library ABI.
// A private in-process service implements just the protocol replies under test.
// No Wine, native engine, user files, GPU or scanner are used.
#include <dlfcn.h>
#include <stdatomic.h>
#include <time.h>
#include "cudart_unixlib.h"
#include "bambuscan_unix_ipc.h"

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "Line %d failed: %s\n", __LINE__, #expr); exit(1); } } while (0)
enum { BURST = 8, WAIT_US = 6000, ROUNDS = 24 };
typedef int (*op)(void *);
static const op *table;
static int listener;
static atomic_int phase;
static unsigned total_syncs, total_inits;
static const BsInitResp info = {
    .total_unified_mem_bytes = 2048,
    .free_unified_mem_bytes = 1024,
    .device_name = "IPC-test"
};

static double now_ms(void) {
    return (double)clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e6;
}
static void *service(void *unused) {
    (void)unused;
    int fd = accept(listener, NULL, NULL);
    CHECK(fd >= 0);
    for (;;) {
        BsMsgHeader h;
        CHECK(bs_ipc_read_exact(fd, &h, sizeof h) == 0);
        CHECK(h.magic == BAMBUSCAN_PROTOCOL_MAGIC && h.version == BAMBUSCAN_PROTOCOL_VERSION);
        uint8_t payload[64];
        CHECK(h.payload_size <= sizeof payload && !bs_ipc_read_exact(fd, payload, h.payload_size));
        h.status = BS_OK;
        h.payload_size = 0;
        if (h.cmd == BS_CMD_INIT) {
            h.payload_size = sizeof info;
            total_inits++;
        } else if (h.cmd == BS_CMD_DEVICE_SYNC || h.cmd == BS_CMD_STREAM_SYNC) {
            total_syncs++;
            int expected = 1;
            atomic_compare_exchange_strong(&phase, &expected, 2);
            usleep(WAIT_US);
        } else {
            CHECK(h.cmd == BS_CMD_CLIENT_RESET);
        }
        CHECK(!bs_ipc_write_full(fd, &h, sizeof h));
        if (h.payload_size) CHECK(!bs_ipc_write_full(fd, &info, sizeof info));
        if (h.cmd == BS_CMD_CLIENT_RESET) break;
    }
    close(fd);
    return NULL;
}
struct burst {
    int op_id;
    double ms;
};
static void *synchronize(void *arg) {
    struct burst *b = arg;
    CudartStreamArgs a = {0};
    double start = now_ms();
    for (int i = 0; i < BURST; i++)
        CHECK(table[b->op_id](&a) == 0 && a.cuda_err == 0);
    b->ms = now_ms() - start;
    return NULL;
}
static void read_device_info(void) {
    CudartMemInfoArgs a = {0};
    CHECK(!table[CUDART_UNIX_MEM_INFO](&a));
    CHECK(!a.cuda_err && a.free_bytes == info.free_unified_mem_bytes && a.total_bytes == info.total_unified_mem_bytes);
}
int main(int argc, char **argv) {
    CHECK(argc == 2);
    alarm(35);
    struct sockaddr_un addr = {0};
    addr.sun_family = AF_UNIX;
    strcpy(addr.sun_path, "./only-this-test.sock");
    CHECK(!setenv("BAMBUSCAN_ENGINE_SOCK", addr.sun_path, 1));
    CHECK(!setenv("BAMBUSCAN_REQUIRE_PRECOMPILED", "1", 1)); // prohibit spawning the actual engine
    CHECK(!unsetenv("BAMBUSCAN_ENGINE_BIN"));
    listener = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(listener >= 0 && !bind(listener, (struct sockaddr *)&addr, sizeof addr) && !listen(listener, 1));
    void *handle = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!handle) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    table = (const op *)dlsym(handle, "__wine_unix_call_funcs");
    CHECK(table != NULL);
    for (int i = 0; i <= CUDART_UNIX_ARRAY_GET_INFO; i++) CHECK(table[i] != NULL);
    pthread_t svc;
    CHECK(!pthread_create(&svc, NULL, service, NULL));
    CudartInitArgs init = {0};
    CHECK(!table[CUDART_UNIX_INIT](&init) && !init.cuda_err && !strcmp(init.device_name, info.device_name));
    for (int i = 0; i < 100; i++) read_device_info();
    for (int i = 0; i < ROUNDS; i++) {
        struct burst b = {.op_id = i%2 ? CUDART_UNIX_STREAM_SYNC : CUDART_UNIX_DEVICE_SYNC};
        atomic_store(&phase, 1);
        pthread_t sync;
        CHECK(!pthread_create(&sync, NULL, synchronize, &b));
        // The first sync is already holding the lock when the memory query enters.
        while (atomic_load(&phase) != 2) usleep(50);
        double t = now_ms();
        read_device_info();
        double elapsed = now_ms() - t;
        CHECK(!pthread_join(sync, NULL));
        printf("%s,%d,%.4f,%.4f\n", i%2 ? "stream" : "device", i+1, elapsed, b.ms);
    }
    CHECK(!table[CUDART_UNIX_SHUTDOWN](NULL));
    CHECK(!pthread_join(svc, NULL));
    CHECK(total_syncs == ROUNDS * BURST + 1 && total_inits == 1 + 100 + ROUNDS);
    close(listener);
    unlink(addr.sun_path);
    dlclose(handle);
    return 0;
}
