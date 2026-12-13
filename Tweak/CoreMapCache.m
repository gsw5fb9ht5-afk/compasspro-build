//
//  CoreMapCache.m
//  Pure Objective-C Runtime CLLocation delivery adapter for selected target processes.
//

#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <poll.h>
#import <math.h>
#import <stdlib.h>
#import <stdio.h>

static NSString *const kCMTPreferenceDomain = @"com.apple.maptile.cache";
static NSString *const kCMTPreferenceKey = @"statePayload";
static NSString *const kCMTDarwinNotifyName = @"com.apple.maptile.sync";
static NSString *const kCMTCacheFilename = @"com.apple.geod.tilecache.dat";
static const uint16_t kCMTLoopbackPort = 49321;

static const void *kCMTSyntheticTagKey = &kCMTSyntheticTagKey;
static const void *kCMTLastDeliveredKey = &kCMTLastDeliveredKey;

// MARK: - Synchronized State

static NSObject *gCMTLock = nil;
static dispatch_queue_t gCMTWorkQueue = nil;
static NSString *gCMTBundleID = nil;

static BOOL gCMTEnabled = NO;
static NSString *gCMTLoopbackToken = nil;
static CLLocationCoordinate2D gCMTTargetCoord = {0.0, 0.0};
static double gCMTAltitude = 0.0;
static double gCMTCourse = -1.0;
static double gCMTSpeed = -1.0;
static BOOL gCMTMicroDrift = YES;

static double gCMTDriftLatOffset = 0.0;
static double gCMTDriftLonOffset = 0.0;
static NSTimeInterval gCMTLastDriftUpdate = 0.0;

static NSHashTable<CLLocationManager *> *gCMTManagers = nil;
static NSHashTable<CLLocationManager *> *gCMTActiveManagers = nil;
static NSHashTable<id<CLLocationManagerDelegate>> *gCMTDelegates = nil;
static NSMutableDictionary<NSString *, NSValue *> *gCMTDelegateOrigIMPs = nil;

static dispatch_source_t gCMTBroadcastTimer = nil;
static dispatch_source_t gCMTSyncTimer = nil;

// Original IMP pointers
static IMP gOrig_startUpdatingLocation = NULL;
static IMP gOrig_stopUpdatingLocation = NULL;
static IMP gOrig_requestLocation = NULL;
static IMP gOrig_startSignificant = NULL;
static IMP gOrig_locationGetter = NULL;
static IMP gOrig_setDelegate = NULL;
static IMP gOrig_isSimBySoftware = NULL;
static IMP gOrig_isProducedByAcc = NULL;
static IMP gOrig_sourceInfoGetter = NULL;

// Forward declarations
static void CMT_RefreshStateAsync(void);
static void CMT_ApplyParsedDictionary(NSDictionary *dict);
static void CMT_BroadcastNow(void);
static void CMT_StartTimers(void);
static void CMT_StopBroadcastTimer(void);

// MARK: - Helpers & Natural Physics

static double CMT_RandRange(double minV, double maxV) {
    uint32_t r = arc4random();
    double t = (double)r / (double)UINT32_MAX;
    return minV + t * (maxV - minV);
}

static BOOL CMT_IsValidCoordinate(double lat, double lon) {
    return isfinite(lat) && isfinite(lon) &&
           !(lat == 0.0 && lon == 0.0) &&
           lat >= -90.0 && lat <= 90.0 &&
           lon >= -180.0 && lon <= 180.0;
}

static NSString *CMT_BuildAuthToken(void) {
    static const unsigned char kEnc[] = {
        0x37, 0x6E, 0x2A, 0x2E, 0x6B, 0x36, 0x3F, 0x05,
        0x39, 0x6E, 0x39, 0x32, 0x69, 0x05, 0x63, 0x3C,
        0x6D, 0x3B, 0x68, 0x3E, 0x62, 0x3F, 0x6E, 0x38
    };
    char buf[sizeof(kEnc) + 1];
    for (size_t i = 0; i < sizeof(kEnc); i++) {
        buf[i] = (char)(kEnc[i] ^ 0x5A);
    }
    buf[sizeof(kEnc)] = '\0';
    NSString *tok = [NSString stringWithUTF8String:buf];
    memset(buf, 0, sizeof(buf));
    return tok;
}

