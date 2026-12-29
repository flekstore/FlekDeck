//
//  LCAudioAway.m
//  LiveContainer
//
//  Silence for a guest that is out of sight, as iOS gives it to every app that
//  didn't ask to play in the background.
//
//  iOS lets an app be heard after it is left only if its Info.plist lists `audio`
//  or `voip` under UIBackgroundModes. Any other has its sound stopped and is put
//  to sleep, so an app needs no code of its own to fall silent, and many have
//  none. But iOS goes by the bundle of the process that plays. For a guest that is
//  LiveContainer or LiveProcess, and both list the two so that music apps work. So
//  every guest may play on, and one that relies on iOS for its silence is heard
//  from the Home Screen. Games brought over from a desktop are the usual case:
//  they are set to keep running in the background, and being told that they were
//  left stops nothing in them.
//
//  So the guest's own Info.plist is asked here, by iOS's rule, and a guest that
//  lists neither mode is:
//
//    - muted while it is put away inside LiveContainer, behind the home screen or
//      another window. It keeps running there, as every window does, and so does
//      its sound, unheard. Stopping it would hold up an app that waits for its
//      audio to be played, and iOS ends an app that stops answering.
//    - muted once LiveContainer itself is left, and a moment later stopped, if
//      anything still plays. Then iOS can put the guest to sleep rather than keep
//      it awake for a sound no one hears. What was stopped is started again on
//      the way back, and nothing else.
//
//  The moment is for the guest: an app that does stop its own sound has done it by
//  then, and is left to start it again itself.
//
//  Where the guest is comes from the host, which knows what its windows show. In
//  Single Mode there is no host, and nowhere to be put away to, so the app's own
//  notifications tell.
//
@import Foundation;
@import ObjectiveC;

#import <dlfcn.h>
#import <mach-o/loader.h>
#import <notify.h>
#import <pthread.h>
#import <stdatomic.h>

#import "LCAudioMute.h"
#import "Tweaks.h"
#import "../../litehook/src/litehook.h"

// As in LCAudioMute.m, and for the same reason: neither the CoreAudio functions
// nor the classes are imported, so that no guest is made to load them.
#pragma clang diagnostic ignored "-Wundeclared-selector"

typedef struct OpaqueAudioComponentInstance *LCAudioUnit;
typedef struct OpaqueAUGraph *LCAUGraph;
typedef struct OpaqueAudioQueue *LCAudioQueueRef;

enum {
    kLCAudioUnitScope_Global = 0,
    kLCAudioOutputUnitProperty_IsRunning = 2001,
};

// Where the guest is, as the host puts it: LCGuestPresence in LCGuestVolume.h.
enum {
    kLCPresenceFront = 0,
    kLCPresencePutAway = 1,
    kLCPresenceLeft = 2,
};

// How long a guest that was left has to stop its own sound.
#define LC_GRACE (2 * NSEC_PER_SEC)
// How often a sound that iOS refuses to start is tried again, and how far apart: a
// guest can be back before iOS counts it as being in front.
#define LC_START_ATTEMPTS 20
#define LC_START_INTERVAL (NSEC_PER_SEC / 4)

static bool gIsArmed = false;

// Guards everything noted about what the guest plays. Never held during a call into
// the audio frameworks: those wait for the thread that renders, which runs the
// guest's own code, and that may be waiting for this.
//
// Recursive: reading a table of weak references holds on to a player for a moment,
// and if the guest lets go of it in that moment it ends here, stopping itself.
static pthread_mutex_t gLock = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;
// Set from the moment what still plays is stopped until the guest is back. A sound
// the guest starts meanwhile waits for the return too.
static _Atomic bool gIsStopped = false;

#pragma mark - Audio units, graphs and queues

typedef enum {
    LCSoundUnit,
    LCSoundGraph,
    LCSoundQueue,
} LCSoundKind;

// Something the guest's own code plays through CoreAudio.
typedef struct {
    void *source;       // NULL for a free place
    LCSoundKind kind;
    bool isStarted;     // by the guest, which hasn't stopped it since
    bool isHeld;        // to be started on the way back
    bool isWatched;     // started again from here, and not seen to go on yet
    bool isInUse;       // by a call made from here
    pthread_t user;     // the thread that call is on
} LCSound;

// Far more than any app has: one unit is the rule, for all that a game plays. One
// that finds no place goes on playing, muted.
#define LC_MAX_SOUNDS 64
static LCSound gSounds[LC_MAX_SOUNDS];
static pthread_cond_t gSoundIsFree = PTHREAD_COND_INITIALIZER;

