import AVFoundation
import CoreMedia
import CoreVideo

/// A reusable, UI-free camera capture module.
///
/// ## Threading model
/// `CameraSession` owns a **private serial background queue** (`sessionQueue`)
/// on which all AVFoundation interactions occur.  This matches Apple's recommended
/// pattern and ensures the main thread is never blocked by camera I/O.
///
/// `start()` and `stop()` are safe to call from **any** queue; they simply
/// schedule work onto `sessionQueue` without blocking the caller.
///
/// Delegate callbacks are dispatched on the queue supplied to `init(delegateQueue:)`,
/// defaulting to `DispatchQueue.main` when `nil` is passed.
///
/// ## Format selection
/// Rather than setting `AVCaptureSession.sessionPreset` and hoping the hardware
/// honours it, `configure(resolution:fps:)` **iterates `AVCaptureDevice.formats`**
/// to find a format whose media subtype encodes the requested resolution *and* whose
/// `videoSupportedFrameRateRanges` include the requested FPS.  This produces
/// deterministic behaviour across all device generations and throws
/// `CameraSessionError.unsupportedFormat` when the hardware cannot satisfy the request.
public final class CameraSession: NSObject {

    // -------------------------------------------------------------------------
    // MARK: - Public state
    // -------------------------------------------------------------------------

    /// The receiver of frame-ready callbacks.
    ///
    /// Held `weak` to prevent retain cycles when the owner also strongly holds
    /// the session (the typical pattern with view controllers).
    public weak var delegate: CameraSessionDelegate?

    // -------------------------------------------------------------------------
    // MARK: - Private state
    // -------------------------------------------------------------------------

    /// All AVFoundation calls run here.  Serial so we never need locks for
    /// session mutation; background so the main thread stays free.
    private let sessionQueue: DispatchQueue

    /// The queue on which delegate callbacks are delivered.
    private let delegateQueue: DispatchQueue

    /// The underlying capture session.  Created once; reconfigured as needed.
    private let captureSession = AVCaptureSession()

    /// The video data output that vends pixel buffers.
    private let videoOutput = AVCaptureVideoDataOutput()

    /// The camera device currently in use.  Set during `configure`.
    private var captureDevice: AVCaptureDevice?

    // -------------------------------------------------------------------------
    // MARK: - Init
    // -------------------------------------------------------------------------

    /// Creates a new `CameraSession`.
    ///
    /// - Parameter delegateQueue: The queue on which
    ///   `CameraSessionDelegate.cameraSession(_:didOutputPixelBuffer:timestamp:)`
    ///   will be called.  Pass `nil` to use `DispatchQueue.main` (the safe default
    ///   for UI-update delegates).
    public init(delegateQueue: DispatchQueue? = nil) {
        self.delegateQueue = delegateQueue ?? .main
        // Label follows reverse-DNS convention and embeds a UUID so multiple
        // CameraSession instances never share a queue label (useful in Instruments).
        self.sessionQueue = DispatchQueue(
            label: "com.camerasession.session-\(UUID().uuidString)",
            qos: .userInitiated
        )
        super.init()
    }

    // -------------------------------------------------------------------------
    // MARK: - Public API
    // -------------------------------------------------------------------------

