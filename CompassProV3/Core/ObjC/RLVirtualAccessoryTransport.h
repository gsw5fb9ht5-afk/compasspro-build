#import <Foundation/Foundation.h>
#import "RLStreamSocket.h"

NS_ASSUME_NONNULL_BEGIN

/// A software-only CoreAccessories iAP2 endpoint, exposed as the existing socket transport.
/// Requires no pairing record or IP loopback. MFi authentication still runs over iAP2.
@interface RLVirtualAccessoryTransport : NSObject
@property(nonatomic, strong, readonly) RLStreamSocket *socket;
@property(nonatomic, copy, readonly) NSString *connectionUUID;
@property(nonatomic, copy, readonly) NSString *endpointUUID;

- (nullable instancetype)initWithEventHandler:(nullable void (^)(NSString *, NSDictionary<NSString *, id> *))handler
                                       error:(NSError * _Nullable * _Nullable)error NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
/// Unblocks the socket immediately and removes only this instance's endpoint and connection.
- (void)close;
@end

/// Safely toggles `CLLocationManager.allowsBackgroundLocationUpdates` inside `@try/@catch`
/// so container wrappers (e.g., LiveContainer without `location` background mode) do not crash.
FOUNDATION_EXPORT BOOL RLTrySetAllowsBackgroundLocationUpdates(id locationManager, BOOL enabled);

/// Thu gọn ứng dụng về Màn hình chính iPhone (giữ nguyên cửa sổ PiP và tác vụ nền đang chạy).
FOUNDATION_EXPORT BOOL RLSuspendApplicationToHomeScreen(void);

NS_ASSUME_NONNULL_END
