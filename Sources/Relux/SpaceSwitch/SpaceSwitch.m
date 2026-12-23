#import "SpaceSwitch.h"

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <stdint.h>
#import <string.h>

typedef int32_t CGSConnectionID;
typedef CGSConnectionID (*CGSMainConnectionIDFn)(void);
typedef CFArrayRef (*CGSCopyManagedDisplaySpacesFn)(CGSConnectionID, CFStringRef);

static CGSMainConnectionIDFn ReluxMainConnectionID(void) {
    static CGSMainConnectionIDFn fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (CGSMainConnectionIDFn)dlsym(RTLD_DEFAULT, "CGSMainConnectionID");
    });
    return fn;
}

static CGSCopyManagedDisplaySpacesFn ReluxCopyManagedDisplaySpaces(void) {
    static CGSCopyManagedDisplaySpacesFn fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (CGSCopyManagedDisplaySpacesFn)dlsym(RTLD_DEFAULT, "CGSCopyManagedDisplaySpaces");
    });
    return fn;
}

static void ReluxEnsureSkyLight(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW);
    });
}

static NSArray<NSDictionary *> *ReluxReadSpaces(CGSConnectionID connection) {
    CGSCopyManagedDisplaySpacesFn copy = ReluxCopyManagedDisplaySpaces();
    if (!copy) {
        return nil;
    }
    CFArrayRef displays = copy(connection, NULL);
    if (!displays) {
        return nil;
    }

    NSMutableArray<NSDictionary *> *spaces = [NSMutableArray array];
    for (NSDictionary *display in (__bridge NSArray *)displays) {
        NSString *identifier = display[@"Display Identifier"];
        NSNumber *currentID = ((NSDictionary *)display[@"Current Space"])[@"id64"];
        if (![identifier isKindOfClass:[NSString class]] || currentID == nil) {
            continue;
        }
        for (NSDictionary *space in display[@"Spaces"]) {
            NSNumber *spaceID = space[@"id64"];
            if (spaceID == nil) {
                continue;
            }
            [spaces addObject:@{
                @"id": spaceID,
                @"display": identifier,
                @"active": @([spaceID isEqual:currentID]),
            }];
        }
    }
    CFRelease(displays);
    return spaces;
}

// Undocumented CGEvent fields and CGS event/phase constants used by the
// synthetic dock-swipe route (same layout as gechr/WhichSpace).
enum {
    ReluxEventTypeField = 55,
    ReluxGestureHIDTypeField = 110,
    ReluxGestureSwipeMotionField = 123,
    ReluxGestureSwipeProgressField = 124,
    ReluxGestureSwipePositionXField = 125,
    ReluxGestureSwipePositionYField = 126,
    ReluxGestureSwipeVelocityXField = 129,
    ReluxGestureSwipeVelocityYField = 130,
    ReluxGesturePhaseField = 132,
    ReluxGesturePhaseAliasField = 134,
    ReluxGestureFlavorField = 138,
    ReluxEventTimestampAliasField = 169,
};

enum {
    ReluxCGSEventGesture = 29,
    ReluxCGSEventDockControl = 30,
};

enum {
    ReluxIOHIDEventTypeVelocity = 9,
    ReluxIOHIDEventTypeFluidTouchGesture = 23,
    ReluxIOHIDGestureFlavorDockPrimary = 3,
};

enum {
    ReluxGesturePhaseBegan = 1,
    ReluxGesturePhaseChanged = 2,
    ReluxGesturePhaseEnded = 4,
    ReluxGesturePhaseCancelled = 8,
};

enum {
    ReluxGestureMotionHorizontal = 1,
    ReluxIOHIDPayloadField = 4205,
};

// Base swipe velocity; scaled by step count so multi-Space jumps stay instant.
static const double ReluxSwipeVelocity = 2000.0;

// Smallest non-zero 16.16 fixed-point progress keeps the direction while
// leaving the animation nothing visible to draw; full travel flashes the old
// Space on macOS 27 before landing.
static const double ReluxSwipeProgress = 0.000016;

