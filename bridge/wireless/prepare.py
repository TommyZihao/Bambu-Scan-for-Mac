"""Stage only pinned macport v0.1.2 inputs. Never edit an upstream checkout."""
import hashlib
from pathlib import Path
import sys


def stage(upstream, output):
    here = Path(__file__).resolve().parent
    output.mkdir(mode=0o700, parents=False, exist_ok=False)
    for line in (here / "upstream.sha256").read_text().splitlines():
        digest, name = line.split()
        data = (upstream / name).read_bytes()
        if hashlib.sha256(data).hexdigest() != digest:
            raise SystemExit(f"Unexpected macport 0.1.2 input: {name}")
        dest = output / name
        dest.parent.mkdir(exist_ok=True, parents=True)
        dest.write_bytes(data)
    src = output / "native/wlan-runtime/bs_wlan.m"
    src.with_name("association.h").write_bytes((here / "association.h").read_bytes())
    text = src.read_text()
    for anchor, replacement in [
        ('#include "bs_wlan.h"', '#include "bs_wlan.h"\n#include "association.h"'),
        # Each CoreWLAN getter can involve IPC. Use request-local values for
        # the interface report only, never cached association credentials.
        ('''    BOOL connected = (iface.ssid != nil || iface.wlanChannel != nil);''',
         '''    NSString *ssid = iface.ssid;
    CWChannel *channel = iface.wlanChannel;
    BOOL connected = (ssid != nil || channel != nil);'''),
        ('iface.wlanChannel ? (uint32_t)iface.wlanChannel.channelNumber : 0u',
         '(uint32_t)channel.channelNumber'),
        ('''    if (iface.ssid && iface.ssid.length > 0) {
        bs_copy_cstr(out->current_ssid, sizeof(out->current_ssid), iface.ssid);
    } else if (iface.ssidData && iface.ssidData.length > 0) {
        size_t n = iface.ssidData.length;''',
         '''    NSData *raw = ssid.length ? nil : iface.ssidData;
    if (ssid.length > 0) {
        bs_copy_cstr(out->current_ssid, sizeof(out->current_ssid), ssid);
    } else if (raw.length > 0) {
        size_t n = raw.length;'''),
        ('memcpy(out->current_ssid, iface.ssidData.bytes, n);',
         'memcpy(out->current_ssid, raw.bytes, n);'),
        ('bs_parse_mac(iface.hardwareAddress, out->hw_mac);', 'bs_parse_mac(hw, out->hw_mac);'),
        ('bs_is_location_authorized() || (iface.ssid && iface.ssid.length > 0)',
         'bs_is_location_authorized() || ssid.length > 0'),
        ('if (connected && (!iface.ssid || iface.ssid.length == 0))',
         'if (connected && ssid.length == 0)'),
        ('    NSError *err = nil;\n    NSSet<CWNetwork *> *nets = [iface scanForNetworksWithName:targetSsid\n',
         '''    BOOL full = req_len == sizeof(BsWlanScanReq) && ((const BsWlanScanReq *)req)->ssid_len == 0 &&
                ((const BsWlanScanReq *)req)->reserved == 0;
    uint64_t began = s1_scan_now();
    if (full && s1_reuse_full_scan(iface, g_scan_cache[iface.interfaceName ?: bs_guid_hex(resolved)], began)) {
        return bs_return_op(BS_OK, BS_WIN32_SUCCESS, 0, out_status, out_resp, out_resp_len);
    }
    s1_last_full_list = nil;
    NSError *err = nil;
    NSSet<CWNetwork *> *nets = [iface scanForNetworksWithName:targetSsid
'''),
        ('    if (!nets) {\n        /* Fallback to cached results',
         '    BOOL fresh = full && nets.count > 0 && !err;\n    if (!nets) {\n        /* Fallback to cached results'),
        ('    g_scan_cache[key] = sorted ?: @[];',
         '''    g_scan_cache[key] = sorted ?: @[];
    if (fresh) {
        s1_last_full_list = sorted;
        s1_last_full_time = began;
    }'''),
        ('NSArray<CWNetwork *> *nets = g_scan_cache[key];',
         'NSArray<CWNetwork *> *nets = s1_candidates(iface, g_scan_cache[key]);'),
        ('NSString *password = nil;', 'NSString *password = nil;\n    NSDictionary *requestedProfile = nil;'),
        ('targetSsid = rec[@"ssid"];', 'requestedProfile = rec;\n        targetSsid = rec[@"ssid"];'),
        ('    /* Targeted scan for the requested SSID', '''    // An idempotent association is NOT proof of a scanner handshake.
    // Only a resolved, compatible profile or an explicit secure discovery request qualifies.
    BOOL profile = creq->mode == 0 && requestedProfile &&
                   [requestedProfile[@"ssid"] isEqualToString:targetSsid] &&
                   [requestedProfile[@"encryption"] isEqualToString:@"AES"] &&
                   [requestedProfile[@"authentication"] isKindOfClass:NSString.class];
    BOOL direct = creq->mode == 2 && !requestedProfile && creq->ssid_len > 0;
    BOOL agrees = creq->ssid_len == 0 ||
                  (creq->ssid_len <= sizeof(creq->ssid) &&
                   [[targetSsid dataUsingEncoding:NSUTF8StringEncoding]
                       isEqualToData:[NSData dataWithBytes:creq->ssid length:creq->ssid_len]]);
    if ((!dry || strcmp(dry, "1") != 0) && (profile || direct) && agrees &&
        s1_associated(iface, targetSsid, requestedProfile[@"authentication"])) {
        fprintf(stderr, "[S1-WLAN] reused current association\\n");
        return bs_return_op(BS_OK, BS_WIN32_SUCCESS, 0, out_status, out_resp, out_resp_len);
    }

    /* Targeted scan for the requested SSID'''),
    ]:
        if text.count(anchor) != 1:
            raise SystemExit(f"Unexpected patch context: {anchor}")
        text = text.replace(anchor, replacement)
    src.write_text(text)


if __name__ == "__main__":
    stage(Path(sys.argv[1]), Path(sys.argv[2]))
