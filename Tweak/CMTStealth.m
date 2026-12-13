//
//  CMTStealth.m
//  Runtime hardening for selected target processes.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <string.h>
#import <errno.h>
#import <stdarg.h>
#import <fcntl.h>
#import <stdio.h>
#import <dirent.h>
#import <sys/stat.h>
#import <unistd.h>

// Path needles are stored XOR-encoded (key 0xA5) so a static scan of the
// dylib cannot find "Cydia", "MobileSubstrate", etc. Decoding happens on the
// stack for each check and the scratch buffer is wiped immediately after use.
static const unsigned char kCMTNeedleBlob[] =
    "\x8B\xCF\xC7\xD7\xCA\xCA\xD1\0"
    "\xCF\xC7\xD7\xCA\xCA\xD1\0"
    "\x8A\xD3\xC4\xD7\x8A\xCF\xC7\0"
    "\xE8\xCA\xC7\xCC\xC9\xC0\xF6\xD0\xC7\xD6\xD1\xD7\xC4\xD1\xC0\0"
    "\xE1\xDC\xCB\xC4\xC8\xCC\xC6\xE9\xCC\xC7\xD7\xC4\xD7\xCC\xC0\xD6\0"
    "\xC0\xC9\xC9\xC0\xCE\xCC\xD1\0"
    "\xC9\xCC\xC7\xCD\xCA\xCA\xCE\xC0\xD7\0"
    "\xC9\xCC\xC7\xD6\xD0\xC7\xD6\xD1\xCC\xD1\xD0\xD1\xC0\0"
    "\xD6\xD0\xC7\xD6\xD1\xD7\xC4\xD1\xC0\0"
    "\xF1\xD2\xC0\xC4\xCE\xEC\xCB\xCF\xC0\xC6\xD1\0"
    "\xE6\xCA\xD7\xC0\xE8\xC4\xD5\xE6\xC4\xC6\xCD\xC0\0"
    "\xC8\xC4\xD5\xC6\xC4\xC6\xCD\xC0\xD6\xDC\xCB\xC6\0"
    "\xE6\xDC\xC1\xCC\xC4\0"
    "\xF6\xCC\xC9\xC0\xCA\0"
    "\xFF\xC0\xC7\xD7\xC4\0"
    "\xE3\xCC\xC9\xDF\xC4\0"
    "\xF1\xD7\xCA\xC9\xC9\xF6\xD1\xCA\xD7\xC0\0"
    "\xE1\xCA\xD5\xC4\xC8\xCC\xCB\xC0\0"
    "\xD5\xC4\xC9\xC0\xD7\xC4\x94\xCB\0"
    "\xC6\xCD\xC0\xC6\xCE\xD7\xC4\x94\xCB\0"
    "\xD0\xCB\xC1\xC0\xC6\xCC\xC8\xD0\xD6\0"
    "\x8A\xD0\xD6\xD7\x8A\xD6\xC7\xCC\xCB\x8A\xD6\xD6\xCD\xC1\0"
    "\x8A\xD0\xD6\xD7\x8A\xC7\xCC\xCB\x8A\xD6\xD6\xCD\0"
    "\x8A\xC7\xCC\xCB\x8A\xC7\xC4\xD6\xCD\0"
    "\x8A\xC0\xD1\xC6\x8A\xC4\xD5\xD1\0"
    "\x8A\xD3\xC4\xD7\x8A\xC9\xCC\xC7\x8A\xC1\xD5\xCE\xC2\0"
    "\x8A\xD3\xC4\xD7\x8A\xC6\xC4\xC6\xCD\xC0\x8A\xC4\xD5\xD1\0"
    "\x8A\xD5\xD7\xCC\xD3\xC4\xD1\xC0\x8A\xD3\xC4\xD7\x8A\xC9\xCC\xC7\x8A\xC4\xD5\xD1\0"
    "\x8A\xD0\xD6\xD7\x8A\xC9\xCC\xC7\xC0\xDD\xC0\xC6\x8A\xC6\xDC\xC1\xCC\xC4\0"
    "\x8A\xE9\xCC\xC7\xD7\xC4\xD7\xDC\x8A\xE8\xCA\xC7\xCC\xC9\xC0\xF6\xD0\xC7\xD6\xD1\xD7\xC4\xD1\xC0\0"
    "\xC6\xDC\xC1\xCC\xC4\0"
    "\xD6\xCC\xC9\xC0\xCA\0"
    "\xDF\xC7\xD7\xC4\0"
    "\xC3\xCC\xC9\xDF\xC4\0"
    "\xD1\xD7\xCA\xC9\xC9\xD6\xD1\xCA\xD7\xC0\0"
    "\xC1\xCA\xD5\xC4\xC8\xCC\xCB\xC0\0"
    "\xD5\xC4\xC9\xC0\xD7\xC4\x94\xCB\0"
    "\xC6\xCD\xC0\xC6\xCE\xD7\xC4\x94\xCB\0"
    "\xD0\xCB\xC1\xC0\xC6\xCC\xC8\xD0\xD6\0"
    "\xC3\xD7\xCC\xC1\xC4\0"
    "\xC6\xDC\xC6\xD7\xCC\xD5\xD1\0"
    "\xC9\xCC\xC7\xCF\xC4\xCC\xC9\xC7\xD7\xC0\xC4\xCE\0"
    "\xCF\xC4\xCC\xC9\xC7\xD7\xC0\xC4\xCE\xC1\0"
    "\xD7\xCA\xCA\xD1\xCD\xCC\xC1\xC0\0"
    "\xCA\xC1\xDC\xD6\xD6\xC0\xDC\0"
    "\xD0\xCB\xC6\x95\xD3\xC0\xD7\0"
    "\xD1\xC4\xD0\xD7\xCC\xCB\xC0\0"
    "\xD6\xD0\xC7\xD6\xD1\xCC\xD1\xD0\xD1\xC0\0";