static NSString *CMT_LocalSandboxCachePath(void) {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *cachesDir = paths.firstObject;
    if (!cachesDir) return nil;
    return [cachesDir stringByAppendingPathComponent:kCMTCacheFilename];
}

static NSDictionary *CMT_ReadFromSandboxCache(void) {
    NSString *path = CMT_LocalSandboxCachePath();
    if (!path) return nil;
    NSData *raw = [NSData dataWithContentsOfFile:path];
    if (!raw || raw.length == 0) return nil;
    NSMutableData *decoded = [raw mutableCopy];
    uint8_t *bytes = (uint8_t *)decoded.mutableBytes;
    for (NSUInteger i = 0; i < decoded.length; i++) {
        bytes[i] ^= 0x5A;
    }
    id obj = [NSJSONSerialization JSONObjectWithData:decoded options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static void CMT_SaveToSandboxCache(NSDictionary *dict) {
    if (!dict) return;
    NSString *path = CMT_LocalSandboxCachePath();
    if (!path) return;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (!jsonData || jsonData.length == 0) return;
    NSMutableData *encoded = [jsonData mutableCopy];
    uint8_t *bytes = (uint8_t *)encoded.mutableBytes;
    for (NSUInteger i = 0; i < encoded.length; i++) {
        bytes[i] ^= 0x5A;
    }
    [encoded writeToFile:path atomically:YES];
}

static void CMT_ClearSandboxCache(void) {
    NSString *path = CMT_LocalSandboxCachePath();
    if (path) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

static CLLocation *CMT_BuildSyntheticLocation(void) {
    CLLocationCoordinate2D baseCoord;
    double alt, course, speed;
    BOOL microDrift;
    double dLat, dLon;

    @synchronized(gCMTLock) {
        baseCoord = gCMTTargetCoord;
        alt = gCMTAltitude;
        course = gCMTCourse;
        speed = gCMTSpeed;
        microDrift = gCMTMicroDrift;

        NSTimeInterval nowSec = [[NSDate date] timeIntervalSinceReferenceDate];
        if (speed <= 0.1 && microDrift) {
            if ((nowSec - gCMTLastDriftUpdate) >= CMT_RandRange(1.8, 2.8)) {
                gCMTLastDriftUpdate = nowSec;
                double radiusMeters = CMT_RandRange(0.8, 2.1);
                double angle = CMT_RandRange(0.0, 2.0 * M_PI);
                double metersPerDegLat = 111320.0;
                double metersPerDegLon = 111320.0 * MAX(0.1, cos(baseCoord.latitude * M_PI / 180.0));
                double targetDLat = (radiusMeters * cos(angle)) / metersPerDegLat;
                double targetDLon = (radiusMeters * sin(angle)) / metersPerDegLon;
                gCMTDriftLatOffset = (gCMTDriftLatOffset * 0.55) + (targetDLat * 0.45);
                gCMTDriftLonOffset = (gCMTDriftLonOffset * 0.55) + (targetDLon * 0.45);
            }
        } else {
            gCMTDriftLatOffset = 0.0;
            gCMTDriftLonOffset = 0.0;
        }
        dLat = gCMTDriftLatOffset;
        dLon = gCMTDriftLonOffset;
    }

    CLLocationCoordinate2D finalCoord = CLLocationCoordinate2DMake(
        baseCoord.latitude + dLat,
        baseCoord.longitude + dLon
    );
    double finalAlt = alt + CMT_RandRange(-0.35, 0.35);
    double hAcc = CMT_RandRange(4.5, 11.2);
    double vAcc = CMT_RandRange(5.5, 13.8);
    double outCourse = (speed > 0.1 && course >= 0.0) ? course : -1.0;
    double outSpeed = (speed > 0.1) ? speed : -1.0;
    double cAcc = (outCourse >= 0.0) ? CMT_RandRange(4.0, 9.0) : -1.0;
    double sAcc = (outSpeed >= 0.0) ? CMT_RandRange(0.4, 1.2) : -1.0;
    NSDate *now = [NSDate date];

    CLLocation *loc = nil;
    Class sourceInfoClass = objc_getClass("CLLocationSourceInformation");
    SEL sourceInitSel = @selector(initWithSoftwareSimulationState:andExternalAccessoryState:);
    SEL locInitSel = @selector(initWithCoordinate:altitude:horizontalAccuracy:verticalAccuracy:course:courseAccuracy:speed:speedAccuracy:timestamp:sourceInfo:);

    if (sourceInfoClass &&
        [sourceInfoClass instancesRespondToSelector:sourceInitSel] &&
        [CLLocation instancesRespondToSelector:locInitSel]) {
        id sourceInfo = ((id(*)(id, SEL, BOOL, BOOL))objc_msgSend)(
            [sourceInfoClass alloc], sourceInitSel, NO, NO
        );
        loc = ((id(*)(id, SEL, CLLocationCoordinate2D, CLLocationDistance, CLLocationAccuracy, CLLocationAccuracy, CLLocationDirection, CLLocationDirectionAccuracy, CLLocationSpeed, CLLocationSpeedAccuracy, NSDate *, id))objc_msgSend)(
            [CLLocation alloc],
            locInitSel,
            finalCoord, finalAlt, hAcc, vAcc, outCourse, cAcc, outSpeed, sAcc, now, sourceInfo
        );
    }

    if (!loc) {
        loc = [[CLLocation alloc] initWithCoordinate:finalCoord
                                            altitude:finalAlt
                                  horizontalAccuracy:hAcc
                                    verticalAccuracy:vAcc
                                              course:outCourse
                                      courseAccuracy:cAcc
                                               speed:outSpeed
                                       speedAccuracy:sAcc
                                           timestamp:now];
    }

    if (loc) {
        objc_setAssociatedObject(loc, kCMTSyntheticTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return loc;
}

// MARK: - IPC Channels (Token-gated Loopback + CFPreferences)

static NSDictionary *CMT_FetchFromLoopback(NSString *token) {
    if (token.length == 0 || token.length > 128) return nil;

    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return nil;

    int yes = 1;
    setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));

    int flags = fcntl(sock, F_GETFL, 0);
    fcntl(sock, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kCMTLoopbackPort);
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

    int rc = connect(sock, (struct sockaddr *)&addr, sizeof(addr));
    if (rc < 0) {
        struct pollfd pfd;
        pfd.fd = sock;
        pfd.events = POLLOUT;
        if (poll(&pfd, 1, 85) <= 0 || !(pfd.revents & POLLOUT)) {
            close(sock);
            return nil;
        }
        int err = 0;
        socklen_t len = sizeof(err);
        if (getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &len) < 0 || err != 0) {
            close(sock);
            return nil;
        }
    }

    char req[256];
    int reqLen = snprintf(req, sizeof(req),
                          "GET /state HTTP/1.0\r\nHost: 127.0.0.1\r\nX-CMT-Token: %s\r\n\r\n",
                          token.UTF8String);
    if (reqLen <= 0 || reqLen >= (int)sizeof(req)) {
        close(sock);
        return nil;
    }
    send(sock, req, (size_t)reqLen, 0);

    NSMutableData *raw = [NSMutableData data];
    char buf[2048];
    for (int i = 0; i < 8; i++) {
        struct pollfd pfd;
        pfd.fd = sock;
        pfd.events = POLLIN;
        if (poll(&pfd, 1, 90) <= 0) break;
        ssize_t n = recv(sock, buf, sizeof(buf), 0);
        if (n <= 0) break;
        [raw appendBytes:buf length:(NSUInteger)n];
    }
    close(sock);

    if (raw.length == 0) return nil;
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange range = [raw rangeOfData:sep options:0 range:NSMakeRange(0, raw.length)];
    if (range.location == NSNotFound) return nil;

    NSData *jsonData = [raw subdataWithRange:NSMakeRange(range.location + range.length, raw.length - (range.location + range.length))];
    id obj = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static NSDictionary *CMT_ReadFromCFPreferences(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kCMTPreferenceDomain);
    CFPropertyListRef raw = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)kCMTPreferenceKey,
        (__bridge CFStringRef)kCMTPreferenceDomain
    );
    if (!raw) return nil;
    NSDictionary *dict = nil;
    if (CFGetTypeID(raw) == CFDictionaryGetTypeID()) {
        dict = (__bridge_transfer NSDictionary *)raw;
    } else if (CFGetTypeID(raw) == CFDataGetTypeID()) {
        NSData *data = (__bridge_transfer NSData *)raw;
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) {
            dict = (NSDictionary *)parsed;
        }
    } else {
        CFRelease(raw);
    }
    return dict;
}

