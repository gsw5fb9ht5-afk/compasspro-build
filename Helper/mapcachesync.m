//
//  mapcachesync.m
//  Privileged jbroot helper for Navix+ (V4 Roothide)
//

#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <sys/sysctl.h>
#import <signal.h>
#import <sys/stat.h>
#import <unistd.h>
#import <limits.h>
#import <dlfcn.h>

typedef int (*CMT_ProcPidPathFn)(int pid, void *buffer, uint32_t buffersize);

@interface LSApplicationProxy : NSObject
+ (instancetype)applicationProxyForIdentifier:(NSString *)identifier;
- (NSString *)bundleExecutable;
- (NSURL *)bundleURL;
@end

static NSString *ResolveJBRootPath(void) {
    char rawPath[PATH_MAX];
    uint32_t size = sizeof(rawPath);
    if (_NSGetExecutablePath(rawPath, &size) != 0) {
        return nil;
    }
    char resolved[PATH_MAX];
    if (!realpath(rawPath, resolved)) {
        return nil;
    }
    // <jbroot>/usr/libexec/mapcachesync -> delete 3 components
    NSString *execPath = [NSString stringWithUTF8String:resolved];
    NSString *jbroot = [[[execPath stringByDeletingLastPathComponent]
                         stringByDeletingLastPathComponent]
                        stringByDeletingLastPathComponent];
    return jbroot;
}

static int CmdSyncFilter(NSString *jbroot, NSArray<NSString *> *bundles) {
    NSString *plistPath = [jbroot stringByAppendingPathComponent:@"Library/MobileSubstrate/DynamicLibraries/CoreMapCache.plist"];
    NSArray<NSString *> *effective = bundles.count > 0 ? bundles : @[@"__navixplus.none__"];
    NSDictionary *dict = @{
        @"Filter": @{
            @"Bundles": effective
        }
    };

    NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:dict
                                                                   format:NSPropertyListXMLFormat_v1_0
                                                                  options:0
                                                                    error:nil];
    if (!plistData) return 2;

    NSString *dir = [plistPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

    if (![plistData writeToFile:plistPath atomically:YES]) {
        return 3;
    }
    chown([plistPath UTF8String], 0, 0);
    chmod([plistPath UTF8String], 0644);
    return 0;
}

static int CmdWritePrefs(NSString *jbroot, NSString *base64JSON) {
    if (!base64JSON) return 2;
    NSData *jsonData = [[NSData alloc] initWithBase64EncodedString:base64JSON options:0];
    if (!jsonData) return 3;
    id obj = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return 4;

    NSDictionary *payload = @{ @"statePayload": (NSDictionary *)obj };
    NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:payload
                                                                   format:NSPropertyListBinaryFormat_v1_0
                                                                  options:0
                                                                    error:nil];
    if (!plistData) return 5;

    NSString *prefPath = [jbroot stringByAppendingPathComponent:@"var/mobile/Library/Preferences/com.apple.maptile.cache.plist"];
    NSString *dir = [prefPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

    if (![plistData writeToFile:prefPath atomically:YES]) {
        return 6;
    }
    chown([prefPath UTF8String], 501, 501);
    chmod([prefPath UTF8String], 0644);
    return 0;
}

static int CmdTerminateBundle(NSString *bundleID) {
    if (!bundleID || bundleID.length == 0) return 2;
    NSBundle *csBundle = [NSBundle bundleWithPath:@"/System/Library/Frameworks/CoreServices.framework"];
    [csBundle load];
    Class proxyCls = NSClassFromString(@"LSApplicationProxy");
    if (!proxyCls) return 3;

    LSApplicationProxy *proxy = (LSApplicationProxy *)[proxyCls applicationProxyForIdentifier:bundleID];
    if (!proxy) return 4;

    NSString *execName = [proxy bundleExecutable];
    NSString *bundlePath = [[proxy bundleURL] path];
    if ((!execName || execName.length == 0) && (!bundlePath || bundlePath.length == 0)) return 5;

    CMT_ProcPidPathFn procPidPathFn = (CMT_ProcPidPathFn)dlsym(RTLD_DEFAULT, "proc_pidpath");

    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) < 0 || size == 0) return 6;

    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
    if (!procs) return 7;

    if (sysctl(mib, 4, procs, &size, NULL, 0) < 0) {
        free(procs);
        return 8;
    }

    size_t count = size / sizeof(struct kinfo_proc);
    char pidPath[4096];
    for (size_t i = 0; i < count; i++) {
        pid_t pid = procs[i].kp_proc.p_pid;
        if (pid <= 1) continue;
        if (bundlePath && procPidPathFn && procPidPathFn(pid, pidPath, sizeof(pidPath)) > 0) {
            NSString *fullExec = [NSString stringWithUTF8String:pidPath];
            if ([fullExec hasPrefix:bundlePath]) {
                kill(pid, SIGTERM);
                continue;
            }
        }
        if (execName) {
            NSString *pName = [NSString stringWithUTF8String:procs[i].kp_proc.p_comm];
            if ([execName hasPrefix:pName] && pName.length >= 4 && [pName isEqualToString:[execName substringToIndex:MIN(execName.length, pName.length)]]) {
                kill(pid, SIGTERM);
            }
        }
    }
    free(procs);
    return 0;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        setuid(0);
        setgid(0);

        if (argc < 2) return 1;
        NSString *cmd = [NSString stringWithUTF8String:argv[1]];
        NSString *jbroot = ResolveJBRootPath();
        if (!jbroot) return 10;

        if ([cmd isEqualToString:@"sync-filter"]) {
            NSMutableArray<NSString *> *bundles = [NSMutableArray array];
            for (int i = 2; i < argc; i++) {
                NSString *b = [NSString stringWithUTF8String:argv[i]];
                if (b.length > 0) [bundles addObject:b];
            }
            return CmdSyncFilter(jbroot, bundles);
        } else if ([cmd isEqualToString:@"write-prefs"]) {
            NSString *b64 = (argc >= 3) ? [NSString stringWithUTF8String:argv[2]] : nil;
            return CmdWritePrefs(jbroot, b64);
        } else if ([cmd isEqualToString:@"terminate"]) {
            NSString *bundleID = (argc >= 3) ? [NSString stringWithUTF8String:argv[2]] : nil;
            return CmdTerminateBundle(bundleID);
        }
        return 1;
    }
}