static BOOL CMT_IsSuspiciousPath(const char *path) {
    if (!path || path[0] == '\0') return NO;

    char scratch[96];
    size_t i = 0;
    const size_t total = sizeof(kCMTNeedleBlob) - 1; // drop implicit terminator
    while (i < total && kCMTNeedleBlob[i] != 0) {
        size_t len = 0;
        while (i < total && kCMTNeedleBlob[i] != 0) {
            if (len + 1 < sizeof(scratch)) {
                scratch[len++] = (char)(kCMTNeedleBlob[i] ^ 0xA5);
            }
            i++;
        }
        scratch[len] = '\0';
        if (len > 0 && strstr(path, scratch) != NULL) {
            memset(scratch, 0, sizeof(scratch));
            return YES;
        }
        if (i < total) i++; // skip separator
    }
    memset(scratch, 0, sizeof(scratch));
    return NO;
}

static void *CMT_ResolveSymbol(const char *name) {
    void *p = dlsym(RTLD_NEXT, name);
    if (p) return p;
    static void *systemHandle = NULL;
    if (!systemHandle) systemHandle = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY);
    if (systemHandle) {
        p = dlsym(systemHandle, name);
        if (p) return p;
    }
    static void *dyldHandle = NULL;
    if (!dyldHandle) dyldHandle = dlopen("/usr/lib/libdyld.dylib", RTLD_LAZY);
    if (dyldHandle) return dlsym(dyldHandle, name);
    return NULL;
}

typedef const char *(*CMT_ImageNameFn)(uint32_t);
static CMT_ImageNameFn CMT_OrigImageName = NULL;

static const char *CMT_ImageName(uint32_t index) {
    if (!CMT_OrigImageName) {
        CMT_OrigImageName = (CMT_ImageNameFn)CMT_ResolveSymbol("_dyld_get_image_name");
    }
    const char *name = CMT_OrigImageName ? CMT_OrigImageName(index) : NULL;
    if (name && CMT_IsSuspiciousPath(name)) {
        static const char *safeNames[] = {
            "/usr/lib/libSystem.B.dylib",
            "/usr/lib/libobjc.A.dylib",
            "/usr/lib/system/libdispatch.dylib",
            "/usr/lib/system/libxpc.dylib",
            "/usr/lib/libc++.1.dylib",
            "/usr/lib/libz.1.dylib",
            "/System/Library/Frameworks/Foundation.framework/Foundation",
            "/System/Library/Frameworks/UIKit.framework/UIKit"
        };
        return safeNames[index % (sizeof(safeNames) / sizeof(safeNames[0]))];
    }
    return name;
}