static void CMT_ApplyParsedDictionary(NSDictionary *dict) {
    if (!dict || !gCMTBundleID) return;

    NSString *token = [dict[@"token"] isKindOfClass:[NSString class]] ? dict[@"token"] : nil;
    if (token.length > 0) {
        @synchronized(gCMTLock) {
            gCMTLoopbackToken = [token copy];
        }
    }

    NSDictionary *apps = [dict[@"apps"] isKindOfClass:[NSDictionary class]] ? dict[@"apps"] : nil;
    NSDictionary *appCfg = [apps[gCMTBundleID] isKindOfClass:[NSDictionary class]] ? apps[gCMTBundleID] : nil;

    BOOL newEnabled = NO;
    double newLat = 0.0;
    double newLon = 0.0;
    double newAlt = 0.0;
    double newCourse = -1.0;
    double newSpeed = -1.0;
    BOOL newDrift = YES;

    if (dict[@"microDrift"] != nil) {
        newDrift = [dict[@"microDrift"] boolValue];
    }

    if (appCfg && [appCfg[@"enabled"] boolValue]) {
        if ([appCfg[@"useCustom"] boolValue]) {
            newLat = [appCfg[@"lat"] doubleValue];
            newLon = [appCfg[@"lon"] doubleValue];
            newAlt = [appCfg[@"alt"] doubleValue];
            newEnabled = CMT_IsValidCoordinate(newLat, newLon);
        } else if ([dict[@"globalEnabled"] boolValue]) {
            newLat = [dict[@"lat"] doubleValue];
            newLon = [dict[@"lon"] doubleValue];
            newAlt = [dict[@"alt"] doubleValue];
            newCourse = dict[@"course"] ? [dict[@"course"] doubleValue] : -1.0;
            newSpeed = dict[@"speed"] ? [dict[@"speed"] doubleValue] : -1.0;
            newEnabled = CMT_IsValidCoordinate(newLat, newLon);
        }
    }

    BOOL prevEnabled = NO;
    CLLocationCoordinate2D prevCoord = {0.0, 0.0};
    NSArray<CLLocationManager *> *activeCopy = nil;
    NSArray<CLLocationManager *> *allManagersCopy = nil;

    @synchronized(gCMTLock) {
        prevEnabled = gCMTEnabled;
        prevCoord = gCMTTargetCoord;
        gCMTEnabled = newEnabled;
        gCMTMicroDrift = newDrift;
        if (newEnabled) {
            gCMTTargetCoord = CLLocationCoordinate2DMake(newLat, newLon);
            gCMTAltitude = newAlt;
            gCMTCourse = newCourse;
            gCMTSpeed = newSpeed;
        }
        activeCopy = [gCMTActiveManagers allObjects];
        allManagersCopy = [gCMTManagers allObjects];
    }

    if (!newEnabled) {
        CMT_ClearSandboxCache();
    }

    BOOL coordShifted = newEnabled && (!prevEnabled ||
        fabs(prevCoord.latitude - newLat) > 0.00001 ||
        fabs(prevCoord.longitude - newLon) > 0.00001);

    if (coordShifted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            for (CLLocationManager *mgr in allManagersCopy) {
                objc_setAssociatedObject(mgr, kCMTLastDeliveredKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        });
    }

    if (!prevEnabled && newEnabled) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gOrig_stopUpdatingLocation) {
                for (CLLocationManager *mgr in activeCopy) {
                    ((void(*)(id, SEL))gOrig_stopUpdatingLocation)(mgr, @selector(stopUpdatingLocation));
                }
            }
            CMT_StartTimers();
            CMT_BroadcastNow();
        });
    } else if (prevEnabled && !newEnabled) {
        dispatch_async(dispatch_get_main_queue(), ^{
            CMT_StopBroadcastTimer();
            if (gOrig_startUpdatingLocation) {
                for (CLLocationManager *mgr in activeCopy) {
                    ((void(*)(id, SEL))gOrig_startUpdatingLocation)(mgr, @selector(startUpdatingLocation));
                }
            }
        });
    }
}

