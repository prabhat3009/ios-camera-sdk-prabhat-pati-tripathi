# CameraSession — Design Notes, Trade-offs & Future Work

## 1. Threading Architecture

### The session queue
`CameraSession` owns a **private serial `DispatchQueue`** (`sessionQueue`) on which
every AVFoundation interaction runs. This is the pattern Apple recommends in the
AVCaptureSession WWDC sessions and in their own sample code.

| Concern | Decision | Rationale |
|---|---|---|
| Queue type | Serial | Eliminates data races on `captureSession` without any `@synchronized` or `os_unfair_lock` overhead. |
| QoS | `.userInitiated` | AVFoundation is latency-sensitive; `.background` risks frame drops on thermal-throttled devices. |
| Uniqueness | UUID suffix in label | Multiple `CameraSession` instances get distinct queue labels in Instruments/lldb. |

`start()` and `stop()` use `sessionQueue.async`, so the caller returns
immediately and the session changes asynchronously. They are safe to call from
**any** thread including the main thread, a URLSession completion handler, or a
Metal render thread.

---

## 2. Format Selection — Why Not `sessionPreset`?

Setting `AVCaptureSession.sessionPreset` is the "easy" path, but it has subtle failure modes:

1. **Silent downgrade.** If you set `.hd4K3840x2160` on a device that does not
   support it, the OS silently falls back to a lesser format. There is no
   notification, exception, or delegate callback.
2. **FPS is invisible.** A preset says nothing about frame rate. You can set a
   preset and then find `activeVideoMaxFrameDuration` restricted to 30 fps even
   though you wanted 60.
3. **`inputPriority` conflicts.** Some slow-motion or depth-data features only
   activate when you own format selection (`.inputPriority`). Mixing preset
   selection with format-level configuration produces undefined behaviour.

`configure(resolution:fps:)` therefore uses **format iteration**:

```swift
device.formats.first { format in
    let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
    guard dims.width == targetWidth, dims.height == targetHeight else { return false }
    return format.videoSupportedFrameRateRanges.contains {
        $0.minFrameRate <= fps64 && fps64 <= $0.maxFrameRate
    }
}
```

If no format satisfies **both** constraints simultaneously the method throws
`CameraSessionError.unsupportedFormat` — the caller gets a clear, actionable
error rather than a silently degraded stream.

---

## 3. Delegate Queue Contract

The delegate queue is captured at `init` time and stored as a constant. Frame delivery
always ends with:

```swift
delegateQueue.async { [weak self] in
    delegate.cameraSession(self, didOutputPixelBuffer: buffer, timestamp: timestamp)
}
```

This means:
- The caller never needs a `DispatchQueue.main.async { }` wrapper for UI updates.
- Passing a dedicated serial queue is safe and efficient for ML/Vision pipelines
  that should not run on the main thread.
- `nil` defaults to `DispatchQueue.main`, which is the safe choice for view-controller
  delegates that update UI on each frame.

---

## 4. The C Singleton — What it Breaks at Scale

The `camera_start()` / `camera_stop()` shim in `CameraShim.m` uses a
`dispatch_once` singleton. This works well for a single-camera, single-consumer
app. It **fails at scale** in the following ways:

### 4.1 — No multi-session support
`AVCaptureMultiCamSession` (iOS 13+, supported hardware only) can run two
cameras simultaneously. The singleton pattern has exactly one slot. A game
engine that needs front + back camera simultaneously would need to bypass the
shim entirely.

### 4.2 — No per-session configuration from C
Resolution and FPS are hard-coded to 1080p/30 in `camera_shared_session()`.
There is no `camera_configure(width, height, fps)` C function. A C++ plugin
that needs 720p/60 for performance cannot express that requirement.

### 4.3 — Single delegate
The singleton holds one `delegate` slot. If two subsystems (e.g., an AR engine
and a background frame recorder) both want pixel buffers, they must coordinate
externally via a fan-out proxy delegate, which is boilerplate the singleton was
supposed to eliminate.

### 4.4 — Singleton immortality
Once `camera_shared_session()` fires its `dispatch_once` block, the session is
never deallocated for the lifetime of the process. In a multi-tenant app
extension (e.g., a Share Extension running in-process), this leaks the camera
resource across extension invocations.

### 4.5 — Testing is blocked
Unit tests cannot inject a mock or stub because `camera_shared_session()` always
constructs a real `CameraSession`. On iOS simulator, `configure()` throws
`.noCameraAvailable` and `camera_start()` silently no-ops with a log line, but
there is no way to assert this or substitute test behaviour from C.

**Recommendation:** Replace with explicit opaque handle API:
```c
camera_handle_t camera_create(int width, int height, int fps);
void            camera_start(camera_handle_t);
void            camera_stop(camera_handle_t);
void            camera_destroy(camera_handle_t);
```

---

## 5. `dispatchPrecondition` vs `Thread.isMainThread`

`dispatchPrecondition(condition: .onQueue(q))` and `Thread.isMainThread` appear
interchangeable when guarding main-thread work, but they measure fundamentally
different things. `Thread.isMainThread` inspects the POSIX thread ID of the
currently executing thread and returns `true` whenever that thread happens to be
the process's main Mach thread — but GCD is permitted by the OS to *reuse* the
main thread to execute blocks from **non-main** queues as a performance
optimisation (this is sometimes called "thread promotion" or "queue hop
elision"). When that happens, `Thread.isMainThread` returns `true` inside a
block that was submitted to, say, a background serial queue, giving a false
positive and hiding a real queue-identity bug. `dispatchPrecondition`, by
contrast, compares the *dispatch queue* identity stored in GCD's thread-local
storage — the actual `DispatchQueue` object — not the underlying OS thread,
making it immune to the thread-reuse optimisation. A failed
`dispatchPrecondition` always indicates a genuine queue-contract violation
regardless of which OS thread GCD chose to execute on, whereas a passing
`Thread.isMainThread` check inside a background-queue block can lull you into
a false sense of correctness. This distinction matters most in unit tests where
you verify that a delegate fires on a *specific named queue*, and in production
code that enforces thread-safety contracts on internal state machines.

---

## 6. Known Limitations and Improvement Opportunities

| Area | Current State | Improvement |
|---|---|---|
| Multi-cam | Not supported | Adopt `AVCaptureMultiCamSession` with a factory that vends indexed session handles. |
| Torch / zoom | Not exposed | Expose `AVCaptureDevice.torchMode`, `videoZoomFactor` via dedicated setter methods. |
| Error recovery | None | Observe `AVCaptureSessionRuntimeErrorNotification` and attempt automatic restart with exponential back-off. |
| Privacy permission | Caller's responsibility | Add a `CameraSession.requestAccess() async throws` convenience on the public API. |
| Logging | `print()` | Replace with `os_log` or `Logger` (iOS 14+) for structured, filterable log streams. |
| Strict concurrency | Experimental flag | Adopt `@MainActor` / `Sendable` conformances when Swift 6 is the minimum toolchain. |
| C API handles | Singleton | Replace `camera_start()`/`camera_stop()` with opaque handle API (see §4 above). |
| Frame drop telemetry | Log only | Surface drop count via a `CameraSessionDelegate` method or a `Combine` publisher so the app can adapt quality dynamically. |
