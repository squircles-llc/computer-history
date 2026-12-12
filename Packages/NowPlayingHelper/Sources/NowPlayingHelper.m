// What the system says plays on this Mac, read where the system answers it.
//
// The system's media service tells what plays only to processes that Apple signed, so this
// library does not run in the app: the app starts the system's `/usr/bin/perl`, which loads
// it and calls `run`. From then on it writes one line of JSON to its standard output each
// time what plays changes, and once at the start: the app that plays, whether it plays, what
// it plays and the item's artwork. A change of the time alone is not written. It keeps no
// state that matters: started again, it writes what plays now. It ends when its parent ends
// (`endWithParent`) or its output is closed.
//
// A line holds the keys that the system gave, under these names: `bundleID`, `parentBundleID`,
// `isPlaying`, `title`, `artist`, `album`, `genre`, `duration` (seconds), `mediaType`,
// `storeIdentifier`, `subscriptionIdentifier`, `artistIdentifier`, `albumIdentifier`,
// `itemIdentifier`, `artwork` (Base64), `artworkType` (its MIME type) and `date`, when the system
// last set what plays or how fast, in seconds since 1970. A line with `fault`
// says why nothing can be read; the library then ends with status 3.

#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <stdio.h>
#import <unistd.h>

typedef void (*GetInfoFunction)(dispatch_queue_t, void (^)(CFDictionaryRef));
typedef void (*GetIsPlayingFunction)(dispatch_queue_t, void (^)(Boolean));
typedef void (*GetClientFunction)(dispatch_queue_t, void (^)(id));
typedef void (*RegisterFunction)(dispatch_queue_t);
typedef CFStringRef (*ClientStringFunction)(id);

static GetInfoFunction getInfo;
static GetIsPlayingFunction getIsPlaying;
static GetClientFunction getClient;
static ClientStringFunction clientBundleIdentifier;
static ClientStringFunction clientParentBundleIdentifier;

static dispatch_queue_t queue;
/// The last line written, without its `date`: a change of the time alone is not a change.
static NSDictionary *lastLine;
static BOOL isReadPending;
/// How many reads in a row found an item whose artwork the system names but has not given yet.
static int artworkWaits;
/// The system gives an item's artwork a moment after the item; a read waits for it this many
/// times, `artworkWait` apart, before it writes the item without it.
static const int artworkWaitLimit = 4;
static const int64_t artworkWait = 250 * NSEC_PER_MSEC;

static void readNowPlaying(void);

static void writeLine(NSDictionary *object) {
    NSMutableDictionary *withoutDate = [object mutableCopy];
    [withoutDate removeObjectForKey:@"date"];
    if ([withoutDate isEqualToDictionary:lastLine]) return;
    NSData *line = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:nil];
    if (!line) return;
    lastLine = withoutDate;
    fwrite(line.bytes, 1, line.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

static void fail(NSString *fault) {
    writeLine(@{@"fault": fault});
    exit(3);
}

/// The value of a key of the system's answer as text: a string as it is, a number in decimal.
static NSString *text(NSDictionary *info, NSString *key) {
    id value = info[key];
    if ([value isKindOfClass:NSString.class]) return [value length] > 0 ? value : nil;
    if ([value isKindOfClass:NSNumber.class]) return [value isEqual:@0] ? nil : [value stringValue];
    return nil;
}

/// Asks what plays now and writes it, unless it is what was written last.
static void readNowPlaying(void) {
    isReadPending = NO;
    getClient(queue, ^(id client) {
        NSString *bundleID = client ? (__bridge NSString *)clientBundleIdentifier(client) : nil;
        NSString *parentBundleID = client && clientParentBundleIdentifier ? (__bridge NSString *)clientParentBundleIdentifier(client) : nil;
        getIsPlaying(queue, ^(Boolean isPlaying) {
            getInfo(queue, ^(CFDictionaryRef answer) {
                NSDictionary *info = (__bridge NSDictionary *)answer ?: @{};
                NSMutableDictionary *line = [NSMutableDictionary dictionary];
                line[@"isPlaying"] = isPlaying ? @YES : @NO;
                line[@"bundleID"] = bundleID.length > 0 ? bundleID : nil;
                line[@"parentBundleID"] = parentBundleID.length > 0 ? parentBundleID : nil;
                NSDictionary<NSString *, NSString *> *names = @{
                    @"title": @"kMRMediaRemoteNowPlayingInfoTitle",
                    @"artist": @"kMRMediaRemoteNowPlayingInfoArtist",
                    @"album": @"kMRMediaRemoteNowPlayingInfoAlbum",
                    @"genre": @"kMRMediaRemoteNowPlayingInfoGenre",
                    @"mediaType": @"kMRMediaRemoteNowPlayingInfoMediaType",
                    @"storeIdentifier": @"kMRMediaRemoteNowPlayingInfoiTunesStoreIdentifier",
                    @"subscriptionIdentifier": @"kMRMediaRemoteNowPlayingInfoiTunesStoreSubscriptionAdamIdentifier",
                    @"artistIdentifier": @"kMRMediaRemoteNowPlayingInfoArtistiTunesStoreAdamIdentifier",
                    @"albumIdentifier": @"kMRMediaRemoteNowPlayingInfoAlbumiTunesStoreAdamIdentifier",
                    @"itemIdentifier": @"kMRMediaRemoteNowPlayingInfoContentItemIdentifier",
                    @"artworkType": @"kMRMediaRemoteNowPlayingInfoArtworkMIMEType",
                };
                for (NSString *name in names) line[name] = text(info, names[name]);
                id duration = info[@"kMRMediaRemoteNowPlayingInfoDuration"];
                if ([duration isKindOfClass:NSNumber.class] && [duration doubleValue] > 0) line[@"duration"] = duration;
                // When the system last set what plays or how fast: the moment playing began.
                id date = info[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
                if ([date isKindOfClass:NSDate.class]) line[@"date"] = @([date timeIntervalSince1970]);
                id artwork = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
                if ([artwork isKindOfClass:NSData.class] && [artwork length] > 0) {
                    line[@"artwork"] = [artwork base64EncodedStringWithOptions:0];
                } else {
                    line[@"artworkType"] = nil;
                    if (info[@"kMRMediaRemoteNowPlayingInfoArtworkIdentifier"] && artworkWaits < artworkWaitLimit) {
                        artworkWaits += 1;
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, artworkWait), queue, ^{ readNowPlaying(); });
                        return;
                    }
                }
                artworkWaits = 0;
                writeLine(line);
            });
        });
    });
}