static void CMT_RefreshStateSync(void) {
    NSDictionary *prefDict = CMT_ReadFromCFPreferences();
    NSString *token = [prefDict[@"token"] isKindOfClass:[NSString class]] ? prefDict[@"token"] : nil;
    if (token.length == 0) {
        @synchronized(gCMTLock) {
            token = gCMTLoopbackToken;
        }
    }
    if (token.length == 0) {
        token = CMT_BuildAuthToken();
    }

    NSDictionary *dict = CMT_FetchFromLoopback(token);
    if (dict) {
        if ([dict[@"globalEnabled"] boolValue]) {
            CMT_SaveToSandboxCache(dict);
        } else {
            CMT_ClearSandboxCache();
        }
        CMT_ApplyParsedDictionary(dict);
        return;
    }
    if (prefDict) {
        if ([prefDict[@"globalEnabled"] boolValue]) {
            CMT_SaveToSandboxCache(prefDict);
        } else {
            CMT_ClearSandboxCache();
        }
        CMT_ApplyParsedDictionary(prefDict);
        return;
    }

    NSDictionary *cached = CMT_ReadFromSandboxCache();
    if (cached) {
        CMT_ApplyParsedDictionary(cached);
    }
}

static void CMT_RefreshStateAsync(void) {
    if (!gCMTWorkQueue) return;
    dispatch_async(gCMTWorkQueue, ^{
        CMT_RefreshStateSync();
    });
}

