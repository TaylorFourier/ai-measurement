@preconcurrency import AVFoundation
import Combine
import CoreImage
import CoreMedia
import Foundation
import simd
@preconcurrency import UIKit

struct MultiCamCameraDescriptor: Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let deviceType: String
}

/// Pure selection policy, kept separate from device discovery so it can be unit tested.
enum MultiCamPairPolicy {
    static func preferredPair(
        from supportedSets: [[MultiCamCameraDescriptor]]
    ) -> [MultiCamCameraDescriptor]? {
        var candidates: [[MultiCamCameraDescriptor]] = []
        var seen = Set<String>()

        for set in supportedSets {
            guard set.count >= 2 else { continue }
            for firstIndex in 0..<(set.count - 1) {
                for secondIndex in (firstIndex + 1)..<set.count {
                    let pair = [set[firstIndex], set[secondIndex]]
                        .sorted { cameraOrder($0.deviceType) < cameraOrder($1.deviceType) }
                    let key = pair.map(\.id).sorted().joined(separator: "|")
                    if seen.insert(key).inserted {
                        candidates.append(pair)
                    }
                }
            }
        }

        return candidates.min {
            let leftScore = pairScore($0)
            let rightScore = pairScore($1)
            if leftScore != rightScore { return leftScore < rightScore }
            return $0.map(\.id).joined(separator: "|") < $1.map(\.id).joined(separator: "|")
        }
    }

    private static func pairScore(_ pair: [MultiCamCameraDescriptor]) -> Int {
        let types = Set(pair.map(\.deviceType))
        let wide = AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue
        let ultraWide = AVCaptureDevice.DeviceType.builtInUltraWideCamera.rawValue
        let telephoto = AVCaptureDevice.DeviceType.builtInTelephotoCamera.rawValue

        if types == Set([wide, ultraWide]) { return 0 }
        if types == Set([wide, telephoto]) { return 10 }
        if types == Set([ultraWide, telephoto]) { return 20 }
        return 100
    }

    private static func cameraOrder(_ type: String) -> Int {
        switch type {
        case AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue: 0
        case AVCaptureDevice.DeviceType.builtInUltraWideCamera.rawValue: 1
        case AVCaptureDevice.DeviceType.builtInTelephotoCamera.rawValue: 2
        default: 10
        }
    }
}

enum MultiCamExperimentError: LocalizedError, Equatable, Identifiable, Sendable {
    case permissionDenied
    case multiCamUnsupported
    case noSupportedRearPair
    case noSynchronizedVirtualRearPair
    case cannotCreateInput(String)
    case noSustainableFormat(String)
    case cannotAddInput(String)
    case cannotAddOutput(String)
    case cannotConnectOutput(String)
    case hardwareCostTooHigh(Double)
    case configurationFailed(String)
    case captureNotRunning

    var id: String { errorDescription ?? String(describing: self) }

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "没有相机权限，请在系统设置中允许访问相机。"
        case .multiCamUnsupported:
            "此设备不支持同时采集两路相机。"
        case .noSupportedRearPair:
            "系统没有提供可同时工作的两枚后置物理相机组合。"
        case .noSynchronizedVirtualRearPair:
            "系统没有提供包含目标镜头组合的同步虚拟后摄，无法保证两路传感器共用硬件时序。"
        case let .cannotCreateInput(name):
            "无法创建 \(name) 的相机输入。"
        case let .noSustainableFormat(name):
            "\(name) 没有适用于 MultiCam 的持续采集格式。"
        case let .cannotAddInput(name):
            "无法把 \(name) 加入双摄会话。"
        case let .cannotAddOutput(name):
            "无法为 \(name) 添加视频输出。"
        case let .cannotConnectOutput(name):
            "无法连接 \(name) 的视频流。"
        case let .hardwareCostTooHigh(cost):
            "双摄配置超过硬件预算（\(String(format: "%.2f", cost))）。"
        case let .configurationFailed(message):
            "双摄配置失败：\(message)"
        case .captureNotRunning:
            "双摄会话尚未运行。"
        }
    }
}

