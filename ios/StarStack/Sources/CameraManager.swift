import AVFoundation
import CoreMotion
import Foundation
import SwiftUI
import UIKit

/// Battle-tested full-color BGRA + 12-bit ProRAW/Bayer RAW AVFoundation camera engine:
/// - Native `.photo` preset (zero ISP -12785 crashes!)
/// - Configure-once session + 150ms post-start exposure settling + 0.85s safe ceiling
/// - Hardware OIS toggle (`.standard` sensor-shift stabilization for handheld/breezy recovery)
/// - 12-bit Apple ProRAW / Bayer RAW still burst via `AVCapturePhotoOutput`
/// - Manual Exposure, ISO, Focus (0.0..1.0), Digital Zoom (1x..3x), and Locked Daylight White Balance
/// - Built-in 60 Hz CoreMotion rolling gyro RMS + gimbal-lock-free optical-axis roll tracking
final class CameraManager: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.starstack.camera.session")
    private let videoQueue = DispatchQueue(label: "com.starstack.camera.frames", qos: .userInitiated)
    private let photoProcessQueue = DispatchQueue(label: "com.starstack.camera.rawphoto", qos: .userInitiated)
    private var activeDevice: AVCaptureDevice?
    private var videoDataOutput: AVCaptureVideoDataOutput?
    private var photoOutput: AVCapturePhotoOutput?
    private var configuredDeviceID: String?
    private var configuredHighSpeed: Bool = false
    private var sessionStartedAt: CFTimeInterval = 0
    private var highSpeedPlanetaryMode: Bool = false
    private var isCapturingStillPhoto: Bool = false
    private var pendingStillExp: Double = 0.85
    private var pendingStillGyro: Double = 0.0
    private var pendingStillRollDeg: Double = 0.0

    // CoreMotion rolling gyro RMS (0.33s window) + cumulative optical-axis roll (deg)
    private let motionManager = CMMotionManager()
    private let motionQueue = OperationQueue()
    private let gyroLock = NSLock()
    private var recentGyroDegS: [Double] = []
    private var _currentGyroRmsDegS: Double = 0.0
    private var _cumulativeRollDeg: Double = 0.0
    private var _lastMotionTimestamp: TimeInterval = 0.0

    var currentGyroRmsDegPerSec: Double {
        gyroLock.lock()
        defer { gyroLock.unlock() }
        return _currentGyroRmsDegS
    }

    var currentCumulativeRollDeg: Double {
        gyroLock.lock()
        defer { gyroLock.unlock() }
        return _cumulativeRollDeg
    }

    func resetRollReference() {
        gyroLock.lock()
        _cumulativeRollDeg = 0.0
        gyroLock.unlock()
    }

    @Published var isAuthorized = false
    @Published var availableLenses: [AvailableLens] = []
    @Published var selectedLens: AvailableLens?

    @Published var autoExposure: Bool = false
    @Published var exposureSeconds: Double = 0.85
    @Published var isoValue: Float = 3200
    @Published var minExposureSeconds: Double = 0.005
    @Published var maxExposureSeconds: Double = 0.85
    @Published var minISO: Float = 54
    @Published var maxISO: Float = 6400

    @Published var manualFocus: Bool = true
    @Published var focusPosition: Float = 1.0
    @Published var videoZoomFactor: CGFloat = 1.0
    @Published var maxZoomFactor: CGFloat = 3.0
    @Published var lockWhiteBalance: Bool = true
    @Published var enableOIS: Bool = true
    @Published var supportsProRAW: Bool = false
    @Published var supportsBayerRAW: Bool = false
    @Published var liveActualExposureSeconds: Double = 0.0

    /// Called on `videoQueue` for every full-color BGRA frame (`pixelBuffer`, `actualExpSec`, `gyroRmsDegS`, `rollDeg`).
    var onColorFrame: ((CVPixelBuffer, Double, Double, Double) -> Void)?

    /// Called on `photoProcessQueue` when a 12-bit RAW / ProRAW still photo finishes (`fileData`, `expSec`, `gyroRms`, `rollDeg`, `errorMsg`).
    var onRawStillPhoto: ((Data?, Double, Double, Double, String?) -> Void)?

    override init() {
        super.init()
        motionQueue.name = "com.starstack.gyro"
        motionQueue.maxConcurrentOperationCount = 1
        startGyro()
        discoverAvailableLenses()
    }

    private func startGyro() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: motionQueue) { [weak self] motion, _ in
            guard let self, let m = motion else { return }
            let r = m.rotationRate
            let degS = sqrt(r.x * r.x + r.y * r.y + r.z * r.z) * (180.0 / Double.pi)
            let ts = m.timestamp
            self.gyroLock.lock()
            if self._lastMotionTimestamp > 0 {
                let dt = ts - self._lastMotionTimestamp
                if dt > 0.0 && dt < 0.12 {
                    // Gimbal-lock-free roll integration around camera optical axis (Z)
                    self._cumulativeRollDeg += r.z * dt * (180.0 / Double.pi)
                }
            }
            self._lastMotionTimestamp = ts
            self.recentGyroDegS.append(degS)
            if self.recentGyroDegS.count > 20 {
                self.recentGyroDegS.removeFirst(self.recentGyroDegS.count - 20)
            }
            let meanSq = self.recentGyroDegS.reduce(0.0) { $0 + $1 * $1 } / Double(self.recentGyroDegS.count)
            self._currentGyroRmsDegS = sqrt(meanSq)
            self.gyroLock.unlock()
        }
    }

    func discoverAvailableLenses() {
        sessionQueue.async {
            var deviceTypes: [AVCaptureDevice.DeviceType] = [
                .builtInWideAngleCamera,
                .builtInTelephotoCamera,
                .builtInUltraWideCamera,
            ]
            if #available(iOS 17.0, *) {
                deviceTypes.append(.external)
            }
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: deviceTypes,
                mediaType: .video,
                position: .unspecified
            )
            var lenses: [AvailableLens] = []
            for dev in discovery.devices {
                if dev.position == .front { continue }
                switch dev.deviceType {
                case .builtInWideAngleCamera:
                    lenses.append(AvailableLens(id: dev.uniqueID + "_1x", deviceID: dev.uniqueID, displayName: "1x Wide (Best Low-Light)"))
                case .builtInTelephotoCamera:
                    lenses.append(AvailableLens(id: dev.uniqueID + "_tele", deviceID: dev.uniqueID, displayName: "Telephoto"))
                case .builtInUltraWideCamera:
                    lenses.append(AvailableLens(id: dev.uniqueID + "_uw", deviceID: dev.uniqueID, displayName: "0.5x Ultra Wide"))
                default:
                    if #available(iOS 17.0, *), dev.deviceType == .external {
                        lenses.append(AvailableLens(id: dev.uniqueID + "_ext", deviceID: dev.uniqueID, displayName: "USB: \(dev.localizedName)"))
                    }
                }
            }
            lenses.sort { a, b in
                func rank(_ id: String) -> Int {
                    if id.hasSuffix("_1x") { return 0 }
                    if id.hasSuffix("_tele") { return 1 }
                    if id.hasSuffix("_uw") { return 2 }
                    return 3
                }
                return rank(a.id) < rank(b.id)
            }
            DispatchQueue.main.async {
                self.availableLenses = lenses
                if self.selectedLens == nil || !lenses.contains(where: { $0.id == self.selectedLens?.id }) {
                    self.selectedLens = lenses.first
                }
            }
        }
    }

    func startCamera() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { self.isAuthorized = true }
            configureSession(lens: selectedLens ?? availableLenses.first)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { self.isAuthorized = granted }
                if granted {
                    self.discoverAvailableLenses()
                    self.configureSession(lens: self.selectedLens ?? self.availableLenses.first)
                }
            }
        default:
            DispatchQueue.main.async { self.isAuthorized = false }
        }
    }

    func stopCamera() {
        sessionQueue.async {
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func switchLens(_ lens: AvailableLens) {
        DispatchQueue.main.async { self.selectedLens = lens }
        configureSession(lens: lens, highSpeed: highSpeedPlanetaryMode)
    }

    /// Switch cleanly between Deep Sky (`.photo` 4:3 long exposure up to 0.85s) and Planetary
    /// (60 fps high-speed fast-shutter `1/2000s..1/15s` video pipeline).
    func setHighSpeedPlanetaryMode(_ enabled: Bool) {
        highSpeedPlanetaryMode = enabled
        configureSession(lens: selectedLens ?? availableLenses.first, highSpeed: enabled)
    }

    func applyCameraControls() {
        let isAuto = autoExposure
        let exp = exposureSeconds
        let iso = isoValue
        let isManualFocus = manualFocus
        let focusPos = focusPosition
        let zoom = videoZoomFactor
        let lockWB = lockWhiteBalance
        let ois = enableOIS

        sessionQueue.async {
            if let conn = self.videoDataOutput?.connection(with: .video), conn.isVideoStabilizationSupported {
                conn.preferredVideoStabilizationMode = (!self.highSpeedPlanetaryMode && ois) ? .standard : .off
            }
            guard let device = self.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                // Focus (manual lens position 0..1 for eyepiece digiscoping, or continuous auto)
                if isManualFocus && device.isFocusModeSupported(.locked) && device.isLockingFocusWithCustomLensPositionSupported {
                    device.setFocusModeLocked(lensPosition: min(1.0, max(0.0, focusPos)), completionHandler: nil)
                } else if !isManualFocus && device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }

                // Digital Zoom (1x..3x helps crop out dark eyepiece rings cleanly)
                let maxZ = min(4.0, device.activeFormat.videoMaxZoomFactor)
                device.videoZoomFactor = min(maxZ, max(1.0, zoom))

                // White Balance (lock to neutral daylight 5200K while stacking so nebula colors don't drift!)
                if lockWB && device.isWhiteBalanceModeSupported(.locked) {
                    let temp = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: 5200, tint: 0)
                    let rawGains = device.deviceWhiteBalanceGains(for: temp)
                    let maxGain = device.maxWhiteBalanceGain
                    let safeGains = AVCaptureDevice.WhiteBalanceGains(
                        redGain: min(maxGain, max(1.0, rawGains.redGain)),
                        greenGain: min(maxGain, max(1.0, rawGains.greenGain)),
                        blueGain: min(maxGain, max(1.0, rawGains.blueGain))
                    )
                    device.setWhiteBalanceModeLocked(with: safeGains, completionHandler: nil)
                } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }

                // Exposure & ISO
                let fmt = device.activeFormat
                let minD = max(0.0005, CMTimeGetSeconds(fmt.minExposureDuration))
                let maxD = self.highSpeedPlanetaryMode
                    ? min(0.066, CMTimeGetSeconds(fmt.maxExposureDuration))
                    : min(0.85, CMTimeGetSeconds(fmt.maxExposureDuration) * 0.90)
                if isAuto {
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                    if device.isLowLightBoostSupported {
                        device.automaticallyEnablesLowLightBoostWhenAvailable = true
                    }
                } else if device.isExposureModeSupported(.custom) {
                    let clampedDur = min(max(exp, minD), maxD)
                    let clampedISO = min(max(iso, fmt.minISO), fmt.maxISO)
                    let cmDur = CMTimeMakeWithSeconds(clampedDur, preferredTimescale: 1_000_000)
                    device.setExposureModeCustom(duration: cmDur, iso: clampedISO) { _ in
                        let act = CMTimeGetSeconds(device.exposureDuration)
                        DispatchQueue.main.async {
                            if act.isFinite && act > 0 {
                                self.liveActualExposureSeconds = act
                            }
                        }
                    }
                }
            } catch {
                print("[StarStackCam] Control error: \(error)")
            }
        }
    }

    private func configureSession(lens: AvailableLens?, highSpeed: Bool = false) {
        sessionQueue.async {
            let device: AVCaptureDevice?
            if let lens, let matched = AVCaptureDevice(uniqueID: lens.deviceID) {
                device = matched
            } else {
                device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            }
            guard let device else { return }

            let needsReconfigure = (self.configuredDeviceID != device.uniqueID)
                || (self.configuredHighSpeed != highSpeed)
                || self.session.inputs.isEmpty
                || self.session.outputs.isEmpty

            if needsReconfigure {
                if self.session.isRunning {
                    self.session.stopRunning()
                }
                self.session.beginConfiguration()
                if highSpeed {
                    if self.session.canSetSessionPreset(.hd1920x1080) {
                        self.session.sessionPreset = .hd1920x1080
                    } else if self.session.canSetSessionPreset(.high) {
                        self.session.sessionPreset = .high
                    }
                } else {
                    if self.session.canSetSessionPreset(.photo) {
                        self.session.sessionPreset = .photo
                    } else if self.session.canSetSessionPreset(.high) {
                        self.session.sessionPreset = .high
                    }
                }

                for input in self.session.inputs { self.session.removeInput(input) }
                for output in self.session.outputs { self.session.removeOutput(output) }
                self.activeDevice = device

                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    if self.session.canAddInput(input) {
                        self.session.addInput(input)
                    }

                    let videoOut = AVCaptureVideoDataOutput()
                    videoOut.videoSettings = [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                    ]
                    videoOut.alwaysDiscardsLateVideoFrames = true
                    videoOut.setSampleBufferDelegate(self, queue: self.videoQueue)
                    if self.session.canAddOutput(videoOut) {
                        self.session.addOutput(videoOut)
                    }

                    if let conn = videoOut.connection(with: .video) {
                        if #available(iOS 17.0, *) {
                            if conn.isVideoRotationAngleSupported(90) {
                                conn.videoRotationAngle = 90
                            }
                        } else if conn.isVideoOrientationSupported {
                            conn.videoOrientation = .portrait
                        }
                        if conn.isVideoStabilizationSupported {
                            conn.preferredVideoStabilizationMode = (!highSpeed && self.enableOIS) ? .standard : .off
                        }
                    }
                    self.videoDataOutput = videoOut

                    // Deep Sky mode: attach AVCapturePhotoOutput for 12-bit Apple ProRAW / Bayer RAW bursts!
                    self.photoOutput = nil
                    var proRawSupported = false
                    var bayerRawSupported = false
                    if !highSpeed {
                        let pOut = AVCapturePhotoOutput()
                        if self.session.canAddOutput(pOut) {
                            self.session.addOutput(pOut)
                            pOut.maxPhotoQualityPrioritization = .quality
                            if pOut.isAppleProRAWSupported {
                                pOut.isAppleProRAWEnabled = true
                                proRawSupported = true
                            }
                            bayerRawSupported = !pOut.availableRawPhotoPixelFormatTypes.isEmpty
                            if let pConn = pOut.connection(with: .video) {
                                if #available(iOS 17.0, *) {
                                    if pConn.isVideoRotationAngleSupported(90) {
                                        pConn.videoRotationAngle = 90
                                    }
                                } else if pConn.isVideoOrientationSupported {
                                    pConn.videoOrientation = .portrait
                                }
                            }
                            self.photoOutput = pOut
                        }
                    }
                    DispatchQueue.main.async {
                        self.supportsProRAW = proRawSupported
                        self.supportsBayerRAW = bayerRawSupported
                    }

                    // In Planetary mode, enable native 60 fps if supported by the current format
                    if highSpeed {
                        let supports60 = device.activeFormat.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.0 }
                        if !supports60 {
                            if let fmt60 = device.formats.first(where: { fmt in
                                let sub = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
                                let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                                let okSub = (sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                                let okFps = fmt.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.0 }
                                return okSub && dims.width == 1920 && dims.height == 1080 && okFps
                            }) {
                                try? device.lockForConfiguration()
                                device.activeFormat = fmt60
                                device.unlockForConfiguration()
                            }
                        }
                        if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= 59.0 }) {
                            try? device.lockForConfiguration()
                            let fps60 = CMTime(value: 1, timescale: 60)
                            device.activeVideoMinFrameDuration = fps60
                            device.activeVideoMaxFrameDuration = fps60
                            device.unlockForConfiguration()
                        }
                    }

                    self.configuredDeviceID = device.uniqueID
                    self.configuredHighSpeed = highSpeed
                } catch {
                    print("[StarStackCam] Config error: \(error)")
                    self.session.commitConfiguration()
                    return
                }
                self.session.commitConfiguration()
            }

            let fmt = device.activeFormat
            let minD = max(0.0005, CMTimeGetSeconds(fmt.minExposureDuration))
            let maxD = highSpeed
                ? min(0.066, CMTimeGetSeconds(fmt.maxExposureDuration))
                : min(0.85, CMTimeGetSeconds(fmt.maxExposureDuration) * 0.90)
            let minI = fmt.minISO
            let maxI = fmt.maxISO
            let maxZ = min(6.0, fmt.videoMaxZoomFactor)

            DispatchQueue.main.async {
                self.minExposureSeconds = minD
                self.maxExposureSeconds = maxD
                self.minISO = minI
                self.maxISO = maxI
                self.maxZoomFactor = maxZ
                self.exposureSeconds = min(max(self.exposureSeconds, minD), maxD)
                self.isoValue = min(max(self.isoValue, minI), maxI)
            }

            if !self.session.isRunning {
                self.session.startRunning()
            }
            self.sessionStartedAt = CACurrentMediaTime()
            self.sessionQueue.asyncAfter(deadline: .now() + 0.15) {
                guard self.session.isRunning else { return }
                self.applyCameraControls()
            }
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let actualExp: Double = {
            if let dev = self.activeDevice {
                let s = CMTimeGetSeconds(dev.exposureDuration)
                if s.isFinite && s > 0.001 { return min(2.0, s) }
            }
            return max(0.01, self.exposureSeconds)
        }()

        // Time-bounded 1.3s ramp-up guard right after startRunning() for manual long exposures
        let sinceStart = CACurrentMediaTime() - self.sessionStartedAt
        if !self.autoExposure && self.exposureSeconds >= 0.25 && sinceStart < 1.3 && actualExp < 0.18 {
            return
        }

        let gyro = currentGyroRmsDegPerSec
        let roll = currentCumulativeRollDeg
        onColorFrame?(pb, actualExp, gyro, roll)
    }

    /// Trigger a single 12-bit Apple ProRAW (or Bayer RAW / `.quality` fallback) still capture
    /// with hardware OIS active. Delivers raw DNG/image bytes via `onRawStillPhoto`.
    func captureRawStillFrame() {
        sessionQueue.async {
            guard !self.highSpeedPlanetaryMode,
                  self.session.isRunning,
                  let pOut = self.photoOutput,
                  !self.isCapturingStillPhoto else {
                return
            }

            let rawTypes = pOut.availableRawPhotoPixelFormatTypes
            let settings: AVCapturePhotoSettings
            var usingProRAW = false

            if pOut.isAppleProRAWEnabled,
               let proRawFmt = rawTypes.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) {
                settings = AVCapturePhotoSettings(rawPixelFormatType: proRawFmt)
                usingProRAW = true
            } else if let bayerFmt = rawTypes.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) {
                settings = AVCapturePhotoSettings(rawPixelFormatType: bayerFmt)
            } else {
                settings = AVCapturePhotoSettings()
            }

            if pOut.supportedFlashModes.contains(.off) {
                settings.flashMode = .off
            }
            // Note: Bayer RAW requires <= .balanced prioritization; Apple ProRAW & processed stills allow .quality
            if usingProRAW || rawTypes.isEmpty {
                settings.photoQualityPrioritization = self.minQualityPrioritization(.quality, pOut.maxPhotoQualityPrioritization)
            } else {
                settings.photoQualityPrioritization = self.minQualityPrioritization(.balanced, pOut.maxPhotoQualityPrioritization)
            }

            let actualExp: Double = {
                if let dev = self.activeDevice {
                    let s = CMTimeGetSeconds(dev.exposureDuration)
                    if s.isFinite && s > 0.001 { return min(2.0, s) }
                }
                return max(0.01, self.exposureSeconds)
            }()

            self.isCapturingStillPhoto = true
            self.pendingStillExp = actualExp
            self.pendingStillGyro = self.currentGyroRmsDegPerSec
            self.pendingStillRollDeg = self.currentCumulativeRollDeg

            pOut.capturePhoto(with: settings, delegate: self)
        }
    }

    private func minQualityPrioritization(
        _ a: AVCapturePhotoOutput.QualityPrioritization,
        _ b: AVCapturePhotoOutput.QualityPrioritization
    ) -> AVCapturePhotoOutput.QualityPrioritization {
        a.rawValue <= b.rawValue ? a : b
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        let exp = pendingStillExp
        let gyro = pendingStillGyro
        let roll = pendingStillRollDeg
        let data = photo.fileDataRepresentation()
        let errMsg = error?.localizedDescription

        sessionQueue.async {
            self.isCapturingStillPhoto = false
        }

        photoProcessQueue.async { [weak self] in
            self?.onRawStillPhoto?(data, exp, gyro, roll, errMsg)
        }
    }
}

/// Persistent portrait-locked live camera preview layer (hidden via opacity rather than torn down).
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        view.lockPortraitConnection()
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.lockPortraitConnection()
    }

    final class PreviewContainerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            lockPortraitConnection()
        }

        func lockPortraitConnection() {
            guard let conn = previewLayer.connection else { return }
            if #available(iOS 17.0, *) {
                if conn.isVideoRotationAngleSupported(90) && conn.videoRotationAngle != 90 {
                    conn.videoRotationAngle = 90
                }
            } else if conn.isVideoOrientationSupported && conn.videoOrientation != .portrait {
                conn.videoOrientation = .portrait
            }
        }
    }
}