    /// Configures the capture session for the requested resolution and frame rate.
    ///
    /// This method **must not be called** while the session is running.  Stop the
    /// session first, reconfigure, then restart.
    ///
    /// Unlike a simple `sessionPreset` assignment, this method iterates
    /// `AVCaptureDevice.formats` to guarantee the hardware can satisfy both the
    /// resolution *and* the FPS simultaneously before committing any changes.
    ///
    /// - Parameters:
    ///   - resolution: An `AVCaptureSession.Preset` that encodes the desired
    ///     resolution (e.g. `.hd1280x720`).  The preset's dimensions are extracted
    ///     and matched against device format dimensions.
    ///   - fps: The desired capture frame rate in frames per second.
    ///
    /// - Throws:
    ///   - `CameraSessionError.noCameraAvailable` – no back-facing camera found.
    ///   - `CameraSessionError.unsupportedFormat` – the device has no format that
    ///     simultaneously satisfies `resolution` and `fps`.
    ///   - `CameraSessionError.deviceLockFailed` – the device is held by another process.
    ///   - `CameraSessionError.sessionConfigurationFailed` – I/O wiring failed.
    public func configure(resolution: AVCaptureSession.Preset, fps: Int) throws {
        // Discover the back camera.  Using `.builtInWideAngleCamera` gives the
        // most predictable format list across all iPhone generations.
        guard let device = AVCaptureDevice.default(
            .builtInWideAngleCamera,
            for: .video,
            position: .back
        ) else {
            throw CameraSessionError.noCameraAvailable
        }

        // Resolve the pixel dimensions implied by the preset so we can match
        // against AVCaptureDevice.Format.formatDescription.
        let (targetWidth, targetHeight) = try dimensions(for: resolution)

        // ── Format selection ──────────────────────────────────────────────────
        // We iterate ALL formats on the device and pick the first one whose
        // dimensions and FPS ranges satisfy the caller's request.
        //
        // Why not just set sessionPreset?
        //   • sessionPreset is a *hint*; the OS may silently downgrade it when
        //     another constraint (e.g., slow-motion) is active.
        //   • sessionPreset does not let you verify FPS capability before
        //     committing—format iteration does.
        //   • Format iteration is the only approach that lets us throw a
        //     descriptive error rather than silently giving the wrong result.
        let fps64 = Float64(fps)
        guard let matchedFormat = device.formats.first(where: { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width == targetWidth, dims.height == targetHeight else { return false }
            return format.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= fps64 && fps64 <= range.maxFrameRate
            }
        }) else {
            throw CameraSessionError.unsupportedFormat(
                resolution: "\(targetWidth)×\(targetHeight)",
                fps: fps
            )
        }

        // ── Lock device and apply format + FPS ────────────────────────────────
        do {
            try device.lockForConfiguration()
        } catch {
            throw CameraSessionError.deviceLockFailed(underlyingError: error)
        }
        device.activeFormat = matchedFormat
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.unlockForConfiguration()

        // ── Wire the capture graph ─────────────────────────────────────────────
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        // Remove stale inputs/outputs from a previous configure() call.
        captureSession.inputs.forEach { captureSession.removeInput($0) }
        captureSession.outputs.forEach { captureSession.removeOutput($0) }

        // We set `automaticallyConfiguresCaptureDeviceForWideColor = false` so
        // we stay in full control of the device format we just carefully selected.
        captureSession.automaticallyConfiguresCaptureDeviceForWideColor = false

        // sessionPreset must be .inputPriority when we manage the format ourselves;
        // otherwise AVFoundation may override activeFormat on commitConfiguration.
        captureSession.sessionPreset = .inputPriority

        guard let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else {
            throw CameraSessionError.sessionConfigurationFailed(
                reason: "Could not create or add AVCaptureDeviceInput for \(device.localizedName)"
            )
        }
        captureSession.addInput(input)

        // Pixel format biOS 420f gives the widest ML/Vision compatibility.
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        // Drop frames rather than queue them—avoids unbounded memory growth under load.
        videoOutput.alwaysDiscardsLateVideoFrames = true

        // The sample-buffer delegate is called on sessionQueue so AVFoundation
        // never needs to cross to another thread for delivery.
        videoOutput.setSampleBufferDelegate(self, queue: sessionQueue)

        guard captureSession.canAddOutput(videoOutput) else {
            throw CameraSessionError.sessionConfigurationFailed(
                reason: "Could not add AVCaptureVideoDataOutput to session"
            )
        }
        captureSession.addOutput(videoOutput)