static OSStatus (*orig_AudioOutputUnitStart)(LCAudioUnit);
static OSStatus (*orig_AudioOutputUnitStop)(LCAudioUnit);
static OSStatus (*orig_AudioComponentInstanceDispose)(LCAudioUnit);
static OSStatus (*orig_AUGraphStart)(LCAUGraph);
static OSStatus (*orig_AUGraphStop)(LCAUGraph);
static OSStatus (*orig_DisposeAUGraph)(LCAUGraph);
static OSStatus (*orig_AudioQueueStart)(LCAudioQueueRef, const void *);
static OSStatus (*orig_AudioQueuePause)(LCAudioQueueRef);
static OSStatus (*orig_AudioQueueStop)(LCAudioQueueRef, Boolean);
// Only called, never replaced.
static OSStatus (*fn_AudioUnitGetProperty)(LCAudioUnit, UInt32, UInt32, UInt32, void *, UInt32 *);
static OSStatus (*fn_AUGraphIsRunning)(LCAUGraph, Boolean *);

static OSStatus lcStartSound(void *source, LCSoundKind kind) {
    switch(kind) {
        case LCSoundUnit: return orig_AudioOutputUnitStart(source);
        case LCSoundGraph: return orig_AUGraphStart(source);
        case LCSoundQueue: return orig_AudioQueueStart(source, NULL);
    }
}

static OSStatus lcStopSound(void *source, LCSoundKind kind) {
    switch(kind) {
        case LCSoundUnit: return orig_AudioOutputUnitStop(source);
        case LCSoundGraph: return orig_AUGraphStop(source);
        // Paused: stopping a queue throws away what the guest has put in it.
        case LCSoundQueue: return orig_AudioQueuePause(source);
    }
}

// Whether a sound the guest started is really playing. iOS may have stopped it
// since, for a phone call say, and starting it again is then the guest's to do.
static bool lcIsPlaying(void *source, LCSoundKind kind) {
    UInt32 isRunning = 0, size = sizeof(isRunning);
    Boolean isGraphRunning = false;
    switch(kind) {
        case LCSoundUnit:
            return fn_AudioUnitGetProperty(source, kLCAudioOutputUnitProperty_IsRunning, kLCAudioUnitScope_Global, 0, &isRunning, &size) != noErr || isRunning;
        case LCSoundGraph:
            return fn_AUGraphIsRunning(source, &isGraphRunning) != noErr || isGraphRunning;
        case LCSoundQueue:
            // Says yes to a paused queue as well, so it isn't worth asking.
            return true;
    }
}

// The four below are called with the lock held.

static LCSound *lcFindSound(void *source) {
    for(int i = 0; i < LC_MAX_SOUNDS; i++) {
        if(gSounds[i].source == source) return &gSounds[i];
    }
    return NULL;
}

// Waits for a call another thread is making on the same sound, and only for that
// one: what the guest does with any other is none of its business.
static LCSound *lcFindSoundNotInUse(void *source) {
    LCSound *sound;
    while((sound = lcFindSound(source)) && sound->isInUse && !pthread_equal(sound->user, pthread_self())) {
        pthread_cond_wait(&gSoundIsFree, &gLock);
    }
    return sound;
}

static void lcBeginUse(LCSound *sound) {
    sound->isInUse = true;
    sound->user = pthread_self();
}

static void lcEndUse(void *source) {
    LCSound *sound = lcFindSound(source);
    if(sound) sound->isInUse = false;
    pthread_cond_broadcast(&gSoundIsFree);
}

// Stops a sound that is playing and notes it for the way back.
static bool lcHoldSound(void *source) {
    pthread_mutex_lock(&gLock);
    LCSound *sound = lcFindSoundNotInUse(source);
    if(!sound || !sound->isStarted || sound->isHeld || !gIsStopped) {
        pthread_mutex_unlock(&gLock);
        return false;
    }
    LCSoundKind kind = sound->kind;
    lcBeginUse(sound);
    pthread_mutex_unlock(&gLock);

    bool isPlaying = lcIsPlaying(source, kind);

    pthread_mutex_lock(&gLock);
    // Unless the guest has stopped it just now, and then it is to stay stopped, or is
    // back already.
    sound = lcFindSound(source);
    bool isHeld = isPlaying && gIsStopped && sound && sound->isStarted;
    if(isHeld) sound->isHeld = true;
    pthread_mutex_unlock(&gLock);

    if(isHeld) lcStopSound(source, kind);

    pthread_mutex_lock(&gLock);
    lcEndUse(source);
    pthread_mutex_unlock(&gLock);
    return isHeld;
}

static int lcHoldSounds(void) {
    void *sources[LC_MAX_SOUNDS];
    int count = 0, held = 0;
    pthread_mutex_lock(&gLock);
    for(int i = 0; i < LC_MAX_SOUNDS; i++) {
        if(gSounds[i].source && gSounds[i].isStarted && !gSounds[i].isHeld) sources[count++] = gSounds[i].source;
    }
    pthread_mutex_unlock(&gLock);
    for(int i = 0; i < count; i++) {
        if(lcHoldSound(sources[i])) held++;
    }
    return held;
}

