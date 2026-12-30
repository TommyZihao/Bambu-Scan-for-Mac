/* Build and call the actual macport Unix call table with simulated IOKit.
 * Never link this test with IOKit, Wine or any scanner DLL. */
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>

static uint64_t registry[8];
static unsigned cursor, attached;
static unsigned unrelated;
static int match_error, iface_available;
static int pause_open(useconds_t t);
static IOCFPlugInInterface **interface_plugin;

enum { DEV_ITER = 100, IFACE_ITER, IFACE };
static io_object_t next_object(io_iterator_t it)
{
    if (it == DEV_ITER) return cursor < attached ? ++cursor : IO_OBJECT_NULL;
    assert(it == IFACE_ITER);
    if (!iface_available) return IO_OBJECT_NULL;
    iface_available = 0;
    return IFACE;
}

static CFTypeRef property(io_service_t s, CFStringRef key)
{
    assert(s > 0 && s <= attached);
    int value;
    if (CFEqual(key, CFSTR("idVendor"))) value = s == unrelated ? 1 : 0x39ed;
    else if (CFEqual(key, CFSTR("idProduct"))) value = 4;
    else if (CFEqual(key, CFSTR("kUSBSerialNumberString"))) return CFRetain(CFSTR("TEST"));
    else return NULL;
    return CFNumberCreate(NULL, kCFNumberIntType, &value);
}

#define IOServiceGetMatchingServices(port, dict, it) (cursor = 0, *(it) = DEV_ITER, match_error)
#define IOServiceGetMatchingService(port, dict) IO_OBJECT_NULL
#define IOIteratorNext(it) next_object(it)
#define IOObjectRelease(obj) ((void)(obj))
#define IORegistryEntryGetRegistryEntryID(s, id) (*(id) = registry[(s) - 1], *(id) == UINT64_MAX)
#define IORegistryEntryCreateCFProperty(s, key, alloc, opts) property(s, key)
#define IOCreatePlugInInterfaceForService(s, type, iid, obj, score) \
    ((void)(type), (void)(score), (s) == IFACE ? (*(obj) = interface_plugin, 0) : 1)
#define IODestroyPlugInInterface(obj) ((void)(obj))
#define usleep(t) pause_open(t)

#ifdef ORIGINAL
#include "source/unixlib.c"
#else
static int stale_iterator;
#define IOIteratorIsValid(it) ((it) == DEV_ITER && !stale_iterator)
static time_t test_second;
static int test_clock(clockid_t id, struct timespec *time)
{
    if (id != CLOCK_MONOTONIC || !test_second) return clock_gettime(id, time);
    *time = (struct timespec){ .tv_sec = test_second };
    return 0;
}
#define clock_gettime test_clock
static int drain_mock(pthread_cond_t *, pthread_mutex_t *, const struct timespec *);
#define pthread_cond_timedwait drain_mock
#include "unixlib.c"
#undef pthread_cond_timedwait
#undef clock_gettime
#endif

_Static_assert(BS_USB_FUNC_COUNT == 12 && BS_USB_RELEASE == 6, "macport dispatch ABI");
_Static_assert(sizeof(struct bs_usb_enum_params) == 16, "enumeration ABI");
_Static_assert(sizeof(struct bs_usb_dev_params) == 24, "device ABI");

static unsigned snapshot(uint64_t id)
{
    struct bs_usb_dev_info info[8] = {0};
    struct bs_usb_enum_params en = { (uintptr_t)info, 8, 0 };
    attached = id ? 1 : 0;
    registry[0] = id;
    assert(__wine_unix_call_funcs[BS_USB_ENUMERATE](&en) == ST_SUCCESS);
    assert(en.count <= 1);
    if (en.count) {
        assert(info[0].id == id && !strcmp(info[0].serial, "TEST"));
        assert(info[0].desc[8] == 0xed && info[0].desc[9] == 0x39 && info[0].desc[10] == 4);
    }
    return en.count;
}

static uint32_t call_device(enum bs_usb_func f, uint64_t id)
{
    struct bs_usb_dev_params p = { .id = id, .status = -1 };
    assert(__wine_unix_call_funcs[f](&p) == ST_SUCCESS);
    return (uint32_t)p.status;
}

/* Minimal model of Wine 11 handle_bus_relations() for one constant USB
 * instance name: add before remove, no re-enable unless the ID changes. */
static uint64_t current;
static int enabled;
static void poll_bus(uint64_t id)
{
    uint64_t next = snapshot(id) ? id : 0;
    if (next && next != current) enabled = 1;
    if (current && next != current) {
        enabled = 0;
        assert(!call_device(BS_USB_RELEASE, current));
    }
    current = next;
}

