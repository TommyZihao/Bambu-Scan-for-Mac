// Direct arm64 Metal reference for the synthetic transform in metal_probe.c.
// Use the same group size, serial dispatch order and in-place scalar writes.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <ctime>

static const char *source = R"metal(
#include <metal_stdlib>
using namespace metal;
struct ProbePoint { float x, y, z, id; };
kernel void rotate_points(device ProbePoint *points [[buffer(0)]],
                          uint i [[thread_position_in_grid]]) {
    float x = points[i].x;
    points[i].x = 2.0f - points[i].y;
    points[i].y = x + 1.0f;
    points[i].z += 0.25f;
}
)metal";

struct ProbePoint { float x, y, z, id; };
static_assert(sizeof(ProbePoint) == 16);
constexpr unsigned capacity = 786432, block = 256;
static ProbePoint initial(unsigned i) {
    return {float(i%503)-251, float(i%277), float(i%73), float(i)};
}

static void check(const ProbePoint *points, unsigned n, unsigned passes) {
    for (unsigned i = 0; i < n; ++i) {
        ProbePoint p = initial(i), q = points[i];
        for (unsigned k = 0; k < passes%4; ++k) {
            float x = p.x;
            p.x = 2 - p.y;
            p.y = x + 1;
        }
        p.z += passes * 0.25f;
        if (q.x != p.x || q.y != p.y || q.z != p.z || q.id != p.id) {
            fprintf(stderr, "Metal reference mismatch at %u after %u passes\n", i, passes);
            exit(1);
        }
    }
}

static void test(id<MTLCommandQueue> queue, id<MTLComputePipelineState> pipeline,
                 id<MTLBuffer> buffer, unsigned samples, unsigned n,
                 const char *label, unsigned passes, bool each, bool gpu) {
    ProbePoint *points = static_cast<ProbePoint *>(buffer.contents);
    for (unsigned i = 0; i < n; ++i) points[i] = initial(i);
    for (unsigned r = 0; r < samples + 4; ++r) @autoreleasepool {
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        double us = 0;
        for (unsigned j = 0; j < (each ? passes : 1); ++j) {
            id<MTLCommandBuffer> cmd = [queue commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:pipeline];
            [enc setBuffer:buffer offset:0 atIndex:0];
            for (unsigned k = 0; k < (each ? 1 : passes); ++k) {
                [enc dispatchThreadgroups:MTLSizeMake(n/block, 1, 1)
                    threadsPerThreadgroup:MTLSizeMake(block, 1, 1)];
            }
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.status != MTLCommandBufferStatusCompleted) {
                NSLog(@"Metal command failed: %@", cmd.error);
                exit(1);
            }
            if (gpu) us += (cmd.GPUEndTime - cmd.GPUStartTime) * 1e6;
        }
        if (!gpu) us = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e3;
        if (!std::isfinite(us) || us <= 0) exit(1);
        if (r >= 4) printf("%s,%u,%u,%.4f\n", label, n, passes, us);
        if (!r) check(points, n, passes);
    }
    check(points, n, (samples + 4) * passes);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        unsigned samples = argc == 2 ? (unsigned)strtoul(argv[1], nullptr, 10) : 0;
        if (!samples || samples > 1000) return 2;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:source]
                                                     options:nil error:&error];
        if (!library) { NSLog(@"Metal compilation failed: %@", error); return 1; }
        id<MTLFunction> function = [library newFunctionWithName:@"rotate_points"];
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function
                                                                                   error:&error];
        id<MTLBuffer> buffer = [device newBufferWithLength:capacity*sizeof(ProbePoint)
                                                   options:MTLResourceStorageModeShared];
        if (!queue || !pipeline || !buffer || pipeline.maxTotalThreadsPerThreadgroup < block) {
            NSLog(@"Metal setup failed: %@", error);
            return 1;
        }
        fprintf(stderr, "Native GPU %s, SIMD %lu\n", device.name.UTF8String,
                (unsigned long)pipeline.threadExecutionWidth);
        unsigned sizes[] = {block, 65536, capacity};
        for (unsigned n : sizes) {
            test(queue, pipeline, buffer, samples, n, "stream", 1, false, false);
            test(queue, pipeline, buffer, samples, n, "gpu", 1, false, true);
            if (n == block) continue;
            test(queue, pipeline, buffer, samples, n, "separate8", 8, true, false);
            test(queue, pipeline, buffer, samples, n, "batch8", 8, false, false);
            test(queue, pipeline, buffer, samples, n, "gpu", 8, false, true);
        }
    }
    return 0;
}
