// Synthetic IPC only. Exercise the public Unixlib ABI with no Wine or Metal.
#include <dlfcn.h>
#include <stdatomic.h>
#include <time.h>
#include "cudart_unixlib.h"
#include "bambuscan_unix_ipc.h"

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "line %d: %s failed\n", __LINE__, #x); exit(1); } } while (0)
enum { WORKERS = 4, CYCLES = 32, REPS = 6, IDLE = 50000, DELAY_US = 6000 };
enum { NORMAL, BAD_INIT, SHORT_INIT, DROP_INIT, LIVE, DROP_SYNC, ERR_SYNC, HOLD_RESET, DELAY };
static const uint64_t total_base = UINT64_C(0x1122334400000000);
static const uint64_t stream_id = UINT64_C(0x123400000056);
typedef int (*entry)(void *);
static const entry *api;
static int listener;
static atomic_int next_action, phase, stopping, go, started, returned, done;
static unsigned inits, resets, full_resets, devices, streams, connections;
static unsigned expected_inits, expected_resets, expected_full, expected_devices, expected_streams;

static uint64_t tick(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static BsInitResp profile(unsigned gen) {
    BsInitResp p = {
        .total_unified_mem_bytes = total_base + gen, .free_unified_mem_bytes = 88000 + gen,
        .max_threadgroup_mem_bytes = 16000 + gen, .max_threads_per_threadgroup = 512 + gen,
        .simd_width = gen % 2 ? 0 : 16, .gpu_core_count = gen % 2 ? 0 : 24,
        .supports_metal3 = gen % 2
    };
    if (gen % 3 == 0) memset(p.device_name, 'X', sizeof(p.device_name) - 1);
    if (gen % 3 == 1) snprintf(p.device_name, sizeof(p.device_name), "offline-%u", gen);
    return p;
}

static void check_init(const CudartInitArgs *a, unsigned gen, int error, int fill) {
    CudartInitArgs expected;
    memset(&expected, fill, sizeof expected);
    expected.cuda_err = error;
    if (!error) {
        BsInitResp p = profile(gen);
        expected.total_global_mem = p.total_unified_mem_bytes;
        expected.free_global_mem = p.free_unified_mem_bytes;
        expected.max_threadgroup_mem = p.max_threadgroup_mem_bytes;
        expected.max_threads_per_block = p.max_threads_per_threadgroup;
        expected.simd_width = p.simd_width ? p.simd_width : 32;
        expected.mp_count = p.gpu_core_count ? p.gpu_core_count : 10;
        expected.supports_metal3 = p.supports_metal3;
        strcpy(expected.device_name, p.device_name);
    }
    // Also check unmodified tail bytes in the caller's buffer.
    CHECK(!memcmp(a, &expected, sizeof(*a)));
}

static void *service(void *unused) {
    (void)unused;
    uint64_t req = 0;
    int fd = -1;
    for (;;) {
        if (fd < 0) {
            fd = accept(listener, NULL, NULL);
            CHECK(fd >= 0);
            connections++;
        }
        BsMsgHeader h;
        CHECK(!bs_ipc_read_exact(fd, &h, sizeof(h)));
        CHECK(h.magic == BAMBUSCAN_PROTOCOL_MAGIC && h.version == BAMBUSCAN_PROTOCOL_VERSION);
        CHECK(h.request_id == ++req && !h.status && !h.flags);
        BsInitResp reply = profile(resets + 1);
        int close_after = 0;
        int action = atomic_exchange(&next_action, NORMAL);
        if (h.cmd == BS_CMD_INIT) {
            CHECK(h.payload_size == 0);
            inits++;
            if (action == DROP_INIT) { close(fd); fd = -1; continue; }
            if (action == BAD_INIT) h.status = BS_ERR_IO;
            else if (action == SHORT_INIT) h.payload_size = sizeof(reply) - 1;
            else {
                CHECK(action == NORMAL || action == LIVE);
                if (action == LIVE) reply.free_unified_mem_bytes = 777;
                h.payload_size = sizeof(reply);
            }
        } else if (h.cmd == BS_CMD_DEVICE_SYNC || h.cmd == BS_CMD_STREAM_SYNC) {
            if (h.cmd == BS_CMD_DEVICE_SYNC) {
                CHECK(!h.payload_size);
                devices++;
            } else {
                BsStreamOpReq s;
                CHECK(h.payload_size == sizeof s && !bs_ipc_read_exact(fd,&s,sizeof s));
                CHECK(s.stream_id == stream_id);
                streams++;
                h.payload_size = 0;
            }
            if (action == DROP_SYNC) { close(fd); fd = -1; continue; }
            if (action == ERR_SYNC) h.status = BS_ERR_INVALID_ARGUMENT;
            else if (action == DELAY || action == HOLD_RESET) {
                atomic_store(&phase, 1);
                while (atomic_load(&phase) != 2) usleep(10);
                if (action == DELAY) usleep(DELAY_US);
            } else CHECK(action == NORMAL);
        } else {
            BsClientResetReq reset;
            CHECK(h.cmd == BS_CMD_CLIENT_RESET && action == NORMAL);
            CHECK(h.payload_size == sizeof reset && !bs_ipc_read_exact(fd,&reset,sizeof reset));
            CHECK(reset.reset_modules <= 1 && !reset.reserved);
            h.payload_size = 0;
            close_after = reset.reset_modules;
            full_resets += close_after;
            resets++;
        }
        CHECK(!bs_ipc_write_full(fd, &h, sizeof h));
        if (h.payload_size) CHECK(!bs_ipc_write_full(fd, &reply, h.payload_size));
        if (close_after) {
            close(fd);
            fd = -1;
            if (atomic_load(&stopping)) break;
        }
    }
    return NULL;
}

static void init_check(unsigned gen, int error, int fill) {
    CudartInitArgs a;
    memset(&a,fill,sizeof a);
    CHECK(!api[CUDART_UNIX_INIT](&a));
    check_init(&a, gen, error, fill);
}

static void memory_live(unsigned gen) {
    CudartMemInfoArgs a = {.cuda_err = -1};
    atomic_store(&next_action, LIVE);
    CHECK(!api[CUDART_UNIX_MEM_INFO](&a));
    CHECK(!a.cuda_err && a.free_bytes == 777 && a.total_bytes == total_base + gen);
    expected_inits++;
}

static void sync_check(int op, int error) {
    CudartStreamArgs s = {.stream_handle = stream_id, .cuda_err = -1};
    CHECK(!api[op](&s) && s.cuda_err == error && s.stream_handle == stream_id);
}

static void *perform(void *arg) {
    int op = *(const int *)arg;
    if (op == CUDART_UNIX_SHUTDOWN || op == CUDART_UNIX_DEVICE_RESET)
        CHECK(!api[op](NULL));
    else sync_check(op,0);
    return NULL;
}

static pthread_t held(int *op, int action) {
    atomic_store(&phase,0);
    atomic_store(&next_action,action);
    pthread_t t;
    CHECK(!pthread_create(&t, NULL, perform, op));
    while (!atomic_load(&phase)) usleep(10);
    return t;
}

static void *pending_init(void *arg) {
    atomic_store(&started,1);
    init_check(*(unsigned *)arg,0,0xba);
    atomic_store(&returned,1);
    return NULL;
}

static void test_reset(int op) {
    unsigned gen = expected_resets + 2;
    pthread_t reset = held(&op, HOLD_RESET), reader;
    atomic_store(&started,0);
    atomic_store(&returned,0);
    CHECK(!pthread_create(&reader, NULL, pending_init, &gen));
    while (!atomic_load(&started)) usleep(10);
    usleep(10000);
    CHECK(!atomic_load(&returned)); // cache must already be invalid during reset's first flush
    atomic_store(&phase,2);
    CHECK(!pthread_join(reset,NULL) && !pthread_join(reader,NULL));
    expected_devices++;
    expected_resets++;
    expected_full += op == CUDART_UNIX_SHUTDOWN;
    expected_inits++;
    init_check(gen,0,0xa5);
}

static void *hammer(void *arg) {
    int fill = *(int *)arg;
    atomic_fetch_add(&started,1);
    while (!atomic_load(&go)) usleep(10);
    unsigned previous = 0;
    do {
        CudartInitArgs a;
        memset(&a,fill,sizeof a);
        CHECK(!api[CUDART_UNIX_INIT](&a) && !a.cuda_err);
        unsigned gen = (unsigned)(a.total_global_mem - total_base);
        CHECK(gen >= 3 && gen <= CYCLES + 3 && gen >= previous);
        check_init(&a, gen, 0, fill);
        previous = gen;
    } while (!atomic_load(&done));
    return NULL;
}

static void regression(void) {
    // Never publish failures. Test bad status, truncated payload and broken IPC.
    for (int i = BAD_INIT; i <= DROP_INIT; i++) {
        atomic_store(&next_action,i);
        init_check(0,3,0xbb);
        expected_inits++;
    }
    init_check(1,0,0xff);
    expected_inits++;
    init_check(1,0,0x55);
    memory_live(1);
    init_check(1,0,0xcc);
    // A failed sync does not invalidate upstream's g_initialized.
    atomic_store(&next_action,DROP_SYNC);
    sync_check(CUDART_UNIX_DEVICE_SYNC,719);
    expected_devices++;
    init_check(1,0,0x44);
    memory_live(1);
    atomic_store(&next_action,ERR_SYNC);
    sync_check(CUDART_UNIX_STREAM_SYNC,1);
    expected_streams++;
    test_reset(CUDART_UNIX_DEVICE_RESET);
    test_reset(CUDART_UNIX_SHUTDOWN);

    atomic_store(&started,0);
    pthread_t readers[WORKERS];
    int fills[WORKERS];
    for (int j=0; j<WORKERS; j++) {
        fills[j] = 110+j;
        CHECK(!pthread_create(&readers[j],NULL,hammer,&fills[j]));
    }
    while (atomic_load(&started)!=WORKERS) usleep(10);
    atomic_store(&go,1);
    for (int i=0; i<CYCLES; i++) {
        int full = i%2;
        CHECK(!api[full ? CUDART_UNIX_SHUTDOWN : CUDART_UNIX_DEVICE_RESET](NULL));
        expected_full += full;
        expected_devices++;
        expected_resets++;
        init_check(expected_resets+1,0,0x88);
        expected_inits++;
    }
    atomic_store(&done,1);
    for (int j=0; j<WORKERS; j++) CHECK(!pthread_join(readers[j],NULL));
}

// One synchronization holds the bridge lock. Server delay starts only after
// the calling thread confirms the server received the request.
static void measure(const char *label,int block) {
    unsigned gen = expected_resets + 1;
    const char *names[] = {"idle_init","device_init","stream_init","device_meminfo","stream_meminfo"};
    for (int i=0; i<=REPS; i++) for (int k=0; k<5; k++) {
        int method = (k+i)%5;
        int count = method == 0 ? IDLE : 1;
        uint64_t elapsed, sync_elapsed = 0;
        if (!method) {
            CudartInitArgs a = {0};
            uint64_t start = tick();
            for (int j=0;j<count;j++) CHECK(!api[CUDART_UNIX_INIT](&a));
            elapsed = tick() - start;
            check_init(&a,gen,0,0);
        } else {
            int op = method % 2 ? CUDART_UNIX_DEVICE_SYNC : CUDART_UNIX_STREAM_SYNC;
            pthread_t t = held(&op, DELAY);
            if (op == CUDART_UNIX_DEVICE_SYNC) expected_devices++; else expected_streams++;
            CudartInitArgs init;
            memset(&init,0xda,sizeof init);
            CudartMemInfoArgs info = {.cuda_err = -1};
            if (method > 2) atomic_store(&next_action,LIVE);
            uint64_t pair_start = tick();
            atomic_store(&phase,2);
            uint64_t start = tick();
            int status = method <= 2 ? api[CUDART_UNIX_INIT](&init) : api[CUDART_UNIX_MEM_INFO](&info);
            elapsed = tick() - start;
            CHECK(!pthread_join(t,NULL));
            sync_elapsed = tick() - pair_start;
            CHECK(!status);
            if (method <= 2) check_init(&init,gen,0,0xda);
            else {
                expected_inits++;
                CHECK(!info.cuda_err && info.free_bytes == 777 && info.total_bytes == total_base + gen);
            }
            CHECK(sync_elapsed >= DELAY_US*1000ull);
        }
        if (i) printf("%s,%d,%s,%d,%d,%.3f,%llu\n", label,block,names[method],i,count,
                      (double)elapsed / count,(unsigned long long)sync_elapsed);
    }
}

int main(int argc,char **argv) {
    CHECK(argc==4);
    alarm(35);
    struct sockaddr_un a = {.sun_family=AF_UNIX,.sun_path="./init-test.sock"};
    CHECK(!setenv("BAMBUSCAN_ENGINE_SOCK",a.sun_path,1));
    CHECK(!setenv("BAMBUSCAN_REQUIRE_PRECOMPILED","1",1));
    CHECK(!unsetenv("BAMBUSCAN_ENGINE_BIN"));
    CHECK(!unsetenv("BAMBUSCAN_CUDA_TRACE"));
    listener = socket(AF_UNIX,SOCK_STREAM,0);
    CHECK(listener >= 0 && !bind(listener,(struct sockaddr *)&a,sizeof(a)) && !listen(listener,2));
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) fprintf(stderr,"%s\n",dlerror());
    CHECK(lib);
    api = (const entry *)dlsym(lib,"__wine_unix_call_funcs");
    CHECK(api);
    pthread_t svc;
    CHECK(!pthread_create(&svc,NULL,service,NULL));
    regression();
    if (atoi(argv[3])) measure(argv[2],atoi(argv[3]));
    atomic_store(&stopping,1);
    CHECK(!api[CUDART_UNIX_SHUTDOWN](NULL));
    expected_devices++; expected_resets++; expected_full++;
    CHECK(!pthread_join(svc,NULL));
    CHECK(inits == expected_inits && devices == expected_devices && streams == expected_streams);
    CHECK(resets == expected_resets && full_resets == expected_full);
    CHECK(connections == expected_full + 2); // initial + two dropped replies + full resets except last
    CHECK(!close(listener) && !unlink(a.sun_path) && !dlclose(lib));
    fprintf(stderr,"PASS %s block %s: %u init, %u device, %u stream, %u reset, %u connections\n",
            argv[2],argv[3],inits,devices,streams,resets,connections);
    return 0;
}