struct MultiCamSessionDiagnostics: Equatable, Sendable {
    var primaryCameraName: String?
    var secondaryCameraName: String?
    var primaryResolution: String?
    var secondaryResolution: String?
    var hardwareCost: Double
    var systemPressureCost: Double
    var factoryExtrinsicsAvailable: Bool
    var primaryIntrinsicsObserved: Bool
    var secondaryIntrinsicsObserved: Bool
    var baselineMillimeters: Double?
    var synchronizedPairCount: Int
    var droppedPrimaryFrameCount: Int
    var droppedSecondaryFrameCount: Int
    var lastTimestampSkewMilliseconds: Double?
    var virtualCameraName: String? = nil
    var usesSynchronizedVirtualDevice = false
    var sessionIsRunning = false
    var primaryConnectionEnabled = false
    var secondaryConnectionEnabled = false
    var primaryConnectionActive = false
    var secondaryConnectionActive = false
    var synchronizerCallbackCount = 0
    var collectionsWithBothOutputs = 0
    var primaryOnlyCollectionCount = 0
    var secondaryOnlyCollectionCount = 0
    var emptyCollectionCount = 0

    static let empty = MultiCamSessionDiagnostics(
        primaryCameraName: nil,
        secondaryCameraName: nil,
        primaryResolution: nil,
        secondaryResolution: nil,
        hardwareCost: 0,
        systemPressureCost: 0,
        factoryExtrinsicsAvailable: false,
        primaryIntrinsicsObserved: false,
        secondaryIntrinsicsObserved: false,
        baselineMillimeters: nil,
        synchronizedPairCount: 0,
        droppedPrimaryFrameCount: 0,
        droppedSecondaryFrameCount: 0,
        lastTimestampSkewMilliseconds: nil
    )

    var calibrationFoundationReady: Bool {
        factoryExtrinsicsAvailable && primaryIntrinsicsObserved && secondaryIntrinsicsObserved
    }
}

struct StereoFrameSnapshot: @unchecked Sendable {
    let image: CGImage
    let pixelSize: CGSize
}

struct MultiCamCapturedPair: @unchecked Sendable {
    let primaryFrame: StereoFrameSnapshot
    let secondaryFrame: StereoFrameSnapshot
    let primaryCameraName: String
    let secondaryCameraName: String
    let presentationTimeSeconds: Double
    let timestampSkewMilliseconds: Double
    let calibration: StereoCalibrationSnapshot
}

private struct MultiCamEngineUpdate: @unchecked Sendable {
    let primaryPreview: CGImage?
    let secondaryPreview: CGImage?
    let capturedPair: MultiCamCapturedPair?
    let diagnostics: MultiCamSessionDiagnostics
}

@MainActor
final class MultiCamExperimentController: ObservableObject {
    @Published private(set) var authorizationStatus: CameraAuthorizationState
    @Published private(set) var isPreparing = false
    @Published private(set) var isConfigured = false
    @Published private(set) var isRunning = false
    @Published private(set) var isCapturingPair = false
    @Published private(set) var primaryPreview: CGImage?
    @Published private(set) var secondaryPreview: CGImage?
    @Published private(set) var capturedPair: MultiCamCapturedPair?
    @Published private(set) var diagnostics: MultiCamSessionDiagnostics = .empty
    @Published private(set) var error: MultiCamExperimentError?

    private let engine = MultiCamCaptureEngine()
    /// Main-actor lifecycle intent. Every transition receives a new generation so
    /// permission/configuration callbacks from an older tab appearance cannot
    /// resurrect a session after `stop()` (or overwrite a newer start).
    private var desiredRunning = false
    private var lifecycleGeneration: UInt64 = 0

