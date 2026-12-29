#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "utils.h"
#import "Localization.h"

#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <objc/runtime.h>

#include <dlfcn.h>
#include <execinfo.h>
#include <notify.h>
#import <Network/Network.h>
#include <signal.h>
#include <sys/mman.h>
#include <stdlib.h>
#include "../litehook/src/litehook.h"
#import "Tweaks/Tweaks.h"
#include <mach-o/ldsyms.h>

extern char **environ;
static int (*appMain)(int, char**, char**);

// Mirrors AccessVerdictStore.defaultGraceWindow / .maximumGraceWindow in
// LiveContainerSwiftUI. Kept in sync by hand: the bootstrap runs before any
// Swift is loaded, so it cannot read the constants from there.
static const NSTimeInterval kDefaultOfflineGraceWindow = 3 * 24 * 60 * 60;
static const NSTimeInterval kMaximumOfflineGraceWindow = 30 * 24 * 60 * 60;

NSUserDefaults *lcUserDefaults;
NSUserDefaults *lcSharedDefaults;
NSString *lcAppGroupPath;
NSString* lcAppUrlScheme;
NSBundle* lcMainBundle;
NSDictionary* guestAppInfo;
NSDictionary* guestContainerInfo;
NSString* lcGuestAppId;
NSString* lcLaunchURL;
bool isLiveProcess = false;
bool isSharedBundle = false;
bool isSideStore = false;
bool sideStoreExist = false;

@implementation NSUserDefaults(LiveContainer)
+ (instancetype)lcUserDefaults {
    return lcUserDefaults;
}
+ (instancetype)lcSharedDefaults {
    if(!lcUserDefaults) {
        lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    }
    return lcSharedDefaults;
}
+ (NSString *)lcAppGroupPath {
    return lcAppGroupPath;
}
+ (NSString *)lcAppUrlScheme {
    return lcAppUrlScheme;
}
+ (NSBundle *)lcMainBundle {
    return lcMainBundle;
}
+ (NSDictionary *)guestAppInfo {
    return guestAppInfo;
}

+ (NSDictionary *)guestContainerInfo {
    return guestContainerInfo;
}

+ (bool)isLiveProcess {
    return isLiveProcess;
}
+ (bool)isSharedApp {
    return isSharedBundle;
}
+ (bool)isSideStore {
    return isSideStore;
}
+ (bool)sideStoreExist {
    return sideStoreExist;
}

+ (NSString*)lcGuestAppId {
    return lcGuestAppId;
}
+ (NSString*)lcLaunchURL {
    return lcLaunchURL;
}
@end

static BOOL checkJITEnabled() {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    if([lcUserDefaults boolForKey:@"LCIgnoreJITOnLaunch"]) {
        return NO;
    }
    // check if jailbroken
    if (access("/usr/lib/systemhook.dylib", R_OK) == 0) {
        return YES;
    }
    
    // check csflags
    int flags;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

/// Says in the app itself, over whatever it shows, that the connection which
/// was switched off for JIT to start, by Airplane Mode or with Mobile Data,
/// can go back on. A notification would not do: FlekDeck is what is in front,
/// and one of its own is not shown then.
static void LCShowJITNotice(int attempt) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isHidden) continue;
            if (!window || candidate.isKeyWindow) window = candidate;
        }
        if (window.isKeyWindow) break;
    }
    if (!window) {
        // The app has not put its window up yet.
        if (attempt < 20) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                LCShowJITNotice(attempt + 1);
            });
        }
        return;
    }

    UIVisualEffectView *notice = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    notice.userInteractionEnabled = NO;
    notice.layer.cornerRadius = 18;
    notice.layer.cornerCurve = kCACornerCurveContinuous;
    notice.clipsToBounds = YES;
    notice.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *label = [UILabel new];
    label.text = @"lc.flek.launch.jitOnBackOnline".loc;
    label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [notice.contentView addSubview:label];
    [window addSubview:notice];
    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:notice.contentView.topAnchor constant:10],
        [label.bottomAnchor constraintEqualToAnchor:notice.contentView.bottomAnchor constant:-10],
        [label.leadingAnchor constraintEqualToAnchor:notice.contentView.leadingAnchor constant:16],
        [label.trailingAnchor constraintEqualToAnchor:notice.contentView.trailingAnchor constant:-16],
        [notice.topAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.topAnchor constant:8],
        [notice.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
        [notice.widthAnchor constraintLessThanOrEqualToAnchor:window.widthAnchor constant:-32],
    ]];
    notice.alpha = 0;
    [UIView animateWithDuration:0.25 animations:^{
        notice.alpha = 1;
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.3 animations:^{
            notice.alpha = 0;
        } completion:^(BOOL finished) {
            [notice removeFromSuperview];
        }];
    });
}

/// Runs the user's FlekJIT shortcut with "on", which switches Mobile Data
/// back on: the app list had it switched off for this launch, as JIT cannot be
/// started over mobile data (FlekMobileDataShortcut). An app runs a shortcut
/// only by opening the Shortcuts app, which comes to the front for a moment
/// and hands back through a link of FlekDeck's own, one that the launched app
/// is not shown.
static void LCTurnMobileDataBackOn(int attempt) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!app || app.applicationState != UIApplicationStateActive) {
        // Another app cannot be opened from behind, nor before this one is
        // up. Left at that, FlekDeck does it the next time it opens.
        if (attempt < 60) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                LCTurnMobileDataBackOn(attempt + 1);
            });
        }
        return;
    }
    NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
    if ([shared doubleForKey:@"FlekJITMobileDataOff"] <= 0) {
        return;
    }
    NSString *back = [lcAppUrlScheme stringByAppendingString:@"://jit-mobile-data"];
    NSURLComponents *link = [NSURLComponents new];
    link.scheme = @"shortcuts";
    link.host = @"x-callback-url";
    link.path = @"/run-shortcut";
    link.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"name" value:@"FlekJIT"],
        [NSURLQueryItem queryItemWithName:@"input" value:@"text"],
        [NSURLQueryItem queryItemWithName:@"text" value:@"on"],
        [NSURLQueryItem queryItemWithName:@"x-success" value:[back stringByAppendingString:@"/success"]],
        [NSURLQueryItem queryItemWithName:@"x-cancel" value:[back stringByAppendingString:@"/cancel"]],
        [NSURLQueryItem queryItemWithName:@"x-error" value:[back stringByAppendingString:@"/error"]],
    ];
    // Asked once: a shortcut that has gone missing would otherwise be asked
    // for at every launch.
    [shared removeObjectForKey:@"FlekJITMobileDataOff"];
    [app openURL:link.URL options:@{} completionHandler:nil];
}

