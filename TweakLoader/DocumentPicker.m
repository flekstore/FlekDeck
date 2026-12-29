@import UniformTypeIdentifiers;
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "../LiveContainer/utils.h"
#import "../LiveContainer/FoundationPrivate.h"

BOOL fixFilePicker;
static void (*originalSetHostIdentifier)(id self, SEL _cmd, NSString *hostIdentifier);

// Whether Fix File Picker is on for this app, by the same rule as
// -[LCAppInfo fixFilePickerNew]: the choice made in the app's settings, else on,
// except for an app that uses the legacy fix, which keeps that one alone. The older
// fixFilePickerNew key only counts when YES: every app updated while this fix was
// off by default had NO written into it.
static BOOL LCFixFilePickerEnabled(NSDictionary *appInfo) {
    id choice = appInfo[@"fixFilePickerChoice"];
    if (choice) {
        return [choice boolValue];
    }
    if ([appInfo[@"fixFilePickerNew"] boolValue]) {
        return YES;
    }
    return ![appInfo[@"doSymlinkInbox"] boolValue];
}

__attribute__((constructor))
static void NSFMGuestHooksInit() {
    if(!NSUserDefaults.lcGuestAppId) return;
    NSDictionary *appInfo = NSUserDefaults.guestAppInfo;
    fixFilePicker = [appInfo[@"doSymlinkInbox"] boolValue];

    swizzle(UIDocumentPickerViewController.class, @selector(initForOpeningContentTypes:asCopy:), @selector(hook_initForOpeningContentTypes:asCopy:));
    swizzle(UIDocumentPickerViewController.class, @selector(initWithDocumentTypes:inMode:), @selector(hook_initWithDocumentTypes:inMode:));
    swizzle(UIDocumentBrowserViewController.class, @selector(initForOpeningContentTypes:), @selector(hook_initForOpeningContentTypes));
    swizzleClassMethod(UTType.class, @selector(typeWithIdentifier:), @selector(hook_typeWithIdentifier:));
    if (fixFilePicker) {
        swizzle(NSURL.class, @selector(startAccessingSecurityScopedResource), @selector(hook_startAccessingSecurityScopedResource));
        swizzle(UIDocumentPickerViewController.class, @selector(setAllowsMultipleSelection:), @selector(hook_setAllowsMultipleSelection:));
    }
    // Not swapped like the others, see hook_setHostIdentifier:. The original is kept
    // with the fix off as well, because an app can still put the hook in place itself.
    Method hostIdentifierSetter = class_getInstanceMethod(DOCConfiguration.class, @selector(setHostIdentifier:));
    originalSetHostIdentifier = (void (*)(id, SEL, NSString *))method_getImplementation(hostIdentifierSetter);
    if (LCFixFilePickerEnabled(appInfo) || NSUserDefaults.isSideStore) {
        method_setImplementation(hostIdentifierSetter, class_getMethodImplementation(DOCConfiguration.class, @selector(hook_setHostIdentifier:)));
    }

}

@implementation UIDocumentPickerViewController(LiveContainerHook)

- (instancetype)hook_initForOpeningContentTypes:(NSArray<UTType *> *)contentTypes asCopy:(BOOL)asCopy {
    
    // prevent crash when selecting only folder
    BOOL shouldMultiselect = NO;
    if (fixFilePicker && [contentTypes count] == 1 && contentTypes[0] == UTTypeFolder) {
        shouldMultiselect = YES;
    }
    
    // if app is going to choose any unrecognized file type, then we replace it with @[UTTypeItem, UTTypeFolder];
    NSArray<UTType *> * contentTypesNew = @[UTTypeItem, UTTypeFolder];
    

    
    if(fixFilePicker) {
        UIDocumentPickerViewController* ans = [self hook_initForOpeningContentTypes:contentTypesNew asCopy:YES];
        if(shouldMultiselect) {
            [ans hook_setAllowsMultipleSelection:YES];
        }
        return ans;
    } else {
        return [self hook_initForOpeningContentTypes:contentTypesNew asCopy:asCopy];
    }
}

- (instancetype)hook_initWithDocumentTypes:(NSArray<UTType *> *)contentTypes inMode:(NSUInteger)mode {
    return [self initForOpeningContentTypes:contentTypes asCopy:(mode == 1 ? NO : YES)];
}

- (void)hook_setAllowsMultipleSelection:(BOOL)allowsMultipleSelection {
    if([self allowsMultipleSelection]) {
        return;
    }
    [self hook_setAllowsMultipleSelection:YES];
}

@end


@implementation UIDocumentBrowserViewController(LiveContainerHook)

- (instancetype)hook_initForOpeningContentTypes:(NSArray<UTType *> *)contentTypes {
    NSArray<UTType *> * contentTypesNew = @[UTTypeItem, UTTypeFolder];
    return [self hook_initForOpeningContentTypes:contentTypesNew];
}

@end


@implementation NSURL(LiveContainerHook)

- (BOOL)hook_startAccessingSecurityScopedResource {
    [self hook_startAccessingSecurityScopedResource];
    return YES;
}

@end

@implementation UTType(LiveContainerHook)

+(instancetype)hook_typeWithIdentifier:(NSString*)identifier {
    UTType* ans = [UTType hook_typeWithIdentifier:identifier];
    // imported / exported TypeWithIdentifier calls ___UTGetDeclarationStatusFromInfoPlist which directly creates types without tags from Info.plist
    if(ans) {
        return ans;
    } else if((ans = [UTType exportedTypeWithIdentifier:identifier])) {
        return ans;
    } else {
        return [UTType importedTypeWithIdentifier:identifier];
    }
}

@end


// The app ID this process is signed with: its application-identifier entitlement
// without the team prefix. nil when the signature has none (simulator and some ad hoc
// signings) or only a wildcard.
static NSString *LCSignedApplicationIdentifier(void) {
    static NSString *identifier;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *task = SecTaskCreateFromSelf(NULL);
        if (!task) {
            return;
        }
        CFErrorRef error = NULL;
        id value = CFBridgingRelease(SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), &error));
        CFRelease(task);
        if (error) {
            NSLog(@"Error fetching entitlement: %@", error);
            CFRelease(error);
        }
        if (![value isKindOfClass:NSString.class]) {
            return;
        }
        NSString *entitlement = value;
        NSRange dotRange = [entitlement rangeOfString:@"."];
        NSString *appID = dotRange.location == NSNotFound ? entitlement : [entitlement substringFromIndex:dotRange.location + 1];
        if (appID.length > 0 && ![appID containsString:@"*"]) {
            identifier = appID;
        }
    });
    return identifier;
}

@implementation DOCConfiguration(LiveContainerHook)

// The picker hands what the user chose to the app named here. UIKit names the bundle
// ID the guest sees, which is not the app this process runs as, so picks that open a
// file in place (folders, large files) fail and Done does nothing. Name the signed app
// instead, or keep UIKit's name when the signature gives none.
//
// MeloNX finds this method by its name and swaps it with setHostIdentifier: by itself.
// If the two were swapped here already, that would undo the fix. So the name has to
// stay, and with the fix on both methods do the same, which leaves nothing to undo.
- (void)hook_setHostIdentifier:(NSString *)hostIdentifier {
    originalSetHostIdentifier(self, @selector(setHostIdentifier:), LCSignedApplicationIdentifier() ?: hostIdentifier);
}

@end
