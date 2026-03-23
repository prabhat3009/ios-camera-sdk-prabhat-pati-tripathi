/*
 * CameraShim.m
 * CameraSession Swift Package – Objective-C / C shim implementation
 *
 * See CameraShim.h for the full singleton trade-off discussion.
 */

#import "include/CameraShim.h"
#import <Foundation/Foundation.h>

// ---------------------------------------------------------------------------
// Swift interop
// ---------------------------------------------------------------------------
// When SPM links CameraShim against CameraSession, the Swift compiler generates
// a compatibility header at build time that Objective-C can import.
// The generated header name follows the pattern <ModuleName>-Swift.h.
//
// NOTE: IDE in-file linters (SourceKit, clangd) will flag this import as
// "file not found" because the generated header does not exist until a full
// `swift build` / Xcode build runs.  The error disappears once the package
// is compiled.  This is an expected limitation of SPM's mixed-language targets
// and does not indicate a code defect.
#import <CameraSession/CameraSession-Swift.h>


// ---------------------------------------------------------------------------
// Module-private singleton helpers
// ---------------------------------------------------------------------------

/// Returns (and lazily creates) the single shared CameraSession.
///
/// `dispatch_once` guarantees the block runs exactly once even if
/// camera_start() is called reentrantly or from multiple threads simultaneously,
/// eliminating the initialisation data race described in the header.
///
/// Resolution / FPS are hard-coded to 1080p / 30.  In a production system you
/// would expose camera_configure(width, height, fps) before camera_start().
static CameraSession * _Nullable camera_shared_session(void) {
    static CameraSession *session = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Passing nil for delegateQueue → callbacks arrive on DispatchQueue.main.
        // Replace with a custom queue if the consumer processes frames off the
        // main thread (e.g. a Metal renderer on a dedicated queue).
        session = [[CameraSession alloc] initWithDelegateQueue:nil];

        NSError *error = nil;
        BOOL ok = [session configureWithResolution:AVCaptureSessionPresetHD1920x1080
                                               fps:30
                                             error:&error];
        if (!ok || error) {
            NSLog(@"[CameraShim] ⚠️ Configuration failed: %@", error.localizedDescription);
            // We still return the session object; start/stop will silently
            // no-op because the session was never fully configured.
        }
    });
    return session;
}

// ---------------------------------------------------------------------------
// Public C API
// ---------------------------------------------------------------------------

void camera_start(void) {
    [camera_shared_session() start];
}

void camera_stop(void) {
    [camera_shared_session() stop];
}