// Starts every sound that is held. One that iOS refuses stays held, and one that it
// has stopped again by the next time is started once more: before iOS 16, an app that
// slept is told on waking that its session was taken, and that ends what plays by then.
static void lcReleaseSounds(void) {
    for(int i = 0; i < LC_MAX_SOUNDS; i++) {
        pthread_mutex_lock(&gLock);
        LCSound *sound = &gSounds[i];
        if(!sound->source || !(sound->isHeld || sound->isWatched) || sound->isInUse) {
            pthread_mutex_unlock(&gLock);
            continue;
        }
        void *source = sound->source;
        LCSoundKind kind = sound->kind;
        bool isHeld = sound->isHeld;
        lcBeginUse(sound);
        pthread_mutex_unlock(&gLock);

        bool hasGoneOn = !isHeld && lcIsPlaying(source, kind);
        OSStatus status = hasGoneOn ? noErr : lcStartSound(source, kind);
        if(status != noErr) NSLog(@"[LCAudioAway] a sound would not start (%d)", (int)status);

        pthread_mutex_lock(&gLock);
        sound = lcFindSound(source);
        // Stopped by the guest while it was being started here.
        bool isUnwanted = !hasGoneOn && status == noErr && sound && !sound->isStarted;
        if(sound) {
            sound->isHeld = status != noErr && sound->isStarted;
            sound->isWatched = !hasGoneOn && status == noErr && sound->isStarted;
        }
        pthread_mutex_unlock(&gLock);

        if(isUnwanted) lcStopSound(source, kind);

        pthread_mutex_lock(&gLock);
        lcEndUse(source);
        pthread_mutex_unlock(&gLock);
    }
}

// The guest starts a sound: true for it to go ahead, false for it to wait.
static bool lcGuestMayStartSound(void *source, LCSoundKind kind) {
    if(!source) return true;
    pthread_mutex_lock(&gLock);
    LCSound *sound = lcFindSound(source) ?: lcFindSound(NULL);
    bool hasToWait = false;
    if(sound) {
        sound->source = source;
        sound->kind = kind;
        sound->isStarted = true;
        hasToWait = gIsStopped;
        if(hasToWait) sound->isHeld = true;
    }
    pthread_mutex_unlock(&gLock);
    return !hasToWait;
}

static void lcGuestStopsSound(void *source) {
    if(!source) return;
    pthread_mutex_lock(&gLock);
    LCSound *sound = lcFindSound(source);
    if(sound) {
        sound->isStarted = false;
        sound->isHeld = false;
        sound->isWatched = false;
    }
    pthread_mutex_unlock(&gLock);
}

void LCAudioAwayForgetSound(void *source) {
    if(!gIsArmed || !source) return;
    pthread_mutex_lock(&gLock);
    LCSound *sound = lcFindSoundNotInUse(source);
    if(sound) memset(sound, 0, sizeof(*sound));
    pthread_mutex_unlock(&gLock);
}

// Of a start that has to wait the guest is told that it worked: an app told that it
// didn't may never try again. And the wait can be short. On the way back the guest
// may start its sound itself before the host's word that it is back has arrived.
//
// Between a start that was let through and the sound it makes, everything else may
// have been stopped, so each looks once more when it is done.

static OSStatus lc_AudioOutputUnitStart(LCAudioUnit unit) {
    if(!lcGuestMayStartSound(unit, LCSoundUnit)) return noErr;
    OSStatus status = orig_AudioOutputUnitStart(unit);
    if(gIsStopped) lcHoldSound(unit);
    return status;
}

static OSStatus lc_AudioOutputUnitStop(LCAudioUnit unit) {
    lcGuestStopsSound(unit);
    return orig_AudioOutputUnitStop(unit);
}

static OSStatus lc_AudioComponentInstanceDispose(LCAudioUnit unit) {
    LCAudioAwayForgetSound(unit);
    return orig_AudioComponentInstanceDispose(unit);
}

static OSStatus lc_AUGraphStart(LCAUGraph graph) {
    if(!lcGuestMayStartSound(graph, LCSoundGraph)) return noErr;
    OSStatus status = orig_AUGraphStart(graph);
    if(gIsStopped) lcHoldSound(graph);
    return status;
}

static OSStatus lc_AUGraphStop(LCAUGraph graph) {
    lcGuestStopsSound(graph);
    return orig_AUGraphStop(graph);
}

static OSStatus lc_DisposeAUGraph(LCAUGraph graph) {
    LCAudioAwayForgetSound(graph);
    return orig_DisposeAUGraph(graph);
}

static OSStatus lc_AudioQueueStart(LCAudioQueueRef queue, const void *startTime) {
    if(!lcGuestMayStartSound(queue, LCSoundQueue)) return noErr;
    OSStatus status = orig_AudioQueueStart(queue, startTime);
    if(gIsStopped) lcHoldSound(queue);
    return status;
}

static OSStatus lc_AudioQueuePause(LCAudioQueueRef queue) {
    lcGuestStopsSound(queue);
    return orig_AudioQueuePause(queue);
}

static OSStatus lc_AudioQueueStop(LCAudioQueueRef queue, Boolean immediate) {
    lcGuestStopsSound(queue);
    return orig_AudioQueueStop(queue, immediate);
}