/// Waits for the helper to say that the debugger has let go of this app,
/// which with TXM is some time after JIT came on, as the app prepares its
/// memory through it first. Only then is the connection it came over done
/// with. JIT cannot be started over mobile data, so away from Wi-Fi it is
/// started with Mobile Data off or in Airplane Mode: where the FlekJIT
/// shortcut switched Mobile Data off, it is switched back on, and where the
/// user did either, on a device that is on nothing they are told.
///
/// FlekDeck's VPN is turned off then too, as nothing goes through it until
/// the next app with JIT starts, which turns it on again. Not where the device
/// is on nothing at all: a VPN cannot be turned on there, and the next app
/// would need it already on. In a window FlekDeck sees to it
/// (FlekJITVPNWatch), as only the app can.
static void LCWatchForJITHelperDone(void) {
    static int token;
    NSString *name = [NSString stringWithFormat:@"com.flekdeck.jit.done.%d", getpid()];
    // On the main queue, which is served once the app is running.
    notify_register_dispatch(name.UTF8String, &token, dispatch_get_main_queue(), ^(int fired) {
        notify_cancel(fired);
        if ([NSUserDefaults.lcSharedDefaults doubleForKey:@"FlekJITMobileDataOff"] > 0) {
            // In a window FlekDeck is what is in front, and does it there.
            if (!isLiveProcess) {
                LCTurnMobileDataBackOn(0);
                // Mobile Data is coming back, over which the VPN can be
                // turned on again.
                [LCSharedUtils stopBuiltInVPN];
            }
            return;
        }
        nw_path_monitor_t monitor = nw_path_monitor_create();
        nw_path_monitor_set_queue(monitor, dispatch_get_main_queue());
        __block BOOL answered = NO;
        nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
            if (answered) return;
            answered = YES;
            nw_path_monitor_cancel(monitor);
            if (nw_path_uses_interface_type(path, nw_interface_type_wifi) ||
                nw_path_uses_interface_type(path, nw_interface_type_wired) ||
                nw_path_uses_interface_type(path, nw_interface_type_cellular)) {
                if (!isLiveProcess) {
                    [LCSharedUtils stopBuiltInVPN];
                }
                return;
            }
            // On nothing, the VPN stays on for the next app.
            LCShowJITNotice(0);
        });
        nw_path_monitor_start(monitor);
    });
}

static NSString *enableJITWithStikJIT(NSString *docPath) {
    // Built-in JIT is a Premium feature: the app says how long Premium lasts,
    // or that it has just confirmed it for this launch. The app asks the same
    // before a launch from the home screen, but not every launch starts
    // there — a link opened in another guest leads straight here. Ahead of
    // everything else, so that a launch that is refused sets nothing up and
    // is told why, whatever else it lacks.
    {
        NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
        NSTimeInterval clock = NSDate.date.timeIntervalSince1970;
        // The latest the clock has been seen at stands in for one wound back.
        NSTimeInterval now = MAX(clock, [shared doubleForKey:@"FSAccessClockHighWaterMark"]);
        BOOL justConfirmed = fabs(clock - [shared doubleForKey:@"FlekPremiumConfirmedAt"]) < 60;
        if (!justConfirmed && [shared doubleForKey:@"FlekPremiumUntil"] <= now) {
            return @"lc.flek.launch.flekJITPremium".loc;
        }
    }

    __block NSError *error;
    NSExtension *ext = [NSExtension extensionWithIdentifier:LCSharedUtils.liveProcessBundleIdentifier error:&error];
    if (!ext) {
        return [NSString stringWithFormat:@"lc.flek.launch.stikJITNoLiveProcess %@".loc, error.localizedDescription ?: @""];
    }
    
    // FIXME:
    // 1. can't move these items to app group as it's part of SideStore and I don't like duplicating...
    // 2. can't use file bookmark here as fileproviderd keeps rejecting for some reason
    NSString *key = @"LCStikJITSandboxExtension";
    NSString *sandboxExtension = [NSUserDefaults.lcSharedDefaults stringForKey:key];
    if (!sandboxExtension || sandbox_extension_consume(sandboxExtension.UTF8String) < 1 ||
        ![NSFileManager.defaultManager fileExistsAtPath:[sandboxExtension componentsSeparatedByString:@";"].lastObject]) {
        if ([lcAppUrlScheme isEqualToString:LCSharedUtils.lcUnorderedUrlSchemes.firstObject]) {
            NSURL *sandboxURL = [NSURL fileURLWithPath:[docPath stringByAppendingPathComponent:@"SideStore/Documents"]];
            NSURL *ddiPath = [sandboxURL URLByAppendingPathComponent:@"DMG"];
            if (![NSFileManager.defaultManager createDirectoryAtURL:ddiPath withIntermediateDirectories:YES attributes:nil error:nil]) {
                return @"Failed to create SideStore/Documents/DMG folder?";
            }
            char *sandboxExtStr = sandbox_extension_issue_file(APP_SANDBOX_READ_WRITE, sandboxURL.fileSystemRepresentation, 0);
            if (!sandboxExtStr) {
                return @"Failed in sandbox_extension_issue_file";
            }
            sandboxExtension = @(sandboxExtStr);
            [NSUserDefaults.lcSharedDefaults setValue:sandboxExtension forKey:key];
        } else {
            return @"lc.flek.launch.sandboxToken".loc;
        }
    }
    
    // The helper reaches this device through a VPN. Where that is FlekDeck's own
    // it is turned on as the guest launches: by the app for a window, and here
    // for a single-process launch, where this is the app.
    if (!isLiveProcess) {
        __block BOOL answered = NO;
        [LCSharedUtils startBuiltInVPNWithCompletionHandler:^(BOOL requested) {
            answered = YES;
        }];
        // The answer comes on the main queue, which only a running loop serves.
        for (int i = 0; i < 60 && !answered; i++) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
        }
    }
    // Either way the tunnel takes a moment to come up, so the helper is told
    // when one was just asked for and that an unanswered first try is no failure.
    NSDate *vpnRequested = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCBuiltInVPNStartRequested"];
    BOOL waitForVPN = [vpnRequested isKindOfClass:NSDate.class] && fabs(vpnRequested.timeIntervalSinceNow) < 20;
    // The device's pairing service is not always on StikJIT's 49152: the app
    // finds it before the launch (FlekJITPort) and keeps where.
    NSInteger port = [NSUserDefaults.lcSharedDefaults integerForKey:@"LCBuiltInJITPort"];

    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{
        @"customPayloadDylib": @"@rpath/StikJITHeadless.framework/StikJITHeadless",
        @"customPayloadEntry": @"StikJITHeadlessMain",
        //@"callbackScheme": lcAppUrlScheme,
        @"sandboxExtension": sandboxExtension,
        @"script": guestAppInfo[@"jitLaunchScriptJs"] ?: @"",
        @"waitForVPN": @(waitForVPN),
        @"port": @(port),
        @"pid": @(getpid())
    };
    LCWatchForJITHelperDone();
    ext.requestCancellationBlock = ^(NSUUID *uuid, NSError *jitError) {
        error = jitError;
    };
    ext.requestInterruptionBlock = ^(NSUUID *uuid) {
        error = [NSError errorWithDomain:@"StikJIT" code:1 userInfo:@{NSLocalizedDescriptionKey: @"lc.flek.launch.jitHelperCrashed".loc}];
    };
    [ext beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
        CFRunLoopStop(CFRunLoopGetMain());
    }];
    CFRunLoopRun();
    while (!error && !checkJITEnabled()) {
        usleep(1000*100);
    }
    // Where TXM is absent the helper attaches, detaches and exits within one
    // turn of the loop above, and its exit is reported as an error too.
    if (checkJITEnabled()) {
        return nil;
    }
    return error ? [NSString stringWithFormat:@"lc.flek.launch.flekJITFailed %@".loc, error.localizedDescription] : nil;
}

