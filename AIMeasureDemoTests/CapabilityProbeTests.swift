import AVFoundation
import XCTest
@testable import AIMeasureDemo

@MainActor
final class CapabilityProbeTests: XCTestCase {
    func testEmptyReportContainsNoHardwareClaims() {
        let report = CapabilityProbe.Report.empty

        XCTAssertNil(report.generatedAt)
        XCTAssertTrue(report.cameras.isEmpty)
        XCTAssertTrue(report.physicalCameras.isEmpty)
        XCTAssertTrue(report.virtualCameras.isEmpty)
        XCTAssertFalse(report.multiCam.hasUsableDeviceSet)
        XCTAssertFalse(report.arKit.hasLiDARFeatures)
        XCTAssertFalse(report.hasAVFoundationLiDARDevice)
    }

    func testReportSeparatesPhysicalAndVirtualCameras() {
        let wide = makeCamera(
            id: "wide",
            name: "Wide Camera",
            type: .builtInWideAngleCamera,
            kind: .physical
        )
        let triple = makeCamera(
            id: "triple",
            name: "Triple Camera",
            type: .builtInTripleCamera,
            kind: .virtual
        )

        let report = makeReport(cameras: [wide, triple])

        XCTAssertEqual(report.physicalCameras.map(\.id), ["wide"])
        XCTAssertEqual(report.virtualCameras.map(\.id), ["triple"])
    }

    func testDepthAndLiDARComputedPropertiesUseStructuredValues() {
        let depthFormat = CapabilityProbe.DepthFormatCapability(
            id: "depth",
            width: 640,
            height: 480,
            pixelFormat: "fdep",
            frameRateRanges: [
                .init(minimum: 15, maximum: 30)
            ]
        )
        let videoFormat = CapabilityProbe.CameraFormatCapability(
            id: "video",
            width: 1920,
            height: 1080,
            mediaSubType: "420f",
            fieldOfViewDegrees: 60,
            isVideoBinned: false,
            frameRateRanges: [.init(minimum: 30, maximum: 60)],
            depthFormats: [depthFormat]
        )
        let lidar = makeCamera(
            id: "lidar",
            name: "LiDAR",
            type: .builtInLiDARDepthCamera,
            kind: .physical,
            formats: [videoFormat]
        )
        let report = makeReport(cameras: [lidar])

        XCTAssertTrue(lidar.supportsDepth)
        XCTAssertEqual(lidar.depthFormatCount, 1)
        XCTAssertEqual(videoFormat.resolutionText, "1920 × 1080")
        XCTAssertEqual(depthFormat.resolutionText, "640 × 480")
        XCTAssertTrue(report.hasAVFoundationLiDARDevice)
    }

    func testMultiCamAndARKitFlagsAreDerivedWithoutProbingDevice() {
        let set = CapabilityProbe.MultiCamDeviceSetCapability(
            id: "wide+ultra",
            deviceIDs: ["wide", "ultra"],
            deviceNames: ["Wide", "Ultra Wide"]
        )
        let multiCam = CapabilityProbe.MultiCamCapability(
            isSupported: true,
            supportedDeviceSets: [set]
        )
        let arKit = CapabilityProbe.ARKitCapability(
            isWorldTrackingSupported: true,
            isSceneDepthSupported: true,
            isSmoothedSceneDepthSupported: false,
            isMeshSupported: false,
            isMeshWithClassificationSupported: false
        )

        XCTAssertTrue(multiCam.hasUsableDeviceSet)
        XCTAssertEqual(set.displayName, "Wide + Ultra Wide")
        XCTAssertTrue(arKit.hasLiDARFeatures)
    }

    private func makeCamera(
        id: String,
        name: String,
        type: AVCaptureDevice.DeviceType,
        kind: CapabilityProbe.CameraKind,
        formats: [CapabilityProbe.CameraFormatCapability] = []
    ) -> CapabilityProbe.CameraCapability {
        CapabilityProbe.CameraCapability(
            id: id,
            name: name,
            deviceType: type.rawValue,
            deviceTypeDisplayName: name,
            kind: kind,
            constituentDeviceIDs: [],
            constituentDeviceNames: [],
            minimumZoomFactor: 1,
            maximumZoomFactor: 1,
            hasFlash: false,
            hasTorch: false,
            formats: formats
        )
    }

    private func makeReport(
        cameras: [CapabilityProbe.CameraCapability]
    ) -> CapabilityProbe.Report {
        CapabilityProbe.Report(
            generatedAt: Date(timeIntervalSince1970: 1),
            cameraAuthorization: .authorized,
            cameras: cameras,
            multiCam: .init(isSupported: false, supportedDeviceSets: []),
            arKit: .init(
                isWorldTrackingSupported: false,
                isSceneDepthSupported: false,
                isSmoothedSceneDepthSupported: false,
                isMeshSupported: false,
                isMeshWithClassificationSupported: false
            )
        )
    }
}
