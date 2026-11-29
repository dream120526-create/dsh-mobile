#import "DSHCloudEnvironment.h"
#import "DSHHarness.h"
#import <Security/Security.h>

NSString *const DSHCloudModeDefaultsKey = @"dsh.environment.cloud";

static NSString *const kCloudURL = @"dsh.cloud.baseURL";
static NSString *const kCloudToken = @"dsh.cloud.token";
static NSString *const kCloudMachine = @"dsh.cloud.machineId";
static NSString *const kCloudKey = @"dsh.cloud.apiKey";
static NSString *const kApiBase = @"https://api.instabox.sh";
/// Where the credentials used to live. Read once so upgrades keep working.
static NSString *const kLegacyToken = @"dsh.cloud.token";

static const NSTimeInterval kResumeTimeout = 20;
static const NSTimeInterval kPollTimeout = 12;
static const NSTimeInterval kSuspendTimeout = 10;
static const NSInteger kMaxPollAttempts = 60;
static const NSTimeInterval kPollInterval = 2.5;

#pragma mark - Keychain

static NSMutableDictionary *DSHKeychainQuery(NSString *account) {
    NSString *bundle = NSBundle.mainBundle.bundleIdentifier ?: @"com.xnuapp.dsh";
    return [@{ (__bridge id) kSecClass: (__bridge id) kSecClassGenericPassword,
               (__bridge id) kSecAttrService: [bundle stringByAppendingString:@".cloud"],
               (__bridge id) kSecAttrAccount: account } mutableCopy];
}

static NSString *DSHKeychainRead(NSString *account) {
    NSMutableDictionary *query = DSHKeychainQuery(account);
    query[(__bridge id) kSecReturnData] = @YES;
    query[(__bridge id) kSecMatchLimit] = (__bridge id) kSecMatchLimitOne;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef) query, &result) != errSecSuccess || result == NULL)
        return nil;
    NSData *data = (__bridge_transfer NSData *) result;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static void DSHKeychainDelete(NSString *account) {
    SecItemDelete((__bridge CFDictionaryRef) DSHKeychainQuery(account));
}

static BOOL DSHKeychainWrite(NSString *account, NSString *value) {
    DSHKeychainDelete(account);
    if (value.length == 0)
        return YES;
    NSMutableDictionary *attributes = DSHKeychainQuery(account);
    attributes[(__bridge id) kSecValueData] = [value dataUsingEncoding:NSUTF8StringEncoding];
    attributes[(__bridge id) kSecAttrAccessible] = (__bridge id) kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    return SecItemAdd((__bridge CFDictionaryRef) attributes, NULL) == errSecSuccess;
}

/// Reads a credential from the keychain, falling back to the legacy plaintext
/// defaults value once and migrating it. Returns nil when neither has a value.
static NSString *DSHCredential(NSString *account, NSString *legacyDefaultsKey) {
    NSString *stored = DSHKeychainRead(account);
    if (stored.length > 0)
        return stored;
    NSString *legacy = [NSUserDefaults.standardUserDefaults stringForKey:legacyDefaultsKey];
    if (legacy.length > 0) {
        DSHKeychainWrite(account, legacy);
        [NSUserDefaults.standardUserDefaults removeObjectForKey:legacyDefaultsKey];
        return legacy;
    }
    return nil;
}

#pragma mark - Validation

static NSString *DSHTrimmed(NSString *value) {
    return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
}

/// Machine ids are opaque, but they must survive being put in a path segment.
static BOOL DSHMachineIdIsUsable(NSString *candidate) {
    if (candidate.length == 0 || candidate.length > 128)
        return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                               @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-."];
    return [candidate rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

@interface DSHCloudEnvironment ()
@property (nonatomic) NSUInteger operationGeneration;
@end

@implementation DSHCloudEnvironment

+ (instancetype)shared {
    static DSHCloudEnvironment *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [DSHCloudEnvironment new]; });
    return shared;
}

+ (BOOL)cloudModeEnabled {
    if (![NSUserDefaults.standardUserDefaults boolForKey:DSHCloudModeDefaultsKey])
        return NO;
    return [self URLForBase:DSHCloudEnvironment.shared.baseURLString
                      token:DSHCloudEnvironment.shared.token] != nil;
}