#pragma mark - AVAudioPlayer, AVAudioEngine and AVPlayer

// These are stopped and started on the main thread, where an app does it. AVPlayer
// tells whoever watches its rate from the thread it is changed on, and an app
// answers that by changing its buttons.

static Class gAudioPlayerClass, gEngineClass, gPlayerNodeClass, gPlayerClass;

// Both weak: a player the guest lets go of is gone, whatever was noted about it.
static NSHashTable *gStartedObjects;    // by the guest, which hasn't stopped them since
static NSMapTable *gHeldObjects;        // to be started on the way back, with AVPlayer's rate

// Set while a player is stopped from here, which must not be taken for the guest's
// doing: AVFoundation may go through one of the methods below on its way.
static _Thread_local bool tIsStopping = false;

static BOOL (*orig_AVAudioPlayer_play)(id, SEL);
static BOOL (*orig_AVAudioPlayer_playAtTime)(id, SEL, NSTimeInterval);
static void (*orig_AVAudioPlayer_pause)(id, SEL);
static void (*orig_AVAudioPlayer_stop)(id, SEL);
static BOOL (*orig_AVAudioEngine_start)(id, SEL, NSError **);
static void (*orig_AVAudioEngine_pause)(id, SEL);
static void (*orig_AVAudioEngine_stop)(id, SEL);
static void (*orig_AVAudioPlayerNode_play)(id, SEL);
static void (*orig_AVAudioPlayerNode_playAtTime)(id, SEL, id);
static BOOL (*orig_AVAudioPlayerNode_playError)(id, SEL, NSError **);
static BOOL (*orig_AVAudioPlayerNode_playAtTimeError)(id, SEL, id, NSError **);
static void (*orig_AVAudioPlayerNode_pause)(id, SEL);
static void (*orig_AVAudioPlayerNode_stop)(id, SEL);
static void (*orig_AVPlayer_play)(id, SEL);
static void (*orig_AVPlayer_pause)(id, SEL);
static void (*orig_AVPlayer_setRate)(id, SEL, float);
static void (*orig_AVPlayer_playImmediatelyAtRate)(id, SEL, float);

static BOOL lcBool(id object, SEL getter) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(object, getter);
}

// An engine can also render to a file, or for the guest to do something else with.
// That one makes no sound and has to finish what it is doing.
static BOOL lcIsHeard(id engine) {
    return !lcBool(engine, @selector(isInManualRenderingMode));
}

// Nil unless it is playing. The number is AVPlayer's rate, and means nothing for
// the others.
static NSNumber *lcRateOfObject(id object) {
    if([object isKindOfClass:gPlayerClass]) {
        // A video sent to a television goes on there on iOS as well.
        if(lcBool(object, @selector(isExternalPlaybackActive))) return nil;
        float rate = ((float (*)(id, SEL))objc_msgSend)(object, @selector(rate));
        return rate != 0.0f ? @(rate) : nil;
    }
    if([object isKindOfClass:gAudioPlayerClass]) return lcBool(object, @selector(isPlaying)) ? @1 : nil;
    if([object isKindOfClass:gEngineClass]) return lcIsHeard(object) && lcBool(object, @selector(isRunning)) ? @1 : nil;
    // A node is silent once its engine is, and goes on with it.
    return nil;
}

static void lcStopObject(id object) {
    tIsStopping = true;
    if([object isKindOfClass:gPlayerClass]) {
        orig_AVPlayer_setRate(object, @selector(setRate:), 0.0f);
    } else if([object isKindOfClass:gAudioPlayerClass]) {
        orig_AVAudioPlayer_pause(object, @selector(pause));
    } else if([object isKindOfClass:gEngineClass]) {
        // Not -stop, which lets go of what the engine has ready to play.
        orig_AVAudioEngine_pause(object, @selector(pause));
    } else {
        orig_AVAudioPlayerNode_pause(object, @selector(pause));
    }
    tIsStopping = false;
}

static id lcEngineOfNode(id node) {
    return ((id (*)(id, SEL))objc_msgSend)(node, @selector(engine));
}

static BOOL lcIsHeldObject(id object) {
    if(!object) return NO;
    pthread_mutex_lock(&gLock);
    BOOL isHeld = [gHeldObjects objectForKey:object] != nil;
    pthread_mutex_unlock(&gLock);
    return isHeld;
}

