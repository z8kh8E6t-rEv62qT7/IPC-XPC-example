#import "BrokerClient.h"

#import "../Shared/BrokerXPCProtocol.h"
#include "../Shared/SharedLogging.hpp"

static std::string ToStdString(NSString *value) {
    if (value == nil) {
        return {};
    }
    const char *utf8 = [value UTF8String];
    return utf8 == nullptr ? std::string() : std::string(utf8);
}

static NSXPCInterface *CreateBrokerInterface(void) {
    NSXPCInterface *brokerInterface = [NSXPCInterface interfaceWithProtocol:@protocol(BrokerXPCProtocol)];
    NSXPCInterface *progressInterface = [NSXPCInterface interfaceWithProtocol:@protocol(BrokerProgressProtocol)];
    [brokerInterface setInterface:progressInterface
                       forSelector:@selector(startTaskForFile:message:progress:completion:)
                      argumentIndex:2
                            ofReply:NO];
    return brokerInterface;
}

@interface BrokerProgressReceiver : NSObject <BrokerProgressProtocol>
- (instancetype)initWithHandler:(BrokerProgressHandler)handler;
@end

@implementation BrokerProgressReceiver {
    BrokerProgressHandler _handler;
    uint32_t _lastLoggedProgress;
}

- (instancetype)initWithHandler:(BrokerProgressHandler)handler {
    self = [super init];
    if (self) {
        _handler = [handler copy];
        _lastLoggedProgress = UINT32_MAX;
    }
    return self;
}

- (void)taskDidUpdateProgress:(NSNumber *)percent fileName:(NSString *)fileName {
    uint32_t value = [percent unsignedIntValue];
    if (_lastLoggedProgress == UINT32_MAX || value == 0 || value == 100 || value >= _lastLoggedProgress + 10) {
        _lastLoggedProgress = value;
        IPCLog::appendLine("QuickLookBridge", "progress=" + std::to_string(value) +
                                              " file=" + ToStdString(fileName));
    }

    BrokerProgressHandler handler = [_handler copy];
    if (handler == nil) {
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        handler(percent ?: @0, fileName ?: @"");
    });
}

@end

@interface BrokerClient ()
@property (nonatomic, strong, nullable) NSXPCConnection *connection;
@property (nonatomic, strong, nullable) BrokerProgressReceiver *progressReceiver;
@end

@implementation BrokerClient

+ (void)logQuickLookEvent:(NSString *)message {
    IPCLog::appendLine("QuickLook", ToStdString(message));
}

- (void)startTaskForFilePath:(NSString *)filePath
                     message:(NSString *)message
                    progress:(BrokerProgressHandler)progress
                  completion:(BrokerClientCompletionHandler)completion {
    [BrokerClient logQuickLookEvent:[NSString stringWithFormat:@"SwiftUI click path=%@ message=%@",
                                                               filePath ?: @"",
                                                               message ?: @""]];

    [self.connection invalidate];
    self.connection = nil;
    self.progressReceiver = nil;

    NSXPCConnection *connection = [[NSXPCConnection alloc] initWithServiceName:@"app.sevenzip.broker"];
    connection.remoteObjectInterface = CreateBrokerInterface();
    self.connection = connection;
    self.progressReceiver = [[BrokerProgressReceiver alloc] initWithHandler:progress];

    __block BOOL didComplete = NO;
    __weak BrokerClient *weakSelf = self;

    void (^finishOnce)(BOOL, NSString *) = ^(BOOL success, NSString *finalMessage) {
        BrokerClient *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }

        @synchronized (strongSelf) {
            if (didComplete) {
                return;
            }
            didComplete = YES;
        }

        IPCLog::appendLine("QuickLookBridge", "completion success=" + std::string(success ? "true" : "false") +
                                              " message=" + ToStdString(finalMessage ?: @""));

        BrokerClientCompletionHandler completionCopy = [completion copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completionCopy != nil) {
                completionCopy(@(success), finalMessage ?: @"");
            }
            [connection invalidate];
            strongSelf.connection = nil;
            strongSelf.progressReceiver = nil;
        });
    };

    connection.interruptionHandler = ^{
        IPCLog::appendLine("QuickLookBridge", "XPC connection interrupted");
        finishOnce(NO, @"XPC connection interrupted");
    };

    connection.invalidationHandler = ^{
        IPCLog::appendLine("QuickLookBridge", "XPC connection invalidated");
        finishOnce(NO, @"XPC connection invalidated");
    };

    [connection resume];

    id<BrokerXPCProtocol> broker = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        NSString *errorMessage = [NSString stringWithFormat:@"XPC error: %@",
                                                            error.localizedDescription ?: @"unknown error"];
        finishOnce(NO, errorMessage);
    }];

    IPCLog::appendLine("QuickLookBridge", "send XPC request");
    [broker startTaskForFile:filePath ?: @""
                     message:message ?: @""
                    progress:self.progressReceiver
                  completion:^(BOOL success, NSString *finalMessage) {
        finishOnce(success, finalMessage ?: @"");
    }];
}

@end