void overwriteMainCFBundle(void) {
    // Overwrite CFBundleGetMainBundle
    uint32_t *pc = (uint32_t *)CFBundleGetMainBundle;
    void **mainBundleAddr = 0;
    
#if !TARGET_OS_SIMULATOR
    if(@available(iOS 27.0, *)) {
        // at least in iOS 27.0 db1, the logic is inversed and the __mainBundle is right after the first tbz instruction
        while (true) {
            bool isTbz = ((*pc) & 0x7F000000) == 0x36000000;
            if (isTbz) {
                // adrp <- pc-1
                // tbz <- pc
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)(pc+1), (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
    } else {
#endif
        while (true) {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr) {
                // adrp <- pc-1
                // tbnz <- pc
                // ...
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)addr, (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
#if !TARGET_OS_SIMULATOR
    }
#endif
    assert(mainBundleAddr != NULL);
    *mainBundleAddr = (__bridge void *)NSBundle.mainBundle._cfBundle;
}

void overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle
    // iOS 16: x19 is _MergedGlobals
    // iOS 17: x19 is _MergedGlobals+4

    NSString *oldPath = NSBundle.mainBundle.executablePath;
    uint32_t *mainBundleImpl = (uint32_t *)method_getImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)));
    for (int i = 0; i < 20; i++) {
        void **_MergedGlobals = (void **)aarch64_emulate_adrp_add(mainBundleImpl[i], mainBundleImpl[i+1], (uint64_t)&mainBundleImpl[i]);
        if (!_MergedGlobals) continue;

        // In iOS 17, adrp+add gives _MergedGlobals+4, so it uses ldur instruction instead of ldr
        if ((mainBundleImpl[i+4] & 0xFF000000) == 0xF8000000) {
            uint64_t ptr = (uint64_t)_MergedGlobals - 4;
            _MergedGlobals = (void **)ptr;
        }

        for (int mgIdx = 0; mgIdx < 20; mgIdx++) {
            if (_MergedGlobals[mgIdx] == (__bridge void *)NSBundle.mainBundle) {
                _MergedGlobals[mgIdx] = (__bridge void *)newBundle;
                break;
            }
        }
    }

    assert(![NSBundle.mainBundle.executablePath isEqualToString:oldPath]);
}

typedef struct {
    void *gap_0x0[2];                  // 0x00, 0x08
    char *mainExecutablePath_old;      // 0x10
    void *gap_0x18;                    // 0x18
    char *mainExecutablePath_18_4;     // 0x20
    size_t mainExecutablePathLen_27_0; // 0x28
} DyldConfig;
typedef struct {
    void *gap_0x0;
    DyldConfig *dyldConfig;
} DyldAPI;

int hook__NSGetExecutablePath_overwriteExecPath(DyldAPI* dyldApiInstancePtr, char* newPath, uint32_t* bufsize) {
    assert(dyldApiInstancePtr != 0);
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    assert(dyldConfig != 0);
    
    char** mainExecutablePathPtr = 0;
    // mainExecutablePath is at 0x10 for iOS 15~18.3.2, 0x20 for iOS 18.4+
    if(dyldConfig->mainExecutablePath_old != 0 && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != 0 && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    } else {
        assert(mainExecutablePathPtr != 0);
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(dyldConfig), false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    
    // in iOS 27, the length is also cached, it's at +0x28
    if(@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    
    if(ret != KERN_SUCCESS) {
        os_thread_self_restrict_tpro_to_ro();
    }

    return 0;
}

void overwriteExecPath(const char *newExecPath) {
    // dyld4 stores executable path in a different place (iOS 15.0 +)
    // https://github.com/apple-oss-distributions/dyld/blob/ce1cc2088ef390df1c48a1648075bbd51c5bbc6a/dyld/DyldAPIs.cpp#L802
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize);
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath);
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
}