        self.captureDevice = device
    }

    /// Starts the capture session.
    ///
    /// Safe to call from any queue.  Returns immediately; the session starts
    /// asynchronously on the internal session queue.  Calling `start()` on an
    /// already-running session is a no-op (AVFoundation guards this).
    public func start() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.captureSession.isRunning else { return }
            self.captureSession.startRunning()
        }
    }

    /// Stops the capture session.
    ///
    /// Safe to call from any queue.  Returns immediately; the session stops
    /// asynchronously on the internal session queue.  Calling `stop()` on an
    /// already-stopped session is a no-op.
    public func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.captureSession.isRunning else { return }
            self.captureSession.stopRunning()
        }
    }

    // -------------------------------------------------------------------------
    // MARK: - Internal test helpers
    // -------------------------------------------------------------------------

    /// Synthesises a minimal pixel buffer and fires the delegate callback on
    /// `delegateQueue`.
    ///
    /// - Important: This method is `internal`, not `public`. It exists solely to
    ///   support XCTest via `@testable import CameraSession`.  It is **never**
    ///   part of the public API and must not be called from production code.
    ///
    /// The pixel buffer is a 16×16 YpCbCr 4:2:0 buffer—the smallest valid size
    /// that AVFoundation/Core Video will allocate without error.
    func simulateFrameDelivery() {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            16, 16,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard let buffer = pixelBuffer else { return }
        let timestamp = CMTime(value: 1, timescale: 600)
        delegateQueue.async { [weak self] in
            guard let self, let delegate = self.delegate else { return }
            delegate.cameraSession(self, didOutputPixelBuffer: buffer, timestamp: timestamp)
        }
    }

    // -------------------------------------------------------------------------
    // MARK: - Private helpers
    // -------------------------------------------------------------------------

    /// Extracts the pixel dimensions encoded in an `AVCaptureSession.Preset`.
    ///
    /// AVFoundation does not expose a public API to convert a preset to
    /// dimensions, so we use a switch.  `inputPriority` has no inherent
    /// dimensions and is therefore excluded—callers should use `.inputPriority`
    /// only when they own format selection themselves (which is exactly what
    /// `configure(resolution:fps:)` does).
    private func dimensions(for preset: AVCaptureSession.Preset) throws -> (width: Int32, height: Int32) {
        switch preset {
        case .photo:                         return (4032, 3024) // approximate max for wide camera
        case .high:                          return (1920, 1080)
        case .medium:                        return (480,  360)
        case .low:                           return (192,  144)
        case .hd1280x720:                    return (1280, 720)
        case .hd1920x1080:                   return (1920, 1080)
        case .hd4K3840x2160:                 return (3840, 2160)
        case .iFrame960x540:                 return (960,  540)
        case .iFrame1280x720:                return (1280, 720)
        case .vga640x480:                    return (640,  480)
        case .cif352x288:                    return (352,  288)
        default:
            throw CameraSessionError.sessionConfigurationFailed(
                reason: "Preset '\(preset.rawValue)' does not map to known pixel dimensions"
            )
        }
    }
}

// =============================================================================
// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate
// =============================================================================

extension CameraSession: AVCaptureVideoDataOutputSampleBufferDelegate {

    /// Called by AVFoundation on `sessionQueue` for every captured frame.
    ///
    /// We extract the `CVPixelBuffer` and `CMTime` from the sample buffer and
    /// re-dispatch to `delegateQueue` so the caller's callback always runs on
    /// the queue it declared at init time—regardless of which internal queue
    /// AVFoundation uses for delivery.
    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard
            let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        // Capture `self` weakly to prevent the session from being kept alive
        // solely because a pending dispatch block holds a strong reference.
        delegateQueue.async { [weak self] in
            guard let self, let delegate = self.delegate else { return }
            delegate.cameraSession(self, didOutputPixelBuffer: pixelBuffer, timestamp: timestamp)
        }
    }

    /// Called when a frame is dropped because `alwaysDiscardsLateVideoFrames` is set.
    /// Logging here can help diagnose processing bottlenecks.
    public func captureOutput(
        _ output: AVCaptureOutput,
        didDrop sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        var mode: CMAttachmentMode = 0
        guard let reason = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
            attachmentModeOut: &mode
        ) else { return }
        // In production you would route this to your logging subsystem.
        print("[CameraSession] ⚠️ Frame dropped – reason: \(reason)")
    }
}