typedef struct __attribute__((packed)) {
    uint32_t size;
    uint32_t type;
    uint32_t options;
    uint8_t depth;
    uint8_t reserved[3];
} ReluxIOHIDEventBase;

typedef struct __attribute__((packed)) {
    ReluxIOHIDEventBase base;
    int32_t positionX;
    int32_t positionY;
    int32_t positionZ;
    uint32_t swipeMask;
    uint16_t gestureMotion;
    uint16_t gestureFlavor;
    int32_t swipeProgress;
} ReluxIOHIDFluidTouchGestureData;

typedef struct __attribute__((packed)) {
    ReluxIOHIDEventBase base;
    int32_t velocityX;
    int32_t velocityY;
    int32_t velocityZ;
} ReluxIOHIDVelocityEventData;

typedef struct __attribute__((packed)) {
    uint64_t timestamp;
    uint64_t senderID;
    uint32_t options;
    uint32_t attributeLength;
    uint32_t eventCount;
} ReluxIOHIDSystemQueueElementHeader;

_Static_assert(sizeof(ReluxIOHIDEventBase) == 16, "unexpected IOHID event base layout");
_Static_assert(sizeof(ReluxIOHIDFluidTouchGestureData) == 40, "unexpected IOHID fluid gesture layout");
_Static_assert(sizeof(ReluxIOHIDVelocityEventData) == 28, "unexpected IOHID velocity layout");
_Static_assert(sizeof(ReluxIOHIDSystemQueueElementHeader) == 28, "unexpected IOHID queue header layout");

// macOS 27 validates synthetic dock swipes against a serialized IOHID queue
// payload; earlier releases use the plain event, so only augment on 27+.
static bool ReluxRequiresIOHIDPayload(void) {
    static bool requires;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        requires = [[NSProcessInfo processInfo] operatingSystemVersion].majorVersion >= 27;
    });
    return requires;
}

static int ReluxPreferenceInt(CFStringRef key, CFStringRef applicationID, CFStringRef host) {
    CFPropertyListRef value = CFPreferencesCopyValue(key, applicationID, kCFPreferencesCurrentUser, host);
    if (!value) {
        return 0;
    }
    int result = 0;
    if ([(__bridge id)value isKindOfClass:[NSNumber class]]) {
        result = [(__bridge NSNumber *)value intValue];
    }
    CFRelease(value);
    return result;
}

// On macOS 27 the Dock ignores synthetic swipes while "Swipe between Spaces" is
// off. Read-only on purpose: the trackpad setting belongs to the user.
static bool ReluxSpaceSwipeGestureSettingEnabled(void) {
    if (!ReluxRequiresIOHIDPayload()) {
        return true;
    }

    NSArray<NSString *> *domains = @[
        @"com.apple.AppleMultitouchTrackpad",
        @"com.apple.driver.AppleBluetoothMultitouch.trackpad",
    ];
    NSArray<NSString *> *deviceKeys = @[
        @"TrackpadThreeFingerHorizSwipeGesture",
        @"TrackpadFourFingerHorizSwipeGesture",
    ];
    for (NSString *domain in domains) {
        for (NSString *key in deviceKeys) {
            if (ReluxPreferenceInt((__bridge CFStringRef)key,
                                   (__bridge CFStringRef)domain,
                                   kCFPreferencesAnyHost) != 0) {
                return true;
            }
        }
    }

    NSArray<NSString *> *globalKeys = @[
        @"com.apple.trackpad.threeFingerHorizSwipeGesture",
        @"com.apple.trackpad.fourFingerHorizSwipeGesture",
    ];
    for (NSString *key in globalKeys) {
        if (ReluxPreferenceInt((__bridge CFStringRef)key,
                               kCFPreferencesAnyApplication,
                               kCFPreferencesCurrentHost) != 0) {
            return true;
        }
    }
    return false;
}

// WhichSpace parks its active key window before switching on macOS 27 to avoid
// a stranded menu bar. Relux's only window is a non-activating FloatingPanel
// that joins every Space (.canJoinAllSpaces, .stationary), so it is never a
// Space-bound frontmost window and needs no parking.

