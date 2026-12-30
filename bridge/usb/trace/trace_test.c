/* Use the parent test's complete IOKit fakes and the actual new Unix table. */
#define main hotplug_regression
#include "../hotplug_test.c"
#undef main
#undef usleep

static struct bs_dev mock;
static unsigned writes, reads, aborts;
static IOReturn queue_fake(void *dev, UInt8 pipe, void *buf, UInt32 size,
                           IOAsyncCallback1 callback, void *ref)
{
    assert(dev && !buf && size == 4096 && callback == xfer_callback && ref);
    if (pipe == 1) reads++;
    else { assert(pipe == 2); writes++; }
    return kIOReturnSuccess;
}
static IOReturn abort_fake(void *dev, UInt8 pipe)
{
    assert(dev && pipe == 1);
    aborts++;
    return kIOReturnSuccess;
}
static void setup(void)
{
    static IOUSBInterfaceInterface800 iface = {
        .ReadPipeAsync = queue_fake, .WritePipeAsync = queue_fake, .AbortPipe = abort_fake,
    };
    static IOUSBInterfaceInterface800 *ptr = &iface;
    devices = &mock;
    mock.id = 2847579201;
    mock.open_count = mock.niface = 1;
    mock.ifaces[0].intf = &ptr;
    mock.ifaces[0].npipes = 2;
    mock.ifaces[0].ep_addr[1] = 0x81;
    mock.ifaces[0].ep_addr[2] = 2;
}
static struct bs_xfer *submit(unsigned endpoint, unsigned xid)
{
    struct bs_usb_submit_params p = { .id = mock.id, .xid = xid, .cookie = 8938275570 + xid,
                                       .endpoint = endpoint, .len = 4096 };
    assert(__wine_unix_call_funcs[BS_USB_SUBMIT](&p) == ST_SUCCESS);
    assert(p.status == ST_PENDING && xfers && xfers->xid == xid);
    return xfers;
}
static void check_complete(unsigned expected)
{
    struct bs_usb_event result[8];
    struct bs_usb_wait_params p = { .events = (uintptr_t)result, .cap = 8 };
    assert(__wine_unix_call_funcs[BS_USB_WAIT](&p) == ST_SUCCESS);
    assert(p.count == expected);
    if (expected == 4) {
        assert((uint32_t)result[0].status == ST_CANCELLED);
        assert(!result[1].status && result[1].bytes == 1234);
        assert((uint32_t)result[2].status == ST_IO_TIMEOUT);
        assert((uint32_t)result[3].status == ST_UNSUCCESSFUL);
    } else assert(expected == 1 && result[0].bytes == 777 && !result[0].status);
}
static struct bs_xfer *exercise(void)
{
    struct bs_xfer *a = submit(0x81, 1);
    struct bs_xfer *b = submit(0x81, 2);
    struct bs_usb_cancel_params cancel = { .xid = 1 };
    assert(!__wine_unix_call_funcs[BS_USB_CANCEL](&cancel));
    assert(!__wine_unix_call_funcs[BS_USB_CANCEL](&cancel));
    assert(aborts == 1);
    xfer_callback(a, kIOReturnAborted, NULL);
    xfer_callback(b, kIOReturnAborted, NULL);
    assert(reads == 3 && mock.pending == 1);
    xfer_callback(b, kIOReturnUnderrun, (void *)(uintptr_t)1234);
    xfer_callback(submit(2, 3), kIOReturnTimeout, NULL);
    xfer_callback(submit(2, 4), kIOUSBPipeStalled, NULL);
    assert(writes == 2);
    struct bs_usb_submit_params missing = { .control = 1, .id = 123456789 };
    assert(!__wine_unix_call_funcs[BS_USB_SUBMIT](&missing));
    assert((uint32_t)missing.status == ST_DEVICE_NOT_CONNECTED);
    check_complete(4);
    return submit(0x81, 5);
}
static void sleep_ms(unsigned ms)
{
    struct timespec remain = { ms / 1000, (ms % 1000) * 1000000 };
    while (nanosleep(&remain, &remain) && errno == EINTR) {}
}
int main(int argc, char **argv)
{
    assert(argc == 2);
    if (!strcmp(argv[1], "hotplug")) return hotplug_regression();
    int disabled = !strcmp(argv[1], "off");
    int busy = !strcmp(argv[1], "busy");
    int blocked = !strcmp(argv[1], "blocked");
    setup();
    pthread_mutex_lock(&lock);
    trace_start();
    trace_start(); /* no duplicate writer */
    assert(!!trace_on == !disabled);
    struct bs_xfer *pending = exercise();
    if (disabled) {
        const struct trace_sample zero = {0};
        assert(!memcmp(&trace_counts, &zero, sizeof(zero)) && !pending->trace_begin_ms);
    } else if (busy) sleep_ms(1450);
    pthread_mutex_unlock(&lock);
    if (blocked) {
        /* Reporter should already be blocked on the full pipe. The actual
         * completion and BS_USB_WAIT below must not wait on that pipe. */
        sleep_ms(1700);
        pthread_mutex_lock(&lock);
        assert(!trace_counts.waits);
        pthread_mutex_unlock(&lock);
    } else if (!disabled) sleep_ms(busy ? 1150 : 2450);
    xfer_callback(pending, kIOReturnSuccess, (void *)(uintptr_t)777);
    check_complete(1);
    assert(!mock.pending && !xfers);
    if (!disabled && !blocked && !busy) sleep_ms(2150);
    return 0;
}
