import AVFoundation
import XCTest
@testable import AIMeasureDemo

@MainActor
final class SingleCameraDeviceTests: XCTestCase {
    func testSingleCameraFocusZoomAndPhotoCaptureOnDevice() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("仅在连接的 iPhone 真机上执行。")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw XCTSkip("需要先在已安装的应用中允许相机权限。")
        }

        let controller = CameraController()
        controller.start()

        let startDeadline = Date().addingTimeInterval(8)
        while !controller.isRunning, controller.error == nil, Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNil(controller.error)
        XCTAssertTrue(controller.isRunning, "单摄应在 8 秒内启动。")

        controller.focus(at: CGPoint(x: 0.3, y: 0.4))
        controller.setZoomFactor(2)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertGreaterThan(controller.zoomFactor, 1.5)

        let captureStarted = ProcessInfo.processInfo.systemUptime
        controller.capturePhoto()
        let captureDeadline = Date().addingTimeInterval(8)
        while controller.capturedImage == nil,
              controller.error == nil,
              Date() < captureDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let captureDuration = ProcessInfo.processInfo.systemUptime - captureStarted

        let image = try XCTUnwrap(controller.capturedImage)
        let cgImage = try XCTUnwrap(image.cgImage)
        XCTAssertLessThanOrEqual(max(cgImage.width, cgImage.height), 2_048)
        XCTAssertLessThan(captureDuration, 8, "拍照和限尺寸解码不应出现 8 秒以上卡顿。")

        await controller.stopAndWait()
        #endif
    }
}
