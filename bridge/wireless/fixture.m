// The staged source in this test has *no* CWWiFiClient entry point.
#import <Foundation/Foundation.h>
#import <CoreWLAN/CoreWLAN.h>
#include <assert.h>
static id fakeInterface;
#include "fixture-runtime.m"

@interface Stub : NSObject
@property(copy) NSString *ssid, *bssid;
@property(copy) NSData *ssidData;
@property CWSecurity security;
@property BOOL powerOn;
@property NSUInteger channelNumber, scans, joins;
@property(copy) NSSet *cachedScanResults;
@end

@implementation Stub
- (NSString *)interfaceName { return @"stub0"; }
- (CWInterfaceMode)interfaceMode { return kCWInterfaceModeStation; }
- (id)wlanChannel { return self; }
- (BOOL)ibss { return NO; }
- (NSInteger)rssiValue { return -49; }
- (BOOL)supportsSecurity:(CWSecurity)security { return security == self.security; }
- (id)scanForNetworksWithName:(NSString *)name includeHidden:(BOOL)hidden error:(NSError **)err {
    self.scans++;
    return self.cachedScanResults ?: [NSSet set];
}
- (BOOL)associateToNetwork:(id)net password:(NSString *)password error:(NSError **)err {
    self.joins++;
    return NO;  // The stock error must reach the caller, never silently succeed.
}
@end

@interface ReportStub : Stub
@property NSUInteger names, channels, addresses, rawReads;
@end

@implementation ReportStub
- (NSString *)ssid { self.names++; return super.ssid; }
- (NSData *)ssidData { self.rawReads++; return super.ssidData; }
- (id)wlanChannel { self.channels++; return self.channelNumber ? self : nil; }
- (NSString *)hardwareAddress { self.addresses++; return @"02:00:00:00:00:01"; }
- (CWPHYMode)activePHYMode { return kCWPHYMode11ac; }
- (double)transmitRate { return 200; }
@end

static void interfaceReports(NSString *target) {
    ReportStub *s = [ReportStub new];
    s.channelNumber = 36;
    s.ssid = target;
    s.ssidData = [target dataUsingEncoding:NSUTF8StringEncoding];
    s.security = kCWSecurityWPA2Personal;
    BsWlanInterfaceWire wire;
    for (int i = 0; i < 100; ++i) {
        bs_fill_interface_wire((CWInterface *)(id)s, &wire);
        assert(wire.channel == 36 && wire.state == BS_WLAN_STATE_CONNECTED &&
               !strcmp(wire.current_ssid, target.UTF8String) && wire.location_authorized);
    }
    assert(s.names == 100 && s.channels == 100 && s.addresses == 100 && !s.rawReads);
    s.ssid = nil;
    bs_fill_interface_wire((CWInterface *)(id)s, &wire);
    assert(s.rawReads == 1 && !strcmp(wire.current_ssid, target.UTF8String));
    s.ssidData = nil;
    bs_fill_interface_wire((CWInterface *)(id)s, &wire);
    assert(!wire.location_authorized && !strcmp(wire.current_ssid, "<Hidden/Redacted>"));
    s.channelNumber = 0;
    bs_fill_interface_wire((CWInterface *)(id)s, &wire);
    assert(wire.state == BS_WLAN_STATE_DISCONNECTED && !wire.channel && !wire.current_ssid[0]);
    assert(!s.scans && !s.joins);
    puts("PASS 100 interface reports, one sample per field, redaction and disconnect");
}

static Stub *stub(NSString *name) {
    Stub *s = [Stub new];
    s.ssid = name;
    s.ssidData = [name dataUsingEncoding:NSUTF8StringEncoding];
    s.bssid = @"02:00:00:00:00:11";
    s.security = kCWSecurityWPA2Personal;
    s.channelNumber = 36;
    s.powerOn = YES;
    return s;
}

static uint32_t connectRequest(BsWlanConnectReq *req) {
    void *reply = NULL;
    uint32_t status, len;
    assert(bs_wlan_handle_request(BS_CMD_WLAN_CONNECT, req, sizeof(*req), &status, &reply, &len) == 0);
    assert(len == sizeof(BsWlanOpResp));
    assert((status == BS_OK) == (((BsWlanOpResp *)reply)->win32_error == 0));
    bs_wlan_free(reply);
    return status;
}

static void list(BOOL expectConnected) {
    uint8_t guid[16] = {0};
    void *reply = NULL;
    uint32_t status, len;
    assert(bs_wlan_handle_request(BS_CMD_WLAN_GET_NETWORKS, guid, sizeof(guid), &status, &reply, &len) == 0);
    assert(status == BS_OK && len == sizeof(BsWlanNetworksResp));
    BsWlanNetworksResp *nets = reply;
    assert(nets->count > 0 && !!(nets->networks[0].flags & 1u) == expectConnected);
    bs_wlan_free(reply);
}