    init() {
        authorizationStatus = Self.currentAuthorizationStatus()
    }

    func start() {
        guard !desiredRunning else { return }
        desiredRunning = true
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        isPreparing = true
        error = nil

        Task { [weak self] in
            guard let self else { return }
            let granted = await requestCameraAccess()
            guard
                self.desiredRunning,
                self.lifecycleGeneration == generation
            else { return }
            guard granted else {
                self.desiredRunning = false
                self.isPreparing = false
                self.error = .permissionDenied
                return
            }

            guard
                self.desiredRunning,
                self.lifecycleGeneration == generation
            else { return }
            engine.configureAndStart(
                update: { [weak self] update in
                    Task { @MainActor in
                        guard
                            let self,
                            self.desiredRunning,
                            self.lifecycleGeneration == generation
                        else { return }
                        if let image = update.primaryPreview { self.primaryPreview = image }
                        if let image = update.secondaryPreview { self.secondaryPreview = image }
                        self.diagnostics = update.diagnostics
                        if let pair = update.capturedPair {
                            self.capturedPair = pair
                            self.isCapturingPair = false
                            self.isRunning = false
                            self.stop()
                        }
                    }
                },
                completion: { [weak self] result in
                    Task { @MainActor in
                        guard
                            let self,
                            self.desiredRunning,
                            self.lifecycleGeneration == generation
                        else { return }
                        self.isPreparing = false
                        switch result {
                        case let .success(diagnostics):
                            self.diagnostics = diagnostics
                            self.isConfigured = true
                            self.isRunning = true
                        case let .failure(error):
                            self.desiredRunning = false
                            self.isRunning = false
                            self.error = error
                        }
                    }
                }
            )
        }
    }

    func stop() {
        desiredRunning = false
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        isPreparing = false
        isRunning = false
        isCapturingPair = false
        engine.stop { [weak self] in
            Task { @MainActor in
                guard
                    let self,
                    !self.desiredRunning,
                    self.lifecycleGeneration == generation
                else { return }
                self.isRunning = false
            }
        }
    }

    /// Returns only after the MultiCam session queue has physically stopped.
    /// This is stronger than observing `isRunning`, which is cleared immediately
    /// for UI responsiveness while `stopRunning()` may still be in flight.
    func stopAndWait() async {
        desiredRunning = false
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        isPreparing = false
        isRunning = false
        isCapturingPair = false

        await withCheckedContinuation { continuation in
            engine.stop {
                continuation.resume()
            }
        }

        guard lifecycleGeneration == generation, !desiredRunning else { return }
        isRunning = false
    }

    /// Freezes the next complete frame-aligned pair. The running session is then
    /// stopped so point selection uses immutable images and calibration.
    func captureSynchronizedPair() {
        guard isRunning else {
            error = .captureNotRunning
            return
        }
        isCapturingPair = true
        error = nil
        engine.captureNextPair()
    }

    func retake() {
        capturedPair = nil
        isCapturingPair = false
        stop()
        start()
    }

    func clearError() {
        error = nil
    }

    @discardableResult
    func requestCameraAccess() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            authorizationStatus = .authorized
            return true
        case .denied:
            authorizationStatus = .denied
            return false
        case .restricted:
            authorizationStatus = .restricted
            return false
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    continuation.resume(returning: granted)
                }
            }
            authorizationStatus = granted ? .authorized : .denied
            return granted
        @unknown default:
            authorizationStatus = .unknown
            return false
        }
    }

    private static func currentAuthorizationStatus() -> CameraAuthorizationState {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: .notDetermined
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .unknown
        }
    }
}

