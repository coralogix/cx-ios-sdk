//
//  CRXLaunchRecorder.m
//  CoralogixBootstrap
//

#import "CRXLaunchRecorder.h"
#import <UIKit/UIKit.h>
#import <mach/mach.h>
#import <stdatomic.h>

/// Written on the main thread when the notifications fire; read from whatever thread the SDK is
/// initialized on.
static _Atomic(CFAbsoluteTime) _crx_firstDidBecomeActiveTime = 0;
static _Atomic(bool) _crx_launchWasInterrupted = false;
static _Atomic(bool) _crx_launchStartedInBackground = false;
static _Atomic(bool) _crx_launchTaskRoleRead = false;
static _Atomic(int) _crx_launchTaskRole = 0;

/// -1 until the first foreground or background notification, then 1 for foreground, 0 for background.
static _Atomic(int) _crx_foregroundState = -1;

static atomic_flag _crx_coldStartClaimed = ATOMIC_FLAG_INIT;

/// Set in `+load` and cleared by their first delivery, all on the main thread.
static id _crx_activeObserver;
static id _crx_backgroundObserver;
static id _crx_launchObserver;

static void crx_removeObserver(id __strong *observer) {
    if (*observer == nil) return;
    [[NSNotificationCenter defaultCenter] removeObserver:*observer];
    *observer = nil;
}

/// Reads the process's current task role into `role`; `false` when it cannot be read.
static bool crx_readTaskRole(int *role) {
#if TARGET_OS_TV
    // tvOS has no task_policy_get; treat it like a failed read — role unread, user-started launch.
    return false;
#else
    task_category_policy_data_t policy;
    mach_msg_type_number_t count = TASK_CATEGORY_POLICY_COUNT;
    boolean_t getDefault = FALSE;
    kern_return_t result = task_policy_get(mach_task_self(), TASK_CATEGORY_POLICY,
                                           (task_policy_t)&policy, &count, &getDefault);
    if (result != KERN_SUCCESS || getDefault) return false;
    *role = policy.role;
    return true;
#endif
}

/// Reads the task role into the statics and returns whether it marks a launch the user did not
/// start.
static bool crx_recordTaskRole(void) {
    int role = 0;
    if (!crx_readTaskRole(&role)) return false;

    atomic_store(&_crx_launchTaskRole, role);
    atomic_store(&_crx_launchTaskRoleRead, true);
    return [CRXLaunchRecorder isSystemStartTaskRole:role];
}

@implementation CRXLaunchRecorder

+ (void)load {
    // No autorelease pool exists before main(); the observer tokens are autoreleased.
    @autoreleasepool {
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];

        _crx_launchObserver = [center addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                  object:nil
                                                   queue:nil
                                              usingBlock:^(NSNotification *note) {
            atomic_store(&_crx_launchStartedInBackground, crx_recordTaskRole());
            crx_removeObserver(&_crx_launchObserver);
        }];

        _crx_backgroundObserver = [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *note) {
            atomic_store(&_crx_launchWasInterrupted, true);
            crx_removeObserver(&_crx_backgroundObserver);
        }];

        _crx_activeObserver = [center addObserverForName:UIApplicationDidBecomeActiveNotification
                                                  object:nil
                                                   queue:nil
                                              usingBlock:^(NSNotification *note) {
            atomic_store(&_crx_firstDidBecomeActiveTime, CFAbsoluteTimeGetCurrent());
            // Backgrounding after the first activation is an ordinary warm cycle, not an
            // interrupted launch.
            crx_removeObserver(&_crx_backgroundObserver);
            crx_removeObserver(&_crx_activeObserver);
        }];

        // Kept for the life of the process: an SDK initialized late and off the main thread
        // (from React Native) reads the state here, where `applicationState` is not allowed.
        void (^foreground)(NSNotification *) = ^(NSNotification *note) {
            atomic_store(&_crx_foregroundState, 1);
        };
        [center addObserverForName:UIApplicationWillEnterForegroundNotification
                            object:nil queue:nil usingBlock:foreground];
        [center addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil queue:nil usingBlock:foreground];
        [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                            object:nil queue:nil usingBlock:^(NSNotification *note) {
            atomic_store(&_crx_foregroundState, 0);
        }];
    }
}

+ (BOOL)hasRecordedFirstActivation {
    return atomic_load(&_crx_firstDidBecomeActiveTime) > 0;
}

+ (CFAbsoluteTime)firstDidBecomeActiveTime {
    return atomic_load(&_crx_firstDidBecomeActiveTime);
}

+ (BOOL)launchWasInterrupted {
    return atomic_load(&_crx_launchWasInterrupted);
}

+ (BOOL)launchStartedInBackground {
    return atomic_load(&_crx_launchStartedInBackground);
}

+ (BOOL)isSystemStartTaskRole:(NSInteger)role {
    // Fails open: only roles known to mean "not started by the user" count, so a role nobody has
    // classified — or one a future iOS gives a user launch — keeps the cold start and falls back to
    // the 60 s cap rather than silently dropping it.
    switch (role) {
        case TASK_BACKGROUND_APPLICATION:
        case TASK_DARWINBG_APPLICATION:
        case TASK_NONUI_APPLICATION:
            return YES;
        default:
            return NO;
    }
}

+ (nullable NSNumber *)launchTaskRole {
    if (!atomic_load(&_crx_launchTaskRoleRead)) return nil;
    return @(atomic_load(&_crx_launchTaskRole));
}

+ (BOOL)isUserStartTaskRole:(NSInteger)role {
    return role == TASK_FOREGROUND_APPLICATION;
}

+ (nullable NSNumber *)currentTaskRole {
    int role = 0;
    return crx_readTaskRole(&role) ? @(role) : nil;
}

+ (nullable NSNumber *)lastKnownForeground {
    int state = atomic_load(&_crx_foregroundState);
    return state < 0 ? nil : @(state == 1);
}

+ (BOOL)hasApplication {
    return [UIApplication sharedApplication] != nil;
}

+ (BOOL)claimColdStartReport {
    return !atomic_flag_test_and_set(&_crx_coldStartClaimed);
}

@end
