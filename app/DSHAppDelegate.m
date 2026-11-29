//
//  DSHAppDelegate.m
//  DSH
//

#import "DSHAppDelegate.h"
#import "DSHCloudEnvironment.h"
#import "DSHBootCoordinator.h"
#import "DSHHarness.h"
#import "DSHRootViewController.h"

static NSString *const kCapabilityPreferenceRepair = @"DSHCapabilityPreferenceRepair.2";

static void DSHRepairPreferencesPollutedByLegacyTests(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:kCapabilityPreferenceRepair])
        return;

    // Builds through 1.0.13 ran unit tests inside the application process and
    // wrote their temporary capability switches into the production defaults.
    // An App Store/TestFlight update preserves those defaults. Forget only this
    // namespace once so every capability returns to its declared product
    // default; HealthKit and the other system privacy choices are untouched.
    for (NSString *key in defaults.dictionaryRepresentation.allKeys) {
        if ([key hasPrefix:@"DSHCapabilityEnabled."])
            [defaults removeObjectForKey:key];
    }
    [defaults setBool:YES forKey:kCapabilityPreferenceRepair];
}

@interface DSHAppDelegate ()
/// Background task that keeps the app alive long enough to suspend the cloud box.
@property (nonatomic) UIBackgroundTaskIdentifier suspendTask;
@end

// iSH's AppDelegate boots the kernel inside -willFinishLaunching. That takes
// far longer than iOS's launch watchdog allows on a phone (importing the guest
// image alone can take a minute), so DSH overrides both launch methods, keeps
// only their cheap parts, and lets DSHBootCoordinator do the work in the
// background while the UI is already on screen.
@implementation DSHAppDelegate

- (BOOL)application:(UIApplication *)application willFinishLaunchingWithOptions:(NSDictionary<UIApplicationLaunchOptionsKey,id> *)launchOptions {
    DSHRepairPreferencesPollutedByLegacyTests();
    _suspendTask = UIBackgroundTaskInvalid;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:@"hail mary"]) {
        [defaults removeObjectForKey:@"Boot Command"];
        [defaults removeObjectForKey:@"Init Command"];
        [defaults setBool:NO forKey:@"hail mary"];
    }
    return YES;   // deliberately no [super ...]: that would boot synchronously
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"recovery"])
        return YES;
    // The root view asks whether this run is local or cloud before anything
    // boots: importing the image and starting the kernel is exactly the work the
    // cloud environment is chosen to avoid.
    return YES;
}

// Leaving the app is the signal to put the cloud box back to sleep: it bills by
// the minute. The suspend has to happen inside the background execution window,
// so it fires promptly and the expiration handler finishes the job if iOS cuts
// the window short — the previous 45 s delay with an empty handler both missed
// the window and got the process killed for leaving the task open.
- (void)applicationDidEnterBackground:(UIApplication *)application {
    if (!DSHCloudEnvironment.cloudModeEnabled)
        return;
    if (self.suspendTask != UIBackgroundTaskInvalid)
        return;   // already scheduled; do not stack a second task
    __weak typeof(self) weakSelf = self;
    self.suspendTask = [application beginBackgroundTaskWithName:@"cloud-suspend" expirationHandler:^{
        [weakSelf suspendCloudNow];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (20.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (application.applicationState == UIApplicationStateBackground)
            [weakSelf suspendCloudNow];
        else
            [weakSelf cancelCloudSuspend];
    });
}

/// Sends the suspend and closes the background task. Safe to call twice: the
/// first call clears the identifier, the second returns immediately.
- (void)suspendCloudNow {
    if (self.suspendTask == UIBackgroundTaskInvalid)
        return;
    UIBackgroundTaskIdentifier task = self.suspendTask;
    self.suspendTask = UIBackgroundTaskInvalid;
    [DSHCloudEnvironment.shared sleep];
    [UIApplication.sharedApplication endBackgroundTask:task];
}

- (void)cancelCloudSuspend {
    if (self.suspendTask == UIBackgroundTaskInvalid)
        return;
    UIBackgroundTaskIdentifier task = self.suspendTask;
    self.suspendTask = UIBackgroundTaskInvalid;
    [UIApplication.sharedApplication endBackgroundTask:task];
}

- (void)applicationWillEnterForeground:(UIApplication *)application {
    [self cancelCloudSuspend];
    if (DSHCloudEnvironment.cloudModeEnabled) {
        // Coming back to a box we put to sleep needs a wake, not a health check;
        // the harness cannot launch anything locally in this mode.
        return;
    }
    // Suspension may have broken the guest's sockets. Confirm the server still
    // answers; DSHHarness restarts it otherwise and the UI reloads.
    // The guest is frozen while suspended and needs a moment of CPU before its
    // loopback socket answers again. Probing immediately reported it dead and
    // restarted the whole harness on a half-second trip to the app switcher.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [DSHHarness.shared verifyAliveWithCompletion:nil];
    });
}

@end
