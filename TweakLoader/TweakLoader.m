#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <ptrauth.h>
#import "../LiveContainer/utils.h"
#import "../LiveContainer/Localization.h"

// Set once FlekDeck's own Location Spoofer is loaded, so a copy of it among the
// user's tweaks does not hook everything a second time.
static BOOL locationSpooferLoaded = NO;

static NSString *loadTweakAtURL(NSURL *url) {
    NSString *tweakPath = url.path;
    NSString *tweak = tweakPath.lastPathComponent;
    if (![tweakPath hasSuffix:@".dylib"] && ![tweakPath hasSuffix:@".framework"]) {
        return nil;
    }
    if (locationSpooferLoaded && [tweak isEqualToString:@"LocationSpoofer.dylib"]) {
        NSLog(@"Skipping %@, FlekDeck's own copy is already loaded", tweak);
        return nil;
    }
    if ([tweakPath hasSuffix:@".framework"]) {
        NSURL* infoPlistURL = [url URLByAppendingPathComponent:@"Info.plist"];
        NSDictionary* infoDict = [NSDictionary dictionaryWithContentsOfURL:infoPlistURL];
        NSString* binary = infoDict[@"CFBundleExecutable"];
        if(!binary || ![binary isKindOfClass:NSString.class]) {
            return [NSString stringWithFormat:@"lc.guestTweak.tweakNoInfoPlist %@".loc, tweak];
        }
        tweakPath = [[url URLByAppendingPathComponent:binary] path];
    }
    
    void *handle = dlopen(tweakPath.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
    const char *error = dlerror();
    if (handle) {
        NSLog(@"Loaded tweak %@", tweak);
        return nil;
    } else if (error) {
        NSLog(@"Error: %s", error);
        return @(error);
    } else {
        NSLog(@"Error: dlopen(%@): Unknown error because dlerror() returns NULL", tweak);
        return [NSString stringWithFormat:@"dlopen(%@): unknown error, handle is NULL", tweakPath];
    }
}

static void loadTweaksRecursively(NSURL *folderURL, NSMutableArray *errors) {
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folderURL includingPropertiesForKeys:@[NSURLIsDirectoryKey] options:0 error:nil];
    for (NSURL *fileURL in items) {
        NSString *name = fileURL.lastPathComponent;
        if ([name hasSuffix:@".disabled"]) {
            NSLog(@"Skipping disabled tweak %@", name);
            continue;
        }
        NSNumber *isDirectory = nil;
        [fileURL getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
        // a .framework is a directory but loads as a single tweak
        if (isDirectory.boolValue && ![name hasSuffix:@".framework"]) {
            loadTweaksRecursively(fileURL, errors);
        } else {
            NSString *error = loadTweakAtURL(fileURL);
            if (error) {
                [errors addObject:error];
            }
        }
    }
}

static void showDlerrAlert(NSString *error) {
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"lc.guestTweak.tweaksFailed".loc message:error preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:okAction];
    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"lc.common.copy".loc style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        UIPasteboard.generalPasteboard.string = error;
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = 1000;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void showDlerrAlertIfNeeded(NSArray<NSString *> *errors) {
    if (errors.count > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *error = [errors componentsJoinedByString:@"\n"];
            showDlerrAlert(error);
        });
    }
}

// FlekDeck's own Location Spoofer, turned on per app in its settings. It only
// swizzles Objective-C methods, so unlike tweaks in general it still works when
// TweakLoader comes in after the app's initializers.
static NSString *loadLocationSpooferIfOn(void) {
    if (![NSUserDefaults.guestAppInfo[@"spoofLocation"] boolValue]) {
        return nil;
    }
    NSString *lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath;
    if (NSUserDefaults.isLiveProcess) {
        lcMainBundlePath = lcMainBundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    }
    NSURL *url = [NSURL fileURLWithPath:[lcMainBundlePath stringByAppendingPathComponent:@"Frameworks/LocationSpoofer.dylib"]];
    if (![NSFileManager.defaultManager fileExistsAtPath:url.path]) {
        // A build without it has no toggle to turn it off with, so an alert on
        // every launch would have no way out.
        NSLog(@"Location Spoofer is on but missing from this build");
        return nil;
    }
    // A Premium feature, as FlekJIT is (enableJITWithStikJIT in LCBootstrap.m):
    // FlekDeck says how long Premium lasts, or that it has just confirmed it
    // for this launch. Not every launch starts in FlekDeck, where it is asked
    // first: a link opened in another app leads straight here.
    NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
    NSTimeInterval clock = NSDate.date.timeIntervalSince1970;
    // The latest the clock has been seen at stands in for one wound back.
    NSTimeInterval now = MAX(clock, [shared doubleForKey:@"FSAccessClockHighWaterMark"]);
    BOOL justConfirmed = fabs(clock - [shared doubleForKey:@"FlekPremiumConfirmedAt"]) < 60;
    if (!justConfirmed && [shared doubleForKey:@"FlekPremiumUntil"] <= now) {
        return @"lc.guestTweak.locationSpooferPremium".loc;
    }
    NSString *error = loadTweakAtURL(url);
    locationSpooferLoaded = error == nil;
    return error;
}

