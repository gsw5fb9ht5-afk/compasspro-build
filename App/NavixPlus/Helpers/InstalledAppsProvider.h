//
//  InstalledAppsProvider.h
//  NavixPlus
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface InstalledAppInfo : NSObject
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, assign) BOOL isSystemApp;
@property (nonatomic, strong, nullable) UIImage *icon;
@end

@interface InstalledAppsProvider : NSObject
+ (NSArray<InstalledAppInfo *> *)fetchInstalledApps;
+ (NSArray<InstalledAppInfo *> *)fetchInstalledAppsWithScale:(CGFloat)scale;
+ (BOOL)openApplicationWithBundleID:(NSString *)bundleID;
@end

NS_ASSUME_NONNULL_END
