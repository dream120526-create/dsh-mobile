#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// NSUserDefaults key that selects the cloud environment. Defined once here so
/// the harness, the boot coordinator and the UI cannot drift apart.
extern NSString *const DSHCloudModeDefaultsKey;

/// Remote harness on the cloud box. The app stores the published URL plus the
/// box's API key, so choosing the cloud environment can wake the machine from
/// suspended, wait for it to answer, and put it back to sleep when the app goes
/// away.
@interface DSHCloudEnvironment : NSObject

@property (class, nonatomic, readonly) DSHCloudEnvironment *shared;

@property (nonatomic, copy, readonly, nullable) NSString *baseURLString;
@property (nonatomic, copy, readonly, nullable) NSString *token;
@property (nonatomic, copy, readonly, nullable) NSString *machineId;
/// Read back from the keychain so the settings sheet can show it again.
@property (nonatomic, copy, readonly, nullable) NSString *apiKey;

/// True when every field the API needs is present and non-empty.
@property (nonatomic, readonly) BOOL configured;

/// True when the user selected the cloud environment and it has a parseable URL.
@property (class, nonatomic, readonly) BOOL cloudModeEnabled;

/// Builds the browser URL for a base address plus token. The token is
/// percent-encoded through NSURLComponents and any token already in the base is
/// replaced, so a pasted "?token=" cannot produce a double query. Returns nil
/// for a malformed base (empty, no scheme, no host, or whitespace) so callers
/// can show a real error instead of loading a blank page.
+ (nullable NSURL *)URLForBase:(nullable NSString *)base token:(nullable NSString *)token;

/// Resumes the box, then polls until it reports running. The progress block and
/// the completion always arrive on the main queue, and the completion fires
/// exactly once. A newly started wake cancels any previous one.
- (void)wakeWithProgress:(nullable void (^)(NSString *stage))progress
              completion:(void (^)(BOOL ok, NSString *_Nullable detail))completion;
- (void)wakeWithCompletion:(void (^)(BOOL ok, NSString *_Nullable detail))completion;

/// Suspends the box. Fire-and-forget; returns immediately when unconfigured.
- (void)sleep;

/// Abandons an in-flight wake/poll; the pending completion fires with ok = NO.
- (void)cancelOperations;

/// Saves what the settings sheet collected. Values are trimmed; empty strings
/// clear a field. Credentials go to the keychain, not to NSUserDefaults.
- (void)updateBaseURL:(nullable NSString *)baseURL
                token:(nullable NSString *)token
             machineId:(nullable NSString *)machineId
               apiKey:(nullable NSString *)apiKey;

@end

NS_ASSUME_NONNULL_END