+ (NSURL *)URLForBase:(NSString *)base token:(NSString *)token {
    NSString *trimmed = DSHTrimmed(base ?: @"");
    if (trimmed.length == 0)
        return nil;
    NSURLComponents *components = [NSURLComponents componentsWithString:trimmed];
    if (components == nil || components.scheme.length == 0 || components.host.length == 0)
        return nil;
    if (token.length > 0) {
        NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray array];
        for (NSURLQueryItem *item in components.queryItems ?: @[]) {
            if (![item.name isEqualToString:@"token"])
                [items addObject:item];
        }
        [items addObject:[NSURLQueryItem queryItemWithName:@"token" value:token]];
        components.queryItems = items;
    }
    return components.URL;
}

- (NSString *)baseURLString { return DSHTrimmed([NSUserDefaults.standardUserDefaults stringForKey:kCloudURL] ?: @""); }
- (NSString *)token { return DSHCredential(kCloudToken, kLegacyToken); }
- (NSString *)machineId { return DSHTrimmed([NSUserDefaults.standardUserDefaults stringForKey:kCloudMachine] ?: @""); }

- (NSString *)apiKey { return DSHCredential(kCloudKey, kCloudKey); }

- (BOOL)configured {
    return [self.class URLForBase:self.baseURLString token:self.token] != nil
        && DSHMachineIdIsUsable(self.machineId)
        && self.apiKey.length > 0;
}

- (void)updateBaseURL:(NSString *)baseURL token:(NSString *)token machineId:(NSString *)machineId apiKey:(NSString *)apiKey {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:DSHTrimmed(baseURL ?: @"") forKey:kCloudURL];
    [defaults setObject:DSHTrimmed(machineId ?: @"") forKey:kCloudMachine];
    DSHKeychainWrite(kCloudToken, DSHTrimmed(token ?: @""));
    DSHKeychainWrite(kCloudKey, DSHTrimmed(apiKey ?: @""));
    [defaults removeObjectForKey:kLegacyToken];
}

#pragma mark - Machine lifecycle

- (void)cancelOperations {
    self.operationGeneration++;
}

/// One POST to /v1/machines/<id>/<action>. Every completion is delivered on the
/// main queue so callers never have to guess which thread they are on.
- (void)postAction:(NSString *)action
           timeout:(NSTimeInterval)timeout
        completion:(void (^)(NSInteger status, NSDictionary *body, NSError *error))completion {
    NSString *key = self.apiKey;
    NSString *machine = self.machineId;
    if (key.length == 0 || !DSHMachineIdIsUsable(machine)) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(-1, nil, nil); });
        return;
    }
    NSString *text = [NSString stringWithFormat:@"%@/v1/machines/%@/%@", kApiBase,
                      [machine stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet] ?: machine,
                      action];
    NSURL *url = [NSURL URLWithString:text];
    if (url == nil) {
        // A malformed machine id used to reach requestWithURL: and raise.
        dispatch_async(dispatch_get_main_queue(), ^{ completion(-1, nil, nil); });
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = timeout;
    [request setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:NSUUID.UUID.UUIDString forHTTPHeaderField:@"Idempotency-Key"];
    request.HTTPBody = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = timeout;
    configuration.timeoutIntervalForResource = timeout;
    configuration.waitsForConnectivity = NO;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *) response).statusCode : 0;
        NSDictionary *body = nil;
        if (data.length > 0) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([parsed isKindOfClass:NSDictionary.class])
                body = parsed;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(status, body, error); });
        [session finishTasksAndInvalidate];
    }] resume];
}

- (void)wakeWithCompletion:(void (^)(BOOL, NSString *))completion {
    [self wakeWithProgress:nil completion:completion];
}

- (void)wakeWithProgress:(void (^)(NSString *))progress completion:(void (^)(BOOL, NSString *))completion {
    void (^deliver)(BOOL, NSString *) = ^(BOOL ok, NSString *detail) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(ok, detail); });
    };
    void (^report)(NSString *) = ^(NSString *stage) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (progress) progress(stage); });
    };
    if (!self.configured) {
        deliver(NO, @"云端环境还没配置好：地址、token、机器 ID、API key 四项都要填。");
        return;
    }
    self.operationGeneration++;
    NSUInteger generation = self.operationGeneration;
    report(@"正在唤醒云端机器…");
    [self postAction:@"resume" timeout:kResumeTimeout completion:^(NSInteger status, NSDictionary *body, NSError *error) {
        if (generation != self.operationGeneration) {
            deliver(NO, @"已取消");
            return;
        }
        if (error != nil) {
            [DSHHarness.shared.log append:[NSString stringWithFormat:@"[cloud] resume network error: %@", error.localizedDescription]];
            deliver(NO, [NSString stringWithFormat:@"连不上云端控制面（%@）", error.localizedDescription]);
            return;
        }
        if (status != 200 && status != 202) {
            [DSHHarness.shared.log append:[NSString stringWithFormat:@"[cloud] resume rejected: %ld", (long) status]];
            deliver(NO, [self messageForStatus:status action:@"唤醒"]);
            return;
        }
        [DSHHarness.shared.log append:@"[cloud] resume accepted; waiting for the box"];
        report(@"云端机器已收到唤醒请求，等待启动…");
        [self pollAttempt:0 generation:generation progress:report completion:deliver];
    }];
}

