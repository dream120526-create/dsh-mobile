//
//  DSHHarness.m
//  DSH
//

#import "DSHHarness.h"
#import "DSHCloudEnvironment.h"
#import "DSHPortAllocator.h"
#import "DSHReadinessProbe.h"
#import "DSHGuestLauncher.h"
#import "DSHStartupMetrics.h"

NSNotificationName const DSHHarnessStateDidChangeNotification = @"DSHHarnessStateDidChangeNotification";
static NSString *const kExpectedStartupKey = @"DSHExpectedStartupDuration";
static const NSTimeInterval kDefaultExpectedStartup = 25;
static NSString *const kRecentFailuresKey = @"DSHHarnessRecentFailures.1";
static const NSTimeInterval kPersistentFailureWindow = 10 * 60;

NSString *DSHHarnessStateName(DSHHarnessState state) {
    switch (state) {
        case DSHHarnessStateIdle: return @"idle";
        case DSHHarnessStateStarting: return @"starting";
        case DSHHarnessStateReady: return @"ready";
        case DSHHarnessStateRestarting: return @"restarting";
        case DSHHarnessStateFailed: return @"failed";
        case DSHHarnessStateStopped: return @"stopped";
    }
    return @"?";
}

@interface DSHHarness ()
@property (nonatomic) id<DSHGuestProcessLauncher> launcher;
@property (nonatomic, readwrite) DSHHarnessState state;
@property (nonatomic, readwrite) uint16_t port;
@property (nonatomic, readwrite) DSHLogBuffer *log;
@property (nonatomic, readwrite) NSUInteger restartCount;

/// Token dsh prints on start-up; the web view must redeem it once to get its cookie.
@property (nonatomic, copy, nullable) NSString *launchToken;
@property (nonatomic, readwrite, nullable) NSString *lastError;
@property (nonatomic, readwrite) int guestPid;
@property (nonatomic, readwrite) NSTimeInterval lastStartupDuration;
@property (nonatomic) NSUInteger consecutiveCrashes;
@property (nonatomic) NSUInteger launchGeneration;
@property (nonatomic, nullable) DSHReadinessProbe *probe;
@property (nonatomic) BOOL userStopped;
@property (nonatomic) NSDate *lastLaunchAt;
@property (nonatomic) BOOL healthCheckInFlight;
@property (nonatomic) NSMutableArray<void (^)(BOOL)> *healthCheckCompletions;
@property (nonatomic) BOOL tracksPersistentFailures;
@end

@implementation DSHHarness

+ (instancetype)shared {
    static DSHHarness *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [[DSHHarness alloc] initWithLauncher:[DSHGuestLauncher new]];
    });
    return shared;
}

- (instancetype)initWithLauncher:(id<DSHGuestProcessLauncher>)launcher {
    if (self = [super init]) {
        _launcher = launcher;
        _log = [[DSHLogBuffer alloc] initPersistentWithCapacity:1000];
        _serverExecutable = @"/usr/local/bin/dsh-serve";
        _extraEnvironment = @{};
        _preferredPort = 3080;
        _startupTimeout = 480;
        _maxConsecutiveCrashes = 4;
        _state = DSHHarnessStateIdle;
        _healthCheckCompletions = [NSMutableArray array];
        _tracksPersistentFailures = [launcher isKindOfClass:DSHGuestLauncher.class];
    }
    return self;
}

- (NSTimeInterval)expectedStartupDuration {
    double stored = [NSUserDefaults.standardUserDefaults doubleForKey:kExpectedStartupKey];
    return stored > 1 ? stored : kDefaultExpectedStartup;
}

- (NSDate *)launchStartedAt {
    return self.state == DSHHarnessStateStarting ? self.lastLaunchAt : nil;
}

- (BOOL)isCloudMode {
    return DSHCloudEnvironment.cloudModeEnabled;
}

/// http://127.0.0.1:<port>/?token=… for the guest, or the published cloud URL.
/// The cloud branch runs before the port check on purpose: port stays 0 there
/// because nothing launches locally, and the old ordering returned nil for every
/// cloud session — which the UI could only show as a page that never loaded.
- (NSURL *)baseURL {
    if (self.isCloudMode)
        return [DSHCloudEnvironment URLForBase:DSHCloudEnvironment.shared.baseURLString
                                         token:DSHCloudEnvironment.shared.token];
    if (self.port == 0)
        return nil;
    return [DSHCloudEnvironment URLForBase:[NSString stringWithFormat:@"http://127.0.0.1:%u/", self.port]
                                     token:self.launchToken];
}

