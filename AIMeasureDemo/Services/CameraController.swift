@preconcurrency import AVFoundation
import Combine
import Foundation
import ImageIO
import UIKit

enum CameraAuthorizationState: String, Equatable, Sendable {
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

enum CameraControllerError: LocalizedError, Equatable, Identifiable, Sendable {
    case permissionDenied
    case cameraUnavailable
    case cannotCreateInput(String)
    case cannotAddInput
    case cannotAddPhotoOutput
    case sessionNotReady
    case captureInProgress
    case captureFailed(String)
    case imageDecodingFailed

    var id: String { errorDescription ?? String(describing: self) }

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "没有相机权限，请在“设置”中允许访问相机。"
        case .cameraUnavailable:
            "没有找到后置广角相机。"
        case let .cannotCreateInput(message):
            "无法创建相机输入：\(message)"
        case .cannotAddInput:
            "无法把后置广角相机加入采集会话。"
        case .cannotAddPhotoOutput:
            "无法把拍照输出加入采集会话。"
        case .sessionNotReady:
            "相机尚未准备好。"
        case .captureInProgress:
            "上一张照片仍在处理中。"
        case let .captureFailed(message):
            "拍照失败：\(message)"
        case .imageDecodingFailed:
            "照片数据无法转换为图像。"
        }
    }
}

/// Owns the user-visible state for a single, physical rear wide-angle camera.
/// The capture engine serializes all `AVCaptureSession` work off the main thread.
@MainActor
final class CameraController: ObservableObject {
    typealias AuthorizationState = CameraAuthorizationState
    typealias ControllerError = CameraControllerError

    @Published private(set) var authorizationStatus: CameraAuthorizationState
    @Published private(set) var isPreparing = false
    @Published private(set) var isConfigured = false
    @Published private(set) var isRunning = false
    @Published private(set) var activeCameraName: String?
    @Published private(set) var capturedImage: UIImage?
    @Published private(set) var error: CameraControllerError?
    @Published private(set) var zoomFactor: CGFloat = 1
    @Published private(set) var maximumZoomFactor: CGFloat = 10

    /// The session is stable for the controller's lifetime and can be attached to
    /// an `AVCaptureVideoPreviewLayer` immediately.
    var session: AVCaptureSession { engine.session }

    private let engine = CameraCaptureEngine()
    /// Separates the user's latest lifecycle intent from the capture session's delayed
    /// queue callbacks. `stop()` invalidates every earlier start request immediately.
    private var desiredRunning = false
    private var lifecycleGeneration: UInt64 = 0

    init() {
        authorizationStatus = Self.currentAuthorizationStatus()
    }

    /// Requests permission when necessary and starts the rear 1× preview.
    func start() {
        desiredRunning = true
        guard !isPreparing, !isRunning else { return }

        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        isPreparing = true
        error = nil

        Task { [weak self] in
            guard let self else { return }
            let granted = await self.requestCameraAccess()

            // Permission UI can outlive the screen that initiated it. Never enqueue
            // camera configuration after a matching `stop()` has invalidated this start.
            guard self.isCurrentStart(generation) else { return }
            guard granted else {
                self.isPreparing = false
                self.isRunning = false
                self.error = .permissionDenied
                return
            }

            // Keep this check adjacent to the queue hand-off: there is no suspension
            // between it and `configureAndStart`, so a later stop is ordered after this
            // start on the engine's serial queue and will leave the session stopped.
            guard self.isCurrentStart(generation) else { return }
            self.engine.configureAndStart { [weak self] result in
                Task { @MainActor in
                    guard let self,
                          self.isCurrentStart(generation) else { return }
                    self.isPreparing = false

                    switch result {
                    case let .success(cameraName):
                        self.activeCameraName = cameraName
                        self.isConfigured = true
                        self.isRunning = true
                    case let .failure(error):
                        self.isRunning = false
                        self.error = error
                    }
                }
            }
        }
    }

