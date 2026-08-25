import XCTest
import AVFoundation
import simd
@testable import AIMeasureDemo

@MainActor
final class DeviceCapabilitySmokeTests: XCTestCase {
    func testProDeviceExposesCameraMultiCamAndDepthCapabilities() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("仅在连接的 iPhone Pro 真机上执行。")
        #else
        let probe = CapabilityProbe(automaticallyProbe: false)
        probe.probe()

        XCTAssertFalse(
            probe.report.physicalCameras.isEmpty,
            "至少应发现一枚后置物理相机。"
        )
        XCTAssertTrue(
            probe.report.multiCam.isSupported,
            "iPhone Pro 应支持 AVCaptureMultiCamSession。"
        )
        XCTAssertTrue(
            probe.report.multiCam.hasUsableDeviceSet,
            "应至少发现一组后置 MultiCam 组合。"
        )
        XCTAssertTrue(
            probe.report.arKit.hasLiDARFeatures || probe.report.hasAVFoundationLiDARDevice,
            "iPhone Pro 应通过 ARKit 或 AVFoundation 暴露 LiDAR 相关能力。"
        )
        XCTAssertTrue(
            probe.report.arKit.isSceneDepthSupported,
            "LiDAR 空间测量要求 ARKit Scene Depth。"
        )

        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInWideAngleCamera,
                .builtInUltraWideCamera,
                .builtInTelephotoCamera
            ],
            mediaType: .video,
            position: .back
        )
        let physicalPairs = discoverySession.supportedMultiCamDeviceSets.flatMap { deviceSet in
            let devices = Array(deviceSet)
            guard devices.count >= 2 else { return [(AVCaptureDevice, AVCaptureDevice)]() }
            return devices.indices.flatMap { firstIndex in
                devices.indices.compactMap { secondIndex in
                    guard firstIndex < secondIndex else { return nil }
                    return (devices[firstIndex], devices[secondIndex])
                }
            }
        }
        let extrinsicData = physicalPairs.lazy.compactMap { pair in
            AVCaptureDevice.extrinsicMatrix(from: pair.0, to: pair.1)
        }.first

        XCTAssertEqual(
            try XCTUnwrap(extrinsicData).count,
            MemoryLayout<matrix_float4x3>.size,
            "至少一组可用后摄应提供 SIMD 对齐的工厂物理外参。"
        )
        #endif
    }

    func testMultiCamActuallyDeliversSynchronizedFramesAndCalibration() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("仅在连接的 iPhone Pro 真机上执行。")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw XCTSkip("需要先在 Demo 中授予相机权限。")
        }

        let controller = MultiCamExperimentController()
        controller.start()

        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let error = controller.error {
                await controller.stopAndWait()
                XCTFail("双摄会话启动失败：\(error.localizedDescription)")
                return
            }

            let diagnostics = controller.diagnostics
            if diagnostics.synchronizedPairCount > 0,
               diagnostics.calibrationFoundationReady,
               let baseline = diagnostics.baselineMillimeters {
                let timestampSkew = diagnostics.lastTimestampSkewMilliseconds ?? .infinity
                await controller.stopAndWait()
                XCTAssertTrue(
                    diagnostics.usesSynchronizedVirtualDevice,
                    "立体测量必须使用虚拟后摄的 constituent ports，不能退回两个独立物理输入。"
                )
                XCTAssertGreaterThan(
                    diagnostics.collectionsWithBothOutputs,
                    0,
                    "同步集合必须至少一次同时包含两路 constituent 输出。"
                )
                XCTAssertGreaterThan(baseline, 1, "物理基线必须为正且有实际量级。")
                XCTAssertLessThan(baseline, 100, "手机后摄基线不应超过 100 mm。")
                XCTAssertLessThan(
                    timestampSkew,
                    5,
                    "同步输出的时间戳差不应超过 5 ms。"
                )
                return
            }

            try await Task.sleep(for: .milliseconds(100))
        }

        let finalDiagnostics = controller.diagnostics
        await controller.stopAndWait()
        XCTFail("8 秒内未同时得到同步帧、两路逐帧内参和工厂外参：\(finalDiagnostics)")
        #endif
    }
}
