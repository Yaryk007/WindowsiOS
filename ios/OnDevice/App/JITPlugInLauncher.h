/* SPDX-License-Identifier: GPL-2.0-or-later */
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/* Starts the PlugIns JIT helper in its own process (the same private NSExtension
 * request API LiveContainer uses for LiveProcess). */
@interface WinIOSJITPlugIn : NSObject
- (nullable instancetype)initWithBundleIdentifier:(NSString *)identifier error:(NSError **)error;
/* `started` receives the helper's pid, or 0 if it could not start. `ended`
 * runs once if the request is canceled or the helper process dies. */
- (void)startWithUserInfo:(NSDictionary *)userInfo
                  started:(void (^)(int pid))started
                    ended:(void (^)(NSString *_Nullable error))ended;
- (void)kill;
@end

NS_ASSUME_NONNULL_END
