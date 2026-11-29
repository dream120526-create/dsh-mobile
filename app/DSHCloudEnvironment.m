#import "DSHCloudEnvironment.h"
#import "DSHHarness.h"

static NSString *const kEnvMode = @"dsh.environment";        // "local" | "cloud"
static NSString *const kCloudURL = @"dsh.cloud.baseURL";
static NSString *const kCloudToken = @"dsh.cloud.token";
static NSString *const kCloudMachine = @"dsh.cloud.machineId";
static NSString *const kCloudKey = @"dsh.cloud.apiKey";
static NSString *const kApiBase = @"https://api.instabox.sh";

@implementation DSHCloudEnvironment

+ (instancetype)shared {
    static DSHCloudEnvironment *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [DSHCloudEnvironment new]; });
    return shared;
}

- (NSString *)baseURLString { return [NSUserDefaults.standardUserDefaults stringForKey:kCloudURL]; }
- (NSString *)token { return [NSUserDefaults.standardUserDefaults stringForKey:kCloudToken]; }
- (NSString *)machineId { return [NSUserDefaults.standardUserDefaults stringForKey:kCloudMachine]; }

- (BOOL)configured {
    return self.baseURLString.length > 0 && self.token.length > 0 && self.machineId.length > 0
        && [[NSUserDefaults.standardUserDefaults stringForKey:kCloudKey] length] > 0;
}

- (void)updateBaseURL:(NSString *)baseURL token:(NSString *)token machineId:(NSString *)machineId apiKey:(NSString *)apiKey {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    for (id pair in @[@[kCloudURL, baseURL ?: @""], @[kCloudToken, token ?: @""],
                      @[kCloudMachine, machineId ?: @""], @[kCloudKey, apiKey ?: @""]]) {
        [d setObject:pair[1] forKey:pair[0]];
    }
}

#pragma mark - Machine lifecycle

- (void)call:(NSString *)action completion:(void (^)(NSInteger status, NSDictionary *_Nullable body))completion {
    NSString *key = [NSUserDefaults.standardUserDefaults stringForKey:kCloudKey];
    NSString *machine = self.machineId;
    if (key.length == 0 || machine.length == 0) {
        if (completion) completion(-1, nil);
        return;
    }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/v1/machines/%@/%@", kApiBase, machine, action]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    // The API refuses a machine lifecycle call without one.
    [req setValue:NSUUID.UUID.UUIDString forHTTPHeaderField:@"Idempotency-Key"];
    req.HTTPBody = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *) response).statusCode : 0;
        NSDictionary *body = nil;
        if (data.length > 0) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([parsed isKindOfClass:NSDictionary.class]) body = parsed;
        }
        if (completion) completion(error ? -1 : status, body);
    }] resume];
}

- (void)wakeWithCompletion:(void (^)(BOOL, NSString *))completion {
    if (!self.configured) {
        if (completion) completion(NO, @"云端环境还没配置");
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self call:@"resume" completion:^(NSInteger status, NSDictionary *body) {
        if (status != 200 && status != 202) {
            [DSHHarness.shared.log append:[NSString stringWithFormat:@"[cloud] resume rejected: %ld", (long) status]];
            if (completion) completion(NO, [NSString stringWithFormat:@"唤醒被拒（%ld）", (long) status]);
            return;
        }
        [DSHHarness.shared.log append:@"[cloud] resume accepted; waiting for the box"];
        [weakSelf waitUntilReadyAttempt:0 completion:completion];
    }];
}

- (void)waitUntilReadyAttempt:(NSInteger)attempt completion:(void (^)(BOOL, NSString *))completion {
    if (attempt > 40) {
        if (completion) completion(NO, @"等太久，机器还没起来");
        return;
    }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/v1/machines/%@", kApiBase, self.machineId]];
    NSString *key = [NSUserDefaults.standardUserDefaults stringForKey:kCloudKey];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    __weak typeof(self) weakSelf = self;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSString *state = nil;
        if (data.length > 0) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([parsed isKindOfClass:NSDictionary.class]) state = parsed[@"state"];
        }
        if ([state isEqualToString:@"running"]) {
            [DSHHarness.shared.log append:@"[cloud] box is running"];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(YES, nil); });
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf waitUntilReadyAttempt:attempt + 1 completion:completion];
        });
    }] resume];
}

- (void)sleep {
    if (!self.configured) return;
    [self call:@"suspend" completion:^(NSInteger status, NSDictionary *body) {
        [DSHHarness.shared.log append:[NSString stringWithFormat:@"[cloud] suspend -> %ld", (long) status]];
    }];
}

@end