// What a hooked function of a game prepared for Geode calls until Geode puts
// its own handler in place (FlekGeodePatcher.c): asked which function to run,
// it names the function itself, its first instructions moved beside the
// handler, and has nothing to do once that returns. The game then runs as if
// it held no hooks, should Geode fail to load or be turned off.
static void *geodeHandlerStandIn(void *function, size_t number, ptrdiff_t movedOffset, void *handler, int call) {
    return call == 0 ? (uint8_t *)handler + movedOffset : NULL;
}

// A game prepared for Geode without JIT (FlekGeodeJITLess.swift) holds its
// hooks already. They lead through the address at the start of its
// __GEODE_DATA segment, which is given the stand-in above before any of the
// game's code runs. With Geode on, Geode is told where that address is, from
// the start of the game's image, and puts its own there, writing no hooks of
// its own; ahead of whatever else LCBootstrap.m has for it, such as safe mode.
static void setUpPreparedGame(BOOL geodeOn) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!header || header->magic != MH_MAGIC_64) {
            continue;
        }
        uint64_t text = 0;
        uint64_t data = 0;
        const uint8_t *cursor = (const uint8_t *)(header + 1);
        for (uint32_t c = 0; c < header->ncmds; c++) {
            const struct load_command *command = (const struct load_command *)cursor;
            if (command->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
                if (strncmp(segment->segname, SEG_TEXT, sizeof(segment->segname)) == 0) {
                    text = segment->vmaddr;
                } else if (strncmp(segment->segname, "__GEODE_DATA", sizeof(segment->segname)) == 0) {
                    data = segment->vmaddr;
                }
            }
            cursor += command->cmdsize;
        }
        if (!data || data < text) {
            continue;
        }
        void *standIn = (void *)geodeHandlerStandIn;
#if __has_feature(ptrauth_calls)
        // The handler calls it as a plain address.
        standIn = ptrauth_strip(standIn, ptrauth_key_function_pointer);
#endif
        *(void **)((uint8_t *)header + (data - text)) = standIn;
        if (!geodeOn) {
            return;
        }
        NSString *arguments = [NSString stringWithFormat:@"--geode:use-common-handler-offset=%llx", data - text];
        const char *more = getenv("LAUNCHARGS");
        if (more && *more) {
            arguments = [arguments stringByAppendingFormat:@" %s", more];
        }
        setenv("LAUNCHARGS", arguments.UTF8String, 1);
        return;
    }
}

// Geode's mods keep full paths in their JSON files, a setting's folder even
// where it is the mod's own: Death Tracker's statistics, Texture Loader's
// applied packs. The game's data folder keeps its name but not its place, which
// is in FlekDeck's own Documents in Single Mode and under the app group's
// Staging while the game runs in a window, so a mod first used in one of them
// found nothing in the other. Before Geode reads the files, each path into this
// data folder, wherever it was, is set to where it is now.
static void updatePathsSavedByMods(void) {
    NSString *home = NSHomeDirectory();
    if (![home.stringByDeletingLastPathComponent hasSuffix:@"/Data/Application"]) {
        // A folder the user picked, which doesn't move.
        return;
    }
    NSString *place = [@"/Data/Application/" stringByAppendingString:home.lastPathComponent];
    NSData *placeData = [place dataUsingEncoding:NSUTF8StringEncoding];
    // From the start of a path to this folder's name, within one JSON string.
    NSString *pattern = [NSString stringWithFormat:@"(?:/private)?/var/mobile/Containers/(?:(?!/var/mobile/)[^\"\\\\])*?%@(?=[/\"])",
                         [NSRegularExpression escapedPatternForString:place]];
    NSRegularExpression *savedPath = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSString *newPath = [NSRegularExpression escapedTemplateForString:home];

    NSURL *mods = [NSURL fileURLWithPath:[home stringByAppendingPathComponent:@"Documents/save/geode/mods"]];
    for (NSURL *file in [NSFileManager.defaultManager enumeratorAtURL:mods includingPropertiesForKeys:nil options:0 errorHandler:nil]) {
        if (![file.pathExtension isEqualToString:@"json"]) {
            continue;
        }
        @autoreleasepool {
            NSData *data = [NSData dataWithContentsOfURL:file options:NSDataReadingMappedIfSafe error:nil];
            // Most files have no such path, and some are megabytes long.
            if (!data || [data rangeOfData:placeData options:0 range:NSMakeRange(0, data.length)].location == NSNotFound) {
                continue;
            }
            NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (!text) {
                continue;
            }
            NSString *updated = [savedPath stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:newPath];
            if ([updated isEqualToString:text]) {
                continue;
            }
            NSError *error = nil;
            if ([updated writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
                NSLog(@"[LC] Geode: updated the paths in %@/%@", file.URLByDeletingLastPathComponent.lastPathComponent, file.lastPathComponent);
            } else {
                NSLog(@"[LC] Geode: couldn't update the paths in %@: %@", file.lastPathComponent, error);
            }
        }
    }
}

// Geode, Geometry Dash's mod loader, when FlekDeck runs it (FlekGeode.swift),
// which keeps it in the game's data folder and signs it before each launch.
// Loaded among the game's initializers, as Geode's own launcher loads it.
static NSString *loadGeodeIfOn(void) {
    if (![NSUserDefaults.guestAppInfo[@"flekGeode"] boolValue]) {
        return nil;
    }
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Geode/Geode.ios.dylib"];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        return @"lc.guestTweak.geodeMissing".loc;
    }
    updatePathsSavedByMods();
    return loadTweakAtURL([NSURL fileURLWithPath:path]);
}

 __attribute__((constructor))