- (NSString *)messageForStatus:(NSInteger)status action:(NSString *)action {
    if (status == 401 || status == 403)
        return [NSString stringWithFormat:@"%@被拒（%ld）：API key 无效或没有权限。", action, (long) status];
    if (status == 404)
        return [NSString stringWithFormat:@"%@被拒（404）：机器 ID 不存在。", action];
    if (status == 429)
        return [NSString stringWithFormat:@"%@被拒（429）：额度用完了。", action];
    if (status <= 0)
        return [NSString stringWithFormat:@"%@失败：没有拿到响应。", action];
    return [NSString stringWithFormat:@"%@被拒（%ld）。", action, (long) status];
}

- (void)pollAttempt:(NSInteger)attempt
         generation:(NSUInteger)generation
           progress:(void (^)(NSString *))progress
         completion:(void (^)(BOOL, NSString *))completion {
    if (generation != self.operationGeneration) {
        completion(NO, @"已取消");
        return;
    }
    if (attempt > kMaxPollAttempts) {
        completion(NO, @"等太久了，机器还没起来。稍后再试，或在云端控制台看一眼。");
        return;
    }
    NSString *key = self.apiKey;
    NSString *machine = self.machineId;
    if (key.length == 0 || !DSHMachineIdIsUsable(machine)) {
        completion(NO, @"机器 ID 不合法。");
        return;
    }
    NSString *text = [NSString stringWithFormat:@"%@/v1/machines/%@", kApiBase,
                      [machine stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet] ?: machine];
    NSURL *url = [NSURL URLWithString:text];
    if (url == nil) {
        completion(NO, @"机器 ID 拼不出合法地址。");
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = kPollTimeout;
    [request setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = kPollTimeout;
    configuration.timeoutIntervalForResource = kPollTimeout;
    configuration.waitsForConnectivity = NO;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *) response).statusCode : 0;
        NSString *state = nil;
        if (data.length > 0) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([parsed isKindOfClass:NSDictionary.class])
                state = parsed[@"state"];
        }
        [session finishTasksAndInvalidate];
        if (error == nil && (status == 401 || status == 403)) {
            // Without this the loop spun for minutes on an expired key.
            dispatch_async(dispatch_get_main_queue(), ^{
                [DSHHarness.shared.log append:[NSString stringWithFormat:@"[cloud] poll rejected: %ld", (long) status]];
                completion(NO, [self messageForStatus:status action:@"查询机器状态"]);
            });
            return;
        }
        if ([state isEqualToString:@"running"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [DSHHarness.shared.log append:@"[cloud] box is running"];
                completion(YES, nil);
            });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.operationGeneration) {
                completion(NO, @"已取消");
                return;
            }
            NSString *stage = state.length > 0
                ? [NSString stringWithFormat:@"云端机器状态：%@（第 %ld 次查询）", state, (long) (attempt + 1)]
                : [NSString stringWithFormat:@"等待云端机器启动…（第 %ld 次查询）", (long) (attempt + 1)];
            if (progress) progress(stage);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (kPollInterval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self pollAttempt:attempt + 1 generation:generation progress:progress completion:completion];
            });
        });
    }] resume];
}

- (void)sleep {
    if (!self.configured)
        return;
    [self postAction:@"suspend" timeout:kSuspendTimeout completion:^(NSInteger status, NSDictionary *body, NSError *error) {
        [DSHHarness.shared.log append:[NSString stringWithFormat:@"[cloud] suspend -> %ld%@", (long) status,
                                       error ? [@" (" stringByAppendingString:error.localizedDescription] : @""]];
    }];
}

@end