// Swipes go to the session, not to one app. Since macOS 27.3 plain AX trust can
// mean access to a single selected app, so ask about all applications there.
static bool ReluxHasSystemWideAccess(void) {
    if (@available(macOS 27.3, *)) {
        // Resolved at runtime: SDKs older than 27.3 do not declare these.
        CFStringRef const *option = dlsym(RTLD_DEFAULT, "kAXTrustedCheckOptionTargetBundleIdentifier");
        CFStringRef const *allApplications = dlsym(RTLD_DEFAULT, "kAXTrustedCheckTargetAllApplications");
        if (option && allApplications) {
            return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{
                (__bridge NSString *)*option: (__bridge NSString *)*allApplications,
            });
        }
    }
    return CGPreflightPostEventAccess();
}

ReluxSpaceSwitchReadiness ReluxGetSpaceSwitchReadiness(void) {
    if (!ReluxHasSystemWideAccess()) {
        return ReluxSpaceSwitchReadinessNeedsAccessibility;
    }
    if (!ReluxSpaceSwipeGestureSettingEnabled()) {
        return ReluxSpaceSwitchReadinessNeedsTrackpadGesture;
    }
    return ReluxSpaceSwitchReadinessReady;
}

static bool ReluxNaturalScrollingEnabled(void) {
    CFPropertyListRef value = CFPreferencesCopyValue(
        CFSTR("com.apple.swipescrolldirection"),
        kCFPreferencesAnyApplication,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost
    );
    bool natural = true;
    if (value) {
        if ([(__bridge id)value isKindOfClass:[NSNumber class]]) {
            natural = [(__bridge NSNumber *)value intValue] != 0;
        }
        CFRelease(value);
    }
    return natural;
}

// Dock reverses HID-backed swipes when Natural scrolling is off.
static bool ReluxAugmentedSwipeGoesRight(bool requestedGoRight, bool naturalScrollingEnabled) {
    return naturalScrollingEnabled ? requestedGoRight : !requestedGoRight;
}

static int32_t ReluxFixedPoint(double value) {
    double scaled = value * 65536.0;
    if (scaled >= (double)INT32_MAX) {
        return INT32_MAX;
    }
    if (scaled <= (double)INT32_MIN) {
        return INT32_MIN;
    }
    int32_t fixed = (int32_t)scaled;
    if (fixed == 0 && value != 0.0) {
        return value > 0.0 ? 1 : -1;
    }
    return fixed;
}

static CFDataRef ReluxCreateIOHIDPayload(CGEventRef event, int64_t phase, double velocity) {
    uint64_t timestamp = CGEventGetTimestamp(event);
    if (timestamp == 0) {
        timestamp = mach_absolute_time();
    }
    double progress = CGEventGetDoubleValueField(event, (CGEventField)ReluxGestureSwipeProgressField);
    double positionX = CGEventGetDoubleValueField(event, (CGEventField)ReluxGestureSwipePositionXField);
    double positionY = CGEventGetDoubleValueField(event, (CGEventField)ReluxGestureSwipePositionYField);

    ReluxIOHIDSystemQueueElementHeader header = {
        .timestamp = timestamp,
        .senderID = 0,
        .options = 0,
        .attributeLength = 0,
        .eventCount = 2,
    };
    ReluxIOHIDFluidTouchGestureData gesture = {
        .base =
            {
                .size = sizeof(ReluxIOHIDFluidTouchGestureData),
                .type = ReluxIOHIDEventTypeFluidTouchGesture,
                .options = (uint32_t)((phase & 0xFF) << 24),
                .depth = 0,
                .reserved = {0, 0, 0},
            },
        .positionX = ReluxFixedPoint(positionX),
        .positionY = ReluxFixedPoint(positionY),
        .positionZ = 0,
        .swipeMask = 0,
        .gestureMotion = ReluxGestureMotionHorizontal,
        .gestureFlavor = ReluxIOHIDGestureFlavorDockPrimary,
        // IOHID's progress/velocity signs are opposite CGEvent's.
        .swipeProgress = ReluxFixedPoint(-progress),
    };
    ReluxIOHIDVelocityEventData velocityEvent = {
        .base =
            {
                .size = sizeof(ReluxIOHIDVelocityEventData),
                .type = ReluxIOHIDEventTypeVelocity,
                .options = 0,
                .depth = 1,
                .reserved = {0, 0, 0},
            },
        .velocityX = ReluxFixedPoint(-velocity),
        .velocityY = 0,
        .velocityZ = 0,
    };

    uint8_t payload[sizeof(header) + sizeof(gesture) + sizeof(velocityEvent)];
    memcpy(payload, &header, sizeof(header));
    memcpy(payload + sizeof(header), &gesture, sizeof(gesture));
    memcpy(payload + sizeof(header) + sizeof(gesture), &velocityEvent, sizeof(velocityEvent));
    return CFDataCreate(kCFAllocatorDefault, payload, (CFIndex)sizeof(payload));
}

