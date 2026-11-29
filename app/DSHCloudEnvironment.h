#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Remote harness on the cloud box. The app stores the published URL plus the
/// box's API key, so choosing the cloud environment can wake the machine from
/// suspended, wait for it to answer, and put it back to sleep when the app goes
/// away.
@interface DSHCloudEnvironment : NSObject

@property (class, nonatomic, readonly) DSHCloudEnvironment *shared;

@property (nonatomic, copy, readonly, nullable) NSString *baseURLString;
@property (nonatomic, copy, readonly, nullable) NSString *token;
@property (nonatomic, copy, readonly, nullable) NSString *machineId;

/// True when the user picked the cloud environment and filled in enough to try.
@property (nonatomic, readonly) BOOL configured;

/// Runs a resume, then polls the box until it reports running. Calls back once.
- (void)wakeWithCompletion:(void (^)(BOOL ok, NSString *_Nullable detail))completion;

/// Fire-and-forget suspend; safe to call when nothing is running.
- (void)sleep;

/// Saves what the settings sheet collected. Empty strings clear a field.
- (void)updateBaseURL:(nullable NSString *)baseURL
                token:(nullable NSString *)token
             machineId:(nullable NSString *)machineId
               apiKey:(nullable NSString *)apiKey;

@end

NS_ASSUME_NONNULL_END