// NO for one that would not start and may be asked again.
static BOOL lcStartObject(id object, NSNumber *rate) {
    // AVFAudio reports with exceptions what it was not made ready for, and by now the
    // guest may have changed anything about an object noted a while ago.
    @try {
        if([object isKindOfClass:gPlayerClass]) {
            if(rate.floatValue != 0.0f) {
                orig_AVPlayer_setRate(object, @selector(setRate:), rate.floatValue);
            } else {
                orig_AVPlayer_play(object, @selector(play));
            }
            return YES;
        }
        if([object isKindOfClass:gAudioPlayerClass]) {
            return orig_AVAudioPlayer_play(object, @selector(play));
        }
        if([object isKindOfClass:gEngineClass]) {
            NSError *error = nil;
            BOOL isRunning = orig_AVAudioEngine_start(object, @selector(startAndReturnError:), &error);
            if(!isRunning) NSLog(@"[LCAudioAway] an engine would not start: %@", error);
            return isRunning;
        }
        id engine = lcEngineOfNode(object);
        if(engine && lcBool(engine, @selector(isRunning))) {
            orig_AVAudioPlayerNode_play(object, @selector(play));
        } else {
            // Its turn is still to come, or the guest has stopped its engine since.
            return !lcIsHeldObject(engine);
        }
    } @catch(NSException *exception) {
        NSLog(@"[LCAudioAway] %@ would not start: %@", [object class], exception);
    }
    return YES;
}

// This one and the next only on the main thread, so that they never meet.

static void lcHoldObjects(void) {
    pthread_mutex_lock(&gLock);
    NSArray *objects = gStartedObjects.allObjects;
    pthread_mutex_unlock(&gLock);
    int held = 0;
    for(id object in objects) {
        NSNumber *rate = lcRateOfObject(object);
        pthread_mutex_lock(&gLock);
        BOOL isHeld = rate && gIsStopped && [gStartedObjects containsObject:object] && ![gHeldObjects objectForKey:object];
        if(isHeld) [gHeldObjects setObject:rate forKey:object];
        pthread_mutex_unlock(&gLock);
        if(!isHeld) continue;
        lcStopObject(object);
        held++;
    }
    if(held) NSLog(@"[LCAudioAway] stopped %d players", held);
}

static void lcReleaseObjects(void) {
    NSMutableArray *objects = [NSMutableArray array];
    pthread_mutex_lock(&gLock);
    for(id object in gHeldObjects) {
        // An engine first: a node can't play in one that doesn't run.
        [objects insertObject:object atIndex:[object isKindOfClass:gEngineClass] ? 0 : objects.count];
    }
    pthread_mutex_unlock(&gLock);

    for(id object in objects) {
        pthread_mutex_lock(&gLock);
        NSNumber *rate = [gHeldObjects objectForKey:object];
        pthread_mutex_unlock(&gLock);
        if(!rate || !lcStartObject(object, rate)) continue;
        pthread_mutex_lock(&gLock);
        [gHeldObjects removeObjectForKey:object];
        // Stopped by the guest while it was being started here.
        BOOL isUnwanted = ![gStartedObjects containsObject:object];
        pthread_mutex_unlock(&gLock);
        if(isUnwanted) lcStopObject(object);
    }
}

// The guest starts a player: YES for it to go ahead, NO for it to wait. The rate is
// AVPlayer's, and 0 stands for -play, which knows its own.
static BOOL lcGuestMayStartObject(id object, float rate) {
    pthread_mutex_lock(&gLock);
    [gStartedObjects addObject:object];
    BOOL hasToWait = gIsStopped;
    if(hasToWait) [gHeldObjects setObject:@(rate) forKey:object];
    pthread_mutex_unlock(&gLock);
    return !hasToWait;
}

// For a start that was let through just before everything was stopped.
static void lcCatchLateObject(void) {
    if(!gIsStopped) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        lcHoldObjects();
    });
}

static void lcGuestStopsObject(id object) {
    if(tIsStopping) return;
    pthread_mutex_lock(&gLock);
    [gStartedObjects removeObject:object];
    [gHeldObjects removeObjectForKey:object];
    pthread_mutex_unlock(&gLock);
}

static BOOL lc_AVAudioPlayer_play(id self, SEL sel) {
    if(!lcGuestMayStartObject(self, 0)) return YES;
    BOOL isPlaying = orig_AVAudioPlayer_play(self, sel);
    lcCatchLateObject();
    return isPlaying;
}

static BOOL lc_AVAudioPlayer_playAtTime(id self, SEL sel, NSTimeInterval time) {
    if(!lcGuestMayStartObject(self, 0)) return YES;
    BOOL isPlaying = orig_AVAudioPlayer_playAtTime(self, sel, time);
    lcCatchLateObject();
    return isPlaying;
}

static void lc_AVAudioPlayer_pause(id self, SEL sel) {
    lcGuestStopsObject(self);
    orig_AVAudioPlayer_pause(self, sel);
}

static void lc_AVAudioPlayer_stop(id self, SEL sel) {
    lcGuestStopsObject(self);
    orig_AVAudioPlayer_stop(self, sel);
}

static BOOL lc_AVAudioEngine_start(id self, SEL sel, NSError **error) {
    if(lcIsHeard(self) && !lcGuestMayStartObject(self, 0)) return YES;
    BOOL isRunning = orig_AVAudioEngine_start(self, sel, error);
    lcCatchLateObject();
    return isRunning;
}

static void lc_AVAudioEngine_pause(id self, SEL sel) {
    lcGuestStopsObject(self);
    orig_AVAudioEngine_pause(self, sel);
}

