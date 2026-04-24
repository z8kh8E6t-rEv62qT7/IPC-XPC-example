#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol BrokerProgressProtocol
- (void)taskDidUpdateProgress:(NSNumber *)percent fileName:(NSString *)fileName;
@end

@protocol BrokerXPCProtocol
- (void)startTaskForFile:(NSString *)filePath
                 message:(NSString *)message
                progress:(id<BrokerProgressProtocol>)progress
              completion:(void (^)(BOOL success, NSString *finalMessage))completion;
@end

NS_ASSUME_NONNULL_END