typedef int (*CMT_DladdrFn)(const void *, Dl_info *);
static CMT_DladdrFn CMT_OrigDladdr = NULL;

static int CMT_Dladdr(const void *addr, Dl_info *info) {
    if (!CMT_OrigDladdr) CMT_OrigDladdr = (CMT_DladdrFn)CMT_ResolveSymbol("dladdr");
    int result = CMT_OrigDladdr ? CMT_OrigDladdr(addr, info) : 0;
    if (result && info && info->dli_fname && CMT_IsSuspiciousPath(info->dli_fname)) {
        info->dli_fname = "/usr/lib/libSystem.B.dylib";
    }
    return result;
}

typedef const struct mach_header *(*CMT_ImageHeaderFn)(uint32_t);
static CMT_ImageHeaderFn CMT_OrigImageHeader = NULL;

static const struct mach_header *CMT_ImageHeader(uint32_t index) {
    if (!CMT_OrigImageName) CMT_OrigImageName = (CMT_ImageNameFn)CMT_ResolveSymbol("_dyld_get_image_name");
    if (!CMT_OrigImageHeader) CMT_OrigImageHeader = (CMT_ImageHeaderFn)CMT_ResolveSymbol("_dyld_get_image_header");
    const char *name = CMT_OrigImageName ? CMT_OrigImageName(index) : NULL;
    if (name && CMT_IsSuspiciousPath(name)) {
        // Keep a valid header so dyld/fishhook style iteration does not fault,
        // but point callers at the main executable instead of the injected image.
        return CMT_OrigImageHeader ? CMT_OrigImageHeader(0) : NULL;
    }
    return CMT_OrigImageHeader ? CMT_OrigImageHeader(index) : NULL;
}

typedef int (*CMT_StatFn)(const char *, struct stat *);
static CMT_StatFn CMT_OrigStat = NULL;

static int CMT_Stat(const char *path, struct stat *buf) {
    if (CMT_IsSuspiciousPath(path)) { errno = ENOENT; return -1; }
    if (!CMT_OrigStat) CMT_OrigStat = (CMT_StatFn)CMT_ResolveSymbol("stat");
    return CMT_OrigStat ? CMT_OrigStat(path, buf) : -1;
}

typedef int (*CMT_LstatFn)(const char *, struct stat *);
static CMT_LstatFn CMT_OrigLstat = NULL;

static int CMT_Lstat(const char *path, struct stat *buf) {
    if (CMT_IsSuspiciousPath(path)) { errno = ENOENT; return -1; }
    if (!CMT_OrigLstat) CMT_OrigLstat = (CMT_LstatFn)CMT_ResolveSymbol("lstat");
    return CMT_OrigLstat ? CMT_OrigLstat(path, buf) : -1;
}

typedef int (*CMT_AccessFn)(const char *, int);
static CMT_AccessFn CMT_OrigAccess = NULL;

static int CMT_Access(const char *path, int mode) {
    if (CMT_IsSuspiciousPath(path)) { errno = ENOENT; return -1; }
    if (!CMT_OrigAccess) CMT_OrigAccess = (CMT_AccessFn)CMT_ResolveSymbol("access");
    return CMT_OrigAccess ? CMT_OrigAccess(path, mode) : -1;
}

typedef int (*CMT_FaccessatFn)(int, const char *, int, int);
static CMT_FaccessatFn CMT_OrigFaccessat = NULL;

static int CMT_Faccessat(int dirfd, const char *path, int mode, int flags) {
    if (CMT_IsSuspiciousPath(path)) { errno = ENOENT; return -1; }
    if (!CMT_OrigFaccessat) CMT_OrigFaccessat = (CMT_FaccessatFn)CMT_ResolveSymbol("faccessat");
    return CMT_OrigFaccessat ? CMT_OrigFaccessat(dirfd, path, mode, flags) : -1;
}

typedef int (*CMT_OpenFn)(const char *, int, ...);
static CMT_OpenFn CMT_OrigOpen = NULL;

