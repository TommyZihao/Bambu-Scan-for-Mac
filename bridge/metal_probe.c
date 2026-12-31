// Synthetic GPU workload for the Unix side of macport v0.1.2.
#include "cudart_unixlib.h"
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>

typedef int (*Call)(void *);
static Call *api;
static uint64_t device;
static uint32_t *input, *output;
static CudartEventArgs event;
static unsigned samples;
enum { CAPACITY = 786432, BLOCK = 256, POINT_SIZE = 16 };
#define CHECK(op, a) do { \
    if (api[CUDART_UNIX_##op](&(a)) || (a).cuda_err) { \
        fprintf(stderr, #op " error %d (line %d)\n", (a).cuda_err, __LINE__); exit(1); \
    } \
} while (0)
static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void record(const char *label, unsigned count, unsigned units, double ns) {
    if (!isfinite(ns) || ns <= 0) { fprintf(stderr, "invalid timer for %s\n", label); exit(1); }
    printf("%s,%u,%u,%.4f\n", label, count, units, ns / 1000.0);
}

// 90 degree rotation about Z and translation. All operands are binary-exact.
// Z changes on every launch so missing dispatches cannot hide after four turns.
static const char ptx[] =
    ".version 8.4\n.target sm_89\n.address_size 64\n"
    ".visible .entry rotate_points(\n  .param .u64 points\n)\n{\n"
    "  .reg .b32 %r<5>;\n  .reg .b64 %rd<5>;\n  .reg .f32 %f<8>;\n"
    "  ld.param.u64 %rd1, [points];\n"
    "  mov.u32 %r1, %ctaid.x;\n  mov.u32 %r2, %ntid.x;\n  mov.u32 %r3, %tid.x;\n"
    "  mad.lo.s32 %r4, %r1, %r2, %r3;\n"
    "  mul.wide.u32 %rd2, %r4, 16;\n  add.s64 %rd3, %rd1, %rd2;\n"
    "  ld.global.f32 %f1, [%rd3];\n  ld.global.f32 %f2, [%rd3+4];\n"
    "  ld.global.f32 %f3, [%rd3+8];\n"
    "  sub.f32 %f4, 0f40000000, %f2;\n  add.f32 %f5, %f1, 0f3F800000;\n"
    "  add.f32 %f6, %f3, 0f3E800000;\n"
    "  st.global.f32 [%rd3], %f4;\n  st.global.f32 [%rd3+4], %f5;\n"
    "  st.global.f32 [%rd3+8], %f6;\n  ret;\n}\n";

// A module with 63 decoys and one real target, registered last. A dispatch to
// any decoy subtracts rather than adds in Z and fails the output comparison.
static char *registry_source(void) {
    const char *entry = strstr(ptx, ".visible .entry");
    size_t prefix = (size_t)(entry - ptx), span = strlen(entry);
    char *text = calloc(1, prefix + 64*span + 1);
    if (!text) exit(1);
    memcpy(text, ptx, prefix);
    for (unsigned i=0; i<64; ++i) {
        char *body = text + prefix + i*span;
        memcpy(body, entry, span);
        if (i == 63) break;
        char name[32];
        int n = snprintf(name, sizeof(name), "decoy_%07u", i);
        if (n != 13) exit(1);
        memcpy(strstr(body, "rotate_points"), name, n);
        memcpy(strstr(body, "add.f32 %f6"), "sub", 3);
    }
    return text;
}

static void setup(void) {
    char *multi = getenv("S1_PROBE_REGISTRY") ? registry_source() : NULL;
    const char *source = multi ? multi : ptx;
    size_t size = strlen(source) + 1;
    const uint64_t padded = (size + 7) & ~7ULL, total = 88 + padded;
    unsigned char *blob = calloc(1, 16 + total);
    if (!blob) exit(1);
    uint32_t magic = 0xba55ed50, sm = 89, header = 88, version = 0x00080004;
    uint16_t hsz = 16, one = 1, fmt = 0x101;
    uint64_t flags = 0x41;
    memcpy(blob, &magic, 4); memcpy(blob+4, &one, 2);
    memcpy(blob+6, &hsz, 2); memcpy(blob+8, &total, 8);
    unsigned char *entry = blob + 16;
    memcpy(entry, &one, 2); memcpy(entry+2, &fmt, 2);
    memcpy(entry+4, &header, 4); memcpy(entry+8, &padded, 8);
    memcpy(entry+24, &version, 4); memcpy(entry+28, &sm, 4);
    memcpy(entry+40, &flags, 8); memcpy(entry+88, source, size);
    CudartRegisterFatbinArgs mod = {.fat_cubin_ptr = (uintptr_t)blob};
    CHECK(REGISTER_FATBIN, mod);
    free(blob);
    if (multi) {
        free(multi);
        for (unsigned i=0; i<63; ++i) {
            char name[32];
            snprintf(name, sizeof(name), "decoy_%07u", i);
            CudartRegisterFuncArgs other = {.fatbin_handle=mod.fatbin_handle,
                .host_fun=16*(i+1), .device_name_ptr=(uintptr_t)name};
            CHECK(REGISTER_FUNC, other);
        }
    }
    CudartRegisterFuncArgs reg = {.fatbin_handle = mod.fatbin_handle, .host_fun = 1,
                                   .device_name_ptr = (uintptr_t)"rotate_points"};
    CHECK(REGISTER_FUNC, reg);
    CHECK(EVENT_CREATE, event);
}

static void sync_gpu(int all) {
    CudartStreamArgs stream = {0};
    if (all) CHECK(DEVICE_SYNC, stream);
    else CHECK(STREAM_SYNC, stream);
}

static void launch(unsigned n) {
    void *args[] = {&device};
    CudartLaunchArgs cmd = {.func = 1, .args_ptr = (uintptr_t)args,
                            .grid_x = n/BLOCK, .grid_y = 1, .grid_z = 1,
                            .block_x = BLOCK, .block_y = 1, .block_z = 1};
    CHECK(LAUNCH_KERNEL, cmd);
}
static void copy_bytes(size_t bytes, int upload) {
    CudartMemcpyArgs op = {.count_bytes = bytes, .kind = upload ? 1 : 2,
                           .src = upload ? (uintptr_t)input : device,
                           .dst = upload ? device : (uintptr_t)output};
    CHECK(MEMCPY, op);
}

static void check_points(unsigned n, unsigned passes) {
    copy_bytes(n * POINT_SIZE, 0);
    for (unsigned i = 0; i < n; ++i) {
        float v[4], got[4];
        memcpy(v, input + 4*i, sizeof(v));
        memcpy(got, output + 4*i, sizeof(got));
        for (unsigned r = 0; r < passes % 4; ++r) {
            float x = v[0]; v[0] = 2 - v[1]; v[1] = x + 1;
        }
        v[2] += passes * 0.25f;
        if (got[0] != v[0] || got[1] != v[1] || got[2] != v[2] || got[3] != v[3]) {
            fprintf(stderr, "point %u after %u passes: expected %.2f %.2f %.2f, got %.2f %.2f %.2f\n",
                    i, passes, v[0],v[1],v[2],got[0],got[1],got[2]);
            exit(1);
        }
    }
}

// Continuous work with both explicit device waits and a final synchronous
// stream batch. The extra pass keeps a partially filled final batch and
// makes the first result a non-identity rotation even for long chains.
static void sustained(unsigned n, unsigned passes, int all) {
    copy_bytes(n * POINT_SIZE, 1);
    for (unsigned r = 0; r < samples + 4; ++r) {
        uint64_t start = now();
        for (unsigned k = 0; k < passes; ++k) launch(n);
        sync_gpu(all);
        uint64_t stop = now();
        if (r >= 4) record(all ? "sustained_device" : "sustained_stream", n, passes, stop - start);
        if (!r) check_points(n, passes);
    }
    check_points(n, (samples + 4) * passes);
}

static void kernel(const char *label, unsigned n, unsigned passes, int each, int gpu, unsigned gap) {
    copy_bytes(n * POINT_SIZE, 1);
    for (unsigned r = 0; r < samples + 4; ++r) {
        if (gap) usleep(gap);
        uint64_t start = now();
        for (unsigned k = 0; k < passes; ++k) {
            launch(n);
            if (each) sync_gpu(0);
        }
        double ns;
        if (gpu) {
            // v0.1.2 returns GPUEndTime-GPUStartTime for a single command-buffer tag.
            CHECK(EVENT_RECORD, event);
            CHECK(EVENT_SYNC, event);
            CudartEventElapsedArgs timer = {.start_event=event.event_handle,.end_event=event.event_handle};
            CHECK(EVENT_ELAPSED, timer);
            ns = timer.elapsed_ms * 1e6;
            if (ns > now() - start + 5000) { fprintf(stderr, "invalid GPU interval\n"); exit(1); }
        } else {
            if (!each) sync_gpu(0);
            ns = (double)(now() - start);
        }
        if (r >= 4) record(label,n,passes,ns);
        if (!r) check_points(n, passes);  // Single rotation before the cycle repeats.
    }
    check_points(n, (samples+4) * passes);
}

// Timed upload, eight dependent kernels, download. The validated output
// is the same regardless of where synchronization is requested.
static void pipeline(unsigned n, unsigned width, int separate) {
    unsigned rows = n * POINT_SIZE / width;
    CudartMemcpy2DArgs put = {.src=(uintptr_t)input, .dst=device, .width_bytes=width,
                              .spitch=width, .dpitch=width, .height=rows, .kind=1};
    CudartMemcpy2DArgs get = put;
    get.src = device; get.dst = (uintptr_t)output; get.kind = 2;
    for (unsigned j=0; j<samples+4; ++j) {
        input[3] = 0x3f800000u + j;  // Unique ID to catch stale frames, outside the timed span.
        output[3] = 0;
        uint64_t start = now();
        CHECK(MEMCPY_2D, put);
        for (unsigned k=0;k<8;k++) {
            launch(n);
            if (separate) sync_gpu(0);
        }
        if (!separate) sync_gpu(0);
        CHECK(MEMCPY_2D, get);
        if (j>=4) record(separate?"frame_wait8":"frame_batch8",width,rows,now()-start);
        if (output[3] != input[3]) { fprintf(stderr,"stale frame %u\n",j); exit(1); }
    }
    for (unsigned i=0; i<n; ++i) {
        float point[4];
        memcpy(point,input+4*i,sizeof(point));
        point[2] += 2.0f;
        if (memcmp(point,output+4*i,sizeof(point))) {
            fprintf(stderr,"frame mismatch at %u\n",i);
            exit(1);
        }
    }
}

static void transfers(unsigned width, unsigned height, unsigned padding) {
    const unsigned pitch = width + padding, bytes = pitch * height;
    if (bytes > CAPACITY*POINT_SIZE || bytes % 4) exit(1);
    for (unsigned i=0; i<bytes/4; i++) input[i] = i*31u+3u;
    CudartMemcpy2DArgs put = {.src=(uintptr_t)input, .dst=device, .width_bytes=width,
                              .spitch=pitch, .dpitch=pitch, .height=height, .kind=1};
    CudartMemcpy2DArgs get = put;
    get.src = device; get.dst = (uintptr_t)output; get.kind = 2;
    memset(output,0xa5,bytes);
    for (unsigned j=0; j<samples+4; j++) {
        unsigned marker = (j % height)*pitch/4;
        input[marker] ^= 0x1234u;
        output[marker] = ~input[marker];
        uint64_t begin = now();
        CHECK(MEMCPY_2D, put);
        uint64_t mid = now();
        CHECK(MEMCPY_2D, get);
        uint64_t end = now();
        if (output[marker] != input[marker]) { fprintf(stderr,"stale row\n"); exit(1); }
        if (j >= 4) {
            record(padding?"pitched_in":"copy2d_in",width,height,mid-begin);
            record(padding?"pitched_out":"copy2d_out",width,height,end-mid);
        }
    }
    for (unsigned row=0; row<height; row++) {
        unsigned offset = pitch*row;
        if (memcmp((char *)input+offset,(char *)output+offset,width)) exit(1);
        for (unsigned i=width;i<pitch;i++) if (((uint8_t*)output)[offset+i] != 0xa5) exit(1);
    }
}

int main(int argc, char **argv) {
    struct stat info;
    const char *socket = getenv("BAMBUSCAN_ENGINE_SOCK");
    if (argc != 3 || !socket || lstat(socket,&info) || !S_ISSOCK(info.st_mode) ||
        info.st_uid != geteuid() || !getenv("S1_ISOLATED_PROBE")) return 2;
    samples = (unsigned)strtoul(argv[2],NULL,10);
    if (!samples || samples > 1000) return 2;
    void *lib = dlopen(argv[1],RTLD_LOCAL|RTLD_NOW);
    if (!lib) { fprintf(stderr,"%s\n",dlerror()); return 1; }
    api = dlsym(lib,"__wine_unix_call_funcs");
    if (!api) return 1;
    CudartInitArgs init = {0};
    CHECK(INIT, init);
    fprintf(stderr,"GPU %s, SIMD %u\n",init.device_name,init.simd_width);
    setup();
    CudartAllocArgs alloc = {.size_bytes=CAPACITY*POINT_SIZE};
    CHECK(ALLOC, alloc);
    device = alloc.ptr;
    input = malloc(alloc.size_bytes); output = malloc(alloc.size_bytes);
    if (!input || !output) return 1;
    for (unsigned i=0; i<CAPACITY; i++) {
        float p[4] = {(float)(i%503)-251, (float)(i%277), (float)(i%73), (float)i};
        memcpy(input+4*i,p,sizeof(p));
    }
    CudartFreeArgs release = {.ptr=device};
    int reference = getenv("S1_REFERENCE") != NULL;
    if (getenv("S1_SUSTAINED")) {
        for (unsigned passes = 129; passes <= 513; passes += 384) {
            sustained(CAPACITY, passes, 0);
            sustained(CAPACITY, passes, 1);
        }
        goto cleanup;
    }
    if (!reference) {
        for (unsigned j=0;j<samples+4;j++) {
            for (int all=0;all<2;all++) {
                uint64_t start = now();
                for (unsigned k=0; k<50; ++k) sync_gpu(all);
                if (j>=4) record(all?"empty_device":"empty_stream",0,1,(now()-start)/50.0);
            }
        }
    }
    kernel("stream",BLOCK,1,0,0,0);
    kernel("gpu",BLOCK,1,0,1,0);
    for (unsigned n=65536;n<=CAPACITY;n*=12) {
        kernel("stream",n,1,0,0,0);
        kernel("gpu",n,1,0,1,0);
        kernel("separate8",n,8,1,0,0);
        kernel("batch8",n,8,0,0,0);
        kernel("gpu",n,8,0,1,0);
    }
    if (!reference) {
        kernel("gap_3ms",65536,1,0,0,3000);
        kernel("gap_16ms",65536,1,0,0,16000);
        pipeline(CAPACITY,4096,1);
        pipeline(CAPACITY,4096,0);
        pipeline(CAPACITY,256,1);
        pipeline(CAPACITY,256,0);
        transfers(16,131072,0);
        transfers(32,65536,0);
        transfers(64,32768,0);
        transfers(128,16384,0);
        transfers(256,8192,0);
        transfers(512,4096,0);
        transfers(516,4064,0);
        transfers(1024,2048,0);
        transfers(1280,960,0);
        transfers(256,8192,64);
        transfers(2048,1024,0);
        transfers(4096,2048,0);
        transfers(1280,960,64);
    }
cleanup:
    CHECK(FREE,release);
    CHECK(EVENT_DESTROY,event);
    api[CUDART_UNIX_SHUTDOWN](NULL);
    free(input); free(output);
    dlclose(lib);
    return 0;
}