- (void)setState:(DSHHarnessState)state {
    if (_state == state)
        return;
    _state = state;
    [self.log append:[NSString stringWithFormat:@"[dsh-ios] state -> %@", DSHHarnessStateName(state)]];
    [NSNotificationCenter.defaultCenter postNotificationName:DSHHarnessStateDidChangeNotification object:self];
}

/// dsh prints `dsh web: http://127.0.0.1:PORT/?token=...` once it listens. That
/// token is the only way in: every other request gets 401, which is why the web
/// view used to mount an empty document.
- (void)noteLaunchTokenInLine:(NSString *)line {
    NSRange marker = [line rangeOfString:@"?token="];
    if (marker.location == NSNotFound)
        return;
    NSString *rest = [line substringFromIndex:NSMaxRange(marker)];
    NSString *token = [[rest componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] firstObject];
    if (token.length < 8 || [token isEqualToString:self.launchToken])
        return;
    self.launchToken = token;
    [self.log append:@"[dsh-ios] captured launch token for the web view"];
    [NSNotificationCenter.defaultCenter postNotificationName:@"DSHLaunchTokenDidArriveNotification" object:self];
}

#pragma mark - Control

- (void)start {
    NSAssert(NSThread.isMainThread, @"start on main");
    self.userStopped = NO;
    if (self.state == DSHHarnessStateStarting || self.state == DSHHarnessStateReady)
        return;
    // Cloud environment: nothing runs on this device, the web view talks to the box.
    if (self.isCloudMode) {
        [self.log append:@"[cloud] environment = cloud (no local guest)"];
        self.state = DSHHarnessStateReady;
        return;
    }
    if (self.recentPersistentFailureCount >= self.maxConsecutiveCrashes) {
        self.lastError = @"The harness failed repeatedly across recent launches. Use Restart Harness to try again, or Repair Linux Environment if it continues.";
        [self.log append:@"[dsh-ios] persistent crash-loop fuse is open"];
        self.state = DSHHarnessStateFailed;
        return;
    }
    self.consecutiveCrashes = 0;
    [self launch];
}

- (void)stop {
    NSAssert(NSThread.isMainThread, @"stop on main");
    self.userStopped = YES;
    self.launchGeneration++;
    [self.probe cancel];
    self.probe = nil;
    if (self.guestPid > 0) {
        [self.launcher killProcess:self.guestPid signal:SIGTERM];
        self.guestPid = 0;
    }
    self.state = DSHHarnessStateStopped;
}

- (void)restart {
    [self restartResettingCrashFuse:YES];
}

/// A restart the user asked for is a fresh start, so the crash fuse resets. A
/// restart the health check started is not: that path used to clear the counter
/// every time, so a server that failed on every launch could be relaunched
/// forever from the foreground without ever reaching the limit.
- (void)restartResettingCrashFuse:(BOOL)resetFuse {
    NSAssert(NSThread.isMainThread, @"restartResettingCrashFuse on main");
    [self.log append:resetFuse ? @"[dsh-ios] restart requested" : @"[dsh-ios] restart requested by the health check"];
    [self stop];
    self.userStopped = NO;
    if (resetFuse) {
        self.consecutiveCrashes = 0;
        [self clearPersistentFailures];
    }
    self.restartCount++;
    if (self.isCloudMode) {
        // In the cloud "restart" means "wake the box again"; it must never reach
        // launch, which would spin up a guest the user never asked for.
        self.state = DSHHarnessStateStarting;
        __weak typeof(self) weakSelf = self;
        [DSHCloudEnvironment.shared wakeWithCompletion:^(BOOL ok, NSString *detail) {
            if (weakSelf == nil || weakSelf.userStopped)
                return;
            if (ok) {
                weakSelf.state = DSHHarnessStateReady;
                return;
            }
            weakSelf.lastError = detail ?: @"云端机器没起来";
            [weakSelf.log append:[@"[cloud] " stringByAppendingString:weakSelf.lastError]];
            weakSelf.state = DSHHarnessStateFailed;
        }];
        return;
    }
    // Capture the generation so a double tap inside the 0.5 s window cannot queue
    // two launches: the first guest pid would be overwritten and its port stays held.
    NSUInteger generation = self.launchGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.userStopped || generation != self.launchGeneration)
            return;
        [self launch];
    });
}