private final class MultiCamCaptureEngine: NSObject, @unchecked Sendable {
    private let session = AVCaptureMultiCamSession()
    private let sessionQueue = DispatchQueue(label: "com.aimeasure.multicam.session", qos: .userInitiated)
    private let frameQueue = DispatchQueue(label: "com.aimeasure.multicam.frames", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])

    private var primaryOutput: AVCaptureVideoDataOutput?
    private var secondaryOutput: AVCaptureVideoDataOutput?
    private var primaryConnection: AVCaptureConnection?
    private var secondaryConnection: AVCaptureConnection?
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private var isConfigured = false
    private var capturePending = false
    private var lastPreviewTime = 0.0
    private var lastDiagnosticsPublishTime = 0.0
    private var updateHandler: (@Sendable (MultiCamEngineUpdate) -> Void)?
    private var diagnostics = MultiCamSessionDiagnostics.empty
    private var extrinsicValues: [Float]?

    func configureAndStart(
        update: @escaping @Sendable (MultiCamEngineUpdate) -> Void,
        completion: @escaping @Sendable (Result<MultiCamSessionDiagnostics, MultiCamExperimentError>) -> Void
    ) {
        sessionQueue.async { [self] in
            updateHandler = update
            do {
                if !isConfigured {
                    try configureSession()
                }
                var initialDiagnostics = diagnostics
                initialDiagnostics.hardwareCost = Double(session.hardwareCost)
                initialDiagnostics.systemPressureCost = Double(session.systemPressureCost)
                diagnostics = initialDiagnostics
                if !session.isRunning {
                    session.startRunning()
                }
                guard session.isRunning else {
                    throw MultiCamExperimentError.configurationFailed(
                        "采集图已配置，但 AVCaptureMultiCamSession 未进入运行状态。"
                    )
                }
                refreshRuntimeDiagnostics()
                completion(.success(diagnostics))
            } catch let error as MultiCamExperimentError {
                completion(.failure(error))
            } catch {
                completion(.failure(.configurationFailed(error.localizedDescription)))
            }
        }
    }

    func stop(completion: @escaping @Sendable () -> Void) {
        frameQueue.async { [self] in
            capturePending = false
        }
        sessionQueue.async { [self] in
            if session.isRunning {
                session.stopRunning()
            }
            completion()
        }
    }

    func captureNextPair() {
        frameQueue.async { [self] in
            capturePending = true
        }
    }

    private func configureSession() throws {
        guard AVCaptureMultiCamSession.isMultiCamSupported else {
            throw MultiCamExperimentError.multiCamUnsupported
        }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInWideAngleCamera,
                .builtInUltraWideCamera,
                .builtInTelephotoCamera
            ],
            mediaType: .video,
            position: .back
        )
        let deviceByID = Dictionary(uniqueKeysWithValues: discovery.devices.map { ($0.uniqueID, $0) })
        let supportedSets = discovery.supportedMultiCamDeviceSets.map { set in
            set
                .filter { $0.position == .back && !$0.isVirtualDevice }
                .map {
                    MultiCamCameraDescriptor(
                        id: $0.uniqueID,
                        name: $0.localizedName,
                        deviceType: $0.deviceType.rawValue
                    )
                }
        }
        guard
            let selectedDescriptors = MultiCamPairPolicy.preferredPair(from: supportedSets),
            selectedDescriptors.count == 2,
            let primaryDevice = deviceByID[selectedDescriptors[0].id],
            let secondaryDevice = deviceByID[selectedDescriptors[1].id]
        else {
            throw MultiCamExperimentError.noSupportedRearPair
        }

        let virtualDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInDualWideCamera,
                .builtInDualCamera,
                .builtInTripleCamera
            ],
            mediaType: .video,
            position: .back
        )
        let selectedPhysicalIDs = Set([primaryDevice.uniqueID, secondaryDevice.uniqueID])
        let virtualCandidates = virtualDiscovery.devices.filter { device in
            device.isVirtualDevice
                && selectedPhysicalIDs.isSubset(
                    of: Set(device.constituentDevices.map(\.uniqueID))
                )
        }
        guard let virtualDevice = virtualCandidates.min(by: { left, right in
                virtualDeviceScore(left, for: selectedDescriptors)
                    < virtualDeviceScore(right, for: selectedDescriptors)
            })
        else {
            throw MultiCamExperimentError.noSynchronizedVirtualRearPair
        }

        let virtualFormat = try selectAndApplyFormat(to: virtualDevice)

        let virtualInput: AVCaptureDeviceInput
        do {
            virtualInput = try AVCaptureDeviceInput(device: virtualDevice)
        } catch {
            throw MultiCamExperimentError.cannotCreateInput(error.localizedDescription)
        }

        let primaryOutput = makeVideoOutput()
        let secondaryOutput = makeVideoOutput()

        session.beginConfiguration()
        do {
            try addInput(virtualInput, named: virtualDevice.localizedName)
            // AVCaptureDeviceInput resets this override when it is added to a
            // session, so apply it only after addInputWithNoConnections(_:).
            virtualInput.videoMinFrameDurationOverride = CMTime(value: 1, timescale: 30)
            try addOutput(primaryOutput, named: primaryDevice.localizedName)
            try addOutput(secondaryOutput, named: secondaryDevice.localizedName)

            let primaryConnection = try connect(
                input: virtualInput,
                output: primaryOutput,
                device: primaryDevice
            )
            let secondaryConnection = try connect(
                input: virtualInput,
                output: secondaryOutput,
                device: secondaryDevice
            )

            configureCalibrationDelivery(on: primaryConnection)
            configureCalibrationDelivery(on: secondaryConnection)
            session.commitConfiguration()
            self.primaryConnection = primaryConnection
            self.secondaryConnection = secondaryConnection
        } catch {
            session.commitConfiguration()
            resetSessionGraph()
            throw error
        }

        guard session.hardwareCost <= 1 else {
            let cost = Double(session.hardwareCost)
            resetSessionGraph()
            throw MultiCamExperimentError.hardwareCostTooHigh(cost)
        }

        let synchronizer = AVCaptureDataOutputSynchronizer(
            dataOutputs: [primaryOutput, secondaryOutput]
        )
        synchronizer.setDelegate(self, queue: frameQueue)

        self.primaryOutput = primaryOutput
        self.secondaryOutput = secondaryOutput
        self.synchronizer = synchronizer
        extrinsicValues = Self.extrinsicValues(from: primaryDevice, to: secondaryDevice)

        let dimensions = CMVideoFormatDescriptionGetDimensions(virtualFormat.formatDescription)
        let calibration = StereoCalibrationSnapshot(
            primaryIntrinsicMatrix: nil,
            secondaryIntrinsicMatrix: nil,
            primaryToSecondaryExtrinsicMatrix: extrinsicValues
        )
        diagnostics = MultiCamSessionDiagnostics(
            primaryCameraName: primaryDevice.localizedName,
            secondaryCameraName: secondaryDevice.localizedName,
            primaryResolution: "\(dimensions.width) × \(dimensions.height)",
            secondaryResolution: "\(dimensions.width) × \(dimensions.height)",
            hardwareCost: Double(session.hardwareCost),
            systemPressureCost: Double(session.systemPressureCost),
            factoryExtrinsicsAvailable: extrinsicValues != nil,
            primaryIntrinsicsObserved: false,
            secondaryIntrinsicsObserved: false,
            baselineMillimeters: calibration.baselineMillimeters,
            synchronizedPairCount: 0,
            droppedPrimaryFrameCount: 0,
            droppedSecondaryFrameCount: 0,
            lastTimestampSkewMilliseconds: nil,
            virtualCameraName: virtualDevice.localizedName,
            usesSynchronizedVirtualDevice: true,
            sessionIsRunning: false,
            primaryConnectionEnabled: self.primaryConnection?.isEnabled ?? false,
            secondaryConnectionEnabled: self.secondaryConnection?.isEnabled ?? false,
            primaryConnectionActive: self.primaryConnection?.isActive ?? false,
            secondaryConnectionActive: self.secondaryConnection?.isActive ?? false,
            synchronizerCallbackCount: 0,
            collectionsWithBothOutputs: 0,
            primaryOnlyCollectionCount: 0,
            secondaryOnlyCollectionCount: 0,
            emptyCollectionCount: 0
        )
        isConfigured = true
    }

    private func selectAndApplyFormat(
        to device: AVCaptureDevice
    ) throws -> AVCaptureDevice.Format {
        let targetArea = Double(1280 * 720)
        let formats = device.formats.filter { format in
            guard format.isMultiCamSupported else { return false }
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dimensions.width >= 640, dimensions.height >= 480 else { return false }
            return format.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= 30 && $0.maxFrameRate >= 30
            }
        }

        guard let selected = formats.min(by: { left, right in
            formatScore(left, targetArea: targetArea) < formatScore(right, targetArea: targetArea)
        }) else {
            throw MultiCamExperimentError.noSustainableFormat(device.localizedName)
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeFormat = selected
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isGeometricDistortionCorrectionSupported {
                // Keep rectilinear correction enabled. AVFoundation delivers the
                // matching per-frame intrinsic matrix for GDC-corrected buffers;
                // this avoids requiring a separate lens-distortion model,
                // especially for the ultra-wide camera.
                device.isGeometricDistortionCorrectionEnabled = true
            }
        } catch {
            throw MultiCamExperimentError.configurationFailed(
                "\(device.localizedName)：\(error.localizedDescription)"
            )
        }
        return selected
    }

    private func formatScore(_ format: AVCaptureDevice.Format, targetArea: Double) -> Double {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let width = Double(dimensions.width)
        let height = Double(dimensions.height)
        let aspectPenalty = abs(width / height - 16.0 / 9.0) * 10_000
        let areaPenalty = abs(width * height - targetArea) / 10_000
        let binningPenalty = format.isVideoBinned ? 0.0 : 50.0
        return aspectPenalty + areaPenalty + binningPenalty
    }

    private func virtualDeviceScore(
        _ device: AVCaptureDevice,
        for selectedPair: [MultiCamCameraDescriptor]
    ) -> Int {
        let selectedTypes = Set(selectedPair.map(\.deviceType))
        let wide = AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue
        let ultraWide = AVCaptureDevice.DeviceType.builtInUltraWideCamera.rawValue
        let telephoto = AVCaptureDevice.DeviceType.builtInTelephotoCamera.rawValue

        let typeScore: Int
        if selectedTypes == Set([wide, ultraWide]) {
            switch device.deviceType {
            case .builtInDualWideCamera: typeScore = 0
            case .builtInTripleCamera: typeScore = 10
            default: typeScore = 100
            }
        } else if selectedTypes == Set([wide, telephoto]) {
            switch device.deviceType {
            case .builtInDualCamera: typeScore = 0
            case .builtInTripleCamera: typeScore = 10
            default: typeScore = 100
            }
        } else {
            typeScore = 100
        }

        return typeScore + device.constituentDevices.count
    }

    private func makeVideoOutput() -> AVCaptureVideoDataOutput {
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        return output
    }

    private func addInput(_ input: AVCaptureDeviceInput, named name: String) throws {
        guard session.canAddInput(input) else {
            throw MultiCamExperimentError.cannotAddInput(name)
        }
        session.addInputWithNoConnections(input)
    }

    private func addOutput(_ output: AVCaptureVideoDataOutput, named name: String) throws {
        guard session.canAddOutput(output) else {
            throw MultiCamExperimentError.cannotAddOutput(name)
        }
        session.addOutputWithNoConnections(output)
    }

    private func connect(
        input: AVCaptureDeviceInput,
        output: AVCaptureVideoDataOutput,
        device: AVCaptureDevice
    ) throws -> AVCaptureConnection {
        guard let port = input.ports(
            for: .video,
            sourceDeviceType: device.deviceType,
            sourceDevicePosition: .back
        ).first else {
            throw MultiCamExperimentError.cannotConnectOutput(device.localizedName)
        }
        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(connection) else {
            throw MultiCamExperimentError.cannotConnectOutput(device.localizedName)
        }
        session.addConnection(connection)
        if connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }
        return connection
    }

    private func configureCalibrationDelivery(on connection: AVCaptureConnection) {
        if connection.isCameraIntrinsicMatrixDeliverySupported {
            connection.isCameraIntrinsicMatrixDeliveryEnabled = true
        }
    }

    private func refreshRuntimeDiagnostics() {
        diagnostics.sessionIsRunning = session.isRunning
        diagnostics.primaryConnectionEnabled = primaryConnection?.isEnabled ?? false
        diagnostics.secondaryConnectionEnabled = secondaryConnection?.isEnabled ?? false
        diagnostics.primaryConnectionActive = primaryConnection?.isActive ?? false
        diagnostics.secondaryConnectionActive = secondaryConnection?.isActive ?? false
        diagnostics.hardwareCost = Double(session.hardwareCost)
        diagnostics.systemPressureCost = Double(session.systemPressureCost)
    }

    private func publishDiagnosticsIfDue(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastDiagnosticsPublishTime >= 0.2 else { return }
        lastDiagnosticsPublishTime = now
        refreshRuntimeDiagnostics()
        updateHandler?(
            MultiCamEngineUpdate(
                primaryPreview: nil,
                secondaryPreview: nil,
                capturedPair: nil,
                diagnostics: diagnostics
            )
        )
    }

    private func resetSessionGraph() {
        session.beginConfiguration()
        session.connections.forEach(session.removeConnection)
        session.outputs.forEach(session.removeOutput)
        session.inputs.forEach(session.removeInput)
        session.commitConfiguration()
        primaryOutput = nil
        secondaryOutput = nil
        primaryConnection = nil
        secondaryConnection = nil
        synchronizer = nil
        isConfigured = false
    }

    private static func extrinsicValues(
        from primary: AVCaptureDevice,
        to secondary: AVCaptureDevice
    ) -> [Float]? {
        guard let data = AVCaptureDevice.extrinsicMatrix(from: primary, to: secondary) else {
            return nil
        }
        return StereoCalibrationMatrixDecoder.extrinsicValues(from: data)
    }

    private static func intrinsicValues(from sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard
            let attachment = CMGetAttachment(
                sampleBuffer,
                key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                attachmentModeOut: nil
            ),
            let data = attachment as? Data
        else { return nil }
        return StereoCalibrationMatrixDecoder.intrinsicValues(from: data)
    }

    private func makeImage(from sampleBuffer: CMSampleBuffer) -> CGImage? {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        return context.createCGImage(image, from: image.extent)
    }
}

