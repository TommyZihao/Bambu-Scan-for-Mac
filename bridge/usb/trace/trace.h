/* Test-only transport counters for the hotplug build. All mutable counters
 * are protected by wineusb's existing lock. No device/buffer identifiers,
 * request data or log paths are collected. */
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>

typedef unsigned long long trace_num;
struct trace_bin {
    trace_num submit, rejected, callback, done, bytes, cancel, aborted, retry;
    trace_num errors, timeout, stall, offline, pending, oldest_ms;
};
struct trace_sample {
    trace_num waits, delivered, queued, pending;
    struct trace_bin bins[33]; /* OUT 0..15, IN 16..31, all control 32 */
};
static struct trace_sample trace_counts;
static int trace_on;
static trace_num trace_epoch_ms;

static trace_num trace_clock(void)
{
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
}

static unsigned trace_index(int control, uint8_t endpoint)
{
    return control ? 32 : ((endpoint & 0x80) >> 3) | (endpoint & 15);
}

static struct trace_bin *trace_for(const struct bs_xfer *x)
{
    return &trace_counts.bins[trace_index(x->control, x->endpoint)];
}

static void trace_error(struct trace_bin *b, uint32_t status)
{
    b->errors++;
    if (status == ST_IO_TIMEOUT) b->timeout++;
    if (status == ST_UNSUCCESSFUL) b->stall++;
    if (status == ST_DEVICE_NOT_CONNECTED || status == ST_NO_SUCH_DEVICE) b->offline++;
}

static void trace_submission(int control, uint8_t endpoint, uint32_t status)
{
    struct trace_bin *b = &trace_counts.bins[trace_index(control, endpoint)];
    b->submit++;
    if (status != ST_PENDING) {
        b->rejected++;
        trace_error(b, status);
    }
}

static void trace_done(const struct bs_xfer *x, uint32_t status, uint32_t bytes)
{
    struct trace_bin *b = trace_for(x);
    b->done++;
    if (status == ST_SUCCESS) b->bytes += bytes;
    else if (status != ST_CANCELLED || !x->cancelled) trace_error(b, status);
}

/* The dedicated reporter only attempts the lock. A skipped sample preserves
 * all deltas for the next interval. Keep formatting and I/O outside lock. */
static int trace_snapshot(struct trace_sample *out, trace_num *now)
{
    if (pthread_mutex_trylock(&lock)) {
        *now = trace_clock();
        return 0;
    }
    *now = trace_clock();
    *out = trace_counts;
    memset(&trace_counts, 0, sizeof(trace_counts));
    out->queued = ev_count;
    for (const struct bs_xfer *x = xfers; x; x = x->next) {
        struct trace_bin *b = &out->bins[trace_index(x->control, x->endpoint)];
        trace_num age = *now - x->trace_begin_ms;
        if (age > b->oldest_ms) b->oldest_ms = age;
        b->pending++;
        out->pending++;
    }
    pthread_mutex_unlock(&lock);
    return 1;
}

/* One bounded write per line. On an unavailable sink abandon the reporter.
 * In particular, never change the flags of Wine's shared stderr descriptor. */
static int trace_emit(int fd, const struct trace_sample *s, trace_num tick,
                      trace_num elapsed, trace_num span)
{
    char line[768];
    int n = snprintf(line, sizeof(line),
                     "[S1_USB_TRACE] tick=%llu elapsed_ms=%llu span_ms=%llu busy=%u",
                     tick, elapsed, span, s == NULL);
    if (s)
        n += snprintf(line + n, sizeof(line) - n,
                      " waits=%llu delivered=%llu queued=%llu pending=%llu",
                      s->waits, s->delivered, s->queued, s->pending);
    line[n++] = '\n';
    if (write(fd, line, (size_t)n) != n) return 0;
    if (!s) return 1;
    for (unsigned i = 0; i < 33; i++) {
        const struct trace_bin *b = &s->bins[i];
        if (!b->submit && !b->callback && !b->cancel && !b->pending) continue;
        n = snprintf(line, sizeof(line),
                     "[S1_USB_TRACE] tick=%llu dir=%s ep=%u submit=%llu rejected=%llu"
                     " callback=%llu done=%llu bytes=%llu pending=%llu oldest_ms=%llu"
                     " cancel=%llu aborted=%llu retry=%llu errors=%llu timeout=%llu"
                     " stall=%llu offline=%llu\n",
                     tick, i == 32 ? "ctrl" : i >= 16 ? "in" : "out", i & 15,
                     b->submit, b->rejected, b->callback, b->done, b->bytes, b->pending,
                     b->oldest_ms, b->cancel, b->aborted, b->retry, b->errors, b->timeout,
                     b->stall, b->offline);
        if (n <= 0 || (size_t)n >= sizeof(line) || write(fd, line, (size_t)n) != n) return 0;
    }
    return 1;
}

static void *trace_worker(void *arg)
{
    int fd = (int)(intptr_t)arg;
    trace_num tick = 0, prior = trace_epoch_ms, now;
    struct trace_sample sample;
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGPIPE);
    if (!pthread_sigmask(SIG_BLOCK, &mask, NULL)) {
        for (;;) {
            struct timespec remaining = {1, 0};
            while (nanosleep(&remaining, &remaining) && errno == EINTR) {}
            int ready = trace_snapshot(&sample, &now);
            if (!trace_emit(fd, ready ? &sample : NULL, ++tick, now - trace_epoch_ms, now - prior)) break;
            if (ready) prior = now;
        }
    }
    close(fd);
    return NULL;
}

/* Called once, under lock. bs_run_loop never returns and keeps this DSO
 * resident. No extra thread, descriptor or per-transfer clock when disabled. */
static void trace_start(void)
{
    const char *enabled = getenv("S1_USB_TRACE");
    if (trace_on || !enabled || strcmp(enabled, "1")) return;
    int fd = fcntl(STDERR_FILENO, F_DUPFD_CLOEXEC, 3);
    if (fd < 0) return;
    pthread_t worker;
    trace_epoch_ms = trace_clock();
    if (pthread_create(&worker, NULL, trace_worker, (void *)(intptr_t)fd)) {
        close(fd);
        return;
    }
    trace_on = 1;
    pthread_detach(worker);
}
