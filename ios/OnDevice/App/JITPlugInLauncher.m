/* SPDX-License-Identifier: GPL-2.0-or-later */
#import "JITPlugInLauncher.h"
#include <signal.h>

@interface NSExtension : NSObject
+ (instancetype)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
- (void)beginExtensionRequestWithInputItems:(NSArray *)items completion:(void (^)(NSUUID *))callback;
- (int)pidForRequestIdentifier:(NSUUID *)identifier;
- (void)cancelExtensionRequestWithIdentifier:(NSUUID *)identifier;
- (void)setRequestCancellationBlock:(void (^)(NSUUID *uuid, NSError *error))callback;
- (void)setRequestInterruptionBlock:(void (^)(NSUUID *uuid))callback;
- (void)_kill:(int)signal;
@end

@implementation WinIOSJITPlugIn {
    NSExtension *_extension;
    NSUUID *_request;
    int _pid;
}

- (instancetype)initWithBundleIdentifier:(NSString *)identifier error:(NSError **)error {
    if (!(self = [super init])) return nil;
    if (!NSClassFromString(@"NSExtension")) {
        if (error) *error = [NSError errorWithDomain:@"WindowsiOS" code:1
                                            userInfo:@{NSLocalizedDescriptionKey: @"This iOS version cannot start the JIT helper."}];
        return nil;
    }
    _extension = [NSClassFromString(@"NSExtension") extensionWithIdentifier:identifier error:error];
    return _extension ? self : nil;
}

- (void)startWithUserInfo:(NSDictionary *)userInfo
                  started:(void (^)(int))started
                    ended:(void (^)(NSString *))ended {
    __block BOOL didEnd = NO;
    void (^finish)(NSString *) = ^(NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (didEnd) return;
            didEnd = YES;
            ended(message);
        });
    };
    [_extension setRequestCancellationBlock:^(NSUUID *uuid, NSError *error) {
        finish(error.localizedDescription ?: @"The JIT helper stopped.");
    }];
    [_extension setRequestInterruptionBlock:^(NSUUID *uuid) {
        finish(@"The JIT helper stopped unexpectedly.");
    }];

    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = userInfo;
    __weak typeof(self) weakSelf = self;
    [_extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *identifier) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            int pid = 0;
            if (strongSelf && identifier) {
                strongSelf->_request = identifier;
                pid = [strongSelf->_extension pidForRequestIdentifier:identifier];
                strongSelf->_pid = pid;
            }
            started(pid);
        });
    }];
}

- (void)kill {
    if (_request && [_extension respondsToSelector:@selector(cancelExtensionRequestWithIdentifier:)]) {
        [_extension cancelExtensionRequestWithIdentifier:_request];
    }
    if (_pid > 0 && [_extension respondsToSelector:@selector(_kill:)]) [_extension _kill:SIGKILL];
    _pid = 0;
    _request = nil;
}
@end
