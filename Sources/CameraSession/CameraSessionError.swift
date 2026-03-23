import Foundation

/// Errors that CameraSession can surface to callers.
public enum CameraSessionError: Error, CustomStringConvertible {

    /// No camera device was found that matches the requested characteristics.
    case noCameraAvailable

    /// The device was found but none of its `AVCaptureDevice.Format` entries satisfies
    /// the requested resolution *and* FPS combination simultaneously.
    case unsupportedFormat(resolution: String, fps: Int)

    /// The device could not be locked for configuration (another process holds it).
    case deviceLockFailed(underlyingError: Error)

    /// An input or output could not be added to the capture session.
    case sessionConfigurationFailed(reason: String)

    // MARK: - CustomStringConvertible

    public var description: String {
        switch self {
        case .noCameraAvailable:
            return "CameraSessionError: No suitable camera device is available on this platform."
        case let .unsupportedFormat(resolution, fps):
            return "CameraSessionError: No device format supports \(resolution) at \(fps) fps."
        case let .deviceLockFailed(error):
            return "CameraSessionError: Could not lock device for configuration – \(error.localizedDescription)"
        case let .sessionConfigurationFailed(reason):
            return "CameraSessionError: Session configuration failed – \(reason)"
        }
    }
}