/// Reads once a burst of notifications is over: a change of item posts several at once.
static void readSoon(void) {
    if (isReadPending) return;
    isReadPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), queue, ^{ readNowPlaying(); });
}

/// The watch on the parent's exit. A dispatch source is let go of, and stops, when the last
/// reference to it goes, so it is kept here for the life of the process.
static dispatch_source_t parentExit;

/// Ends this process when its parent, the app, ends, however it ends: a helper whose app is
/// gone has no one to write to. The kernel tells of the exit (`kqueue`'s `NOTE_EXIT`, through
/// a dispatch source); nothing is polled. On a queue of its own, so that it works whatever the
/// main thread does.
__attribute__((visibility("default"))) void endWithParent(void) {
    pid_t parent = getppid();
    // The app ended before this began: this process already belongs to launchd.
    if (parent == 1) _exit(0);
    parentExit = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)parent, DISPATCH_PROC_EXIT, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0)
    );
    dispatch_source_set_event_handler(parentExit, ^{ _exit(0); });
    dispatch_resume(parentExit);
    // A parent that ended before the watch began is not told of; this process then belongs to
    // another parent already.
    if (getppid() != parent) _exit(0);
}

/// The entry point that the loading program calls. It does not return.
__attribute__((visibility("default"))) void run(void) {
    @autoreleasepool {
        queue = dispatch_get_main_queue();
        endWithParent();

        void *framework = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
        if (!framework) fail(@"MediaRemote could not be loaded");
        getInfo = (GetInfoFunction)dlsym(framework, "MRMediaRemoteGetNowPlayingInfo");
        getIsPlaying = (GetIsPlayingFunction)dlsym(framework, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
        getClient = (GetClientFunction)dlsym(framework, "MRMediaRemoteGetNowPlayingClient");
        clientBundleIdentifier = (ClientStringFunction)dlsym(framework, "MRNowPlayingClientGetBundleIdentifier");
        clientParentBundleIdentifier = (ClientStringFunction)dlsym(framework, "MRNowPlayingClientGetParentAppBundleIdentifier");
        RegisterFunction registerForNotifications = (RegisterFunction)dlsym(framework, "MRMediaRemoteRegisterForNowPlayingNotifications");
        if (!getInfo || !getIsPlaying || !getClient || !clientBundleIdentifier || !registerForNotifications) {
            fail(@"a function of MediaRemote is missing");
        }

        registerForNotifications(queue);
        for (NSString *name in @[
                 @"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
                 @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
                 @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
             ]) {
            [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                                                        usingBlock:^(__unused NSNotification *notification) { readSoon(); }];
        }
        readNowPlaying();
    }
    CFRunLoopRun();
    exit(0);
}
