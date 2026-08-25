import ARKit
import AVFoundation
import Combine
import CoreMedia
import Foundation

/// Collects the camera and ARKit capabilities that matter to the measurement demo.
///
/// `report` only contains value types, so a SwiftUI view can render it without
/// retaining any `AVCaptureDevice` instances.
@MainActor
final class CapabilityProbe: ObservableObject {
    enum CameraKind: String, Equatable {
        case physical
        case virtual

        var displayName: String {
            switch self {
            case .physical: "物理相机"
            case .virtual: "虚拟组合相机"
            }
        }
    }

    enum CameraAuthorization: String, Equatable {
        case notDetermined
        case authorized
        case denied
        case restricted
        case unknown

        var displayName: String {
            switch self {
            case .notDetermined: "尚未询问"
            case .authorized: "已授权"
            case .denied: "已拒绝"
            case .restricted: "受系统限制"
            case .unknown: "未知"
            }
        }
    }

    struct FrameRateRangeCapability: Equatable, Identifiable {
        let minimum: Double
        let maximum: Double

        var id: String { "\(minimum)-\(maximum)" }
        var displayName: String { String(format: "%.0f–%.0f fps", minimum, maximum) }
    }

    struct DepthFormatCapability: Equatable, Identifiable {
        let id: String
        let width: Int32
        let height: Int32
        let pixelFormat: String
        let frameRateRanges: [FrameRateRangeCapability]

        var resolutionText: String { "\(width) × \(height)" }
    }

    struct CameraFormatCapability: Equatable, Identifiable {
        let id: String
        let width: Int32
        let height: Int32
        let mediaSubType: String
        let fieldOfViewDegrees: Float
        let isVideoBinned: Bool
        let frameRateRanges: [FrameRateRangeCapability]
        let depthFormats: [DepthFormatCapability]

        var resolutionText: String { "\(width) × \(height)" }
        var supportsDepth: Bool { !depthFormats.isEmpty }
    }

    struct CameraCapability: Equatable, Identifiable {
        let id: String
        let name: String
        let deviceType: String
        let deviceTypeDisplayName: String
        let kind: CameraKind
        let constituentDeviceIDs: [String]
        let constituentDeviceNames: [String]
        let minimumZoomFactor: Double
        let maximumZoomFactor: Double
        let hasFlash: Bool
        let hasTorch: Bool
        let formats: [CameraFormatCapability]

        var formatCount: Int { formats.count }
        var depthFormatCount: Int {
            formats.reduce(into: 0) { count, format in
                count += format.depthFormats.count
            }
        }
        var supportsDepth: Bool { depthFormatCount > 0 }
    }

    struct MultiCamDeviceSetCapability: Equatable, Identifiable {
        let id: String
        let deviceIDs: [String]
        let deviceNames: [String]

        var displayName: String { deviceNames.joined(separator: " + ") }
    }

    struct MultiCamCapability: Equatable {
        let isSupported: Bool
        let supportedDeviceSets: [MultiCamDeviceSetCapability]

        var hasUsableDeviceSet: Bool { isSupported && !supportedDeviceSets.isEmpty }
    }

    struct ARKitCapability: Equatable {
        let isWorldTrackingSupported: Bool
        let isSceneDepthSupported: Bool
        let isSmoothedSceneDepthSupported: Bool
        let isMeshSupported: Bool
        let isMeshWithClassificationSupported: Bool

        /// ARKit scene depth and mesh reconstruction are the useful LiDAR signals
        /// for this demo. This is deliberately separate from finding an AVFoundation
        /// LiDAR depth device.
        var hasLiDARFeatures: Bool {
            isSceneDepthSupported || isSmoothedSceneDepthSupported || isMeshSupported
        }
    }

    struct Report: Equatable {
        let generatedAt: Date?
        let cameraAuthorization: CameraAuthorization
        let cameras: [CameraCapability]
        let multiCam: MultiCamCapability
        let arKit: ARKitCapability

        static let empty = Report(
            generatedAt: nil,
            cameraAuthorization: .notDetermined,
            cameras: [],
            multiCam: MultiCamCapability(isSupported: false, supportedDeviceSets: []),
            arKit: ARKitCapability(
                isWorldTrackingSupported: false,
                isSceneDepthSupported: false,
                isSmoothedSceneDepthSupported: false,
                isMeshSupported: false,
                isMeshWithClassificationSupported: false
            )
        )

        var physicalCameras: [CameraCapability] {
            cameras.filter { $0.kind == .physical }
        }

        var virtualCameras: [CameraCapability] {
            cameras.filter { $0.kind == .virtual }
        }

        var hasAVFoundationLiDARDevice: Bool {
            cameras.contains { $0.deviceType == AVCaptureDevice.DeviceType.builtInLiDARDepthCamera.rawValue }
        }
    }

    @Published private(set) var report: Report = .empty
    @Published private(set) var isProbing = false
    @Published private(set) var lastErrorMessage: String?

    init(automaticallyProbe: Bool = true) {
        if automaticallyProbe {
            probe()
        }
    }

    /// Re-runs the probe. This is useful after the user returns from Settings and
    /// changes camera permission.
    func probe() {
        isProbing = true
        lastErrorMessage = nil

        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.rearCameraDeviceTypes,
            mediaType: .video,
            position: .back
        )

        let devices = Self.uniqueDevices(discoverySession.devices)
        let cameras = devices
            .map(Self.makeCameraCapability)
            .sorted {
                if $0.kind != $1.kind { return $0.kind == .physical }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }

