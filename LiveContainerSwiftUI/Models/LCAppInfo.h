#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "LCUtils.h"

typedef NS_ENUM(NSInteger, LCOrientationLock){
    Disabled = 0,
    Landscape = 1,
    Portrait = 2
};

typedef NS_ENUM(NSInteger, MultitaskSpecified){
    MultitaskSpecifiedDefault = 0,
    MultitaskSpecifiedNo = 1,
    MultitaskSpecifiedYes = 2
};


@interface LCAppInfo : NSObject {
    NSMutableDictionary* _info;
    NSMutableDictionary* _infoPlist;
    NSString* _bundlePath;
}
@property NSString* relativeBundlePath;
@property bool isShared;
@property bool isJITNeeded;
@property bool classicMode;
@property (nonatomic, readonly) NSUInteger defaultClassicMode;
@property bool isLocked;
@property bool isHidden;
@property bool doSymlinkInbox;
@property bool hideLiveContainer;
@property bool dontLoadTweakLoader;
@property bool dontInjectTweakLoader;
@property LCOrientationLock orientationLock;
@property MultitaskSpecified multitaskSpecified;
@property bool fixFilePickerNew;
@property bool fixLocalNotification;
@property bool doUseLCBundleId;
@property NSString* selectedLanguage;
@property NSString* dataUUID;
@property NSString* tweakFolder;
@property NSArray<NSDictionary*>* containerInfo;
@property bool autoSaveDisabled;
@property bool dontSign;
@property bool spoofSDKVersion;
// FlekDeck's bundled Location Spoofer, loaded by TweakLoader
@property bool spoofLocation;
// Geode, Geometry Dash's mod loader, run by FlekDeck itself (FlekGeode.swift)
@property bool flekGeode;
@property (nonatomic, strong) NSString* jitLaunchScriptJs;
// The file a custom script was picked from, shown with it in the app's settings
@property (nonatomic, strong) NSString* jitLaunchScriptName;
@property (nonatomic, strong) NSString* selected32BitEmulator;
@property NSDate* lastLaunched;
@property NSDate* installationDate;
@property NSString* remark;
@property bool is32bit;
@property(readonly) bool is32bitEmulator;
@property UIColor* cachedColor;
@property UIColor* cachedColorDark;
@property UIImage* cachedIcon;
@property UIImage* cachedIconDark;
// An icon was picked for the app in the installer: one picture for every style.
@property(readonly) bool hasCustomIcon;
// The name typed for the app on its page in the installer, kept through updates
@property NSString* customDisplayName;

- (void)setBundlePath:(NSString*)newBundlePath;
- (NSMutableDictionary*)info;
- (UIImage*)iconIsDarkIcon:(BOOL)isDarkIcon;
- (void)clearIconCache;
- (NSString*)displayName;
- (NSString*)bundlePath;
- (NSString*)bundleIdentifier;
- (void)overrideBundleIdentifier:(NSString*)newBundleId;
- (NSString*)version;
- (NSMutableArray<NSString *>*)urlSchemes;
- (instancetype)initWithBundlePath:(NSString*)bundlePath;
- (UIImage *)generateLiveContainerWrappedIconWithStyle:(GeneratedIconStyle)style;
- (NSDictionary *)generateWebClipConfigWithContainerId:(NSString*)containerId iconStyle:(GeneratedIconStyle)style;
- (void)save;
- (void)patchExecAndSignIfNeedWithCompletionHandler:(void(^)(bool success, NSString* errorInfo))completetionHandler progressHandler:(void(^)(NSProgress* progress))progressHandler  forceSign:(BOOL)forceSign;
@end