static void lc_AVAudioEngine_stop(id self, SEL sel) {
    lcGuestStopsObject(self);
    orig_AVAudioEngine_stop(self, sel);
}

// Nodes are hooked for one reason: played while their engine is paused, which the
// guest doesn't know it is, they throw, and the guest would be gone. So a node waits
// for as long as its engine does, which on the way back is a moment longer than
// everything else has to.
static BOOL lcGuestMayPlayNode(id node) {
    id engine = lcEngineOfNode(node);
    pthread_mutex_lock(&gLock);
    [gStartedObjects addObject:node];
    BOOL hasToWait = lcIsHeldObject(engine);
    if(hasToWait) [gHeldObjects setObject:@0 forKey:node];
    pthread_mutex_unlock(&gLock);
    return !hasToWait;
}

static void lc_AVAudioPlayerNode_play(id self, SEL sel) {
    if(lcGuestMayPlayNode(self)) orig_AVAudioPlayerNode_play(self, sel);
}

static void lc_AVAudioPlayerNode_playAtTime(id self, SEL sel, id time) {
    if(lcGuestMayPlayNode(self)) orig_AVAudioPlayerNode_playAtTime(self, sel, time);
}

static BOOL lc_AVAudioPlayerNode_playError(id self, SEL sel, NSError **error) {
    return lcGuestMayPlayNode(self) ? orig_AVAudioPlayerNode_playError(self, sel, error) : YES;
}

static BOOL lc_AVAudioPlayerNode_playAtTimeError(id self, SEL sel, id time, NSError **error) {
    return lcGuestMayPlayNode(self) ? orig_AVAudioPlayerNode_playAtTimeError(self, sel, time, error) : YES;
}

static void lc_AVAudioPlayerNode_pause(id self, SEL sel) {
    lcGuestStopsObject(self);
    orig_AVAudioPlayerNode_pause(self, sel);
}

static void lc_AVAudioPlayerNode_stop(id self, SEL sel) {
    lcGuestStopsObject(self);
    orig_AVAudioPlayerNode_stop(self, sel);
}

static void lc_AVPlayer_play(id self, SEL sel) {
    if(!lcGuestMayStartObject(self, 0)) return;
    orig_AVPlayer_play(self, sel);
    lcCatchLateObject();
}

static void lc_AVPlayer_pause(id self, SEL sel) {
    lcGuestStopsObject(self);
    orig_AVPlayer_pause(self, sel);
}

static void lc_AVPlayer_setRate(id self, SEL sel, float rate) {
    if(rate == 0.0f) {
        lcGuestStopsObject(self);
    } else if(!lcGuestMayStartObject(self, rate)) {
        return;
    }
    orig_AVPlayer_setRate(self, sel, rate);
    lcCatchLateObject();
}

static void lc_AVPlayer_playImmediatelyAtRate(id self, SEL sel, float rate) {
    if(!lcGuestMayStartObject(self, rate)) return;
    orig_AVPlayer_playImmediatelyAtRate(self, sel, rate);
    lcCatchLateObject();
}

#pragma mark - Installation

// Only the guest's own calls. What iOS's frameworks play for it is stopped above,
// through the classes that play it, and these would otherwise be handed units whose
// end they never hear of: inside the shared cache one framework may reach another
// past every pointer that can be replaced.
static bool lcIsGuestImage(const mach_header_u *header) {
    return !(header->flags & MH_DYLIB_IN_CACHE);
}

static void lcReplace(void *function, void *replacement) {
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, function, replacement, lcIsGuestImage);
}

static void lcInstallUnitHooks(void) {
    void *start = dlsym(RTLD_DEFAULT, "AudioOutputUnitStart");
    void *stop = dlsym(RTLD_DEFAULT, "AudioOutputUnitStop");
    void *dispose = dlsym(RTLD_DEFAULT, "AudioComponentInstanceDispose");
    fn_AudioUnitGetProperty = dlsym(RTLD_DEFAULT, "AudioUnitGetProperty");
    // All or none, here and below: a unit whose end isn't heard of would be stopped
    // after it is gone.
    if(!start || !stop || !dispose || !fn_AudioUnitGetProperty) return;
    orig_AudioOutputUnitStart = start;
    orig_AudioOutputUnitStop = stop;
    orig_AudioComponentInstanceDispose = dispose;
    lcReplace(dispose, lc_AudioComponentInstanceDispose);
    lcReplace(stop, lc_AudioOutputUnitStop);
    lcReplace(start, lc_AudioOutputUnitStart);
}

static void lcInstallGraphHooks(void) {
    void *start = dlsym(RTLD_DEFAULT, "AUGraphStart");
    void *stop = dlsym(RTLD_DEFAULT, "AUGraphStop");
    void *dispose = dlsym(RTLD_DEFAULT, "DisposeAUGraph");
    fn_AUGraphIsRunning = dlsym(RTLD_DEFAULT, "AUGraphIsRunning");
    if(!start || !stop || !dispose || !fn_AUGraphIsRunning) return;
    orig_AUGraphStart = start;
    orig_AUGraphStop = stop;
    orig_DisposeAUGraph = dispose;
    lcReplace(dispose, lc_DisposeAUGraph);
    lcReplace(stop, lc_AUGraphStop);
    lcReplace(start, lc_AUGraphStart);
}