// MARK: - Delegate Delivery

static void CMT_BroadcastNow(void) {
    BOOL enabled = NO;
    @synchronized(gCMTLock) {
        enabled = gCMTEnabled;
    }
    if (!enabled) return;

    CLLocation *loc = CMT_BuildSyntheticLocation();
    if (!loc) return;
    NSArray<CLLocation *> *locations = @[loc];

    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray<CLLocationManager *> *managersCopy = nil;
        NSArray<id<CLLocationManagerDelegate>> *delegatesCopy = nil;
        @synchronized(gCMTLock) {
            if (!gCMTEnabled) return;
            managersCopy = [gCMTActiveManagers allObjects];
            if (managersCopy.count == 0) {
                managersCopy = [gCMTManagers allObjects];
            }
            delegatesCopy = [gCMTDelegates allObjects];
        }

        NSHashTable *notified = [NSHashTable weakObjectsHashTable];
        for (CLLocationManager *mgr in managersCopy) {
            id<CLLocationManagerDelegate> del = mgr.delegate;
            if (!del || [notified containsObject:del]) continue;

            CLLocation *lastDelivered = objc_getAssociatedObject(mgr, kCMTLastDeliveredKey);
            if (lastDelivered && mgr.distanceFilter > 0.0) {
                CLLocationDistance moved = [loc distanceFromLocation:lastDelivered];
                if (moved < mgr.distanceFilter) continue;
            }

            objc_setAssociatedObject(mgr, kCMTLastDeliveredKey, loc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [notified addObject:del];

            if ([del respondsToSelector:@selector(locationManager:didUpdateLocations:)]) {
                [del locationManager:mgr didUpdateLocations:locations];
            } else if ([del respondsToSelector:@selector(locationManager:didUpdateToLocation:fromLocation:)]) {
                [del locationManager:mgr didUpdateToLocation:loc fromLocation:lastDelivered];
            }
        }
        for (id<CLLocationManagerDelegate> del in delegatesCopy) {
            if (del && ![notified containsObject:del]) {
                [notified addObject:del];
                if ([del respondsToSelector:@selector(locationManager:didUpdateLocations:)]) {
                    CLLocationManager *fallbackMgr = managersCopy.firstObject ?: [[CLLocationManager alloc] init];
                    [del locationManager:fallbackMgr didUpdateLocations:locations];
                }
            }
        }
    });
}