#ifndef ORIGINAL
static void sequence_tests(void)
{
    struct bs_usb_dev_info info[8] = {0};
    for (unsigned i = 0; i < 8; i++) info[i].id = i + 1;
    assert(publish_snapshot(info, 8, 10) == 8);
    struct bs_usb_dev_info sibling = { .id = 5, .serial = "sibling", .location = 42 };
    info[0].id = 9;
    info[1] = sibling;
    assert(publish_snapshot(info, 2, 11) == 1);
    assert(!memcmp(info, &sibling, sizeof(sibling)));
    for (unsigned i = 1; i < 8; i++) assert(!call_device(BS_USB_RELEASE, i));
    assert(retiring(8) && !retiring(5));
    info[1].id = 10; /* device 9 disappeared while removal was pending */
    assert(publish_snapshot(info, 2, 12) == 1 && info[0].id == 5);
    assert(!call_device(BS_USB_RELEASE, 8));
    assert(publish_snapshot(info, 2, 13) == 2 && info[1].id == 10);
    assert(!publish_snapshot(info, 0, 14));
    assert(!publish_snapshot(info, 2, 18)); /* transient gap, same IDs */
    assert(publish_snapshot(info, 2, 19) == 2); /* missing release fallback */
    assert(!publish_snapshot(info, 0, 20));
    assert(!call_device(BS_USB_RELEASE, 5));
    assert(!call_device(BS_USB_RELEASE, 10));
    assert(!published_count);

    assert(!snapshot(UINT64_MAX)); /* failed registry ID query */
    assert(snapshot(41));
    match_error = 1;
    assert(!snapshot(42));
    match_error = 0;
    assert(!snapshot(42));
    assert(!call_device(BS_USB_RELEASE, 41));
    assert(snapshot(42));
    assert(!snapshot(0));
    assert(!call_device(BS_USB_RELEASE, 42));
}

static unsigned waits, closes, releases;
static int detach, ready_after;
static IOReturn ok(void *dev) { assert(dev); return kIOReturnSuccess; }
static IOReturn close_mock(void *dev) { closes++; return ok(dev); }
static ULONG release_mock(void *dev) { assert(dev); releases++; return 0; }
static IOReturn config(void *dev, UInt8 *val) { *val = 1; return ok(dev); }
static IOReturn iface_number(void *dev, UInt8 *val) { *val = 0; return ok(dev); }
static IOReturn no_descriptor(void *dev, UInt8 index, IOUSBConfigurationDescriptorPtr *ptr)
{
    assert(dev && index == 0 && ptr);
    return kIOReturnNotReady;
}
static IOReturn no_source(void *dev, CFRunLoopSourceRef *src)
{
    assert(dev && src);
    return kIOReturnNotReady;
}
static IOReturn interfaces(void *dev, IOUSBFindInterfaceRequest *req, io_iterator_t *it)
{
    assert(req);
    *it = IFACE_ITER;
    iface_available = ready_after >= 0 && waits >= (unsigned)ready_after;
    return ok(dev);
}
static HRESULT query(void *plugin, REFIID iid, LPVOID *out)
{
    (void)iid;
    static IOUSBInterfaceInterface800 intf = {
        .USBInterfaceOpen = ok, .USBInterfaceClose = ok, .Release = release_mock,
        .GetInterfaceNumber = iface_number, .GetNumEndpoints = iface_number,
        .CreateInterfaceAsyncEventSource = no_source,
    };
    static IOUSBInterfaceInterface800 *ptr = &intf;
    assert(plugin);
    *out = &ptr;
    return S_OK;
}

static int pause_open(useconds_t t)
{
    assert(t == 50000 && devices && devices->busy && !devices->open_count);
    waits++;
    if (detach) {
        assert(!snapshot(0)); /* prune runs between unlock and relock */
        assert(devices && !releases && retiring(devices->id));
    }
    return 0;
}

/* Simulate the last async callback and a poll inside close_device's wait. */
static int drain_mock(pthread_cond_t *cv, pthread_mutex_t *mutex, const struct timespec *deadline)
{
    assert(cv == &state_cond && mutex == &lock && deadline);
    struct bs_dev *pin = devices;
    assert(pin && pin->busy && !pin->open_count && pin->pending == 1);
    pin->pending = 0;
    pthread_mutex_unlock(mutex);
    assert(!snapshot(0) && devices == pin);
    pthread_mutex_lock(mutex);
    return 0;
}

static void check_wait(unsigned due)
{
    struct bs_usb_event event = {0};
    struct bs_usb_wait_params p = { .events = (uintptr_t)&event, .cap = 1, .timeout_ms = 1000 };
    pthread_mutex_lock(&lock);
    push_event(42, ST_SUCCESS, 4096);
    pthread_mutex_unlock(&lock);
    assert(__wine_unix_call_funcs[BS_USB_WAIT](&p) == ST_SUCCESS);
    assert(p.count == 1 && event.cookie == 42 && !event.status && event.bytes == 4096);
    assert(p.poll_due == due && !ev_count);
}