- (void)launch {
    if (self.isCloudMode) {
        // Every retry path funnels through launch, so the guard belongs here and
        // not only in start: otherwise one network blip quietly starts a whole
        // guest, and its pid is never tracked because restart already stopped.
        [self.log append:@"[cloud] launch skipped: the cloud environment owns the server"];
        self.state = DSHHarnessStateReady;
        return;
    }
    self.launchGeneration++;
    NSUInteger generation = self.launchGeneration;

    // Keep the previous port if it is still free so a restart lands on the
    // same URL; otherwise pick a fresh one.
    uint16_t port = self.port;
    if (port == 0 || ![DSHPortAllocator isLoopbackPortFree:port])
        port = [DSHPortAllocator freeLoopbackPortStartingAt:self.preferredPort span:20];
    if (port == 0) {
        self.lastError = @"No free loopback port between 3080 and 3099.";
        [self.log append:[@"[dsh-ios] " stringByAppendingString:self.lastError]];
        self.state = DSHHarnessStateFailed;
        return;
    }
    self.port = port;
    self.lastError = nil;
    self.lastLaunchAt = NSDate.date;
    self.state = DSHHarnessStateStarting;

    NSMutableDictionary *env = [self.extraEnvironment mutableCopy];
    // The lite profile skips dsh-purge and the Codex slider; it is the difference
    // between a boot that finishes and one that does not on older phones.
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"dsh.liteProfile"])
        env[@"DSH_LITE"] = @"1";
    env[@"DSH_PORT"] = [NSString stringWithFormat:@"%u", port];
    [self.log append:[NSString stringWithFormat:@"[dsh-ios] launching %@ on port %u", self.serverExecutable, port]];

    __weak typeof(self) weakSelf = self;
    int pid = [self.launcher launchExecutable:self.serverExecutable
                                    arguments:@[]
                                  environment:env
                                         line:^(NSString *line, BOOL isStdErr) {
        [weakSelf.log append:line];
        [weakSelf noteLaunchTokenInLine:line];
    } exit:^(int exitCode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf processExitedWithCode:exitCode generation:generation];
        });
    }];
    if (pid < 0) {
        self.lastError = [NSString stringWithFormat:@"Could not start %@ (error %d).", self.serverExecutable, pid];
        [self.log append:[@"[dsh-ios] " stringByAppendingString:self.lastError]];
        self.guestPid = 0;
        [self scheduleRelaunchAfterFailure];
        return;
    }
    self.guestPid = pid;
    [self.log append:[NSString stringWithFormat:@"[dsh-ios] guest pid %d", pid]];

    // A shorter interval trims up to 250 ms from the visible startup tail
    // without adding meaningful work during the roughly 20-second guest boot.
    self.probe = [[DSHReadinessProbe alloc] initWithURL:self.baseURL interval:0.25 timeout:self.startupTimeout];
    [self.probe startWithHandler:^(BOOL ready, NSTimeInterval elapsed) {
        typeof(self) self = weakSelf;
        if (self == nil || generation != self.launchGeneration)
            return;
        if (ready) {
            self.lastStartupDuration = elapsed;
            // Smooth the estimate for next time (EMA, weight on the new sample).
            double prev = [NSUserDefaults.standardUserDefaults doubleForKey:kExpectedStartupKey];
            double next = prev > 1 ? prev * 0.5 + elapsed * 0.5 : elapsed;
            [NSUserDefaults.standardUserDefaults setDouble:next forKey:kExpectedStartupKey];
            self.consecutiveCrashes = 0;
            [self clearPersistentFailures];
            [self.log append:[NSString stringWithFormat:@"[dsh-ios] server answered after %.1fs", elapsed]];
            [DSHStartupMetrics.shared mark:@"harness_ready"];
            self.state = DSHHarnessStateReady;
        } else if (self.state == DSHHarnessStateStarting) {
            self.lastError = [NSString stringWithFormat:@"The harness did not answer within %.0f seconds.", self.startupTimeout];
            [self.log append:[@"[dsh-ios] " stringByAppendingString:self.lastError]];
            self.launchGeneration++;   // the kill below must not count as a second failure
            if (self.guestPid > 0)
                [self.launcher killProcess:self.guestPid signal:SIGKILL];
            self.guestPid = 0;
            [self scheduleRelaunchAfterFailure];
        }
    }];
}