static void TweakLoaderConstructor() {
    const char *tweakFolderC = getenv("LC_GLOBAL_TWEAKS_FOLDER");
    NSString *globalTweakFolder = @(tweakFolderC);
    unsetenv("LC_GLOBAL_TWEAKS_FOLDER");
    
    NSMutableArray *errors = [NSMutableArray new];
    setUpPreparedGame([NSUserDefaults.guestAppInfo[@"flekGeode"] boolValue]);
    NSString *locationSpooferError = loadLocationSpooferIfOn();
    if (locationSpooferError) {
        [errors addObject:locationSpooferError];
    }
    NSString *geodeError = loadGeodeIfOn();
    if (geodeError) {
        [errors addObject:geodeError];
    }
    
    if([NSUserDefaults.guestAppInfo[@"dontInjectTweakLoader"] boolValue]) {
        // don't load any tweak since tweakloader is loaded after all initializers
        NSLog(@"Skip loading tweaks");
        showDlerrAlertIfNeeded(errors);
        return;
    }
    
    NSArray<NSURL *> *globalTweaks = [NSFileManager.defaultManager contentsOfDirectoryAtURL:[NSURL fileURLWithPath:globalTweakFolder]
    includingPropertiesForKeys:@[] options:0 error:nil];
    NSString *tweakFolderName = NSUserDefaults.guestAppInfo[@"LCTweakFolder"];
    
    if([globalTweaks count] <= 1 && tweakFolderName.length == 0) {
        // nothing to load
        showDlerrAlertIfNeeded(errors);
        return;
    }

    // Load CydiaSubstrate
    const char *lcMainBundlePath;
    if(NSUserDefaults.isLiveProcess) {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.fileSystemRepresentation;
    } else {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.fileSystemRepresentation;
    }
    char substratePath[PATH_MAX];
    snprintf(substratePath, sizeof(substratePath), "%s/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", lcMainBundlePath);
    dlopen(substratePath, RTLD_LAZY | RTLD_GLOBAL);
    const char *substrateError = dlerror();
    if (substrateError) {
        [errors addObject:@(substrateError)];
    }

    // Load global tweaks
    NSLog(@"Loading tweaks from the global folder");

    for (NSURL *fileURL in globalTweaks) {
        NSString *name = fileURL.lastPathComponent;
        if ([name isEqualToString:@"TweakLoader.dylib"]) {
            // skip loading myself
            continue;
        }
        if ([name hasSuffix:@".disabled"]) {
            NSLog(@"Skipping disabled global tweak %@", name);
            continue;
        }
        NSString *error = loadTweakAtURL(fileURL);
        if (error) {
            [errors addObject:error];
        }
    }

    // Load selected tweak folder, recursively
    if (tweakFolderName.length > 0) {
        NSLog(@"Loading tweaks from the selected folder");
        NSString *tweakFolder = [globalTweakFolder stringByAppendingPathComponent:tweakFolderName];
        loadTweaksRecursively([NSURL fileURLWithPath:tweakFolder], errors);
    }

    showDlerrAlertIfNeeded(errors);
}