static void *getAppEntryPoint(void *handle) {
    uint32_t entryoff = 0;
    const struct mach_header_64 *header = (struct mach_header_64 *)getGuestAppHeader();
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    for(int i = 0; i < header->ncmds; ++i) {
        if(command->cmd == LC_MAIN) {
            struct entry_point_command ucmd = *(struct entry_point_command *)imageHeaderPtr;
            entryoff = ucmd.entryoff;
            break;
        }
        imageHeaderPtr += command->cmdsize;
        command = (struct load_command *)imageHeaderPtr;
    }
    assert(entryoff > 0);
    return (void *)header + entryoff;
}

// Access gate for guest app launches.
//
// The SwiftUI launcher can only refuse to draw its own UI. A guest app started
// from the "Launch App" Shortcuts intent, or from a leftover "selected" key,
// reaches invokeAppMain() below without LiveContainerSwiftUI ever being loaded,
// so the check there never runs. This is the one point every launch path passes
// through, which makes it the only place a ban can actually be enforced.
//
// Cache only, never network: this sits on the launch path of every guest app
// and must not add latency or fail when offline. LiveContainerSwiftUI owns
// refreshing the cached verdict; see AccessVerdictStore, whose keys these are.
static BOOL isGuestLaunchAllowed(NSUserDefaults *sharedDefaults) {
    NSNumber *checkedAt = [sharedDefaults objectForKey:@"FSAccessVerdictCheckedAt"];
    // Nothing has ever been verified on this install. Allow, so that a launch
    // path which legitimately cannot see the cache is not bricked by this
    // check; the SwiftUI gate still applies the first time the launcher opens.
    if (!checkedAt) {
        return YES;
    }

    // A ban is sticky and has no expiry, matching the Swift side: going offline
    // or leaving the app closed must not be a way to shed it.
    if ([sharedDefaults boolForKey:@"FSAccessVerdictIsBanned"]) {
        return NO;
    }

    NSTimeInterval age = NSDate.date.timeIntervalSince1970 - checkedAt.doubleValue;
    // A clock wound backwards shows up as a negative age. Treat it as expired
    // rather than as an arbitrarily fresh verdict.
    if (age < 0) {
        return NO;
    }

    NSNumber *storedWindow = [sharedDefaults objectForKey:@"FSAccessVerdictGraceWindow"];
    NSTimeInterval window = storedWindow ? storedWindow.doubleValue : kDefaultOfflineGraceWindow;
    if (window < 0) {
        window = 0;
    } else if (window > kMaximumOfflineGraceWindow) {
        window = kMaximumOfflineGraceWindow;
    }

    return age <= window;
}

static NSString* invokeAppMain(NSString *selectedApp, NSString *selectedContainer, int argc, char *argv[]) {
    NSString *appError = nil;
    // Not LiveContainer's own key, LCWaitForDebugger: FlekDeck's page in the
    // iPhone's Settings used to offer that switch to everybody. The page is gone,
    // and a wait left on there could only be ended in Developer Mode.
    if([[lcUserDefaults objectForKey:@"FlekWaitForDebugger"] boolValue]) {
        sleep(100);
    }
    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            return @"lc.flek.launch.jitLessRequired".loc;
        }