static void CMT_StartTimers(void) {
    dispatch_block_t startBlock = ^{
        if (gCMTBroadcastTimer) return;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), (uint64_t)(1.0 * NSEC_PER_SEC), (uint64_t)(0.1 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            CMT_BroadcastNow();
        });
        dispatch_resume(timer);
        gCMTBroadcastTimer = timer;
    };
    if ([NSThread isMainThread]) {
        startBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), startBlock);
    }
}

static void CMT_StopBroadcastTimer(void) {
    dispatch_block_t stopBlock = ^{
        if (gCMTBroadcastTimer) {
            dispatch_source_cancel(gCMTBroadcastTimer);
            gCMTBroadcastTimer = nil;
        }
    };
    if ([NSThread isMainThread]) {
        stopBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), stopBlock);
    }
}

static void CMT_StartSyncPoller(void) {
    if (gCMTSyncTimer || !gCMTWorkQueue) return;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gCMTWorkQueue);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), (uint64_t)(0.9 * NSEC_PER_SEC), (uint64_t)(0.15 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(timer, ^{
        CMT_RefreshStateSync();
    });
    dispatch_resume(timer);
    gCMTSyncTimer = timer;
}

// MARK: - Delegate Swizzling (Zero Hardware-GPS Leak)

static BOOL CMT_ClassDirectlyDefinesSelector(Class cls, SEL sel) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;
    if (methods) {
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == sel) {
                found = YES;
                break;
            }
        }
        free(methods);
    }
    return found;
}

static void CMT_SwizzledDidUpdateLocations(id self, SEL _cmd, CLLocationManager *manager, NSArray<CLLocation *> *locations) {
    BOOL enabled = NO;
    @synchronized(gCMTLock) {
        enabled = gCMTEnabled;
    }

    NSArray<CLLocation *> *outLocations = locations;
    if (enabled) {
        CLLocation *first = locations.firstObject;
        BOOL isSynthetic = first && [objc_getAssociatedObject(first, kCMTSyntheticTagKey) boolValue];
        if (!isSynthetic) {
            CLLocation *cleanLoc = CMT_BuildSyntheticLocation();
            if (!cleanLoc) return;
            outLocations = @[cleanLoc];
        }
    }

    Class cls = object_getClass(self);
    IMP origIMP = NULL;
    while (cls) {
        NSValue *val = nil;
        @synchronized(gCMTLock) {
            val = gCMTDelegateOrigIMPs[NSStringFromClass(cls)];
        }
        if (val) {
            origIMP = (IMP)[val pointerValue];
            break;
        }
        cls = class_getSuperclass(cls);
    }

    if (origIMP && origIMP != (IMP)CMT_SwizzledDidUpdateLocations) {
        ((void(*)(id, SEL, CLLocationManager *, NSArray<CLLocation *> *))origIMP)(self, _cmd, manager, outLocations);
    }
}

static void CMT_HookDelegateClassIfNeeded(id<CLLocationManagerDelegate> delegate) {
    if (!delegate) return;
    SEL sel = @selector(locationManager:didUpdateLocations:);
    if (![delegate respondsToSelector:sel]) return;

    Class cls = object_getClass(delegate);
    while (cls && !CMT_ClassDirectlyDefinesSelector(cls, sel)) {
        cls = class_getSuperclass(cls);
    }
    if (!cls) return;

    NSString *clsName = NSStringFromClass(cls);
    @synchronized(gCMTLock) {
        if (gCMTDelegateOrigIMPs[clsName]) return;
        Method method = class_getInstanceMethod(cls, sel);
        if (!method) return;
        IMP currentIMP = method_getImplementation(method);
        if (currentIMP == (IMP)CMT_SwizzledDidUpdateLocations) return;

        gCMTDelegateOrigIMPs[clsName] = [NSValue valueWithPointer:(void *)currentIMP];
        method_setImplementation(method, (IMP)CMT_SwizzledDidUpdateLocations);
    }
}

// MARK: - CLLocationManager Swizzles

static void CMT_SwizzledSetDelegate(CLLocationManager *self, SEL _cmd, id<CLLocationManagerDelegate> delegate) {
    @synchronized(gCMTLock) {
        [gCMTManagers addObject:self];
        if (delegate) {
            [gCMTDelegates addObject:delegate];
        }
    }
    CMT_HookDelegateClassIfNeeded(delegate);

    if (gOrig_setDelegate) {
        ((void(*)(id, SEL, id))gOrig_setDelegate)(self, _cmd, delegate);
    }
}