    /// Stops capture without discarding the configured camera graph, making the
    /// next `start()` inexpensive.
    func stop() {
        desiredRunning = false
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration

        // Reflect the latest UI intent immediately. The engine still serializes the
        // physical stop, while this also lets a subsequent start create a fresh request.
        isPreparing = false
        isRunning = false

        engine.stop { [weak self] in
            Task { @MainActor in
                guard let self,
                      self.lifecycleGeneration == generation,
                      !self.desiredRunning else { return }
                self.isRunning = false
            }
        }
    }

    /// Invalidates pending starts and returns only after the capture queue has
    /// completed `stopRunning()`. The app-level mode coordinator uses this as a
    /// physical resource hand-off barrier before starting ARKit.
    func stopAndWait() async {
        desiredRunning = false
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        isPreparing = false
        isRunning = false

        await withCheckedContinuation { continuation in
            engine.stop {
                continuation.resume()
            }
        }

        guard lifecycleGeneration == generation, !desiredRunning else { return }
        isRunning = false
    }

    /// Captures one still image. The result is delivered through `capturedImage`.
    func capturePhoto() {
        guard authorizationStatus == .authorized else {
            error = .permissionDenied
            return
        }
        guard isConfigured, isRunning else {
            error = .sessionNotReady
            return
        }

        error = nil
        engine.capturePhoto { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case let .success(image):
                    self.capturedImage = image
                case let .failure(error):
                    self.error = error
                }
            }
        }
    }

    func clearCapturedImage() {
        capturedImage = nil
    }

    /// Focus and expose at a point in AVCaptureDevice normalized coordinates.
    func focus(at devicePoint: CGPoint) {
        guard isConfigured else { return }
        let clamped = CGPoint(
            x: min(max(devicePoint.x, 0), 1),
            y: min(max(devicePoint.y, 0), 1)
        )
        engine.focus(at: clamped)
    }

    func setZoomFactor(_ requestedFactor: CGFloat) {
        guard isConfigured else { return }
        let upperBound = max(maximumZoomFactor, 1)
        let clamped = min(max(requestedFactor, 1), upperBound)
        zoomFactor = clamped
        engine.setZoomFactor(clamped) { [weak self] actualFactor, maximumFactor in
            Task { @MainActor in
                guard let self else { return }
                self.zoomFactor = actualFactor
                self.maximumZoomFactor = maximumFactor
            }
        }
    }

    func clearError() {
        error = nil
    }

    func refreshAuthorizationStatus() {
        authorizationStatus = Self.currentAuthorizationStatus()
    }

    /// Can also be called independently by a permission onboarding screen.
    @discardableResult
    func requestCameraAccess() async -> Bool {
        let currentStatus = AVCaptureDevice.authorizationStatus(for: .video)

        switch currentStatus {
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

    private func isCurrentStart(_ generation: UInt64) -> Bool {
        desiredRunning && lifecycleGeneration == generation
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

/// All session mutations are confined to `queue`. The type is marked sendable
/// because that queue is its synchronization boundary.
private final class CameraCaptureEngine: NSObject, @unchecked Sendable {
    /// A 2,048 px camera image is dense enough for line extraction while avoiding a
    /// full 12/24/48 MP decode after every shutter press.
    private static let maximumDecodedPhotoLongEdge = 2_048

    let session = AVCaptureSession()

    private let queue = DispatchQueue(label: "com.aimeasure.camera.session", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let photoCompletionLock = NSLock()
    private var isConfigured = false
    private var configuredPhotoDimensions: CMVideoDimensions?
    private var cameraDevice: AVCaptureDevice?
    private var photoCompletion: (@Sendable (Result<UIImage, CameraControllerError>) -> Void)?

    func configureAndStart(
        completion: @escaping @Sendable (Result<String, CameraControllerError>) -> Void
    ) {
        queue.async { [self] in
            do {
                let cameraName = try configureIfNeeded()
                if !session.isRunning {
                    session.startRunning()
                }
                completion(.success(cameraName))
            } catch let error as CameraControllerError {
                completion(.failure(error))
            } catch {
                completion(.failure(.captureFailed(error.localizedDescription)))
            }
        }
    }

    func stop(completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            if session.isRunning {
                session.stopRunning()
            }
            completion()
        }
    }

    func capturePhoto(
        completion: @escaping @Sendable (Result<UIImage, CameraControllerError>) -> Void
    ) {
        queue.async { [self] in
            guard isConfigured, session.isRunning else {
                completion(.failure(.sessionNotReady))
                return
            }

            photoCompletionLock.lock()
            let alreadyCapturing = photoCompletion != nil
            if !alreadyCapturing {
                photoCompletion = completion
            }
            photoCompletionLock.unlock()

            guard !alreadyCapturing else {
                completion(.failure(.captureInProgress))
                return
            }

            let settings: AVCapturePhotoSettings
            if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }
            if let configuredPhotoDimensions {
                settings.maxPhotoDimensions = configuredPhotoDimensions
            }
            // `.quality` may run a multi-frame computational-photography pipeline.
            // Balanced capture is markedly faster and retains more than enough detail
            // for a flat, high-contrast drawing.
            settings.photoQualityPrioritization = .balanced
            photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    func focus(at point: CGPoint) {
        queue.async { [self] in
            guard let cameraDevice else { return }
            do {
                try cameraDevice.lockForConfiguration()
                defer { cameraDevice.unlockForConfiguration() }

                if cameraDevice.isFocusPointOfInterestSupported {
                    cameraDevice.focusPointOfInterest = point
                    if cameraDevice.isFocusModeSupported(.autoFocus) {
                        cameraDevice.focusMode = .autoFocus
                    } else if cameraDevice.isFocusModeSupported(.continuousAutoFocus) {
                        cameraDevice.focusMode = .continuousAutoFocus
                    }
                }
                if cameraDevice.isExposurePointOfInterestSupported {
                    cameraDevice.exposurePointOfInterest = point
                    if cameraDevice.isExposureModeSupported(.continuousAutoExposure) {
                        cameraDevice.exposureMode = .continuousAutoExposure
                    }
                }
            } catch {
                // A failed focus request should not interrupt the active preview.
            }
        }
    }

    func setZoomFactor(
        _ requestedFactor: CGFloat,
        completion: @escaping @Sendable (CGFloat, CGFloat) -> Void
    ) {
        queue.async { [self] in
            guard let cameraDevice else {
                completion(1, 1)
                return
            }
            let maximum = min(cameraDevice.activeFormat.videoMaxZoomFactor, 10)
            let actual = min(
                max(requestedFactor, cameraDevice.minAvailableVideoZoomFactor),
                maximum
            )
            do {
                try cameraDevice.lockForConfiguration()
                cameraDevice.videoZoomFactor = actual
                cameraDevice.unlockForConfiguration()
                completion(actual, maximum)
            } catch {
                completion(cameraDevice.videoZoomFactor, maximum)
            }
        }
    }

    private func configureIfNeeded() throws -> String {
        if isConfigured {
            return activeWideCameraName ?? "后置广角相机"
        }

        guard let camera = AVCaptureDevice.default(
            .builtInWideAngleCamera,
            for: .video,
            position: .back
        ) else {
            throw CameraControllerError.cameraUnavailable
        }
        cameraDevice = camera

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: camera)
        } catch {
            throw CameraControllerError.cannotCreateInput(error.localizedDescription)
        }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.canSetSessionPreset(.photo) {
            session.sessionPreset = .photo
        }

        guard session.canAddInput(input) else {
            throw CameraControllerError.cannotAddInput
        }
        session.addInput(input)

        guard session.canAddOutput(photoOutput) else {
            session.removeInput(input)
            throw CameraControllerError.cannotAddPhotoOutput
        }
        session.addOutput(photoOutput)
        photoOutput.maxPhotoQualityPrioritization = .balanced

        // Request the smallest native still-photo size that is at least as large as
        // the image we decode. This reduces sensor/codec work before ImageIO downsamples.
        let supportedDimensions = camera.activeFormat.supportedMaxPhotoDimensions
        configuredPhotoDimensions = supportedDimensions
            .filter { max($0.width, $0.height) >= Int32(Self.maximumDecodedPhotoLongEdge) }
            .min { lhs, rhs in
                Int64(lhs.width) * Int64(lhs.height) < Int64(rhs.width) * Int64(rhs.height)
            } ?? supportedDimensions.max { lhs, rhs in
                Int64(lhs.width) * Int64(lhs.height) < Int64(rhs.width) * Int64(rhs.height)
            }
        if let configuredPhotoDimensions {
            photoOutput.maxPhotoDimensions = configuredPhotoDimensions
        }
        if photoOutput.isResponsiveCaptureSupported {
            photoOutput.isResponsiveCaptureEnabled = true
        }

        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }

            let oneX = min(max(CGFloat(1), camera.minAvailableVideoZoomFactor), camera.maxAvailableVideoZoomFactor)
            camera.videoZoomFactor = oneX

            // Use the camera's calibrated rectilinear correction before DocRes handles
            // paper-specific perspective and curvature. Content-aware correction is
            // intentionally not enabled because it can warp straight engineering lines.
            if camera.isGeometricDistortionCorrectionSupported {
                camera.isGeometricDistortionCorrectionEnabled = true
            }

            if camera.isFocusModeSupported(.continuousAutoFocus) {
                camera.focusMode = .continuousAutoFocus
            }
            if camera.isExposureModeSupported(.continuousAutoExposure) {
                camera.exposureMode = .continuousAutoExposure
            }
        } catch {
            session.removeOutput(photoOutput)
            session.removeInput(input)
            throw CameraControllerError.cannotCreateInput(error.localizedDescription)
        }

        isConfigured = true
        return camera.localizedName
    }

    private var activeWideCameraName: String? {
        session.inputs
            .compactMap { $0 as? AVCaptureDeviceInput }
            .first { $0.device.position == .back && $0.device.deviceType == .builtInWideAngleCamera }?
            .device.localizedName
    }

    private func finishPhotoCapture(with result: Result<UIImage, CameraControllerError>) {
        photoCompletionLock.lock()
        let completion = photoCompletion
        photoCompletion = nil
        photoCompletionLock.unlock()
        completion?(result)
    }
}

extension CameraCaptureEngine: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if let error {
            finishPhotoCapture(with: .failure(.captureFailed(error.localizedDescription)))
            return
        }

        guard let data = photo.fileDataRepresentation() else {
            finishPhotoCapture(with: .failure(.captureFailed("系统没有返回照片数据")))
            return
        }
        guard let image = Self.decodePhotoData(
            data,
            maximumLongEdge: Self.maximumDecodedPhotoLongEdge
        ) else {
            finishPhotoCapture(with: .failure(.imageDecodingFailed))
            return
        }

        finishPhotoCapture(with: .success(image))
    }

    /// ImageIO creates the thumbnail directly from compressed HEIF/JPEG data. Using
    /// `UIImage(data:)` here leaves a full-resolution decode to the first later pixel
    /// access, which made page detection appear to freeze after capture.
    private static func decodePhotoData(_ data: Data, maximumLongEdge: Int) -> UIImage? {
        guard maximumLongEdge > 0 else { return nil }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            sourceOptions as CFDictionary
        ) else {
            return nil
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumLongEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions as CFDictionary
        ) else {
            return nil
        }
        return UIImage(cgImage: thumbnail, scale: 1, orientation: .up)
    }
}
