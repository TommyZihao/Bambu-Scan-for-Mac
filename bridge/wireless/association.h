// Used only inside the experimental macport CoreWLAN process, on its WLAN queue.
// No cross-request state. Neither the assistant nor the journal receives an SSID.
#import <CoreWLAN/CoreWLAN.h>

static BOOL s1_hotspot_name(NSString *s) {
    // Deliberately limited to the naming format tested on S1.
    if (![s isKindOfClass:NSString.class] || s.length != 16 || ![s hasPrefix:@"BAMBU_"]) return NO;
    for (NSUInteger i = 6; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (!(('A' <= c && c <= 'Z') || ('0' <= c && c <= '9'))) return NO;
    }
    return YES;
}

// Require the OS to expose the exact bytes and current, secured association.
// No inference from a profile name, saved password, scan cache or channel alone.
static BOOL s1_associated(CWInterface *iface, NSString *target, NSString *auth) {
    if (!s1_hotspot_name(target) || ![target isEqualToString:iface.ssid] ||
        !iface.powerOn || iface.interfaceMode != kCWInterfaceModeStation ||
        iface.wlanChannel.channelNumber == 0) return NO;
    CWSecurity security = iface.security;
    if (security == kCWSecurityWPA2Personal) {
        if (auth && ![auth isEqualToString:@"WPA2PSK"]) return NO;
    } else if (security == kCWSecurityWPA3Personal) {
        if (auth && ![auth isEqualToString:@"WPA3SAE"]) return NO;
    } else {
        return NO;
    }
    return [[target dataUsingEncoding:NSUTF8StringEncoding] isEqualToData:iface.ssidData] &&
           [target isEqualToString:iface.ssid];
}

// Explicit scans remain explicit. For an implicit list, prefer the already
// associated AP if CoreWLAN has a matching entry. Keep the other candidates.
static NSArray<CWNetwork *> *s1_candidates(CWInterface *iface, NSArray<CWNetwork *> *previous) {
    NSString *target = iface.ssid;
    if (!s1_associated(iface, target, nil)) return previous;
    NSData *bytes = [target dataUsingEncoding:NSUTF8StringEncoding];
    NSString *bssid = iface.bssid;
    if (bssid.length == 0) return previous;
    NSSet<CWNetwork *> *cached = iface.cachedScanResults;
    for (CWNetwork *net in cached) {
        if (net.ibss || ![net.ssidData isEqualToData:bytes] || ![target isEqualToString:net.ssid] ||
            ![bssid isEqualToString:net.bssid] || ![net supportsSecurity:iface.security]) continue;
        if (![target isEqualToString:iface.ssid] || ![bssid isEqualToString:iface.bssid]) return previous;
        NSMutableArray *ordered = [NSMutableArray arrayWithObject:net];
        for (CWNetwork *other in previous ?: cached.allObjects) {
            if (![bssid isEqualToString:other.bssid]) [ordered addObject:other];
        }
        return ordered;
    }
    return previous;
}