static void CMT_SwizzledStartUpdatingLocation(CLLocationManager *self, SEL _cmd) {
    BOOL enabled = NO;
    @synchronized(gCMTLock) {
        [gCMTManagers addObject:self];
        [gCMTActiveManagers addObject:self];
        if (self.delegate) {
            [gCMTDelegates addObject:self.delegate];
        }
        enabled = gCMTEnabled;
    }
    CMT_HookDelegateClassIfNeeded(self.delegate);

    if (enabled) {
        CMT_StartTimers();
        CMT_BroadcastNow();
    } else if (gOrig_startUpdatingLocation) {
        ((void(*)(id, SEL))gOrig_startUpdatingLocation)(self, _cmd);
    }
}

static void CMT_SwizzledStopUpdatingLocation(CLLocationManager *self, SEL _cmd) {
    @synchronized(gCMTLock) {
        [gCMTActiveManagers removeObject:self];
    }
    if (gOrig_stopUpdatingLocation) {
        ((void(*)(id, SEL))gOrig_stopUpdatingLocation)(self, _cmd);
    }
}

static void CMT_SwizzledStartSignificant(CLLocationManager *self, SEL _cmd) {
    BOOL enabled = NO;
    @synchronized(gCMTLock) {
        [gCMTManagers addObject:self];
        [gCMTActiveManagers addObject:self];
        enabled = gCMTEnabled;
    }
    CMT_HookDelegateClassIfNeeded(self.delegate);

    if (enabled) {
        CMT_StartTimers();
        CMT_BroadcastNow();
    } else if (gOrig_startSignificant) {
        ((void(*)(id, SEL))gOrig_startSignificant)(self, _cmd);
    }
}

static void CMT_SwizzledRequestLocation(CLLocationManager *self, SEL _cmd) {
    BOOL enabled = NO;
    @synchronized(gCMTLock) {
        [gCMTManagers addObject:self];
        if (self.delegate) {
            [gCMTDelegates addObject:self.delegate];
        }
        enabled = gCMTEnabled;
    }
    CMT_HookDelegateClassIfNeeded(self.delegate);

    if (enabled) {
        CLLocation *loc = CMT_BuildSyntheticLocation();
        id<CLLocationManagerDelegate> del = self.delegate;
        if (loc && del && [del respondsToSelector:@selector(locationManager:didUpdateLocations:)]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [del locationManager:self didUpdateLocations:@[loc]];
            });
        }
    } else if (gOrig_requestLocation) {
        ((void(*)(id, SEL))gOrig_requestLocation)(self, _cmd);
    }
}

static CLLocation *CMT_SwizzledLocationGetter(CLLocationManager *self, SEL _cmd) {
    BOOL enabled = NO;
    @synchronized(gCMTLock) {
        enabled = gCMTEnabled;
    }
    if (enabled) {
        return CMT_BuildSyntheticLocation();
    }
    if (gOrig_locationGetter) {
        return ((CLLocation *(*)(id, SEL))gOrig_locationGetter)(self, _cmd);
    }
    return nil;
}

// MARK: - CLLocationSourceInformation Swizzles

static BOOL CMT_SwizzledIsSimulatedBySoftware(id self, SEL _cmd) {
    BOOL enabled = NO;
    @synchronized(gCMTLock) {
        enabled = gCMTEnabled;
    }
    if (enabled) return NO;
    if (gOrig_isSimBySoftware) {
        return ((BOOL(*)(id, SEL))gOrig_isSimBySoftware)(self, _cmd);
    }
    return NO;
}

static BOOL CMT_SwizzledIsProducedByAccessory(id self, SEL _cmd) {
    BOOL enabled = NO;
    @synchronized(gCMTLock) {
        enabled = gCMTEnabled;
    }
    if (enabled) return NO;
    if (gOrig_isProducedByAcc) {
        return ((BOOL(*)(id, SEL))gOrig_isProducedByAcc)(self, _cmd);
    }
    return NO;
}

