//
//  DSHLogBuffer.m
//  DSH
//

#import "DSHLogBuffer.h"
#import <UIKit/UIKit.h>
#import "DSHStartupMetrics.h"

NSNotificationName const DSHLogBufferDidChangeNotification = @"DSHLogBufferDidChangeNotification";

/// One launch log stops growing past this. A guest process that prints without
/// pause could otherwise fill the disk, and NSFileHandle -writeData: raises when
/// it cannot write, which used to take the whole app down from a log callback.
static const unsigned long long kMaxPersistentLogBytes = 2 * 1024 * 1024;

@interface DSHLogBuffer ()
@property (nonatomic) NSMutableArray<NSString *> *storage;
@property (nonatomic) NSUInteger head;   // index of the oldest line when full
@property (nonatomic) BOOL notifyPending;
@property (nonatomic) NSURL *persistentDirectory;
@property (nonatomic) NSURL *persistentFile;
@property (nonatomic) NSFileHandle *persistentHandle;
@property (nonatomic) unsigned long long persistentBytes;
@property (nonatomic) NSDate *startedAt;
@end

@implementation DSHLogBuffer

- (instancetype)initWithCapacity:(NSUInteger)capacity {
    if (self = [super init]) {
        _capacity = MAX(capacity, 1);
        _storage = [NSMutableArray arrayWithCapacity:_capacity];
    }
    return self;
}

- (instancetype)initPersistentWithCapacity:(NSUInteger)capacity {
    if (self = [self initWithCapacity:capacity]) {
        _startedAt = NSDate.date;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *support = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
        _persistentDirectory = [support URLByAppendingPathComponent:@"Diagnostics" isDirectory:YES];
        if (![fm createDirectoryAtURL:_persistentDirectory withIntermediateDirectories:YES attributes:nil error:nil])
            return self;

        NSDateFormatter *name = [NSDateFormatter new];
        name.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        name.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        name.dateFormat = @"yyyyMMdd-HHmmss-SSS";
        _persistentFile = [_persistentDirectory URLByAppendingPathComponent:
                           [NSString stringWithFormat:@"launch-%@.log", [name stringFromDate:_startedAt]]];
        [fm createFileAtPath:_persistentFile.path contents:nil attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication}];
        _persistentHandle = [NSFileHandle fileHandleForWritingAtPath:_persistentFile.path];

        NSDictionary *info = NSBundle.mainBundle.infoDictionary;
        UIDevice *device = UIDevice.currentDevice;
        NSString *header = [NSString stringWithFormat:
            @"DSH startup diagnostics\n"
             "started: %@\n"
             "app: %@ (%@)\n"
             "device: %@\n"
             "system: %@ %@\n"
             "locale: %@\n\n",
            [NSISO8601DateFormatter stringFromDate:_startedAt timeZone:NSTimeZone.localTimeZone formatOptions:NSISO8601DateFormatWithInternetDateTime],
            info[@"CFBundleShortVersionString"] ?: @"?", info[(NSString *)kCFBundleVersionKey] ?: @"?",
            device.model ?: @"?", device.systemName ?: @"iOS", device.systemVersion ?: @"?",
            NSLocale.currentLocale.localeIdentifier ?: @"?"];
        NSData *headerData = [header dataUsingEncoding:NSUTF8StringEncoding];
        [_persistentHandle writeData:headerData];
        _persistentBytes = headerData.length;
        [self prunePersistentLogs];
    }
    return self;
}

- (void)dealloc {
    [self.persistentHandle closeFile];
}

/// Never raises: a failed write drops disk persistence and keeps the in-memory
/// ring, because this runs on a guest log callback with no recovery above it.
- (void)writeDiagnosticRecord:(NSData *)data {
    if (self.persistentHandle == nil)
        return;
    @try {
        [self.persistentHandle writeData:data];
        self.persistentBytes += data.length;
    } @catch (NSException *exception) {
        [self stopPersisting];
    }
}

- (void)stopPersisting {
    @try {
        [self.persistentHandle closeFile];
    } @catch (NSException *ignored) {
    }
    self.persistentHandle = nil;
}

- (void)prunePersistentLogs {
    if (self.persistentDirectory == nil)
        return;
    NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:self.persistentDirectory
                                                          includingPropertiesForKeys:nil options:0 error:nil];
    files = [[files filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURL *url, NSDictionary *bindings) {
        return [url.lastPathComponent hasPrefix:@"launch-"] && [url.pathExtension isEqualToString:@"log"];
    }]] sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [b.lastPathComponent compare:a.lastPathComponent];
    }];
    for (NSUInteger i = 10; i < files.count; i++)
        [NSFileManager.defaultManager removeItemAtURL:files[i] error:nil];
}

