//
//  InstalledAppsProvider.m
//  NavixPlus
//

#import "InstalledAppsProvider.h"
#import <objc/message.h>

@implementation InstalledAppInfo
@end

@interface UIImage (NavixPrivateIcon)
+ (nullable UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bundleIdentifier format:(int)format scale:(CGFloat)scale;
@end

@implementation InstalledAppsProvider

+ (NSArray<InstalledAppInfo *> *)fetchInstalledApps {
    return [self fetchInstalledAppsWithScale:2.0];
}

+ (NSArray<InstalledAppInfo *> *)fetchInstalledAppsWithScale:(CGFloat)scale {
    CGFloat safeScale = (scale >= 1.0 && scale <= 4.0) ? scale : 2.0;
    NSBundle *csBundle = [NSBundle bundleWithPath:@"/System/Library/Frameworks/CoreServices.framework"];
    [csBundle load];

    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL defaultWsSel = NSSelectorFromString(@"defaultWorkspace");
    if (!wsClass || ![wsClass respondsToSelector:defaultWsSel]) {
        return @[];
    }

    id workspace = ((id(*)(Class, SEL))objc_msgSend)(wsClass, defaultWsSel);
    SEL allAppsSel = NSSelectorFromString(@"allInstalledApplications");
    if (![workspace respondsToSelector:allAppsSel]) {
        allAppsSel = NSSelectorFromString(@"allApplications");
    }
    if (![workspace respondsToSelector:allAppsSel]) {
        return @[];
    }

    NSArray *proxies = ((NSArray *(*)(id, SEL))objc_msgSend)(workspace, allAppsSel);
    NSMutableArray<InstalledAppInfo *> *result = [NSMutableArray array];
    NSString *selfBundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"com.navixplus.atlas";

    SEL idSel = NSSelectorFromString(@"applicationIdentifier");
    SEL nameSel = NSSelectorFromString(@"localizedName");
    SEL typeSel = NSSelectorFromString(@"applicationType");
    SEL iconSel = @selector(_applicationIconImageForBundleIdentifier:format:scale:);

    for (id proxy in proxies) {
        @autoreleasepool {
            @try {
                if (![proxy respondsToSelector:idSel]) continue;
                NSString *bid = ((NSString *(*)(id, SEL))objc_msgSend)(proxy, idSel);
                if (!bid || bid.length == 0 || [bid isEqualToString:selfBundleID]) continue;

                NSString *appType = @"User";
                if ([proxy respondsToSelector:typeSel]) {
                    appType = ((NSString *(*)(id, SEL))objc_msgSend)(proxy, typeSel) ?: @"User";
                }
                if ([appType isEqualToString:@"Hidden"] || [appType isEqualToString:@"Internal"]) {
                    continue;
                }

                NSString *name = bid;
                if ([proxy respondsToSelector:nameSel]) {
                    NSString *locName = ((NSString *(*)(id, SEL))objc_msgSend)(proxy, nameSel);
                    if (locName && locName.length > 0) {
                        name = locName;
                    }
                }

                InstalledAppInfo *info = [[InstalledAppInfo alloc] init];
                info.bundleIdentifier = bid;
                info.displayName = name;
                info.isSystemApp = ![appType isEqualToString:@"User"];

                if ([UIImage respondsToSelector:iconSel]) {
                    info.icon = [UIImage _applicationIconImageForBundleIdentifier:bid format:2 scale:safeScale];
                }
                [result addObject:info];
            } @catch (NSException *ignored) {
                continue;
            }
        }
    }

    [result sortUsingComparator:^NSComparisonResult(InstalledAppInfo *a, InstalledAppInfo *b) {
        if (a.isSystemApp != b.isSystemApp) {
            return a.isSystemApp ? NSOrderedDescending : NSOrderedAscending;
        }
        return [a.displayName localizedCaseInsensitiveCompare:b.displayName];
    }];

    return result;
}

+ (BOOL)openApplicationWithBundleID:(NSString *)bundleID {
    if (!bundleID || bundleID.length == 0) return NO;
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL defaultWsSel = NSSelectorFromString(@"defaultWorkspace");
    SEL openSel = NSSelectorFromString(@"openApplicationWithBundleID:");
    if (!wsClass || ![wsClass respondsToSelector:defaultWsSel]) return NO;

    id workspace = ((id(*)(Class, SEL))objc_msgSend)(wsClass, defaultWsSel);
    if (!workspace || ![workspace respondsToSelector:openSel]) return NO;

    return ((BOOL(*)(id, SEL, NSString *))objc_msgSend)(workspace, openSel, bundleID);
}

@end