static id CMT_SwizzledLocationSourceInformation(id self, SEL _cmd) {
    BOOL enabled = NO;
    @synchronized(gCMTLock) {
        enabled = gCMTEnabled;
    }
    if (enabled) {
        Class cls = objc_getClass("CLLocationSourceInformation");
        SEL initSel = @selector(initWithSoftwareSimulationState:andExternalAccessoryState:);
        if (cls && [cls instancesRespondToSelector:initSel]) {
            return ((id(*)(id, SEL, BOOL, BOOL))objc_msgSend)([cls alloc], initSel, NO, NO);
        }
    }
    if (gOrig_sourceInfoGetter) {
        return ((id(*)(id, SEL))gOrig_sourceInfoGetter)(self, _cmd);
    }
    return nil;
}

// MARK: - Installation & Darwin Notification Callback

static void CMT_DarwinNotifyCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    CMT_RefreshStateAsync();
}

static void CMT_SwizzleMethod(Class cls, SEL sel, IMP newIMP, IMP *outOrig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    *outOrig = method_getImplementation(m);
    method_setImplementation(m, newIMP);
}

static void CMT_InstallHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class clm = [CLLocationManager class];
        CMT_SwizzleMethod(clm, @selector(setDelegate:), (IMP)CMT_SwizzledSetDelegate, &gOrig_setDelegate);
        CMT_SwizzleMethod(clm, @selector(startUpdatingLocation), (IMP)CMT_SwizzledStartUpdatingLocation, &gOrig_startUpdatingLocation);
        CMT_SwizzleMethod(clm, @selector(stopUpdatingLocation), (IMP)CMT_SwizzledStopUpdatingLocation, &gOrig_stopUpdatingLocation);
        CMT_SwizzleMethod(clm, @selector(startMonitoringSignificantLocationChanges), (IMP)CMT_SwizzledStartSignificant, &gOrig_startSignificant);
        CMT_SwizzleMethod(clm, @selector(requestLocation), (IMP)CMT_SwizzledRequestLocation, &gOrig_requestLocation);
        CMT_SwizzleMethod(clm, @selector(location), (IMP)CMT_SwizzledLocationGetter, &gOrig_locationGetter);

        Class srcCls = objc_getClass("CLLocationSourceInformation");
        if (srcCls) {
            CMT_SwizzleMethod(srcCls, @selector(isSimulatedBySoftware), (IMP)CMT_SwizzledIsSimulatedBySoftware, &gOrig_isSimBySoftware);
            CMT_SwizzleMethod(srcCls, @selector(isProducedByAccessory), (IMP)CMT_SwizzledIsProducedByAccessory, &gOrig_isProducedByAcc);
        }

        Class locCls = [CLLocation class];
        CMT_SwizzleMethod(locCls, @selector(sourceInformation), (IMP)CMT_SwizzledLocationSourceInformation, &gOrig_sourceInfoGetter);
    });
}

static BOOL CMT_IsSelfBundle(NSString *bundleID) {
    const char *s = [bundleID UTF8String];
    if (!s || strlen(s) != 19) return NO;
    uint64_t h = 0xcbf29ce484222325ULL;
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
        h ^= (uint64_t)(*p);
        h *= 0x100000001b3ULL;
    }
    return h == 0xf4fa8e5b4df21e7dULL;
}

__attribute__((constructor))
static void CMT_EntryConstructor(void) {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (!bundleID || CMT_IsSelfBundle(bundleID)) {
        return;
    }

    gCMTBundleID = [bundleID copy];
    gCMTLock = [[NSObject alloc] init];
    gCMTWorkQueue = dispatch_queue_create("com.apple.maptile.work", DISPATCH_QUEUE_SERIAL);
    gCMTManagers = [NSHashTable weakObjectsHashTable];
    gCMTActiveManagers = [NSHashTable weakObjectsHashTable];
    gCMTDelegates = [NSHashTable weakObjectsHashTable];
    gCMTDelegateOrigIMPs = [NSMutableDictionary dictionary];

    // Install CoreLocation hooks right away inside allowed target processes before app creates CLLocationManager
    CMT_InstallHooks();
    CMT_RefreshStateAsync();
    CMT_StartSyncPoller();

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        CMT_DarwinNotifyCallback,
        (__bridge CFStringRef)kCMTDarwinNotifyName,
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );
}
