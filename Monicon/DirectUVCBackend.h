#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@protocol MNDirectUVCBackendDelegate <NSObject>
- (void)uvcBackendDidStartWithWidth:(NSUInteger)width height:(NSUInteger)height fps:(NSUInteger)fps;
// RGB delivery runs on a serial background queue; all other callbacks run on main.
- (void)uvcBackendDidReceiveRGB:(NSData *)rgb width:(NSUInteger)width height:(NSUInteger)height;
- (void)uvcBackendDidSelectModeID:(NSString *)modeID;
- (void)uvcBackendDidFail:(NSString *)message;
- (void)uvcBackendDidDiscoverModesJSON:(NSString *)json deviceName:(NSString *)name;
@end
@interface MNDirectUVCBackend : NSObject
@property(nonatomic, weak) id<MNDirectUVCBackendDelegate> delegate;
- (void)refreshModes;
- (void)startWithModeID:(NSString *)modeID policy:(NSString *)policy encoding:(NSString *)encoding retryIndex:(NSUInteger)retryIndex;
- (void)stop;
@end
NS_ASSUME_NONNULL_END
