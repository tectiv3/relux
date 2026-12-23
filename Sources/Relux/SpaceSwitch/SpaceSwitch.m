#import "SpaceSwitch.h"

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>
#import <stdint.h>
#import <string.h>
#import <unistd.h>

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

// The synthetic gesture applies asynchronously, so poll the managed-display
// census for the target Space to become active. Bounded: ~250 ms (25 attempts x 10 ms).
static bool ReluxWaitForActiveSpace(CGSConnectionID connection, NSNumber *spaceID) {
    for (int attempt = 0; attempt < 25; attempt++) {
        for (NSDictionary *space in ReluxReadSpaces(connection)) {
            if ([space[@"active"] boolValue] && [space[@"id"] isEqual:spaceID]) {
                return true;
            }
        }
        if (attempt < 24) {
            usleep(10 * 1000);
        }
    }
    return false;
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
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        result = [(__bridge NSNumber *)value intValue];
    }
    CFRelease(value);
    return result;
}

// Mirrors WhichSpace's preference read for macOS 27's "Swipe between Spaces"
// requirement.
static bool ReluxSpaceSwipeGestureSettingEnabled(void) {
    if (!ReluxRequiresIOHIDPayload()) {
        return true;
    }

    NSArray<NSString *> *domains = @[
        @"com.apple.AppleMultitrackTrackpad",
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

// Trackpad settings use this private backend, so a direct defaults write would
// change the plist without updating Dock's live HID state.
static void ReluxEnableSpaceSwipeGestureIfNeeded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (ReluxSpaceSwipeGestureSettingEnabled()) {
            return;
        }

        const char *path =
            "/System/Library/PrivateFrameworks/PreferencePanesSupport.framework/PreferencePanesSupport";
        if (dlopen(path, RTLD_NOW | RTLD_LOCAL) == NULL) {
            NSLog(@"SpaceSwitch: could not load PreferencePanesSupport to enable 'Swipe between Spaces'.");
            return;
        }

        Class backendClass = NSClassFromString(@"MTTGestureBackEnd");
        SEL sharedSelector = NSSelectorFromString(@"sharedInstance");
        if (!backendClass || ![backendClass respondsToSelector:sharedSelector]) {
            NSLog(@"SpaceSwitch: MTTGestureBackEnd.sharedInstance is unavailable.");
            return;
        }

        IMP sharedImp = class_getMethodImplementation(object_getClass((id)backendClass), sharedSelector);
        if (!sharedImp) {
            return;
        }
        id (*sharedInstance)(id, SEL) = (id (*)(id, SEL))sharedImp;
        id backend = sharedInstance((id)backendClass, sharedSelector);
        if (!backend) {
            return;
        }

        SEL cloudSelector = NSSelectorFromString(@"setShouldSyncChangesToCloud:");
        if ([backend respondsToSelector:cloudSelector]) {
            IMP cloudImp = [backend methodForSelector:cloudSelector];
            if (cloudImp) {
                void (*setCloudSync)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))cloudImp;
                setCloudSync(backend, cloudSelector, NO);
            }
        }

        SEL swipeSelector = NSSelectorFromString(@"setFourFingerHorizSwipe:");
        if (![backend respondsToSelector:swipeSelector]) {
            NSLog(@"SpaceSwitch: MTTGestureBackEnd.setFourFingerHorizSwipe: is unavailable.");
            return;
        }
        IMP swipeImp = [backend methodForSelector:swipeSelector];
        if (!swipeImp) {
            return;
        }
        void (*setSwipe)(id, SEL, NSInteger) = (void (*)(id, SEL, NSInteger))swipeImp;
        setSwipe(backend, swipeSelector, 2);

        if (!ReluxSpaceSwipeGestureSettingEnabled()) {
            NSLog(@"SpaceSwitch: enabling 'Swipe between Spaces' did not take effect.");
        }
    });
}

static void ReluxWarnIfSpaceSwipeGestureDisabled(void) {
    if (ReluxSpaceSwipeGestureSettingEnabled()) {
        return;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSLog(@"SpaceSwitch: 'Swipe between Spaces' is off; macOS 27 ignores synthetic dock swipes "
              @"unless a horizontal three- or four-finger Space swipe is enabled in System Settings > Trackpad.");
    });
}

// WhichSpace parks its active key window before switching on macOS 27 to avoid
// a stranded menu bar. Relux's only window is a non-activating FloatingPanel
// that joins every Space (.canJoinAllSpaces, .stationary), so it is never a
// Space-bound frontmost window and needs no parking.

static bool ReluxEnsureEventPostingAccess(void) {
    if (CGPreflightPostEventAccess()) {
        return true;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSLog(@"SpaceSwitch: synthetic dock swipe requires Accessibility permission to post events; "
              @"grant Relux access in System Settings > Privacy & Security > Accessibility.");
    });
    return false;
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
        if (CFGetTypeID(value) == CFNumberGetTypeID()) {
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

static bool ReluxPostDockSwipe(bool goRight, double velocity) {
    // All three phases are required; with only two, switching fails while
    // Mission Control is open. WhichSpace posts only these three and omits the
    // companion kCGSEventGesture (field 55 = 29) event that ISS adds.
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
        CGEventPost(kCGSessionEventTap, event);
        CFRelease(event);
    }
    return true;
}

static bool ReluxActivateSpace(NSDictionary *target, CGSConnectionID connection, int delta) {
    if (!ReluxEnsureEventPostingAccess()) {
        return false;
    }
    ReluxEnableSpaceSwipeGestureIfNeeded();
    ReluxWarnIfSpaceSwipeGestureDisabled();

    int steps = delta > 0 ? delta : -delta;
    bool goRight = ReluxAugmentedSwipeGoesRight(delta > 0, ReluxNaturalScrollingEnabled());
    // Scale velocity with the step count like WhichSpace so multi-Space jumps
    // stay instant; each gesture moves exactly one Space.
    double velocity = ReluxSwipeVelocity * (double)steps;
    for (int step = 0; step < steps; step++) {
        if (!ReluxPostDockSwipe(goRight, velocity)) {
            return false;
        }
    }

    return ReluxWaitForActiveSpace(connection, target[@"id"]);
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
    if (delta == 0) {
        return false;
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
    if (index == NSNotFound) {
        return false;
    }
    NSInteger targetIndex = index + delta;
    if (targetIndex < 0 || targetIndex >= (NSInteger)local.count) {
        return false;
    }

    return ReluxActivateSpace(local[targetIndex], connection, delta);
}