+ (NSString *)redactedLine:(NSString *)line {
    NSMutableString *safe = [line mutableCopy];
    NSArray<NSString *> *keys = @[@"DEEPSEEK_API_KEY", @"DSH_HOST_BRIDGE_TOKEN", @"Authorization: Bearer"];
    for (NSString *key in keys) {
        NSRange search = NSMakeRange(0, safe.length);
        while (search.length > 0) {
            NSRange hit = [safe rangeOfString:key options:NSCaseInsensitiveSearch range:search];
            if (hit.location == NSNotFound)
                break;
            NSUInteger valueStart = NSMaxRange(hit);
            while (valueStart < safe.length && [@" =:\t" containsString:[safe substringWithRange:NSMakeRange(valueStart, 1)]])
                valueStart++;
            NSUInteger valueEnd = valueStart;
            while (valueEnd < safe.length && ![NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:[safe characterAtIndex:valueEnd]])
                valueEnd++;
            [safe replaceCharactersInRange:NSMakeRange(valueStart, valueEnd - valueStart) withString:@"<redacted>"];
            search = NSMakeRange(MIN(NSMaxRange(hit) + 10, safe.length), safe.length - MIN(NSMaxRange(hit) + 10, safe.length));
        }
    }
    // dsh prints its own URL as ".../?token=xxxx"; that is the way into the
    // server, so it must not survive into a file the user can share.
    NSRange tokenSearch = NSMakeRange(0, safe.length);
    NSCharacterSet *stops = [NSCharacterSet characterSetWithCharactersInString:@" \t\n\"'&<>()[]{},;"];
    while (tokenSearch.length > 0) {
        NSRange hit = [safe rangeOfString:@"token=" options:NSCaseInsensitiveSearch range:tokenSearch];
        if (hit.location == NSNotFound)
            break;
        NSUInteger start = NSMaxRange(hit);
        NSUInteger end = start;
        while (end < safe.length && ![stops characterIsMember:[safe characterAtIndex:end]])
            end++;
        if (end > start)
            [safe replaceCharactersInRange:NSMakeRange(start, end - start) withString:@"<redacted>"];
        NSUInteger next = MIN(start + 13, safe.length);
        tokenSearch = NSMakeRange(next, safe.length - next);
    }
    return safe;
}

+ (BOOL)isNoiseLine:(NSString *)line {
    if (line.length == 0)
        return YES;
    if ([line containsString:@"disabling flag --expose_wasm"])
        return YES;
    return NO;
}

- (void)append:(NSString *)rawLine {
    NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
    if ([DSHLogBuffer isNoiseLine:line])
        return;
    @synchronized (self) {
        line = [DSHLogBuffer redactedLine:line];
        if (self.storage.count < self.capacity) {
            [self.storage addObject:line];
        } else {
            self.storage[self.head] = line;
            self.head = (self.head + 1) % self.capacity;
        }
        if (self.persistentHandle != nil) {
            NSTimeInterval elapsed = -self.startedAt.timeIntervalSinceNow;
            NSString *record = [NSString stringWithFormat:@"+%8.3fs %@\n", elapsed, line];
            NSData *data = [record dataUsingEncoding:NSUTF8StringEncoding];
            if (self.persistentBytes + data.length > kMaxPersistentLogBytes) {
                // Stop writing instead of growing without bound. The ring buffer
                // still holds the recent history for the in-app log view.
                [self stopPersisting];
            } else {
                [self writeDiagnosticRecord:data];
            }
        }
        if (self.notifyPending)
            return;
        self.notifyPending = YES;
    }
    // Coalesce bursts of lines into one UI update per run-loop turn.
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (self) { self.notifyPending = NO; }
        [NSNotificationCenter.defaultCenter postNotificationName:DSHLogBufferDidChangeNotification object:self];
    });
}

- (void)clear {
    @synchronized (self) {
        [self.storage removeAllObjects];
        self.head = 0;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:DSHLogBufferDidChangeNotification object:self];
    });
}

- (NSUInteger)count {
    @synchronized (self) { return self.storage.count; }
}

- (NSArray<NSString *> *)lines {
    @synchronized (self) {
        if (self.storage.count < self.capacity || self.head == 0)
            return [self.storage copy];
        NSMutableArray *ordered = [NSMutableArray arrayWithCapacity:self.capacity];
        [ordered addObjectsFromArray:[self.storage subarrayWithRange:NSMakeRange(self.head, self.capacity - self.head)]];
        [ordered addObjectsFromArray:[self.storage subarrayWithRange:NSMakeRange(0, self.head)]];
        return ordered;
    }
}

- (NSString *)tail:(NSUInteger)n {
    NSArray<NSString *> *all = self.lines;
    if (all.count > n)
        all = [all subarrayWithRange:NSMakeRange(all.count - n, n)];
    return [all componentsJoinedByString:@"\n"];
}

- (NSString *)diagnosticReport {
    if (self.persistentDirectory == nil)
        return [self.lines componentsJoinedByString:@"\n"];
    [self.persistentHandle synchronizeFile];
    NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:self.persistentDirectory
                                                          includingPropertiesForKeys:nil options:0 error:nil];
    files = [[files filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURL *url, NSDictionary *bindings) {
        return [url.lastPathComponent hasPrefix:@"launch-"] && [url.pathExtension isEqualToString:@"log"];
    }]] sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [b.lastPathComponent compare:a.lastPathComponent];
    }];
    NSMutableString *report = [NSMutableString stringWithString:
        @"DSH diagnostic report\nRecent launches, newest first. Review before sharing.\n"];
    [report appendFormat:@"\n%@\n", DSHStartupMetrics.shared.summary];
    for (NSURL *url in files) {
        NSString *contents = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil];
        if (contents.length)
            [report appendFormat:@"\n===== %@ =====\n%@", url.lastPathComponent, contents];
    }
    return report;
}

@end
