//
//  Localization.m
//  LiveContainer
//
//  Created by s s on 2024/9/21.
//
#import "Localization.h"
#import "utils.h"

@implementation NSString (Localization)

// The bundle holding FlekDeck's strings. In LiveProcess, which runs the apps
// opened in windows, the main bundle is the extension, which has none: use the
// app it sits in (FlekDeck.app/PlugIns/LiveProcess.appex), as the share
// extension does.
static NSBundle *lcAppBundle(void) {
    NSBundle *mainBundle = [NSUserDefaults lcMainBundle];
    if (![mainBundle.bundlePath.pathExtension isEqualToString:@"appex"]) {
        return mainBundle;
    }
    static NSBundle *appBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        appBundle = [NSBundle bundleWithPath:mainBundle.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent];
    });
    return appBundle ?: mainBundle;
}

// Where strings are looked up first. An extension never sees a language picked
// for FlekDeck alone, which lives in FlekDeck's own preferences, so FlekDeck
// hands it over in the app group (FlekLanguageView.swift), and the strings are
// read from that language's folder.
static NSBundle *lcStringsBundle(void) {
    NSBundle *appBundle = lcAppBundle();
    if (appBundle == [NSUserDefaults lcMainBundle]) {
        return appBundle;
    }
    static NSBundle *languageBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *language = nil;
        if ([NSUserDefaults respondsToSelector:@selector(lcSharedDefaults)]) {
            language = [NSUserDefaults.lcSharedDefaults stringForKey:@"FlekAppLanguage"];
        }
        NSString *folder = language ? [appBundle pathForResource:language ofType:@"lproj"] : nil;
        languageBundle = folder ? [NSBundle bundleWithPath:folder] : nil;
    });
    return languageBundle ?: appBundle;
}

// Class method for the English language bundle
+ (NSBundle *)enBundle {
    static NSBundle *enBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *language = @"en";
        NSString *path = [lcAppBundle() pathForResource:language ofType:@"lproj"];
        enBundle = [NSBundle bundleWithPath:path];
    });
    return enBundle;
}

// Instance method to return a localized string
- (NSString *)localized {
    NSString *message = [lcStringsBundle() localizedStringForKey:self value:@"" table:nil];
    
    if (![message isEqualToString:self]) {
        return message;
    }

    NSString *forcedString = [[NSString enBundle] localizedStringForKey:self value:nil table:nil];
    
    if (forcedString) {
        return forcedString;
    } else {
        return self;
    }
}

// Instance method for localization with format
- (NSString *)localizeWithFormat:(NSString*)arg1, ... {
    va_list args;
    va_start(args, arg1);
    NSString *formattedString = [NSString localizedStringWithFormat:[self localized], arg1, args];
//    NSString *formattedString = [[NSString alloc] localized:[self localized] arguments:arg1, args];
    va_end(args);
    return formattedString;
}

@end
