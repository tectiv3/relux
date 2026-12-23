#ifndef SpaceSwitch_h
#define SpaceSwitch_h

#import <Foundation/Foundation.h>
#include <stdbool.h>

/// What, if anything, keeps synthetic Space swipes from working.
typedef NS_CLOSED_ENUM(NSInteger, ReluxSpaceSwitchReadiness) {
    ReluxSpaceSwitchReadinessReady = 0,
    /// Accessibility is missing or, on macOS 27.3+, limited to selected apps.
    ReluxSpaceSwitchReadinessNeedsAccessibility,
    /// macOS 27+: "Swipe between Spaces" is off, so the Dock ignores the swipe.
    ReluxSpaceSwitchReadinessNeedsTrackpadGesture,
};

ReluxSpaceSwitchReadiness ReluxGetSpaceSwitchReadiness(void);

/// Switches the active Space on the display under the cursor by `delta` steps
/// (+1 = next, -1 = previous) by posting a synthetic Dock swipe. Main thread only.
/// Returns true if the swipe was posted; the switch itself lands asynchronously.
bool ReluxSwitchSpace(int delta);

/// Swallows the trackpad's own animated horizontal Space swipe while `suppressed`
/// (macOS 27+, no-op before). Main thread only. Returns false if the event tap
/// could not be created; ReluxSwitchSpace retries.
bool ReluxSetNativeSwipeSuppressed(bool suppressed);

#endif /* SpaceSwitch_h */