- (void)processExitedWithCode:(int)exitCode generation:(NSUInteger)generation {
    if (generation != self.launchGeneration)
        return; // an older incarnation; already superseded
    self.guestPid = 0;
    // Retire this launch before cancelling its probe so the probe's handler
    // does not count the same death as a startup timeout too.
    self.launchGeneration++;
    [self.probe cancel];
    self.probe = nil;
    if (self.userStopped) {
        self.state = DSHHarnessStateStopped;
        return;
    }
    self.lastError = [NSString stringWithFormat:@"dsh-serve exited with code %d.", exitCode];
    [self.log append:[@"[dsh-ios] " stringByAppendingString:self.lastError]];
    // A long-lived server that dies is a fresh incident, not a crash loop.
    if (-self.lastLaunchAt.timeIntervalSinceNow > 120)
        self.consecutiveCrashes = 0;
    [self scheduleRelaunchAfterFailure];
}

- (void)scheduleRelaunchAfterFailure {
    self.consecutiveCrashes++;
    [self recordPersistentFailure];
    if (self.consecutiveCrashes > self.maxConsecutiveCrashes) {
        [self.log append:@"[dsh-ios] giving up after repeated failures"];
        self.state = DSHHarnessStateFailed;
        return;
    }
    NSTimeInterval delay = MIN(pow(2, (double) (self.consecutiveCrashes - 1)), 30);
    [self.log append:[NSString stringWithFormat:@"[dsh-ios] relaunching in %.0fs (attempt %lu/%lu)", delay,
                      (unsigned long) self.consecutiveCrashes, (unsigned long) self.maxConsecutiveCrashes]];
    self.state = DSHHarnessStateRestarting;
    self.restartCount++;
    NSUInteger generation = self.launchGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.userStopped || generation != self.launchGeneration)
            return;
        [self launch];
    });
}

- (NSArray<NSDate *> *)recentPersistentFailures {
    if (!self.tracksPersistentFailures) return @[];
    NSArray *raw = [NSUserDefaults.standardUserDefaults arrayForKey:kRecentFailuresKey] ?: @[];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-kPersistentFailureWindow];
    return [raw filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id value, NSDictionary *bindings) {
        return [value isKindOfClass:NSDate.class] && [value compare:cutoff] != NSOrderedAscending;
    }]];
}

- (NSUInteger)recentPersistentFailureCount {
    return self.recentPersistentFailures.count;
}

- (void)recordPersistentFailure {
    if (!self.tracksPersistentFailures) return;
    NSMutableArray *failures = [self.recentPersistentFailures mutableCopy];
    [failures addObject:NSDate.date];
    [NSUserDefaults.standardUserDefaults setObject:failures forKey:kRecentFailuresKey];
}

- (void)clearPersistentFailures {
    if (self.tracksPersistentFailures)
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kRecentFailuresKey];
}

- (void)verifyAliveWithCompletion:(void (^)(BOOL))completion {
    if (self.state != DSHHarnessStateReady || self.baseURL == nil) {
        if (completion) completion(NO);
        return;
    }
    // Both UIApplicationDelegate and UISceneDelegate report foregrounding.
    // Coalesce them so one resume cannot race two failed probes into two
    // restarts (or make the loopback server do duplicate work while waking).
    if (completion)
        [self.healthCheckCompletions addObject:[completion copy]];
    if (self.healthCheckInFlight)
        return;
    self.healthCheckInFlight = YES;
    NSUInteger generation = self.launchGeneration;
    NSURL *url = self.baseURL;
    __weak typeof(self) weakSelf = self;
    [DSHReadinessProbe checkURL:url timeout:5 statusCompletion:^(BOOL alive, NSInteger status) {
        typeof(self) self = weakSelf;
        if (self == nil)
            return;
        // 401 means the server is up and refused this browser session. Treating it
        // as healthy is why a stale token used to sit on screen forever.
        if (status == 401 || status == 403)
            [self.log append:@"[web] the server refused this session; the launch token is stale"];
        self.healthCheckInFlight = NO;
        NSArray<void (^)(BOOL)> *completions = [self.healthCheckCompletions copy];
        [self.healthCheckCompletions removeAllObjects];
        BOOL stillCurrent = generation == self.launchGeneration && self.state == DSHHarnessStateReady;
        if (!alive && stillCurrent) {
            if (self.isCloudMode) {
                // A sleeping box is expected once the app has been away; restarting
                // here would start a local guest instead of waking the remote one.
                [self.log append:@"[cloud] health check failed; the box is probably asleep"];
            } else {
                [self.log append:@"[dsh-ios] health check failed; restarting server"];
                [self restartResettingCrashFuse:NO];
            }
        }
        for (void (^callback)(BOOL) in completions)
            callback(alive && stillCurrent);
    }];
}

@end