static void open_tests(void)
{
    static IOUSBDeviceInterface650 dev = {
        .USBDeviceOpenSeize = ok, .USBDeviceClose = close_mock, .GetConfiguration = config,
        .GetConfigurationDescriptorPtr = no_descriptor, .CreateDeviceAsyncEventSource = no_source,
        .CreateInterfaceIterator = interfaces, .Release = release_mock,
    };
    static IOCFPlugInInterface plugin = { .QueryInterface = query };
    IOCFPlugInInterface *plugin_ptr = &plugin;
    IOUSBDeviceInterface650 *ptr = &dev;
    interface_plugin = &plugin_ptr;
    run_loop = CFRunLoopGetCurrent();
    assert(snapshot(55));
    devices = calloc(1, sizeof(*devices));
    assert(devices);
    devices->dev = &ptr;
    devices->id = 55;
    ready_after = -1;
    assert(call_device(BS_USB_OPEN, 55) == ST_DEVICE_NOT_CONNECTED);
    assert(waits == 40 && closes == 1 && !devices->busy && !devices->open_count);
    assert(!same_open_device());
    waits = 0;
    ready_after = 2;
    assert(!call_device(BS_USB_OPEN, 55));
    assert(waits == 2 && devices->open_count == 1 && devices->niface == 1);
    for (unsigned i = 0; i < 10000; i++) assert(same_open_device());
    attached = 2;
    registry[1] = 97;
    assert(!same_open_device());
    unrelated = 2;
    assert(same_open_device());
    unrelated = 0;
    attached = 1;
    registry[0] = 97;
    assert(!same_open_device());
    registry[0] = UINT64_MAX;
    assert(!same_open_device());
    attached = 0;
    assert(!same_open_device());
    attached = 1;
    registry[0] = 55;
    match_error = 1;
    assert(!same_open_device());
    match_error = 0;
    stale_iterator = 1;
    assert(!same_open_device());
    stale_iterator = 0;
    published[0].retire_until = 1;
    assert(!same_open_device());
    published[0].retire_until = 0;
    devices->busy = 1;
    assert(!same_open_device());
    devices->busy = 0;
    assert(same_open_device());
    test_second = 1000;
    check_wait(0);
    registry[0] = 99;
    check_wait(0); /* already checked during this second */
    test_second++;
    check_wait(1);
    registry[0] = 55;
    test_second++;
    check_wait(0);
    test_second++;
    stale_iterator = 1;
    check_wait(1);
    stale_iterator = 0;
    test_second = 0;
    puts("PASS BS_USB_WAIT preserved event payload and cadence across stable, replaced and invalid snapshots");
    puts("PASS 10000 stable USB identities, unrelated device, replacement, sibling, gap, stale iterator, retirement and service failure");
    assert(!call_device(BS_USB_OPEN, 55));
    assert(!call_device(BS_USB_CLOSE, 55));
    assert(closes == 1 && devices->open_count == 1);
    devices->pending = 1;
    assert(!call_device(BS_USB_CLOSE, 55));
    assert(closes == 2 && releases == 1 && !devices->busy);
    assert(!call_device(BS_USB_RELEASE, 55) && !devices && releases == 2);
    assert(snapshot(56));
    devices = calloc(1, sizeof(*devices));
    assert(devices);
    devices->dev = &ptr;
    devices->id = 56;
    waits = releases = 0;
    detach = 1;
    assert(call_device(BS_USB_OPEN, 56) == ST_DEVICE_NOT_CONNECTED);
    assert(waits == 1 && closes == 3 && !devices->busy && !devices->open_count);
    assert(call_device(BS_USB_OPEN, 56) == ST_DEVICE_NOT_CONNECTED);
    assert(!snapshot(57)); /* disconnected, no busy references remain */
    assert(!devices && releases == 1);
    assert(!call_device(BS_USB_RELEASE, 56) && !published_count);
    assert(snapshot(57));
}
#else
static int pause_open(useconds_t t) { (void)t; abort(); }
#endif

int main(void)
{
    poll_bus(11);
    assert(current == 11 && enabled);
    poll_bus(12);
    assert(!enabled);
    poll_bus(12);
#ifdef ORIGINAL
    assert(current == 12 && !enabled);
    puts("v0.1.2: modeled same-link replacement remains offline");
#else
    assert(current == 12 && enabled);
    for (uint64_t id = 13; id < 1013; id++) {
        poll_bus(id);
        assert(!enabled && !current);
        poll_bus(id);
        assert(enabled && current == id);
    }
    poll_bus(0);
    poll_bus(0);
    poll_bus(1014);
    assert(current == 1014 && enabled);
    poll_bus(0);
    assert(!published_count);
    sequence_tests();
    open_tests();
    puts("patched: 1000 replugs, unplug gap, delayed/missing release, siblings, registry errors, unplug during open and close passed");
#endif
    return 0;
}