static int CMT_Open(const char *path, int flags, ...) {
    if (CMT_IsSuspiciousPath(path)) { errno = ENOENT; return -1; }
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (!CMT_OrigOpen) CMT_OrigOpen = (CMT_OpenFn)CMT_ResolveSymbol("open");
    return CMT_OrigOpen ? CMT_OrigOpen(path, flags, mode) : -1;
}

typedef FILE *(*CMT_FopenFn)(const char *, const char *);
static CMT_FopenFn CMT_OrigFopen = NULL;

static FILE *CMT_Fopen(const char *path, const char *mode) {
    if (CMT_IsSuspiciousPath(path)) { errno = ENOENT; return NULL; }
    if (!CMT_OrigFopen) CMT_OrigFopen = (CMT_FopenFn)CMT_ResolveSymbol("fopen");
    return CMT_OrigFopen ? CMT_OrigFopen(path, mode) : NULL;
}

typedef DIR *(*CMT_OpendirFn)(const char *);
static CMT_OpendirFn CMT_OrigOpendir = NULL;

static DIR *CMT_Opendir(const char *path) {
    if (CMT_IsSuspiciousPath(path)) { errno = ENOENT; return NULL; }
    if (!CMT_OrigOpendir) CMT_OrigOpendir = (CMT_OpendirFn)CMT_ResolveSymbol("opendir");
    return CMT_OrigOpendir ? CMT_OrigOpendir(path) : NULL;
}

typedef char ***(*CMT_NSGetEnvironFn)(void);

static void CMT_SanitizeEnviron(void) {
    CMT_NSGetEnvironFn fn = (CMT_NSGetEnvironFn)CMT_ResolveSymbol("_NSGetEnviron");
    if (!fn) return;

    char ***envp = fn();
    if (!envp || !*envp) return;

    static const char *prefixes[] = {
        "DYLD_INSERT_LIBRARIES=", "DYLD_LIBRARY_PATH=", "DYLD_FRAMEWORK_PATH=",
        "DYLD_FALLBACK_LIBRARY_PATH=", "DYLD_FALLBACK_FRAMEWORK_PATH=",
        "DYLD_PRINT_LIBRARIES=", "DYLD_PRINT_APIS=", "JB_ROOT_PATH=",
        "_MSSafeMode=", "_MSSuppressLogging=", "DISABLE_TWEAKS=",
        NULL
    };

    char **src = *envp;
    char **dst = *envp;
    while (*src) {
        BOOL drop = NO;
        for (size_t i = 0; prefixes[i] != NULL; i++) {
            size_t len = strlen(prefixes[i]);
            if (strncmp(*src, prefixes[i], len) == 0) { drop = YES; break; }
        }
        if (!drop) *dst++ = *src;
        src++;
    }
    *dst = NULL;
}

__attribute__((used)) static struct {
    const void *replacement;
    const void *replacee;
} CMT_Interposers[] __attribute__((section("__DATA,__interpose"))) = {
    { (const void *)CMT_ImageName, (const void *)&_dyld_get_image_name },
    { (const void *)CMT_ImageHeader, (const void *)&_dyld_get_image_header },
    { (const void *)CMT_Dladdr, (const void *)&dladdr },
    { (const void *)CMT_Stat, (const void *)&stat },
    { (const void *)CMT_Lstat, (const void *)&lstat },
    { (const void *)CMT_Access, (const void *)&access },
    { (const void *)CMT_Faccessat, (const void *)&faccessat },
    { (const void *)CMT_Open, (const void *)&open },
    { (const void *)CMT_Fopen, (const void *)&fopen },
    { (const void *)CMT_Opendir, (const void *)&opendir },
};

// MARK: - Objective-C surface hardening

static BOOL CMT_IsSuspiciousNSString(NSString *path) {
    if (!path) return NO;
    return CMT_IsSuspiciousPath(path.fileSystemRepresentation);
}

static void CMT_SetFileError(NSError **error) {
    if (error) {
        *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil];
    }
}

static void CMT_SwizzleInstance(Class cls, SEL sel, IMP newIMP, IMP *orig) {
    if (!cls || !sel || !newIMP) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    if (orig) *orig = method_getImplementation(m);
    method_setImplementation(m, newIMP);
}

