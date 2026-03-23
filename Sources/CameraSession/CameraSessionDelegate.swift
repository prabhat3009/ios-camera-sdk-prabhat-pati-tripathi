import AVFoundation
import CoreMedia
import CoreVideo

/// Receives pixel-buffer callbacks from a running `CameraSession`.
///
/// All delegate methods are dispatched on the queue supplied to
/// `CameraSession.init(delegateQueue:)`, defaulting to `DispatchQueue.main`
/// when `nil` is passed.  The implementor therefore never needs to marshal
/// back to any particular queue itself—the contract is guaranteed by the session.
///
/// - Important: The protocol is declared as `AnyObject` so that `CameraSession`
///   can hold a `weak` reference to it, preventing retain cycles when the owner
///   (e.g. a view controller) also strongly holds the session.
public protocol CameraSessionDelegate: AnyObject {

    /// Called once per captured video frame.
    ///
    /// - Parameters:
    ///   - session:   The session that produced the frame.
    ///   - buffer:    A `CVPixelBuffer` containing the raw frame data.
    ///                Retain it if you need to use it outside this callback.
    ///   - timestamp: The presentation timestamp of the frame in the device's
    ///                clock domain, usable for A/V synchronization.
    func cameraSession(
        _ session: CameraSession,
        didOutputPixelBuffer buffer: CVPixelBuffer,
        timestamp: CMTime
    )
}