extension MultiCamCaptureEngine: AVCaptureDataOutputSynchronizerDelegate {
    func dataOutputSynchronizer(
        _ synchronizer: AVCaptureDataOutputSynchronizer,
        didOutput synchronizedDataCollection: AVCaptureSynchronizedDataCollection
    ) {
        guard let primaryOutput, let secondaryOutput else { return }
        let primaryData = synchronizedDataCollection.synchronizedData(for: primaryOutput)
            as? AVCaptureSynchronizedSampleBufferData
        let secondaryData = synchronizedDataCollection.synchronizedData(for: secondaryOutput)
            as? AVCaptureSynchronizedSampleBufferData

        diagnostics.synchronizerCallbackCount += 1
        switch (primaryData != nil, secondaryData != nil) {
        case (true, true):
            diagnostics.collectionsWithBothOutputs += 1
        case (true, false):
            diagnostics.primaryOnlyCollectionCount += 1
        case (false, true):
            diagnostics.secondaryOnlyCollectionCount += 1
        case (false, false):
            diagnostics.emptyCollectionCount += 1
        }

        guard let primaryData, let secondaryData else {
            // Do not silently present this as "zero callbacks". A virtual-device
            // constituent graph should normally deliver both outputs together.
            publishDiagnosticsIfDue()
            return
        }

        if primaryData.sampleBufferWasDropped {
            diagnostics.droppedPrimaryFrameCount += 1
        }
        if secondaryData.sampleBufferWasDropped {
            diagnostics.droppedSecondaryFrameCount += 1
        }
        guard !primaryData.sampleBufferWasDropped, !secondaryData.sampleBufferWasDropped else {
            publishDiagnosticsIfDue()
            return
        }

        let primaryBuffer = primaryData.sampleBuffer
        let secondaryBuffer = secondaryData.sampleBuffer
        let primaryTime = CMSampleBufferGetPresentationTimeStamp(primaryBuffer)
        let secondaryTime = CMSampleBufferGetPresentationTimeStamp(secondaryBuffer)
        let skewMilliseconds = abs(CMTimeGetSeconds(CMTimeSubtract(primaryTime, secondaryTime))) * 1_000

        let primaryIntrinsics = Self.intrinsicValues(from: primaryBuffer)
        let secondaryIntrinsics = Self.intrinsicValues(from: secondaryBuffer)
        diagnostics.synchronizedPairCount += 1
        diagnostics.primaryIntrinsicsObserved =
            diagnostics.primaryIntrinsicsObserved || primaryIntrinsics != nil
        diagnostics.secondaryIntrinsicsObserved =
            diagnostics.secondaryIntrinsicsObserved || secondaryIntrinsics != nil
        diagnostics.lastTimestampSkewMilliseconds = skewMilliseconds
        refreshRuntimeDiagnostics()

        let now = ProcessInfo.processInfo.systemUptime
        let shouldUpdatePreview = now - lastPreviewTime >= 0.12
        let shouldCapture = capturePending
        guard shouldUpdatePreview || shouldCapture else {
            publishDiagnosticsIfDue()
            return
        }

        guard
            let primaryImage = makeImage(from: primaryBuffer),
            let secondaryImage = makeImage(from: secondaryBuffer)
        else {
            publishDiagnosticsIfDue()
            return
        }

        if shouldUpdatePreview {
            lastPreviewTime = now
        }

        let calibration = StereoCalibrationSnapshot(
            primaryIntrinsicMatrix: primaryIntrinsics,
            secondaryIntrinsicMatrix: secondaryIntrinsics,
            primaryToSecondaryExtrinsicMatrix: extrinsicValues
        )

        let capturedPair: MultiCamCapturedPair?
        if shouldCapture {
            capturePending = false
            capturedPair = MultiCamCapturedPair(
                primaryFrame: StereoFrameSnapshot(
                    image: primaryImage,
                    pixelSize: CGSize(width: primaryImage.width, height: primaryImage.height)
                ),
                secondaryFrame: StereoFrameSnapshot(
                    image: secondaryImage,
                    pixelSize: CGSize(width: secondaryImage.width, height: secondaryImage.height)
                ),
                primaryCameraName: diagnostics.primaryCameraName ?? "主相机",
                secondaryCameraName: diagnostics.secondaryCameraName ?? "副相机",
                presentationTimeSeconds: CMTimeGetSeconds(primaryTime),
                timestampSkewMilliseconds: skewMilliseconds,
                calibration: calibration
            )
        } else {
            capturedPair = nil
        }

        updateHandler?(
            MultiCamEngineUpdate(
                primaryPreview: shouldUpdatePreview ? primaryImage : nil,
                secondaryPreview: shouldUpdatePreview ? secondaryImage : nil,
                capturedPair: capturedPair,
                diagnostics: diagnostics
            )
        )
        lastDiagnosticsPublishTime = now
    }
}