#endif
        // First of all, let's check if we have JIT
        for (int i = 0; i < 10 && !checkJITEnabled(); i++) {
            usleep(1000*100);
        }
        if (!checkJITEnabled()) {
            appError = @"lc.flek.launch.jitNotEnabled".loc;
            return appError;
        }
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
    
    NSURL *appGroupFolder = nil;
    
    // Where a bundle found outside our own Documents keeps its data and tweaks:
    // the shared folder for a shared app, or this FlekDeck's staging folder for a
    // private app copied there to run in a window.
    NSURL *bundleFilesFolder = nil;

    // FlekDeck: how the host handed over a private app it opened in a window,
    // staged into its folder in the app group or through bookmarks. Either way the
    // app is not looked for among the shared apps, where a copy an older build
    // left behind, or a shared app with the same folder name, would run in its
    // place. LiveProcess writes both on every launch.
    NSString *stagingPath = nil;
    BOOL viaAccessPasses = NO;
    if(isLiveProcess) {
        stagingPath = [lcUserDefaults stringForKey:@"LCStagingPath"];
        viaAccessPasses = [lcUserDefaults boolForKey:@"LCPrivateAppViaAccessPasses"];
        [lcUserDefaults removeObjectForKey:@"LCStagingPath"];
        [lcUserDefaults removeObjectForKey:@"LCPrivateAppViaAccessPasses"];
    }

    NSString *bundlePath = 0;
    if(!isSideStore) {
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, selectedApp];
    } else if (isLiveProcess) {
        bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    } else {
        bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    }
    

    guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];

    // not found locally, let's look for the app in shared folder
    if(!guestAppInfo) {
        if(viaAccessPasses) {
            return @"This app's files could not be opened through a bookmark, so it cannot run in a window without being copied.\n\nTurn off \"Open Private Apps in Windows Without Copying\" in FlekDeck's developer settings to open private apps in windows again.";
        }
        NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
        appGroupFolder = [appGroupPath URLByAppendingPathComponent:@"LiveContainer"];
        bundleFilesFolder = stagingPath ? [appGroupFolder URLByAppendingPathComponent:stagingPath] : appGroupFolder;
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", bundleFilesFolder.path, selectedApp];
        guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
        isSharedBundle = true;
    }
    
    if(!guestAppInfo) {
        return @"lc.flek.launch.appInfoMissing".loc;
    }
    
    if([guestAppInfo[@"doUseLCBundleId"] boolValue] ) {
        NSMutableDictionary* infoPlist = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath]];
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFTypeRef value = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
        CFRelease(taskSelf);
        if (value) {
            NSString *entStr = (__bridge NSString *)value;
            CFRelease(value);
            NSRange dotRange = [entStr rangeOfString:@"."];
            if (dotRange.location != NSNotFound) {
                NSString *expectedBundleId = [entStr substringFromIndex:dotRange.location + 1];
                if(![infoPlist[@"CFBundleIdentifier"] isEqualToString:expectedBundleId]) {
                    infoPlist[@"CFBundleIdentifier"] = expectedBundleId;
                    [infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
                }
            }
        }
    }
    
    NSBundle *appBundle = [[NSBundle alloc] initWithPathForMainBundle:bundlePath];
    
    if(!appBundle) {
        return @"lc.flek.launch.appNotFound".loc;
    }
    
    // find container in Info.plist
    NSString* dataUUID = selectedContainer;
    if(!dataUUID) {
        dataUUID = guestAppInfo[@"LCDataUUID"];
    }

    if(dataUUID == nil) {
        return @"lc.flek.launch.containerNotFound".loc;
    }
    
    if(isLiveProcess && !isSideStore) {
        lcAppUrlScheme = [lcUserDefaults stringForKey:@"hostUrlScheme"];
        [lcUserDefaults removeObjectForKey:@"hostUrlScheme"];
    }
    
    NSError *error;

    // Setup tweak loader
    NSString *tweakFolder = nil;
    if (isSharedBundle) {
        tweakFolder = [bundleFilesFolder.path  stringByAppendingPathComponent:@"Tweaks"];
    } else {
        tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
    }
    setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);

    // Update TweakLoader symlink
    NSString *tweakLoaderPath = [tweakFolder stringByAppendingPathComponent:@"TweakLoader.dylib"];
    if (![fm fileExistsAtPath:tweakLoaderPath]) {
        remove(tweakLoaderPath.UTF8String);
        NSString *bundlePath = NSBundle.mainBundle.bundlePath;
        if([bundlePath hasSuffix:@"PlugIns/LiveProcess.appex"]) {
            // traverse back to LiveContainer.app
            bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        }
        NSString *target = [bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
        symlink(target.UTF8String, tweakLoaderPath.UTF8String);
    }

    // If JIT is enabled, bypass library validation so we can load arbitrary binaries
    bool isJitEnabled = checkJITEnabled();
    if (!isJitEnabled && [guestAppInfo[@"isJITNeeded"] boolValue] && [NSUserDefaults.lcSharedDefaults integerForKey:@"LCJITEnablerType"] == 7) { // JITEnablerTypeStikJITHeadless
        NSString *errorString = enableJITWithStikJIT(docPath);
        if (errorString) return errorString;
        isJitEnabled = YES;
    }
    if (isJitEnabled) {
        init_bypassDyldLibValidation();
    }

    // Geode, when FlekDeck runs it (FlekGeode.swift): what Geode's own launcher
    // hands the game, set before the app is loaded, as TweakLoader loads the
    // loader among its initializers.
    if ([guestAppInfo[@"flekGeode"] boolValue]) {
        NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
        setenv("GAME", "1", 1);
        // TulipHook then writes hooks through Geode's JIT script, which StikJIT
        // runs only where TXM is, and only once JIT is on.
        if (isJitEnabled && [shared boolForKey:@"FlekGeodeTXM"]) {
            setenv("TXM_JIT", "1", 1);
        }
        // A restart in safe mode, asked for in the game (UIKit+GuestHooks.m).
        if ([shared boolForKey:@"FlekGeodeSafeMode"]) {
            [shared removeObjectForKey:@"FlekGeodeSafeMode"];
            setenv("LAUNCHARGS", "--geode:safe-mode", 1);
        }
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;
    
    // Overwrite @executable_path
    const char *appExecPath = appBundle.executablePath.fileSystemRepresentation;
    *path = appExecPath;
    overwriteExecPath(appExecPath);
    
    // Overwrite NSUserDefaults
    if([guestAppInfo[@"doUseLCBundleId"] boolValue]) {
        lcGuestAppId = guestAppInfo[@"LCOrignalBundleIdentifier"];
    } else {
        lcGuestAppId = appBundle.bundleIdentifier;
        
    }

    // Overwrite home and tmp path
    NSString *newHomePath = nil;
    NSArray<NSDictionary*>* containers = guestAppInfo[@"LCContainers"];
    NSURL* bookmarkURL = nil;

    // see if the container contains a bookmark. if so, resolve it and report error upon failure.
    if(containers && [containers isKindOfClass:NSArray.class]) {
        for(NSDictionary* container in containers){
            if(![container isKindOfClass:NSDictionary.class]) {
                continue;
            }
            if([container[@"folderName"] isEqualToString:dataUUID]) {
                NSData* bookmarkData = container[@"bookmarkData"];
                if(bookmarkData && [bookmarkData isKindOfClass:NSData.class]) {
                    // we will be killed by watchdog before timedout, so we set this error beforehand.
                    [lcUserDefaults setObject:@"Bookmark resolution timed out. Is the data storage offline?" forKey:@"error"];
                    NSError* err = nil;
                    BOOL isStale = false;
                    bookmarkURL = [NSURL URLByResolvingBookmarkData:bookmarkData options:(1<<10) relativeToURL:nil bookmarkDataIsStale:&isStale error:&err];
                    bool access = [bookmarkURL startAccessingSecurityScopedResource];
                    if(!bookmarkURL || !access) {
                        return [NSString stringWithFormat:@"lc.flek.launch.bookmarkFailed %@".loc, err.localizedDescription ?: @""];
                    }
                    [lcUserDefaults removeObjectForKey:@"error"];
                }
                break;
            }
        }
    }
    
    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];;
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
        }
    } else if (bookmarkURL) {
        newHomePath = bookmarkURL.path;
    } else if(isSharedBundle) {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", bundleFilesFolder.path, dataUUID];
        
    } else {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", docPath, dataUUID];
    }
    
    
    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    remove(newTmpPath.UTF8String);
    symlink(getenv("TMPDIR"), newTmpPath.UTF8String);
    
    if([guestAppInfo[@"doSymlinkInbox"] boolValue]) {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSString* inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];
        
        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if([fm fileExistsAtPath:inboxSymlinkPath]) {
            NSString* fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if(fileType == NSFileTypeDirectory) {
                NSArray* contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for(NSString* content in contents) {
                    [fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content] toPath:[inboxPath stringByAppendingPathComponent:content] error:&error];
                }
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }
        

        symlink(inboxPath.UTF8String, inboxSymlinkPath.UTF8String);
    } else {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSDictionary* targetAttribute = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error];
        if(targetAttribute) {
            if(targetAttribute[NSFileType] == NSFileTypeSymbolicLink) {
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }

    }
    
    setenv("CFFIXED_USER_HOME", newHomePath.UTF8String, 1);
    setenv("HOME", newHomePath.UTF8String, 1);
    // we don't change TMP's env in case some apps clear cache by directly deleting the tmp folder,
    // which if symlinked, the new tmp cannot be recreated (#1040, #1125) or the app may camplain about the tmp folder being a symlimk (#884)

    // Setup directories
    NSArray *dirList = @[@"Library/Caches", @"Library/Cookies", @"Documents", @"SystemData"];
    for (NSString *dir in dirList) {
        NSString *dirPath = [newHomePath stringByAppendingPathComponent:dir];
        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
    }
    
    NSString* containerInfoPath = [newHomePath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];
    
    [LCSharedUtils setContainerUsingByLC:lcAppUrlScheme folderName:dataUUID auditToken:0];

    // Overwrite NSBundle
    overwriteMainNSBundle(appBundle);

    // Overwrite CFBundle
    overwriteMainCFBundle();

    // Overwrite executable info
    if(!appBundle.executablePath) {
        return @"lc.flek.launch.noExecutable".loc;
    }

    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy;
    objcArgv[0] = appBundle.executablePath;
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
    NSProcessInfo.processInfo.processName = appBundle.infoDictionary[@"CFBundleExecutable"];
    *_CFGetProgname() = NSProcessInfo.processInfo.processName.UTF8String;
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if(swiftNSProcessInfo) {
        // Swizzle the arguments method to return the ObjC arguments
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector), class_getMethodImplementation(NSProcessInfo.class, selector));
    }
    
    // hook NSUserDefault before running libraries' initializers
    NUDGuestHooksInit();
    // In place before any guest library loads its first image.
    NSBundleGuestHooksInit();
    if(!isSideStore) {
        SecItemGuestHooksInit();
        NSFMGuestHooksInit();
        initDead10ccFix();
        // Every other way a guest dies comes without a signal, in a window or in
        // single mode, so what it keeps in memory is written out as it goes.
        NUDGuestFlushWhileRunningInit();
    }
    // No-op outside LiveProcess, and once the appex carries the key itself.
    LCHostIdentityInit();
    // Per-window mute, and mixable audio sessions so two guests can be heard at
    // once. Only a LiveProcess guest is ever in a multitask window.
    if(isLiveProcess && !isSideStore) {
        LCAudioMuteInit(dataUUID);
        // The guest cannot hold a PiP window of its own — see LCGuestPiP.m — so
        // its requests are handed to the host, which can.
        LCGuestPiPInit(dataUUID);
        // Nor can it record — see LCGuestCapture.m. The window says so rather
        // than letting the app fall silent with no explanation.
        LCGuestCaptureInit(dataUUID);
        // Nor can the window see where an iPhone Duo puts the app's own side bar,
        // which its buttons stand beside — see LCGuestSideBar.m. The app says.
        LCGuestSideBarInit(dataUUID);
        // Nor does iOS show it the second step of the contacts permission, which
        // it raises only for an app's own process — see LCGuestContacts.m. The
        // host asks instead.
        LCGuestContactsInit(dataUUID);
        // Closing a window signals the guest dead, which is sooner than
        // CFPreferences would have got round to writing its changes out.
        NUDGuestFlushOnTerminationInit();
    }
    // iOS silences an app that is left unless it asked to play in the background,
    // and takes every guest for one that did — see LCAudioAway.m. The host says when
    // that is, and in single mode, where there is none, the app's own notifications.
    if(!isSideStore) {
        LCAudioAwayInit(isLiveProcess ? dataUUID : nil);
    }
    // Background downloads inside LiveProcess get our app group forced onto
    // their session configuration, which is what makes them complete.
    if(isLiveProcess) {
        NSURLSCGuestHooksInit();
    }
    // ignore setting handler from guest app
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, NSSetUncaughtExceptionHandler, hook_do_nothing, nil);
    
    BOOL hookDlopen = !isSideStore && !isSharedBundle && LCSharedUtils.certificatePassword && isLiveProcess;
    DyldHooksInit([guestAppInfo[@"hideLiveContainer"] boolValue], hookDlopen, [guestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);
    
    if([guestContainerInfo[@"spoofIdentifierForVendor"] boolValue]) {
        NSString* idForVendorStr = guestContainerInfo[@"spoofedIdentifierForVendor"];
        if([idForVendorStr isKindOfClass:NSString.class]) {
            NSUUID* idForVendorUUID = [[NSUUID UUID] initWithUUIDString:idForVendorStr];
            if(idForVendorUUID) {
                IDFVHookInit(idForVendorUUID);
            }
        }
    }
    
    bool is32bit = [guestAppInfo[@"is32bit"] boolValue];
    if(is32bit) {
        [lcUserDefaults removeObjectForKey:@"LC32BitTranslationLayerLogFile"];
        if (!isJitEnabled) {
            return @"lc.flek.launch.jitFor32Bit".loc;
        }
        
        NSString *selected32BitLayer = guestAppInfo[@"selected32BitEmulator"] ?: [lcSharedDefaults stringForKey:@"LCSelected32BitEmulator"];
        if(selected32BitLayer.length == 0) {
            appError = @"lc.flek.launch.no32BitEmulator".loc;
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        NSBundle *selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", docPath, selected32BitLayer]];
        if(!selected32bitLayerBundle) {
            selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selected32BitLayer]];
        }
        if(!selected32bitLayerBundle) {
            appError = @"lc.flek.launch.32BitEmulatorMissing".loc;
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        // maybe need to save selected32bitLayerBundle to static variable?
        appExecPath = strdup(selected32bitLayerBundle.executablePath.UTF8String);
        overwriteExecPath(appExecPath);
    }
    if(![guestAppInfo[@"dontInjectTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
    }
    
    // Preload executable to bypass RT_NOLOAD
    appMainImageIndex = _dyld_image_count();
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY|RTLD_GLOBAL|RTLD_FIRST);
    };
    
    BOOL is27up = false;
    if(@available(iOS 27, *)) { is27up = true; }
    if(is27up && [guestAppInfo[@"segCountMismatch"] boolValue]) {
        bypass_linkedit_checks(dlopenBlock);
    } else {
        dlopenBlock();
    }

    appExecutableHandle = appHandle;
    const char *dlerr = dlerror();
    
    if (!appHandle || (uint64_t)appHandle > 0xf00000000000) {
        if (dlerr) {
            appError = @(dlerr);
        } else {
            appError = @"dlopen: an unknown error occurred";
        }
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }
    
    if((is32bit || [guestAppInfo[@"dontInjectTweakLoader"] boolValue]) && ![guestAppInfo[@"dontLoadTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
        if([guestAppInfo[@"hideLiveContainer"] boolValue]) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
        } else {
            dlopen("@loader_path/../TweakLoader.dylib", RTLD_LAZY|RTLD_GLOBAL);
        }
    }
    
    if(isSideStore) {
        tweakLoaderLoaded = true;
        dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
    }
    
    if(sideStoreExist) {
        if (!isLiveProcess && (isSideStore || ![guestAppInfo[@"dontInjectTweakLoader"] boolValue])) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        } else if (isLiveProcess && isSideStore) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        }
    }
    
    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    // Attempt to load the bundle. 32-bit bundle will always fail because of 32-bit main executable, so ignore it
    if (!is32bit && ![appBundle loadAndReturnError:&error]) {
        appError = error.localizedDescription;
        NSLog(@"[LCBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        return appError;
    }
    NSLog(@"[LCBootstrap] loaded bundle");

    // Find main()
    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        appError = @"lc.flek.launch.noEntryPoint".loc;
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    // Go!
    NSLog(@"[LCBootstrap] jumping to main %p", appMain);
    int ret;
    if(!is32bit) {
        argv[0] = (char *)appExecPath;
        ret = appMain(argc, argv, environ);
    } else {
        char *argv32[] = {(char*)appExecPath, (char*)*path, NULL};
        ret = appMain(sizeof(argv32)/sizeof(*argv32) - 1, argv32, environ);
    }
    return [NSString stringWithFormat:@"lc.flek.launch.mainReturned %d".loc, ret];
}