static void scan(BsWlanScanReq *req) {
    uint32_t status, len;
    void *reply = NULL;
    assert(bs_wlan_handle_request(BS_CMD_WLAN_SCAN, req, sizeof(*req), &status, &reply, &len) == 0);
    assert(status == BS_OK && len == sizeof(BsWlanOpResp));
    bs_wlan_free(reply);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        assert(setenv("BAMBUSCAN_WLAN_PROFILES_DIR", argv[1], 1) == 0);
        unsetenv("BAMBUSCAN_WLAN_DRY_RUN");
        NSString *target = @"BAMBU_TEST000001";
        interfaceReports(target);
        Stub *iface = stub(target), *ap = stub(target);
        fakeInterface = iface;
        iface.cachedScanResults = [NSSet setWithObject:ap];
        BsWlanConnectReq req = {0};
        req.mode = 2;
        req.ssid_len = (uint32_t)target.length;
        memcpy(req.ssid, target.UTF8String, req.ssid_len);
        for (int i=0; i<25; i++) {
            assert(connectRequest(&req) == BS_OK);
            list(YES);
        }
        assert(!iface.scans && !iface.joins);
        Stub *elsewhere = stub(@"other");
        elsewhere.bssid = @"02:00:00:00:00:22";
        g_scan_cache[@"stub0"] = @[elsewhere];
        list(YES); // current AP missing from application's stale list
        assert(!iface.scans && !iface.joins);
        ap.bssid = elsewhere.bssid;
        list(NO); // cached same-name AP with different BSSID must not be injected
        ap.bssid = iface.bssid;
        iface.ssid = nil;
        list(NO);
        assert(connectRequest(&req) != BS_OK && iface.scans == 1 && iface.joins == 1);
        iface.ssid = target;
        iface.ssidData = elsewhere.ssidData;
        assert(connectRequest(&req) != BS_OK);
        iface.ssidData = ap.ssidData;
        iface.powerOn = NO;
        assert(connectRequest(&req) != BS_OK);
        iface.powerOn = YES;
        iface.channelNumber = 0;
        assert(connectRequest(&req) != BS_OK);
        iface.channelNumber = 36;
        iface.security = kCWSecurityNone;
        assert(connectRequest(&req) != BS_OK);
        iface.security = kCWSecurityWPA2Personal;
        iface.ssid = @"BAMBU_TEST000002";
        assert(connectRequest(&req) != BS_OK);
        iface.ssid = target;
        req.mode = 3;
        assert(connectRequest(&req) != BS_OK && iface.scans == 7 && iface.joins == 7);
        req.mode = 0;
        req.ssid_len = 0;
        strcpy(req.profile_name, "test-profile");
        assert(connectRequest(&req) != BS_OK && iface.scans == 7);
        uint8_t guid[16];
        bs_guid_from_bsd_name(@"stub0", guid);
        NSString *path = bs_profile_file_path(guid, @"test-profile");
        NSDictionary *profile = @{@"ssid":target, @"authentication":@"WPA2PSK", @"encryption":@"AES"};
        NSData *data = [NSJSONSerialization dataWithJSONObject:profile options:0 error:nil];
        assert([data writeToFile:path atomically:YES]);
        assert(connectRequest(&req) == BS_OK && iface.scans == 7);
        req.ssid_len = 1;
        assert(connectRequest(&req) != BS_OK && iface.scans == 8);
        req.ssid_len = 0;
        iface.security = kCWSecurityWPA3Personal;
        assert(connectRequest(&req) != BS_OK && iface.scans == 9);
        iface.security = kCWSecurityWPA2Personal;
        void *reply = NULL;
        uint32_t status, len;
        assert(bs_wlan_handle_request(BS_CMD_WLAN_SCAN, guid, 16, &status, &reply, &len) == 0);
        assert(status == BS_OK && iface.scans == 10);
        bs_wlan_free(reply);
        BsWlanScanReq poll = {0};
        scan(&poll);
        NSArray *last = s1_last_full_list;
        uint64_t time = s1_last_full_time;
        assert(last && iface.scans == 11);
        assert(s1_reuse_full_scan((CWInterface *)fakeInterface, last, time + 3000000000ull));
        assert(!s1_reuse_full_scan((CWInterface *)fakeInterface, last, time + 5500000000ull));
        assert(!s1_reuse_full_scan((CWInterface *)fakeInterface, last, time - 1));
        assert(!s1_reuse_full_scan((CWInterface *)fakeInterface, @[(CWNetwork *)(id)elsewhere], time));
        scan(&poll);
        assert(iface.scans == 11 && time == s1_last_full_time);
        iface.bssid = elsewhere.bssid;
        scan(&poll);
        assert(iface.scans == 12);
        iface.bssid = ap.bssid;
        poll.ssid_len = 1;
        poll.ssid[0] = 'X';
        scan(&poll);
        assert(iface.scans == 13 && s1_last_full_list == nil);
        poll.ssid_len = 0;
        scan(&poll);
        assert(iface.scans == 14);
        iface.ssid = nil;
        scan(&poll);
        assert(iface.scans == 15);
        iface.ssid = elsewhere.ssid;
        scan(&poll);
        assert(iface.scans == 16);
        puts("PASS full-scan coalescing, manual targeted scan, expired cache, changed AP, redaction and non-S1 fallback");
        assert(!s1_hotspot_name(@"BAMBU_") && !s1_hotspot_name(@"BAMBU_TEST00000X1") &&
               !s1_hotspot_name(@"bambu_TEST000001") && !s1_hotspot_name(@"BAMBU_TEST00000-"));
        puts("PASS CoreWLAN lab: 25 repeated secure requests + implicit lists, 0 scans / joins. First scan and fallbacks verified.");
    }
}