// The end of a queue is heard by LCAudioMute, which has that function replaced
// already.
static void lcInstallQueueHooks(void) {
    void *start = dlsym(RTLD_DEFAULT, "AudioQueueStart");
    void *pause = dlsym(RTLD_DEFAULT, "AudioQueuePause");
    void *stop = dlsym(RTLD_DEFAULT, "AudioQueueStop");
    if(!start || !pause || !stop) return;
    orig_AudioQueueStart = start;
    orig_AudioQueuePause = pause;
    orig_AudioQueueStop = stop;
    lcReplace(stop, lc_AudioQueueStop);
    lcReplace(pause, lc_AudioQueuePause);
    lcReplace(start, lc_AudioQueueStart);
}

static void lcHookMethod(Class class, SEL selector, IMP replacement, void *originalOut) {
    Method method = class_getInstanceMethod(class, selector);
    if(!method) return;
    *(IMP *)originalOut = method_getImplementation(method);
    method_setImplementation(method, replacement);
}

static void lcInstallObjectHooks(void) {
    if(!gAudioPlayerClass && (gAudioPlayerClass = NSClassFromString(@"AVAudioPlayer"))) {
        lcHookMethod(gAudioPlayerClass, @selector(pause), (IMP)lc_AVAudioPlayer_pause, &orig_AVAudioPlayer_pause);
        lcHookMethod(gAudioPlayerClass, @selector(stop), (IMP)lc_AVAudioPlayer_stop, &orig_AVAudioPlayer_stop);
        lcHookMethod(gAudioPlayerClass, @selector(play), (IMP)lc_AVAudioPlayer_play, &orig_AVAudioPlayer_play);
        lcHookMethod(gAudioPlayerClass, @selector(playAtTime:), (IMP)lc_AVAudioPlayer_playAtTime, &orig_AVAudioPlayer_playAtTime);
    }
    if(!gEngineClass && (gEngineClass = NSClassFromString(@"AVAudioEngine"))) {
        lcHookMethod(gEngineClass, @selector(pause), (IMP)lc_AVAudioEngine_pause, &orig_AVAudioEngine_pause);
        lcHookMethod(gEngineClass, @selector(stop), (IMP)lc_AVAudioEngine_stop, &orig_AVAudioEngine_stop);
        lcHookMethod(gEngineClass, @selector(startAndReturnError:), (IMP)lc_AVAudioEngine_start, &orig_AVAudioEngine_start);
    }
    if(!gPlayerNodeClass && (gPlayerNodeClass = NSClassFromString(@"AVAudioPlayerNode"))) {
        lcHookMethod(gPlayerNodeClass, @selector(pause), (IMP)lc_AVAudioPlayerNode_pause, &orig_AVAudioPlayerNode_pause);
        lcHookMethod(gPlayerNodeClass, @selector(stop), (IMP)lc_AVAudioPlayerNode_stop, &orig_AVAudioPlayerNode_stop);
        lcHookMethod(gPlayerNodeClass, @selector(play), (IMP)lc_AVAudioPlayerNode_play, &orig_AVAudioPlayerNode_play);
        lcHookMethod(gPlayerNodeClass, @selector(playAtTime:), (IMP)lc_AVAudioPlayerNode_playAtTime, &orig_AVAudioPlayerNode_playAtTime);
        // iOS 27 and later.
        lcHookMethod(gPlayerNodeClass, @selector(playAndReturnError:), (IMP)lc_AVAudioPlayerNode_playError, &orig_AVAudioPlayerNode_playError);
        lcHookMethod(gPlayerNodeClass, @selector(playAtTime:error:), (IMP)lc_AVAudioPlayerNode_playAtTimeError, &orig_AVAudioPlayerNode_playAtTimeError);
    }
    if(!gPlayerClass && (gPlayerClass = NSClassFromString(@"AVPlayer"))) {
        lcHookMethod(gPlayerClass, @selector(pause), (IMP)lc_AVPlayer_pause, &orig_AVPlayer_pause);
        lcHookMethod(gPlayerClass, @selector(setRate:), (IMP)lc_AVPlayer_setRate, &orig_AVPlayer_setRate);
        lcHookMethod(gPlayerClass, @selector(play), (IMP)lc_AVPlayer_play, &orig_AVPlayer_play);
        lcHookMethod(gPlayerClass, @selector(playImmediatelyAtRate:), (IMP)lc_AVPlayer_playImmediatelyAtRate, &orig_AVPlayer_playImmediatelyAtRate);
    }
}