static CGEventRef ReluxCreateDockSwipeEvent(int64_t phase, bool goRight, double velocity) {
    CGEventRef event = CGEventCreate(NULL);
    if (!event) {
        return NULL;
    }

    double progress = goRight ? ReluxSwipeProgress : -ReluxSwipeProgress;
    double signedVelocity = goRight ? velocity : -velocity;

    CGEventSetIntegerValueField(event, (CGEventField)ReluxEventTypeField, ReluxCGSEventDockControl);
    CGEventSetIntegerValueField(event, (CGEventField)ReluxGestureHIDTypeField, ReluxIOHIDEventTypeFluidTouchGesture);
    CGEventSetIntegerValueField(event, (CGEventField)ReluxGesturePhaseField, phase);
    CGEventSetDoubleValueField(event, (CGEventField)ReluxGestureSwipeProgressField, progress);
    CGEventSetIntegerValueField(event, (CGEventField)ReluxGestureSwipeMotionField, ReluxGestureMotionHorizontal);
    CGEventSetDoubleValueField(event, (CGEventField)ReluxGestureSwipeVelocityXField, signedVelocity);

    if (!ReluxRequiresIOHIDPayload()) {
        CGEventSetDoubleValueField(event, (CGEventField)ReluxGestureSwipeVelocityYField, signedVelocity);
        return event;
    }

    CGEventSetDoubleValueField(event, (CGEventField)ReluxGestureSwipeVelocityYField, 0);
    CGEventSetIntegerValueField(event, (CGEventField)ReluxGesturePhaseAliasField, phase);
    CGEventSetDoubleValueField(event, (CGEventField)ReluxGestureFlavorField, ReluxIOHIDGestureFlavorDockPrimary);
    CGEventSetDoubleValueField(event, (CGEventField)ReluxEventTimestampAliasField, (double)mach_absolute_time());
    CGEventSetDoubleValueField(event, (CGEventField)ReluxGestureSwipePositionXField, 0.1);

    CFDataRef payload = ReluxCreateIOHIDPayload(event, phase, signedVelocity);
    CFDataRef serialized = CGEventCreateData(kCFAllocatorDefault, event);
    CFRelease(event);
    if (!payload || !serialized) {
        if (payload) {
            CFRelease(payload);
        }
        if (serialized) {
            CFRelease(serialized);
        }
        return NULL;
    }

    CFIndex length = CFDataGetLength(serialized);
    const uint8_t *bytes = CFDataGetBytePtr(serialized);
    if (length < 4 || bytes[0] != 0 || bytes[1] != 0 || bytes[2] != 0 || bytes[3] != 2) {
        CFRelease(payload);
        CFRelease(serialized);
        return NULL;
    }

    CFIndex payloadLength = CFDataGetLength(payload);
    uint8_t tag[4] = {
        (uint8_t)((payloadLength >> 8) & 0xFF),
        (uint8_t)(payloadLength & 0xFF),
        (uint8_t)((ReluxIOHIDPayloadField >> 8) & 0xFF),
        (uint8_t)(ReluxIOHIDPayloadField & 0xFF),
    };
    CFMutableDataRef augmentedData = CFDataCreateMutable(kCFAllocatorDefault, length + 4 + payloadLength);
    if (!augmentedData) {
        CFRelease(payload);
        CFRelease(serialized);
        return NULL;
    }
    CFDataAppendBytes(augmentedData, bytes, length);
    CFDataAppendBytes(augmentedData, tag, sizeof(tag));
    CFDataAppendBytes(augmentedData, CFDataGetBytePtr(payload), payloadLength);
    CFRelease(payload);
    CFRelease(serialized);

    CGEventRef augmented = CGEventCreateFromData(kCFAllocatorDefault, augmentedData);
    CFRelease(augmentedData);
    return augmented;
}