static BOOL CMT_IsHiddenBundleID(NSString *bundleID) {
    const char *s = bundleID.UTF8String;
    if (!s || strlen(s) != 19) return NO;
    uint64_t h = 0xcbf29ce484222325ULL;
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
        h ^= (uint64_t)(*p);
        h *= 0x100000001b3ULL;
    }
    return h == 0xf4fa8e5b4df21e7dULL;
}

static NSString *CMT_ProxyBundleID(id proxy) {
    if (!proxy) return nil;
    SEL sel = NSSelectorFromString(@"applicationIdentifier");
    if ([proxy respondsToSelector:sel]) {
        return ((id(*)(id, SEL))objc_msgSend)(proxy, sel);
    }
    sel = NSSelectorFromString(@"bundleIdentifier");
    if ([proxy respondsToSelector:sel]) {
        return ((id(*)(id, SEL))objc_msgSend)(proxy, sel);
    }
    return nil;
}

static NSArray *CMT_FilterApps(NSArray *apps) {
    if (![apps isKindOfClass:[NSArray class]]) return apps;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:apps.count];
    for (id item in apps) {
        if ([item isKindOfClass:[NSString class]]) {
            if (CMT_IsHiddenBundleID((NSString *)item)) continue;
            [out addObject:item];
            continue;
        }
        NSString *bid = CMT_ProxyBundleID(item);
        if (bid && CMT_IsHiddenBundleID(bid)) continue;
        [out addObject:item];
    }
    return out;
}

static IMP gOrigFileExists = NULL;
static BOOL CMT_FileExists(NSFileManager *self, SEL _cmd, NSString *path) {
    if (CMT_IsSuspiciousNSString(path)) return NO;
    return gOrigFileExists ? ((BOOL(*)(id, SEL, id))gOrigFileExists)(self, _cmd, path) : NO;
}

static IMP gOrigFileExistsDir = NULL;
static BOOL CMT_FileExistsDir(NSFileManager *self, SEL _cmd, NSString *path, BOOL *isDir) {
    if (CMT_IsSuspiciousNSString(path)) {
        if (isDir) *isDir = NO;
        return NO;
    }
    return gOrigFileExistsDir ? ((BOOL(*)(id, SEL, id, BOOL *))gOrigFileExistsDir)(self, _cmd, path, isDir) : NO;
}

static IMP gOrigReadable = NULL;
static BOOL CMT_Readable(NSFileManager *self, SEL _cmd, NSString *path) {
    if (CMT_IsSuspiciousNSString(path)) return NO;
    return gOrigReadable ? ((BOOL(*)(id, SEL, id))gOrigReadable)(self, _cmd, path) : NO;
}

static IMP gOrigWritable = NULL;
static BOOL CMT_Writable(NSFileManager *self, SEL _cmd, NSString *path) {
    if (CMT_IsSuspiciousNSString(path)) return NO;
    return gOrigWritable ? ((BOOL(*)(id, SEL, id))gOrigWritable)(self, _cmd, path) : NO;
}

static IMP gOrigExecutable = NULL;
static BOOL CMT_Executable(NSFileManager *self, SEL _cmd, NSString *path) {
    if (CMT_IsSuspiciousNSString(path)) return NO;
    return gOrigExecutable ? ((BOOL(*)(id, SEL, id))gOrigExecutable)(self, _cmd, path) : NO;
}

static IMP gOrigAttributes = NULL;
static NSDictionary *CMT_Attributes(NSFileManager *self, SEL _cmd, NSString *path, NSError **error) {
    if (CMT_IsSuspiciousNSString(path)) {
        CMT_SetFileError(error);
        return nil;
    }
    return gOrigAttributes ? ((id(*)(id, SEL, id, NSError **))gOrigAttributes)(self, _cmd, path, error) : nil;
}

static IMP gOrigContentsOfFile = NULL;
static NSData *CMT_ContentsOfFile(NSFileManager *self, SEL _cmd, NSString *path) {
    if (CMT_IsSuspiciousNSString(path)) return nil;
    return gOrigContentsOfFile ? ((id(*)(id, SEL, id))gOrigContentsOfFile)(self, _cmd, path) : nil;
}

