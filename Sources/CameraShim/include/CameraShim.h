/*
 * CameraShim.h
 * CameraSession Swift Package – Objective-C / C shim
 *
 * PURPOSE
 * -------
 * Exposes a minimal C-callable API surface so that C and C++ translation units
 * (e.g., a game engine plugin compiled as .cpp) can control the camera without
 * linking against any Swift or Objective-C runtime headers.
 *
 * SINGLETON DESIGN – TRADE-OFFS
 * --------------------------------
 * `camera_start()` and `camera_stop()` operate on a single, process-wide
 * CameraSession instance held in a static variable inside CameraShim.m.
 *
 * ADVANTAGES:
 *   • Zero configuration for the caller—just call camera_start().
 *   • No pointer ownership or lifetime management required from C/C++.
 *   • The underlying AVCaptureSession is expensive to create; a singleton
 *     amortises that cost across the app's lifetime.
 *
 * TRADE-OFFS / FAILURE MODES AT SCALE:
 *   1. No multi-camera support.  Applications that need simultaneous front +
 *      back cameras (AVCaptureMultiCamSession), or pip/picture-in-picture
 *      of two streams, cannot be expressed through this API.  A second call to
 *      camera_start() just no-ops on the same session.
 *
 *   2. No per-session configuration.  Resolution, FPS, and delegate queue are
 *      baked into the singleton at creation time (in camera_shared_session()).
 *      Changing them requires stopping the session, reconfiguring, and
 *      restarting—there is no API here to do that.
 *
 *   3. No thread safety of the singleton pointer itself.  If camera_start()
 *      and camera_stop() are called concurrently from different C++ threads
 *      before the singleton is initialised, a data race on the static variable
 *      is possible.  The Objective-C `dispatch_once` inside the shim mitigates
 *      this for the common path, but callers must not destroy and recreate the
 *      singleton from multiple threads.
 *
 *   4. No delegate multiplexing.  A singleton has exactly one delegate slot.
 *      Two subsystems that each want pixel buffers must coordinate externally
 *      (e.g., fan-out proxy delegate pattern), which defeats the simplicity goal.
 *
 *   5. Testing is harder.  Unit tests cannot inject a mock CameraSession;
 *      they always get the real AVFoundation stack, which is unavailable on
 *      the simulator for anything needing live camera hardware.
 *
 * WHEN TO REPLACE THIS PATTERN:
 *   Replace the singleton with explicit session handles (opaque pointers) any
 *   time you need more than one session, per-session configuration, injected
 *   delegates, or testability via dependency injection.
 *
 * COMPILATION FROM C++ TRANSLATION UNITS
 * ---------------------------------------
 * The `extern "C"` guard below tells the C++ compiler to use C linkage
 * (no name-mangling) for these declarations, so the linker can resolve the
 * symbols defined in the Objective-C .m file regardless of C++ name-mangling
 * rules.  Without this guard, a .cpp file including this header would generate
 * mangled call sites that the linker cannot match to the unmangled Objective-C
 * symbols, producing "undefined symbol" link errors.
 */

#pragma once

#ifdef __cplusplus
extern "C" {
#endif

/// Starts the shared camera session.
///
/// The session is configured for 1080p at 30 fps on first call.  Subsequent
/// calls while the session is already running are safe no-ops.
///
/// @note This function returns immediately; the session starts asynchronously
///       on an internal background queue managed by CameraSession.
void camera_start(void);

/// Stops the shared camera session.
///
/// Safe to call at any time, including before `camera_start()`.
/// Returns immediately; the session stops asynchronously.
void camera_stop(void);

#ifdef __cplusplus
} // extern "C"
#endif