// While a posted swipe is still landing, CGS reports the old Space. Stepping from
// it again would overshoot the last Space, which wedges the Dock on macOS 27, so
// the predicted Space stays authoritative for this long.
static const CFTimeInterval ReluxSwipeSettleInterval = 1.0;
static CFAbsoluteTime ReluxLastSwipeTime = 0;
static NSNumber *ReluxPredictedSpaceID = nil;
static NSString *ReluxPredictedDisplay = nil;

static bool ReluxSwipeInFlight(void) {
    return CFAbsoluteTimeGetCurrent() - ReluxLastSwipeTime < ReluxSwipeSettleInterval;
}

// --- Native swipe suppression ---------------------------------------------
// The trackpad setting that makes the Dock accept synthetic swipes also enables
// its own animated swipe. Swallow the physical one so only ours takes effect.
// All of this state is main-thread only: the tap runs on the main run loop.
static bool ReluxSuppressionRequested = false;
static CFMachPortRef ReluxSwipeTap = NULL;
static CFRunLoopSourceRef ReluxSwipeTapSource = NULL;
static bool ReluxTrackingNativeSwipe = false;

// Augmented events re-enter the tap with source pid 0, exactly like hardware
// ones, so our own events are counted out instead of recognized.
static unsigned int ReluxSyntheticEventsInTap = 0;

static CGEventRef ReluxSwipeTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    (void)proxy;
    (void)context;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        ReluxSyntheticEventsInTap = 0;
        ReluxTrackingNativeSwipe = false;
        if (ReluxSwipeTap) {
            CGEventTapEnable(ReluxSwipeTap, true);
        }
        return event;
    }

    int64_t eventType = CGEventGetIntegerValueField(event, (CGEventField)ReluxEventTypeField);
    if (eventType != ReluxCGSEventDockControl && eventType != ReluxCGSEventGesture) {
        return event;
    }

    // A stale count would let physical swipes slip through.
    if (!ReluxSwipeInFlight()) {
        ReluxSyntheticEventsInTap = 0;
    }
    if (ReluxSyntheticEventsInTap > 0) {
        ReluxSyntheticEventsInTap--;
        return event;
    }
    if (CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID) != 0) {
        return event;
    }

    if (eventType == ReluxCGSEventGesture) {
        return ReluxTrackingNativeSwipe ? NULL : event;
    }
    if (CGEventGetIntegerValueField(event, (CGEventField)ReluxGestureHIDTypeField) != ReluxIOHIDEventTypeFluidTouchGesture ||
        CGEventGetIntegerValueField(event, (CGEventField)ReluxGestureSwipeMotionField) != ReluxGestureMotionHorizontal) {
        return event;
    }

    switch (CGEventGetIntegerValueField(event, (CGEventField)ReluxGesturePhaseField)) {
    case ReluxGesturePhaseBegan:
        ReluxTrackingNativeSwipe = true;
        return NULL;
    case ReluxGesturePhaseEnded:
        if (!ReluxTrackingNativeSwipe) {
            return event;
        }
        ReluxTrackingNativeSwipe = false;
        // The Dock needs the real ended event to close its gesture state;
        // without motion it cannot switch a second time.
        CGEventSetDoubleValueField(event, (CGEventField)ReluxGestureSwipeProgressField, 0);
        CGEventSetDoubleValueField(event, (CGEventField)ReluxGestureSwipeVelocityXField, 0);
        CGEventSetDoubleValueField(event, (CGEventField)ReluxGestureSwipeVelocityYField, 0);
        return event;
    case ReluxGesturePhaseCancelled:
        if (!ReluxTrackingNativeSwipe) {
            return event;
        }
        ReluxTrackingNativeSwipe = false;
        return NULL;
    default:
        return ReluxTrackingNativeSwipe ? NULL : event;
    }
}