        let deviceSets = discoverySession.supportedMultiCamDeviceSets
            .map(Self.makeMultiCamSetCapability)
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }

        report = Report(
            generatedAt: Date(),
            cameraAuthorization: Self.cameraAuthorization(),
            cameras: cameras,
            multiCam: MultiCamCapability(
                isSupported: AVCaptureMultiCamSession.isMultiCamSupported,
                supportedDeviceSets: deviceSets
            ),
            arKit: Self.makeARKitCapability()
        )

        isProbing = false
    }

    private static let rearCameraDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera,
        .builtInUltraWideCamera,
        .builtInTelephotoCamera,
        .builtInDualCamera,
        .builtInDualWideCamera,
        .builtInTripleCamera,
        .builtInLiDARDepthCamera
    ]

    private static func uniqueDevices(_ devices: [AVCaptureDevice]) -> [AVCaptureDevice] {
        var seen = Set<String>()
        return devices.filter { seen.insert($0.uniqueID).inserted }
    }

    private static func makeCameraCapability(_ device: AVCaptureDevice) -> CameraCapability {
        let formats = device.formats.enumerated().map { index, format in
            makeCameraFormatCapability(format, deviceID: device.uniqueID, index: index)
        }

        return CameraCapability(
            id: device.uniqueID,
            name: device.localizedName,
            deviceType: device.deviceType.rawValue,
            deviceTypeDisplayName: displayName(for: device.deviceType),
            kind: device.isVirtualDevice ? .virtual : .physical,
            constituentDeviceIDs: device.constituentDevices.map(\.uniqueID).sorted(),
            constituentDeviceNames: device.constituentDevices.map(\.localizedName).sorted(),
            minimumZoomFactor: Double(device.minAvailableVideoZoomFactor),
            maximumZoomFactor: Double(device.maxAvailableVideoZoomFactor),
            hasFlash: device.hasFlash,
            hasTorch: device.hasTorch,
            formats: formats
        )
    }

    private static func makeCameraFormatCapability(
        _ format: AVCaptureDevice.Format,
        deviceID: String,
        index: Int
    ) -> CameraFormatCapability {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        let depthFormats = format.supportedDepthDataFormats.enumerated().map { depthIndex, depthFormat in
            makeDepthFormatCapability(
                depthFormat,
                id: "\(deviceID)-format-\(index)-depth-\(depthIndex)"
            )
        }

        return CameraFormatCapability(
            id: "\(deviceID)-format-\(index)",
            width: dimensions.width,
            height: dimensions.height,
            mediaSubType: fourCCString(subtype),
            fieldOfViewDegrees: format.videoFieldOfView,
            isVideoBinned: format.isVideoBinned,
            frameRateRanges: makeFrameRateRanges(format.videoSupportedFrameRateRanges),
            depthFormats: depthFormats
        )
    }

    private static func makeDepthFormatCapability(
        _ format: AVCaptureDevice.Format,
        id: String
    ) -> DepthFormatCapability {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)

        return DepthFormatCapability(
            id: id,
            width: dimensions.width,
            height: dimensions.height,
            pixelFormat: fourCCString(subtype),
            frameRateRanges: makeFrameRateRanges(format.videoSupportedFrameRateRanges)
        )
    }

    private static func makeFrameRateRanges(
        _ ranges: [AVFrameRateRange]
    ) -> [FrameRateRangeCapability] {
        ranges.map {
            FrameRateRangeCapability(minimum: $0.minFrameRate, maximum: $0.maxFrameRate)
        }
    }

    private static func makeMultiCamSetCapability(
        _ devices: Set<AVCaptureDevice>
    ) -> MultiCamDeviceSetCapability {
        let sortedDevices = devices.sorted {
            $0.localizedName.localizedStandardCompare($1.localizedName) == .orderedAscending
        }
        let ids = sortedDevices.map(\.uniqueID)

        return MultiCamDeviceSetCapability(
            id: ids.sorted().joined(separator: "+"),
            deviceIDs: ids,
            deviceNames: sortedDevices.map(\.localizedName)
        )
    }

    private static func makeARKitCapability() -> ARKitCapability {
        let worldTrackingSupported = ARWorldTrackingConfiguration.isSupported

        return ARKitCapability(
            isWorldTrackingSupported: worldTrackingSupported,
            isSceneDepthSupported: worldTrackingSupported
                && ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
            isSmoothedSceneDepthSupported: worldTrackingSupported
                && ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth),
            isMeshSupported: worldTrackingSupported
                && ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh),
            isMeshWithClassificationSupported: worldTrackingSupported
                && ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
        )
    }

    private static func cameraAuthorization() -> CameraAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: .notDetermined
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .unknown
        }
    }

    private static func displayName(for type: AVCaptureDevice.DeviceType) -> String {
        switch type {
        case .builtInWideAngleCamera: "广角"
        case .builtInUltraWideCamera: "超广角"
        case .builtInTelephotoCamera: "长焦"
        case .builtInDualCamera: "双摄组合"
        case .builtInDualWideCamera: "广角双摄组合"
        case .builtInTripleCamera: "三摄组合"
        case .builtInLiDARDepthCamera: "LiDAR 深度相机"
        default: type.rawValue
        }
    }

    private static func fourCCString(_ value: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff)
        ]
        let printable = bytes.allSatisfy { (32...126).contains($0) }
        return printable
            ? String(bytes: bytes, encoding: .ascii) ?? String(format: "0x%08X", value)
            : String(format: "0x%08X", value)
    }
}