static IMP gOrigContentsOfDir = NULL;
static NSArray *CMT_ContentsOfDir(NSFileManager *self, SEL _cmd, NSString *path, NSError **error) {
    if (CMT_IsSuspiciousNSString(path)) {
        CMT_SetFileError(error);
        return nil;
    }
    return gOrigContentsOfDir ? ((id(*)(id, SEL, id, NSError **))gOrigContentsOfDir)(self, _cmd, path, error) : nil;
}

static IMP gOrigSubpathsOfDir = NULL;
static NSArray *CMT_SubpathsOfDir(NSFileManager *self, SEL _cmd, NSString *path, NSError **error) {
    if (CMT_IsSuspiciousNSString(path)) {
        CMT_SetFileError(error);
        return nil;
    }
    return gOrigSubpathsOfDir ? ((id(*)(id, SEL, id, NSError **))gOrigSubpathsOfDir)(self, _cmd, path, error) : nil;
}

static IMP gOrigSymlinkDest = NULL;
static NSString *CMT_SymlinkDest(NSFileManager *self, SEL _cmd, NSString *path, NSError **error) {
    if (CMT_IsSuspiciousNSString(path)) {
        CMT_SetFileError(error);
        return nil;
    }
    return gOrigSymlinkDest ? ((id(*)(id, SEL, id, NSError **))gOrigSymlinkDest)(self, _cmd, path, error) : nil;
}

static IMP gOrigCreateFile = NULL;
static BOOL CMT_CreateFile(NSFileManager *self, SEL _cmd, NSString *path, NSData *data, NSDictionary *attrs) {
    if (CMT_IsSuspiciousNSString(path)) return NO;
    return gOrigCreateFile ? ((BOOL(*)(id, SEL, id, id, id))gOrigCreateFile)(self, _cmd, path, data, attrs) : NO;
}

static IMP gOrigRemoveItem = NULL;
static BOOL CMT_RemoveItem(NSFileManager *self, SEL _cmd, NSString *path, NSError **error) {
    if (CMT_IsSuspiciousNSString(path)) {
        CMT_SetFileError(error);
        return NO;
    }
    return gOrigRemoveItem ? ((BOOL(*)(id, SEL, id, NSError **))gOrigRemoveItem)(self, _cmd, path, error) : NO;
}

static IMP gOrigCheckResource = NULL;
static BOOL CMT_CheckResource(NSURL *self, SEL _cmd, NSError **error) {
    if (CMT_IsSuspiciousNSString(self.path)) {
        CMT_SetFileError(error);
        return NO;
    }
    return gOrigCheckResource ? ((BOOL(*)(id, SEL, NSError **))gOrigCheckResource)(self, _cmd, error) : NO;
}

static IMP gOrigCanOpenURL = NULL;
static BOOL CMT_CanOpenURL(UIApplication *self, SEL _cmd, NSURL *url) {
    NSString *absolute = url.absoluteString;
    if (absolute && CMT_IsSuspiciousPath(absolute.UTF8String)) return NO;
    NSString *lowered = absolute.lowercaseString;
    if (lowered && CMT_IsSuspiciousPath(lowered.UTF8String)) return NO;
    return gOrigCanOpenURL ? ((BOOL(*)(id, SEL, id))gOrigCanOpenURL)(self, _cmd, url) : NO;
}

static IMP gOrigAllInstalled = NULL;
static NSArray *CMT_AllInstalled(id self, SEL _cmd) {
    NSArray *apps = gOrigAllInstalled ? ((id(*)(id, SEL))gOrigAllInstalled)(self, _cmd) : nil;
    return CMT_FilterApps(apps);
}

static IMP gOrigAllApplications = NULL;
static NSArray *CMT_AllApplications(id self, SEL _cmd) {
    NSArray *apps = gOrigAllApplications ? ((id(*)(id, SEL))gOrigAllApplications)(self, _cmd) : nil;
    return CMT_FilterApps(apps);
}

static IMP gOrigProxyForID = NULL;
static id CMT_ProxyForID(id self, SEL _cmd, NSString *bundleID) {
    if (CMT_IsHiddenBundleID(bundleID)) return nil;
    return gOrigProxyForID ? ((id(*)(id, SEL, id))gOrigProxyForID)(self, _cmd, bundleID) : nil;
}

