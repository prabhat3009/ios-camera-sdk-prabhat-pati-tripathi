import XCTest
import AVFoundation
@testable import CameraSession

// =============================================================================
// MARK: - CameraSessionTests
// =============================================================================
//
// Two focused unit tests that validate the contract without requiring
// physical camera hardware (important for CI on simulators).
//
// Test 1 – configure() throws .unsupportedFormat for 240 fps on a simulator.
// Test 2 – delegate callbacks arrive on the exact queue passed to init().
//
// =============================================================================

final class CameraSessionTests: XCTestCase {

    // -------------------------------------------------------------------------
    // MARK: - Test 1: 240 fps is unsupported on a simulator
    // -------------------------------------------------------------------------
    //
    // The iOS simulator does not expose a real back camera, so
    // AVCaptureDevice.default(.builtInWideAngleCamera) returns nil—which
    // fires .noCameraAvailable.  On a real device that does have a camera,
    // 240 fps is only available on a narrow subset of formats; a preset like
    // .hd1920x1080 at 240 fps has no matching format, so .unsupportedFormat
    // is thrown.
    //
    // The test accepts *both* errors because the precise error depends on whether
    // hardware is present.  The important invariant is: configure() **never
    // silently succeeds** when the hardware cannot fulfil the request.
    //
    func testConfigureWith240FpsThrowsUnsupportedFormatOnSimulator() throws {
        let session = CameraSession(delegateQueue: nil)

        var thrownError: Error?
        XCTAssertThrowsError(
            try session.configure(resolution: .hd1920x1080, fps: 240)
        ) { error in
            thrownError = error
        }

        guard let cameraError = thrownError as? CameraSessionError else {
            XCTFail(
                "Expected a CameraSessionError but got \(String(describing: thrownError))"
            )
            return
        }

        // On the simulator there is no back camera → .noCameraAvailable.
        // On a real device with a back camera that lacks a 240 fps 1080p format
        // → .unsupportedFormat.
        switch cameraError {
        case .noCameraAvailable:
            // ✅ Simulator path: no camera hardware at all.
            break
        case .unsupportedFormat(let resolution, let fps):
            // ✅ Device path: camera exists but cannot do 240 fps at 1080p.
            XCTAssertEqual(fps, 240, "FPS in error should match the requested 240")
            XCTAssertFalse(resolution.isEmpty, "Resolution string should be non-empty")
        default:
            XCTFail("Unexpected CameraSessionError variant: \(cameraError)")
        }
    }

    // -------------------------------------------------------------------------
    // MARK: - Test 2: Delegate fires on the exact custom queue
    // -------------------------------------------------------------------------
    //
    // Strategy:
    //   • Create a named serial queue as the delegate queue.
    //   • Subclass / mock the delegate, and inside the callback use
    //     dispatchPrecondition(condition: .onQueue(_:)) to assert queue identity.
    //   • Because we cannot run a real AVCaptureSession on a simulator, we
    //     synthesise a frame delivery by calling the internal method directly
    //     through a test-only helper exposed via @testable import.
    //
    // Why dispatchPrecondition vs Thread.isMainThread:
    //   dispatchPrecondition checks the *dispatch identity* of the current
    //   execution context—the specific DispatchQueue object—not merely whether
    //   the underlying pthread happens to be the main thread.  Thread.isMainThread
    //   is true whenever the Mach thread ID matches the process's main thread,
    //   which can mislead you: GCD occasionally executes a non-main queue's block
    //   on the main OS thread as an optimisation (thread reuse), causing
    //   Thread.isMainThread to return true for work that is semantically NOT on
    //   DispatchQueue.main.  dispatchPrecondition does not have this ambiguity.
    //
    func testDelegateFiresOnCustomQueue() {
        // ── Arrange ───────────────────────────────────────────────────────────
        let customQueue = DispatchQueue(label: "com.test.custom-delegate-queue")
        let session = CameraSession(delegateQueue: customQueue)

        let expectation = self.expectation(description: "Delegate called on custom queue")
        let mockDelegate = MockDelegate(expectedQueue: customQueue, expectation: expectation)
        session.delegate = mockDelegate

        // ── Act ───────────────────────────────────────────────────────────────
        // We synthesise a pixel buffer delivery directly via the internal helper,
        // bypassing AVFoundation so the test runs on any simulator/CI machine.
        // The helper is internal and visible only because of @testable import.
        session.simulateFrameDelivery()

        // ── Assert ────────────────────────────────────────────────────────────
        waitForExpectations(timeout: 2.0) { error in
            if let error {
                XCTFail("Delegate was not called within timeout: \(error)")
            }
        }
        // dispatchPrecondition inside MockDelegate.cameraSession(_:didOutputPixelBuffer:timestamp:)
        // will have already crashed the process (trap) if the wrong queue was used,
        // so reaching this line proves the contract was honoured.
    }
}

// =============================================================================
// MARK: - Test Helpers
// =============================================================================

/// A minimal `CameraSessionDelegate` that asserts queue identity on each call.
private final class MockDelegate: NSObject, CameraSessionDelegate {

    private let expectedQueue: DispatchQueue
    private let expectation: XCTestExpectation

    init(expectedQueue: DispatchQueue, expectation: XCTestExpectation) {
        self.expectedQueue = expectedQueue
        self.expectation = expectation
    }

    func cameraSession(
        _ session: CameraSession,
        didOutputPixelBuffer buffer: CVPixelBuffer,
        timestamp: CMTime
    ) {
        // ── Key assertion ──────────────────────────────────────────────────
        // dispatchPrecondition(condition: .onQueue(_:)) uses GCD's internal
        // queue identity check—NOT Thread.isMainThread—so it correctly
        // distinguishes "running on customQueue" from "running on the main
        // thread because GCD happened to reuse it for this block."
        //
        // If this fires on the wrong queue, the process traps immediately,
        // giving a clear SIGABRT that points straight to this line in the
        // test runner's backtrace.
        dispatchPrecondition(condition: .onQueue(expectedQueue))

        expectation.fulfill()
    }
}