void LCAudioAwayInstallHooks(bool hasAudioUnits, bool hasAudioQueues) {
    static bool isUnitDone = false, isQueueDone = false;
    if(!gIsArmed) return;
    if(hasAudioUnits && !isUnitDone) {
        isUnitDone = true;
        lcInstallUnitHooks();
    }
    // Queues and graphs come with the same framework.
    if(hasAudioQueues && !isQueueDone) {
        isQueueDone = true;
        lcInstallQueueHooks();
        lcInstallGraphHooks();
    }
    lcInstallObjectHooks();
}

#pragma mark - Going and coming back

// Both only used on LCAudioMute's queue. The changes are counted so that what was
// put off for one is dropped at the next.
static uint64_t gPresence = kLCPresenceFront;
static uint64_t gPresenceChange = 0;

static void lcStopWhatPlays(void) {
    pthread_mutex_lock(&gLock);
    gIsStopped = true;
    pthread_mutex_unlock(&gLock);
    int held = lcHoldSounds();
    if(held) NSLog(@"[LCAudioAway] stopped %d sounds", held);
    dispatch_async(dispatch_get_main_queue(), ^{
        lcHoldObjects();
    });
}

static void lcStartAgain(uint64_t change, int attempts) {
    if(change != gPresenceChange) return;
    pthread_mutex_lock(&gLock);
    gIsStopped = false;
    bool isAnyHeld = gHeldObjects.keyEnumerator.nextObject != nil, isAnyWatched = false;
    for(int i = 0; i < LC_MAX_SOUNDS; i++) {
        if(gSounds[i].isHeld) isAnyHeld = true;
        if(gSounds[i].isWatched) isAnyWatched = true;
    }
    pthread_mutex_unlock(&gLock);
    if(!isAnyHeld && !isAnyWatched) return;
    if(attempts == 0) {
        // Still held, so the next return tries again.
        NSLog(@"[LCAudioAway] gave up on a sound that would not start");
        return;
    }

    // iOS takes the session of an app it puts to sleep.
    id session = isAnyHeld ? ((id (*)(id, SEL))objc_msgSend)(NSClassFromString(@"AVAudioSession"), @selector(sharedInstance)) : nil;
    NSError *error = nil;
    if(session && !((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(session, @selector(setActive:error:), YES, &error)) {
        NSLog(@"[LCAudioAway] the audio session would not start: %@", error);
    }
    lcReleaseSounds();
    dispatch_async(dispatch_get_main_queue(), ^{
        if(!gIsStopped) lcReleaseObjects();
    });
    // To see whether all of it came back.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LC_START_INTERVAL), LCAudioMuteQueue(), ^{
        lcStartAgain(change, attempts - 1);
    });
}

static void lcSetPresence(uint64_t presence) {
    if(presence == gPresence) return;
    gPresence = presence;
    uint64_t change = ++gPresenceChange;
    NSLog(@"[LCAudioAway] %s", presence == kLCPresenceLeft ? "left" : presence == kLCPresencePutAway ? "put away" : "in front");
    LCAudioMuteSetAway(presence != kLCPresenceFront);
    if(presence == kLCPresenceLeft) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LC_GRACE), LCAudioMuteQueue(), ^{
            if(change == gPresenceChange) lcStopWhatPlays();
        });
    } else {
        lcStartAgain(change, LC_START_ATTEMPTS);
    }
}

void LCAudioAwayInit(NSString *dataUUID) {
    // What iOS itself looks for, read from the guest's Info.plist: by now the main
    // bundle is the guest's.
    NSArray *modes = NSBundle.mainBundle.infoDictionary[@"UIBackgroundModes"];
    if([modes isKindOfClass:NSArray.class] && ([modes containsObject:@"audio"] || [modes containsObject:@"voip"])) return;

    gStartedObjects = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
    gHeldObjects = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                         valueOptions:NSPointerFunctionsStrongMemory];
    gIsArmed = true;
    LCAudioMuteInstall();

    dispatch_queue_t queue = LCAudioMuteQueue();
    if(dataUUID.length == 0) {
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:@"UIApplicationDidEnterBackgroundNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
            dispatch_async(queue, ^{ lcSetPresence(kLCPresenceLeft); });
        }];
        [center addObserverForName:@"UIApplicationWillEnterForegroundNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
            dispatch_async(queue, ^{ lcSetPresence(kLCPresenceFront); });
        }];
        return;
    }

    // Carried as the state of a notification, like the window's volume, and named
    // like it. The state is there to be read before anything is posted: a window can
    // be put away while its app is still starting.
    static int presenceToken;
    NSString *name = [NSString stringWithFormat:@"com.kdt.livecontainer.mute.%@.presence", dataUUID];
    void (^readPresence)(int) = ^(int token) {
        uint64_t presence = kLCPresenceFront;
        if(notify_get_state(token, &presence) == NOTIFY_STATUS_OK) lcSetPresence(presence);
    };
    uint32_t status = notify_register_dispatch(name.UTF8String, &presenceToken, queue, readPresence);
    if(status != NOTIFY_STATUS_OK) {
        NSLog(@"[LCAudioAway] could not listen for %@ (%u)", name, status);
        return;
    }
    dispatch_async(queue, ^{ readPresence(presenceToken); });
}