static bool ReluxInstallSwipeTap(void) {
    if (ReluxSwipeTap) {
        return true;
    }
    CGEventMask mask = (1ULL << ReluxCGSEventGesture) | (1ULL << ReluxCGSEventDockControl);
    ReluxSwipeTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                     mask, ReluxSwipeTapCallback, NULL);
    if (!ReluxSwipeTap) {
        return false;
    }
    ReluxSwipeTapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, ReluxSwipeTap, 0);
    if (!ReluxSwipeTapSource) {
        CFMachPortInvalidate(ReluxSwipeTap);
        CFRelease(ReluxSwipeTap);
        ReluxSwipeTap = NULL;
        return false;
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), ReluxSwipeTapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(ReluxSwipeTap, true);
    return true;
}

static void ReluxRemoveSwipeTap(void) {
    if (!ReluxSwipeTap) {
        return;
    }
    CGEventTapEnable(ReluxSwipeTap, false);
    CFRunLoopRemoveSource(CFRunLoopGetMain(), ReluxSwipeTapSource, kCFRunLoopCommonModes);
    CFRelease(ReluxSwipeTapSource);
    ReluxSwipeTapSource = NULL;
    CFMachPortInvalidate(ReluxSwipeTap);
    CFRelease(ReluxSwipeTap);
    ReluxSwipeTap = NULL;
    ReluxSyntheticEventsInTap = 0;
    ReluxTrackingNativeSwipe = false;
}

bool ReluxSetNativeSwipeSuppressed(bool suppressed) {
    // Before macOS 27 synthetic swipes work with the trackpad gesture off, so
    // there is no native swipe to compete with.
    ReluxSuppressionRequested = suppressed && ReluxRequiresIOHIDPayload();
    if (!ReluxSuppressionRequested) {
        ReluxRemoveSwipeTap();
        return true;
    }
    return ReluxInstallSwipeTap();
}

static bool ReluxPostDockSwipe(bool goRight, double velocity) {
    // All three phases are required; with only two, switching fails while
    // Mission Control is open.
    const int64_t phases[] = {
        ReluxGesturePhaseBegan,
        ReluxGesturePhaseChanged,
        ReluxGesturePhaseEnded,
    };
    for (size_t i = 0; i < sizeof(phases) / sizeof(phases[0]); i++) {
        CGEventRef event = ReluxCreateDockSwipeEvent(phases[i], goRight, velocity);
        if (!event) {
            return false;
        }
        // macOS 27.0's Dock drops a dock-control event that arrives without a
        // companion gesture event.
        CGEventRef companion = NULL;
        if (ReluxRequiresIOHIDPayload()) {
            companion = CGEventCreate(NULL);
            if (!companion) {
                CFRelease(event);
                return false;
            }
            CGEventSetIntegerValueField(companion, (CGEventField)ReluxEventTypeField, ReluxCGSEventGesture);
        }

        if (ReluxSwipeTap) {
            ReluxSyntheticEventsInTap += companion ? 2 : 1;
        }
        CGEventPost(kCGSessionEventTap, event);
        CFRelease(event);
        if (companion) {
            CGEventPost(kCGSessionEventTap, companion);
            CFRelease(companion);
        }
    }
    return true;
}

static bool ReluxActivateSpace(NSDictionary *target, int delta) {
    int steps = delta > 0 ? delta : -delta;
    bool goRight = delta > 0;
    // Only HID-backed swipes follow the Natural scrolling preference.
    if (ReluxRequiresIOHIDPayload()) {
        goRight = ReluxAugmentedSwipeGoesRight(goRight, ReluxNaturalScrollingEnabled());
    }
    // Scale velocity with the step count so multi-Space jumps stay instant;
    // each gesture moves exactly one Space.
    double velocity = ReluxSwipeVelocity * (double)steps;

    ReluxLastSwipeTime = CFAbsoluteTimeGetCurrent();
    ReluxPredictedSpaceID = target[@"id"];
    ReluxPredictedDisplay = target[@"display"];
    for (int step = 0; step < steps; step++) {
        if (!ReluxPostDockSwipe(goRight, velocity)) {
            ReluxPredictedSpaceID = nil;
            return false;
        }
    }
    return true;
}

