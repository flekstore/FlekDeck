//
//  LCGuestVolume.h
//  LiveContainer
//

@import Foundation;

NS_ASSUME_NONNULL_BEGIN

/// Where a guest is to be seen. LCAudioAway reads the same numbers in the guest.
typedef NS_ENUM(NSInteger, LCGuestPresence) {
    /// On the screen, or floating above it.
    LCGuestPresenceFront = 0,
    /// Behind the home screen or another window, with FlekDeck in front.
    LCGuestPresencePutAway = 1,
    /// FlekDeck itself has been left.
    LCGuestPresenceLeft = 2,
};

/// The host end of one guest's volume control.
///
/// Nothing on this side can turn down another process's output, so this only
/// carries a level across to the guest, where LCAudioMute applies it. Split out
/// of the scene view controller so that anything with a container id can drive
/// it — a multitask window, or one of the placeholders standing in for the
/// internal pages, which have no guest process to carry it to.
@interface LCGuestVolume : NSObject

- (instancetype)initWithDataUUID:(NSString *)dataUUID;

/// Playback gain for the guest, 0 through 1. Multiplies whatever volume the app
/// itself is using rather than replacing it.
@property(nonatomic) float volume;
@property(nonatomic, readonly) BOOL muted;
/// YES once the guest has answered a level change. Never required for anything —
/// its value is in telling a dead channel apart from an audio path the guest
/// cannot reach.
@property(nonatomic, readonly) BOOL confirmed;

/// Silences the guest, or restores it to the level it had before being muted.
- (void)toggleMute;

/// Where the guest is to be seen, which decides whether an app that iOS would not
/// let play in the background is heard. Leaves `volume` alone: that is the user's
/// own setting, and what the guest comes back to.
@property(nonatomic) LCGuestPresence presence;

/// Drops the notification registrations. Safe to call more than once.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