static void exceptionHandler(NSException *exception) {
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    if(isLiveProcess) {
        NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
        [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: error}]];
    } else {
        [lcUserDefaults setObject:error forKey:@"error"];
    }
}

int LiveContainerMain(int argc, char *argv[]) {
    lcMainBundle = [NSBundle mainBundle];
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    lcAppUrlScheme = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
    lcAppGroupPath = [[NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[NSClassFromString(@"LCSharedUtils") appGroupID]] path];
    isLiveProcess = [lcAppUrlScheme isEqualToString:@"liveprocess"];
    setenv("LC_HOME_PATH", getenv("HOME"), 0);

    NSString *selectedApp = [lcUserDefaults stringForKey:@"selected"];
    NSString *selectedContainer = [lcUserDefaults stringForKey:@"selectedContainer"];
    NSString *launchUrl = nil;
    do {
        if(selectedApp) {
            launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
            break;
        }
        // check launch task in shared defaults
        NSString* scheemFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionScheme"];
        if(![scheemFromLaunchExtension isEqualToString:lcAppUrlScheme]) break;
        NSString* selectedAppFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionBundleID"];
        if(!selectedAppFromLaunchExtension) break;
        NSDate* launchDate = [lcSharedDefaults objectForKey:@"LCLaunchExtensionLaunchDate"];
        NSTimeInterval secondsSinceDate = [launchDate timeIntervalSinceNow];
        if (secondsSinceDate >= 0 || secondsSinceDate < -3.0) break;
        
        selectedApp = selectedAppFromLaunchExtension;
        selectedContainer = [lcSharedDefaults stringForKey:@"LCLaunchExtensionContainerName"];
        launchUrl = [lcSharedDefaults stringForKey:@"LCLaunchExtensionLaunchURL"];
        
        [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionBundleID"];
        if (selectedContainer) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionContainerName"];
        if (launchUrl) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionLaunchURL"];
    } while (0);
    
    NSString* lastLaunchDataUUID;
    if(!isLiveProcess) {
        lastLaunchDataUUID = [lcUserDefaults objectForKey:@"lastLaunchDataUUID"];
    } else {
        lastLaunchDataUUID = selectedContainer;
    }
    
    // we put all files in app group after fixing 0xdead10cc. This call is here in case user upgraded lc with app's data in private Library/SharedDocuments
    [LCSharedUtils moveSharedAppFolderBack];
    
    if(lastLaunchDataUUID) {
        NSString* lastLaunchType = [lcUserDefaults objectForKey:@"lastLaunchType"];
        NSString* preferencesTo;
        if([lastLaunchType isEqualToString:@"Shared"]) {
            preferencesTo = [LCSharedUtils.appGroupPath.path stringByAppendingPathComponent:[NSString stringWithFormat:@"LiveContainer/Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        } else {
            NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
            preferencesTo = [docPath stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        }
        // recover preferences
        // this is not needed anymore, it's here for backward competability
        [LCSharedUtils dumpPreferenceToPath:preferencesTo dataUUID:lastLaunchDataUUID];
        if(!isLiveProcess) {
            [lcUserDefaults removeObjectForKey:@"lastLaunchDataUUID"];
            [lcUserDefaults removeObjectForKey:@"lastLaunchType"];
        }
    }
    // in case some weird apps remove the tmp folder
    [NSFileManager.defaultManager createDirectoryAtPath:@(getenv("TMPDIR")) withIntermediateDirectories:YES attributes:nil error:nil];
    
    if([selectedApp isEqualToString:@"ui"]) {
        selectedApp = nil;
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    }

    if((selectedApp || [lcUserDefaults boolForKey:@"LCOpenSideStore"]) && !isGuestLaunchAllowed(lcSharedDefaults)) {
        // Drop the pending launch and fall through to LiveContainerSwiftUI,
        // which re-checks online and explains itself with the blocked or the
        // verification screen. Under LiveProcess there is no UI to fall through
        // to, so the multitask window closes instead.
        selectedApp = nil;
        selectedContainer = nil;
        launchUrl = nil;
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
    }

    if(isLiveProcess) {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreApp.framework"]];
    } else {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"]];
    }

    if([lcUserDefaults boolForKey:@"LCOpenSideStore"] || [selectedApp isEqualToString:@"builtinSideStore"]) {
        if(sideStoreExist) {
            isSideStore = true;
        } else {
            [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        }
    }
    
    if(selectedApp && !isSideStore && !selectedContainer) {
        selectedContainer = [LCSharedUtils findDefaultContainerWithBundleId:selectedApp];
    }
    NSString* runningLC = [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];
    // if another instance is running, we just switch to that one, these should be called after uiapplication initialized
    // however if the running lc is liveprocess and current lc is flekdeck1 we just continue
    if(selectedApp && runningLC) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        
        if([runningLC hasSuffix:@"liveprocess"]) {
            runningLC = runningLC.stringByDeletingPathExtension;
        }
        
        NSString* selectedAppBackUp = selectedApp;
        selectedApp = nil;
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), ^{
            // Base64 encode the data
            NSString* urlStr;
            if(selectedContainer) {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, selectedAppBackUp, selectedContainer];
            } else {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@", runningLC, selectedAppBackUp];
            }
            
            NSURL* url = [NSURL URLWithString:urlStr];
            if([[NSClassFromString(@"UIApplication") sharedApplication] canOpenURL:url]){
                [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];
                
                NSString *launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
                // also pass url scheme to another lc
                if(launchUrl) {
                    [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];

                    // Base64 encode the data
                    NSData *data = [launchUrl dataUsingEncoding:NSUTF8StringEncoding];
                    NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
                    
                    NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", runningLC, encodedUrl];
                    NSURL* url = [NSURL URLWithString: finalUrl];
                    
                    [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];

                }
            }
        });

    }
    NSSetUncaughtExceptionHandler(&exceptionHandler);
    if (selectedApp || isSideStore) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        if(launchUrl) {
            lcLaunchURL = launchUrl;
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        }
        // A window FlekDeck went away with may have left this app's container
        // staged, with a later session than the one in Documents. The home
        // screen is not opened on the way here, so it is put back now, before
        // the app starts on the older one.
        if(!isLiveProcess && !isSideStore && selectedContainer) {
            [LCSharedUtils settleStagedContainer:selectedContainer];
        }
        NSString *appError = invokeAppMain(selectedApp, selectedContainer, argc, argv);
        if (appError) {
            if(isLiveProcess) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
                    [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: appError}]];
                    exit(1);
                });
                // spin and wait for iOS to terminate
                CFRunLoopRun();
            } else {
                [lcUserDefaults setObject:appError forKey:@"error"];
                // potentially unrecovable state, exit now
                return 1;
            }
        }
    }
    
    if(isLiveProcess) {
        NSLog(@"LiveProcess should not launch lcui!");
        return 0;
    }
    
    // put back cookies
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *libraryURL = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;;
    NSURL *cookies2URL = [libraryURL URLByAppendingPathComponent:@"Cookies2"];
    
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:cookies2URL.path isDirectory:&isDir] && isDir) {
        NSError *error = nil;
        NSURL *cookiesURL  = [libraryURL URLByAppendingPathComponent:@"Cookies"];
        // Remove old Caches folder if exists
        if ([fm fileExistsAtPath:cookiesURL.path]) {
            if ([fm removeItemAtURL:cookiesURL error:&error]) {
                [fm moveItemAtURL:cookies2URL toURL:cookiesURL error:&error];
            } else{
                NSLog(@"Failed to remove old Cookies folder: %@", error);
            }
        }
    }
    
    void *LiveContainerSwiftUIHandle = dlopen("@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI", RTLD_LAZY);
    NSCAssert(LiveContainerSwiftUIHandle, @"%s", dlerror());
    
    if(sideStoreExist) {
        void* sideStoreHandle = dlopen("@executable_path/Frameworks/SideStoreSupport.framework/SideStoreSupport", RTLD_LAZY);
    }

    if ([lcUserDefaults boolForKey:@"LCLoadTweaksToSelf"]) {
        NSString *tweakFolder = nil;
        if (isSharedBundle) {
            NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
            tweakFolder = [appGroupPath.path stringByAppendingPathComponent:@"LiveContainer/Tweaks"];
        } else {
            NSString *docPath = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
            tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
        }
        setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
        extern void DyldHookLoadableIntoProcess(void);
        DyldHookLoadableIntoProcess();
#endif
        dlopen("@executable_path/Frameworks/TweakLoader.dylib", RTLD_LAZY);
    }

    int (*LiveContainerSwiftUIMain)(void) = dlsym(LiveContainerSwiftUIHandle, "main");
    return LiveContainerSwiftUIMain();

}

#ifdef DEBUG
int callAppMain(int argc, char *argv[], char *envp[]) {
    assert(appMain != NULL);
    __attribute__((musttail)) return appMain(argc, argv, envp);
}
#endif