// Every display has a current Space, so "first active" always resolves to the
// main display on multi-monitor setups. The Space that should switch is the one
// on the display under the cursor — the selection the old dock-swipe path got
// from the Dock. CGS names the menu-bar display "Main" and other displays by
// UUID, so both candidates are returned when they can differ.
static NSArray<NSString *> *ReluxCursorDisplayIdentifiers(void) {
    CGEventRef event = CGEventCreate(NULL);
    if (!event) {
        return @[];
    }
    CGPoint cursor = CGEventGetLocation(event);
    CFRelease(event);

    CGDirectDisplayID display = kCGNullDirectDisplay;
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(cursor, 1, &display, &count) != kCGErrorSuccess || count == 0) {
        return @[];
    }

    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display);
    if (uuid) {
        [identifiers addObject:CFBridgingRelease(CFUUIDCreateString(NULL, uuid))];
        CFRelease(uuid);
    }
    if (display == CGMainDisplayID()) {
        [identifiers addObject:@"Main"];
    }
    return identifiers;
}

bool ReluxSwitchSpace(int delta) {
    if (delta == 0 || ReluxGetSpaceSwitchReadiness() != ReluxSpaceSwitchReadinessReady) {
        return false;
    }
    // Access may have been granted after the first attempt to install the tap.
    if (ReluxSuppressionRequested) {
        ReluxInstallSwipeTap();
    }
    ReluxEnsureSkyLight();

    CGSMainConnectionIDFn connectionFn = ReluxMainConnectionID();
    if (!connectionFn) {
        return false;
    }
    CGSConnectionID connection = connectionFn();
    if (connection == 0) {
        return false;
    }

    NSArray<NSDictionary *> *allSpaces = ReluxReadSpaces(connection);
    if (allSpaces.count == 0) {
        return false;
    }

    NSDictionary *active = nil;
    NSArray<NSString *> *cursorDisplays = ReluxCursorDisplayIdentifiers();
    for (NSDictionary *space in allSpaces) {
        if (![space[@"active"] boolValue]) {
            continue;
        }
        if ([cursorDisplays containsObject:space[@"display"]]) {
            active = space;
            break;
        }
    }
    // Cursor display could not be resolved — fall back to the first active Space.
    if (active == nil) {
        for (NSDictionary *space in allSpaces) {
            if ([space[@"active"] boolValue]) {
                active = space;
                break;
            }
        }
    }
    if (active == nil) {
        return false;
    }

    // Step only within the active display's own ordered list of Spaces.
    NSMutableArray<NSDictionary *> *local = [NSMutableArray array];
    for (NSDictionary *space in allSpaces) {
        if ([space[@"display"] isEqual:active[@"display"]]) {
            [local addObject:space];
        }
    }
    NSInteger index = [local indexOfObjectIdenticalTo:active];
    if (ReluxPredictedSpaceID && ReluxSwipeInFlight() && [ReluxPredictedDisplay isEqual:active[@"display"]]) {
        NSUInteger predicted = [local indexOfObjectPassingTest:^BOOL(NSDictionary *space, NSUInteger i, BOOL *stop) {
            (void)i;
            (void)stop;
            return [space[@"id"] isEqual:ReluxPredictedSpaceID];
        }];
        if (predicted != NSNotFound) {
            index = (NSInteger)predicted;
        }
    }
    if (index == NSNotFound) {
        return false;
    }
    NSInteger targetIndex = index + delta;
    if (targetIndex < 0 || targetIndex >= (NSInteger)local.count) {
        return false;
    }

    return ReluxActivateSpace(local[targetIndex], delta);
}
