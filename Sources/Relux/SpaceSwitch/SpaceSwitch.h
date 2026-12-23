#ifndef SpaceSwitch_h
#define SpaceSwitch_h

#include <stdbool.h>

/// Switches the active Space on the display under the cursor by `delta` steps
/// (+1 = next, -1 = previous) by posting a synthetic Dock swipe gesture
/// (macOS 27+: augmented with the required IOHID payload on CGEvent field 4205).
/// Returns true only if the active Space actually changed to the target.
///
/// On macOS 27 the synthetic swipe is only honored when a horizontal three- or
/// four-finger "Swipe between Spaces" trackpad gesture is enabled; the
/// preference is checked and logged about, never modified.
bool ReluxSwitchSpace(int delta);

#endif /* SpaceSwitch_h */
