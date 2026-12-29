//
//  LCAudioMute.h
//  LiveContainer
//
//  What LCAudioMute.m, which sets how loud a guest is, and LCAudioAway.m, which
//  keeps it quiet while it is out of sight, need of each other.
//

@import Foundation;

/// The queue every change to the guest's sound is made on, in either file.
dispatch_queue_t LCAudioMuteQueue(void);

/// Puts the hooks in for a guest without a window of its own to set its volume.
/// Harmless to repeat.
void LCAudioMuteInstall(void);

/// Silences the guest whatever its window's volume control says, or gives it back
/// what the control is at. Only on the queue above.
void LCAudioMuteSetAway(BOOL away);

/// Puts LCAudioAway's own hooks in, as the frameworks they belong to arrive.
void LCAudioAwayInstallHooks(bool hasAudioUnits, bool hasAudioQueues);

/// An audio queue is about to be disposed of, which only LCAudioMute hears.
void LCAudioAwayForgetSound(void *source);
