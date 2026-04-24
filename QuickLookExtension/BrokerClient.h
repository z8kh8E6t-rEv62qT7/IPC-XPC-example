#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^BrokerProgressHandler)(NSNumber *percent, NSString *fileName);
typedef void (^BrokerClientCompletionHandler)(NSNumber *success, NSString *finalMessage);

@interface BrokerClient : NSObject

- (void)startTaskForFilePath:(NSString *)filePath
                     message:(NSString *)message
                    progress:(BrokerProgressHandler)progress
                  completion:(BrokerClientCompletionHandler)completion
    NS_SWIFT_NAME(startTask(filePath:message:progress:completion:));

+ (void)logQuickLookEvent:(NSString *)message NS_SWIFT_NAME(logQuickLookEvent(_:));

@end

NS_ASSUME_NONNULL_END