static BOOL CMT_IsHostBundle(void) {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    const char *s = bundleID.UTF8String;
    if (!s || strlen(s) != 19) return NO;
    uint64_t h = 0xcbf29ce484222325ULL;
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
        h ^= (uint64_t)(*p);
        h *= 0x100000001b3ULL;
    }
    return h == 0xf4fa8e5b4df21e7dULL;
}

__attribute__((constructor))
static void CMT_StealthConstructor(void) {
    // The controller app must keep full visibility of its own files and apps.
    if (CMT_IsHostBundle()) return;

    CMT_SanitizeEnviron();

    CMT_OrigImageName = (CMT_ImageNameFn)CMT_ResolveSymbol("_dyld_get_image_name");
    CMT_OrigImageHeader = (CMT_ImageHeaderFn)CMT_ResolveSymbol("_dyld_get_image_header");
    CMT_OrigDladdr = (CMT_DladdrFn)CMT_ResolveSymbol("dladdr");
    CMT_OrigStat = (CMT_StatFn)CMT_ResolveSymbol("stat");
    CMT_OrigLstat = (CMT_LstatFn)CMT_ResolveSymbol("lstat");
    CMT_OrigAccess = (CMT_AccessFn)CMT_ResolveSymbol("access");

    Class fm = [NSFileManager class];
    CMT_SwizzleInstance(fm, @selector(fileExistsAtPath:), (IMP)CMT_FileExists, &gOrigFileExists);
    CMT_SwizzleInstance(fm, @selector(fileExistsAtPath:isDirectory:), (IMP)CMT_FileExistsDir, &gOrigFileExistsDir);
    CMT_SwizzleInstance(fm, @selector(isReadableFileAtPath:), (IMP)CMT_Readable, &gOrigReadable);
    CMT_SwizzleInstance(fm, @selector(isWritableFileAtPath:), (IMP)CMT_Writable, &gOrigWritable);
    CMT_SwizzleInstance(fm, @selector(isExecutableFileAtPath:), (IMP)CMT_Executable, &gOrigExecutable);
    CMT_SwizzleInstance(fm, @selector(attributesOfItemAtPath:error:), (IMP)CMT_Attributes, &gOrigAttributes);
    CMT_SwizzleInstance(fm, @selector(contentsOfFile:), (IMP)CMT_ContentsOfFile, &gOrigContentsOfFile);
    CMT_SwizzleInstance(fm, @selector(contentsOfDirectoryAtPath:error:), (IMP)CMT_ContentsOfDir, &gOrigContentsOfDir);
    CMT_SwizzleInstance(fm, @selector(subpathsOfDirectoryAtPath:error:), (IMP)CMT_SubpathsOfDir, &gOrigSubpathsOfDir);
    CMT_SwizzleInstance(fm, @selector(destinationOfSymbolicLinkAtPath:error:), (IMP)CMT_SymlinkDest, &gOrigSymlinkDest);
    CMT_SwizzleInstance(fm, @selector(createFileAtPath:contents:attributes:), (IMP)CMT_CreateFile, &gOrigCreateFile);
    CMT_SwizzleInstance(fm, @selector(removeItemAtPath:error:), (IMP)CMT_RemoveItem, &gOrigRemoveItem);

    CMT_SwizzleInstance([NSURL class], @selector(checkResourceIsReachableAndReturnError:), (IMP)CMT_CheckResource, &gOrigCheckResource);
    CMT_SwizzleInstance([UIApplication class], @selector(canOpenURL:), (IMP)CMT_CanOpenURL, &gOrigCanOpenURL);

    Class ws = NSClassFromString(@"LSApplicationWorkspace");
    if (ws) {
        CMT_SwizzleInstance(ws, NSSelectorFromString(@"allInstalledApplications"), (IMP)CMT_AllInstalled, &gOrigAllInstalled);
        CMT_SwizzleInstance(ws, NSSelectorFromString(@"allApplications"), (IMP)CMT_AllApplications, &gOrigAllApplications);
        CMT_SwizzleInstance(ws, NSSelectorFromString(@"applicationProxyForIdentifier:"), (IMP)CMT_ProxyForID, &gOrigProxyForID);
    }
}
