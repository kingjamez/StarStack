import Combine
import CoreVideo
import Foundation
import PhotosUI
import SwiftUI
import UIKit

@MainActor
final class StarStackViewModel: ObservableObject {
    @Published var imagingMode: ImagingMode = .deepSky
    @Published var runState: CaptureRunState = .framing
    @Published var telemetry: StackTelemetryModel = .empty
    @Published var stackedImage: UIImage? = nil
    @Published var showRawLivePreview: Bool = false
    @Published var showEyepieceReticle: Bool = true
    @Published var redNightChrome: Bool = true

    // Planetary / Lunar Lucky-Imaging State
    @Published var isPlanetaryRecording: Bool = false
    @Published var isPlanetaryStacking: Bool = false
    @Published var planetaryTelemetry: PlanetaryTelemetryModel = .empty
    @Published var planetaryImage: UIImage? = nil
    @Published var planetaryFPS: Double = 0.0
    @Published var planetaryRecordSeconds: Double = 0.0
    @Published var planetaryConfig = PlanetaryCaptureConfigModel() {
        didSet { syncPlanetaryConfigToEngine() }
    }
    @Published var planetaryParams = PlanetaryProcessParamsModel() {
        didSet { schedulePlanetaryRerender() }
    }

    // Shared Telescope Target-Centering Guider (PHD2 Multi-Star + Planetary Disk)
    @Published var guideConfig = GuideConfigModel() {
        didSet {
            activeGuideCadence = guideConfig.cadence_seconds
            syncGuiderConfigToEngine()
            saveMountAndGuidePrefs()
        }
    }
    @Published var guideTelemetry: GuideTelemetryModel = .idle
    @Published var mountConfig = MountConnectionConfig() {
        didSet {
            activeMountConfig = mountConfig
            saveMountAndGuidePrefs()
        }
    }
    @Published var mountConnected: Bool = true
    @Published var mountStatusText: String = "Dry-Run ready (pulses logged, no mount)"
    @Published var lastMountPulseLog: String = "No pulses sent yet"

    @Published var liveFocusStars: Int = 0
    @Published var liveFocusFwhm: Double? = nil
    @Published var liveGyroRms: Double = 0.0
    @Published var toastMessage: String? = nil
    @Published var exportedFileURL: URL? = nil

    // Night-Mode-inspired Live Modes + Photos Multi-Image Importer
    @Published var deepSkyCaptureMode: DeepSkyCaptureMode = .liveVideo
    @Published var enableOIS: Bool = true
    @Published var supportsProRAW: Bool = false
    @Published var supportsBayerRAW: Bool = false
    @Published var isImportingPhotos: Bool = false
    @Published var importProgressText: String = ""

    @Published var stackConfig = StackConfigModel() {
        didSet {
            activeMaxWorkingDim = Int(stackConfig.max_working_dim)
            syncConfigToEngine()
        }
    }
    @Published var processParams = ProcessParamsModel() {
        didSet { scheduleRerender() }
    }

    // Mirrored camera controls for smooth SwiftUI binding
    @Published var availableLenses: [AvailableLens] = []
    @Published var selectedLens: AvailableLens?
    @Published var autoExposure: Bool = false
    @Published var exposureSeconds: Double = 0.85
    @Published var isoValue: Float = 3200
    @Published var minExposureSeconds: Double = 0.0005
    @Published var maxExposureSeconds: Double = 0.85
    @Published var minISO: Float = 54
    @Published var maxISO: Float = 6400
    @Published var manualFocus: Bool = true
    @Published var focusPosition: Float = 1.0
    @Published var videoZoomFactor: CGFloat = 1.0
    @Published var maxZoomFactor: CGFloat = 4.0
    @Published var lockWhiteBalance: Bool = true

    let cameraManager = CameraManager()
    private let mountClient = MountClient()
    private let bridge: StarStackBridge?
    private let renderQueue = DispatchQueue(label: "com.starstack.render", qos: .userInitiated)
    private var rerenderWorkItem: DispatchWorkItem?
    private var planetaryRerenderWorkItem: DispatchWorkItem?
    private var lastFrameProcessTime: CFTimeInterval = 0
    private var lastFocusMeasureTime: CFTimeInterval = 0
    private var lastPlanetaryUITick: CFTimeInterval = 0
    private var planetaryRecStartTime: CFTimeInterval = 0
    private var planetaryFpsWindowStart: CFTimeInterval = 0
    private var planetaryFpsFrames: Int = 0
    private let mountPrefsKey = "starstack.mount.config.v1"
    private let guidePrefsKey = "starstack.guide.config.v1"
    private var isLoadingPrefs = true

    nonisolated(unsafe) private var activeImagingMode: ImagingMode = .deepSky
    nonisolated(unsafe) private var activeDeepSkyCaptureMode: DeepSkyCaptureMode = .liveVideo
    nonisolated(unsafe) private var activeMaxWorkingDim: Int = 1280
    nonisolated(unsafe) private var isWaitingForRawStill: Bool = false
    nonisolated(unsafe) private var rawStillSentAt: CFTimeInterval = 0
    nonisolated(unsafe) private var activeRunState: CaptureRunState = .framing
    nonisolated(unsafe) private var activePlanetaryRec: Bool = false
    nonisolated(unsafe) private var activeGuiderEnabled: Bool = false
    nonisolated(unsafe) private var activeGuideCadence: Double = 2.0
    nonisolated(unsafe) private var guiderNextAllowedTime: CFTimeInterval = 0
    nonisolated(unsafe) private var activeMountConfig = MountConnectionConfig()
    nonisolated(unsafe) private var isBusyProcessingFrame = false

    init() {
        self.bridge = StarStackBridge()
        loadMountAndGuidePrefs()
        bindMountClient()
        bindCamera()
        syncConfigToEngine()
        syncParamsToEngine()
        syncPlanetaryConfigToEngine()
        syncPlanetaryParamsToEngine()
        syncGuiderConfigToEngine()
        cameraManager.startCamera()
    }

    private func bindMountClient() {
        mountClient.onStatusChange = { [weak self] connected, msg in
            self?.mountConnected = connected
            self?.mountStatusText = msg
        }
        mountClient.connect(config: mountConfig)
    }

    private func loadMountAndGuidePrefs() {
        let defaults = UserDefaults.standard
        let dec = JSONDecoder()
        if let d = defaults.data(forKey: mountPrefsKey),
           let cfg = try? dec.decode(MountConnectionConfig.self, from: d) {
            mountConfig = cfg
            activeMountConfig = cfg
        }
        if let d = defaults.data(forKey: guidePrefsKey),
           let cfg = try? dec.decode(GuideConfigModel.self, from: d) {
            guideConfig = cfg
            activeGuideCadence = cfg.cadence_seconds
        }
        isLoadingPrefs = false
    }

    private func saveMountAndGuidePrefs() {
        guard !isLoadingPrefs else { return }
        let enc = JSONEncoder()
        if let d = try? enc.encode(mountConfig) {
            UserDefaults.standard.set(d, forKey: mountPrefsKey)
        }
        if let d = try? enc.encode(guideConfig) {
            UserDefaults.standard.set(d, forKey: guidePrefsKey)
        }
    }

    func switchImagingMode(_ mode: ImagingMode) {
        guard mode != imagingMode else { return }
        setRunState(.framing)
        stopPlanetaryRecording()
        imagingMode = mode
        activeImagingMode = mode
        showRawLivePreview = false

        if mode == .planetary {
            // Switch to fast planetary shutter (1/125s, ISO 160) & 60 fps pipeline
            if !guideTelemetry.state.isActive {
                guideConfig.track_mode = .planetaryDisk
            }
            autoExposure = false
            exposureSeconds = 0.008
            isoValue = 160
            cameraManager.autoExposure = false
            cameraManager.exposureSeconds = 0.008
            cameraManager.isoValue = 160
            cameraManager.setHighSpeedPlanetaryMode(true)
        } else {
            // Switch back to Deep Sky long-exposure `.photo` pipeline (0.85s, ISO 3200)
            if !guideTelemetry.state.isActive {
                guideConfig.track_mode = .multiStarPhd2
            }
            autoExposure = false
            exposureSeconds = 0.85
            isoValue = 3200
            cameraManager.autoExposure = false
            cameraManager.exposureSeconds = 0.85
            cameraManager.isoValue = 3200
            cameraManager.setHighSpeedPlanetaryMode(false)
        }
    }

    private func bindCamera() {
        cameraManager.$availableLenses.assign(to: &$availableLenses)
        cameraManager.$selectedLens.assign(to: &$selectedLens)
        cameraManager.$minExposureSeconds.assign(to: &$minExposureSeconds)
        cameraManager.$maxExposureSeconds.assign(to: &$maxExposureSeconds)
        cameraManager.$minISO.assign(to: &$minISO)
        cameraManager.$maxISO.assign(to: &$maxISO)
        cameraManager.$maxZoomFactor.assign(to: &$maxZoomFactor)
        cameraManager.$supportsProRAW.assign(to: &$supportsProRAW)
        cameraManager.$supportsBayerRAW.assign(to: &$supportsBayerRAW)

        cameraManager.onRawStillPhoto = { [weak self] data, exp, gyro, roll, errMsg in
            guard let self, let bridge = self.bridge else { return }
            defer { self.isWaitingForRawStill = false }
            guard let data else {
                if let errMsg {
                    DispatchQueue.main.async { self.showToast("RAW capture error: \(errMsg)") }
                }
                return
            }
            guard self.activeRunState == .stacking, self.activeImagingMode == .deepSky else { return }
            let maxDim = self.activeMaxWorkingDim
            guard let decoded = StarStackBridge.decodeImageDataToRGBA16(data, maxDim: maxDim) else {
                DispatchQueue.main.async { self.showToast("Failed to decode 12-bit RAW frame") }
                return
            }
            let useExp = decoded.exifExposureSeconds ?? exp
            if let tel = bridge.pushLightRGBA16(
                decoded,
                exposureSeconds: useExp,
                gyroRateDegPerSec: gyro,
                imuRotHintDeg: roll,
                isImported: false
            ) {
                if tel.accepted_frames == 1 && tel.last_accepted {
                    self.cameraManager.resetRollReference()
                }
                let img = tel.last_accepted ? bridge.copyPreviewImage() : nil
                DispatchQueue.main.async {
                    self.liveGyroRms = gyro
                    self.telemetry = tel
                    if let img {
                        self.stackedImage = img
                    }
                }
            }
        }

        cameraManager.onColorFrame = { [weak self] pb, actualExp, gyro, roll in
            guard let self, let bridge = self.bridge else { return }
            let now = CACurrentMediaTime()

            // MARK: Periodic Mount Target-Centering Guider Tick (works in BOTH Deep Sky & Planetary!)
            if self.activeGuiderEnabled && now >= self.guiderNextAllowedTime && !self.isBusyProcessingFrame {
                self.isBusyProcessingFrame = true
                let gTel = bridge.stepGuiderBGRA(pb)
                self.isBusyProcessingFrame = false
                if let gTel {
                    let raMs = Int(gTel.pulse.ra_ms)
                    let decMs = Int(gTel.pulse.dec_ms)
                    let maxPulseSec = Double(max(abs(raMs), abs(decMs))) / 1000.0
                    let minWait = gTel.state.isCalibrating ? max(1.2, maxPulseSec + 0.55) : max(self.activeGuideCadence, maxPulseSec + 0.35)
                    self.guiderNextAllowedTime = now + minWait
                    if !gTel.state.isActive {
                        self.activeGuiderEnabled = false
                    }
                    if raMs != 0 || decMs != 0 {
                        let mCfg = self.activeMountConfig
                        self.mountClient.sendPulse(raMs: raMs, decMs: decMs, config: mCfg) { [weak self] logMsg in
                            DispatchQueue.main.async {
                                self?.lastMountPulseLog = logMsg
                            }
                        }
                    }
                    DispatchQueue.main.async {
                        self.guideTelemetry = gTel
                    }
                }
            }

            // MARK: Planetary / Lunar 60fps Path
            if self.activeImagingMode == .planetary {
                if self.activePlanetaryRec {
                    // High-speed uncompressed ROI capture & sharpness scoring on every frame!
                    guard !self.isBusyProcessingFrame else { return }
                    self.isBusyProcessingFrame = true
                    let tel = bridge.pushPlanetaryBGRA(pb)
                    self.isBusyProcessingFrame = false

                    self.planetaryFpsFrames += 1
                    let dtFps = now - self.planetaryFpsWindowStart
                    var computedFps: Double? = nil
                    if dtFps >= 0.45 {
                        computedFps = Double(self.planetaryFpsFrames) / dtFps
                        self.planetaryFpsFrames = 0
                        self.planetaryFpsWindowStart = now
                    }
                    // Throttle SwiftUI telemetry updates to ~10 Hz so 60 fps capture stays silky smooth
                    if let tel, (now - self.lastPlanetaryUITick) >= 0.10 {
                        self.lastPlanetaryUITick = now
                        let elapsed = max(0, now - self.planetaryRecStartTime)
                        DispatchQueue.main.async {
                            self.planetaryTelemetry = tel
                            self.planetaryRecordSeconds = elapsed
                            if let fps = computedFps {
                                self.planetaryFPS = fps
                            }
                        }
                    }
                } else {
                    // Live planet/lunar auto-tracking reticle & sharpness focus assist at ~8 Hz
                    guard !self.isBusyProcessingFrame, (now - self.lastPlanetaryUITick) >= 0.12 else { return }
                    self.lastPlanetaryUITick = now
                    self.isBusyProcessingFrame = true
                    let tel = bridge.probePlanetaryBGRA(pb)
                    self.isBusyProcessingFrame = false
                    if let tel {
                        DispatchQueue.main.async {
                            self.planetaryTelemetry = tel
                        }
                    }
                }
                return
            }

            // MARK: Deep Sky Long-Exposure Live-Stack Path
            let state = self.activeRunState
            switch state {
            case .framing:
                guard !self.isBusyProcessingFrame, (now - self.lastFocusMeasureTime) >= 0.65 else { return }
                self.lastFocusMeasureTime = now
                self.isBusyProcessingFrame = true
                let focus = bridge.measurePreviewFWHM(pb)
                self.isBusyProcessingFrame = false
                DispatchQueue.main.async {
                    self.liveGyroRms = gyro
                    if let focus {
                        self.liveFocusStars = focus.detected_stars
                        self.liveFocusFwhm = focus.median_fwhm_px
                    }
                }

            case .stacking:
                // 12-bit Apple ProRAW / Bayer RAW still burst mode
                if self.activeDeepSkyCaptureMode == .rawStill12Bit {
                    let timedOut = (now - self.rawStillSentAt) > 6.5
                    guard !self.isWaitingForRawStill || timedOut else { return }
                    guard (now - self.lastFrameProcessTime) >= 0.35 else { return }
                    self.lastFrameProcessTime = now
                    self.isWaitingForRawStill = true
                    self.rawStillSentAt = now
                    self.cameraManager.captureRawStillFrame()
                    return
                }

                // Live 8-bit video / Burst OIS mode with IMU roll hint
                let minInterval = actualExp >= 0.35 ? actualExp * 0.75 : max(0.18, actualExp * 0.85)
                guard !self.isBusyProcessingFrame, (now - self.lastFrameProcessTime) >= minInterval else { return }
                self.lastFrameProcessTime = now
                self.isBusyProcessingFrame = true
                if let tel = bridge.pushLightBGRA(
                    pb,
                    exposureSeconds: actualExp,
                    gyroRateDegPerSec: gyro,
                    imuRotHintDeg: roll
                ) {
                    if tel.accepted_frames == 1 && tel.last_accepted {
                        self.cameraManager.resetRollReference()
                    }
                    let img = tel.last_accepted ? bridge.copyPreviewImage() : nil
                    self.isBusyProcessingFrame = false
                    DispatchQueue.main.async {
                        self.liveGyroRms = gyro
                        self.telemetry = tel
                        if let img {
                            self.stackedImage = img
                        }
                    }
                } else {
                    self.isBusyProcessingFrame = false
                }

            case .capturingDark(let collected, let target):
                let minInterval = actualExp >= 0.35 ? actualExp * 0.75 : 0.25
                guard !self.isBusyProcessingFrame, (now - self.lastFrameProcessTime) >= minInterval else { return }
                self.lastFrameProcessTime = now
                self.isBusyProcessingFrame = true
                let tel = bridge.pushDarkBGRA(pb)
                self.isBusyProcessingFrame = false
                let nextCount = collected + 1
                DispatchQueue.main.async {
                    if let tel { self.telemetry = tel }
                    if nextCount >= target {
                        self.setRunState(.framing)
                        self.showToast("Master Dark captured (\(target) frames)")
                    } else {
                        self.setRunState(.capturingDark(collected: nextCount, target: target))
                    }
                }

            case .capturingFlat(let collected, let target):
                let minInterval = actualExp >= 0.35 ? actualExp * 0.75 : 0.25
                guard !self.isBusyProcessingFrame, (now - self.lastFrameProcessTime) >= minInterval else { return }
                self.lastFrameProcessTime = now
                self.isBusyProcessingFrame = true
                let tel = bridge.pushFlatBGRA(pb)
                self.isBusyProcessingFrame = false
                let nextCount = collected + 1
                DispatchQueue.main.async {
                    if let tel { self.telemetry = tel }
                    if nextCount >= target {
                        self.setRunState(.framing)
                        self.showToast("Master Flat captured (\(target) frames)")
                    } else {
                        self.setRunState(.capturingFlat(collected: nextCount, target: target))
                    }
                }
            }
        }
    }

    // MARK: - Deep Sky Actions

    private func setRunState(_ newState: CaptureRunState) {
        runState = newState
        activeRunState = newState
    }

    func toggleStacking() {
        switch runState {
        case .stacking:
            isWaitingForRawStill = false
            setRunState(.framing)
        default:
            showRawLivePreview = false
            if telemetry.accepted_frames == 0 {
                cameraManager.resetRollReference()
            }
            setRunState(.stacking)
        }
    }

    func selectDeepSkyCaptureMode(_ mode: DeepSkyCaptureMode) {
        deepSkyCaptureMode = mode
        activeDeepSkyCaptureMode = mode
        isWaitingForRawStill = false

        switch mode {
        case .liveVideo:
            exposureSeconds = min(maxExposureSeconds, 0.85)
            stackConfig.max_gyro_rate_deg_s = 1.8
            applyCameraControls()
            showToast("Live 8-bit Video (up to 0.85s + IMU)")
        case .handheldBurst:
            // Apple Night Mode's short-subframe trick: 0.25s + OIS ON + IMU roll recovery
            autoExposure = false
            exposureSeconds = min(maxExposureSeconds, 0.25)
            isoValue = min(maxISO, 3200)
            enableOIS = true
            stackConfig.max_gyro_rate_deg_s = 2.8
            applyCameraControls()
            showToast("Burst OIS (0.25s + Sensor-Shift OIS + IMU)")
        case .rawStill12Bit:
            autoExposure = false
            exposureSeconds = min(maxExposureSeconds, 0.85)
            enableOIS = true
            stackConfig.max_gyro_rate_deg_s = 2.2
            applyCameraControls()
            let label = supportsProRAW ? "12-bit Apple ProRAW Still Burst" : (supportsBayerRAW ? "12-bit Bayer RAW Still Burst" : "High-Quality Still Burst")
            showToast(label)
        }
    }

    /// Import & stack multiple native Apple Night Mode (HEIC/JPEG) or 12-bit Apple ProRAW (DNG)
    /// photos straight from the user's Photos library!
    func importAndStackPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty, !isImportingPhotos else { return }
        if imagingMode != .deepSky {
            switchImagingMode(.deepSky)
        }
        setRunState(.framing)
        showRawLivePreview = false
        isImportingPhotos = true
        importProgressText = "Preparing \(items.count) photos..."

        let maxDim = activeMaxWorkingDim
        Task { @MainActor [weak self] in
            guard let self, let bridge = self.bridge else { return }

            // Start fresh stack for the imported Night Mode / ProRAW set
            let resetTel: StackTelemetryModel? = await withCheckedContinuation { cont in
                self.renderQueue.async {
                    cont.resume(returning: bridge.resetStack())
                }
            }
            if let resetTel { self.telemetry = resetTel }
            self.stackedImage = nil

            var sawLinearRaw = false
            var latestTel: StackTelemetryModel? = nil

            for (idx, item) in items.enumerated() {
                self.importProgressText = "Stacking photo \(idx + 1)/\(items.count)..."
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    continue
                }

                let result: (StackTelemetryModel?, UIImage?, Bool) = await withCheckedContinuation { cont in
                    self.renderQueue.async {
                        guard let decoded = StarStackBridge.decodeImageDataToRGBA16(data, maxDim: maxDim) else {
                            cont.resume(returning: (nil, nil, false))
                            return
                        }
                        let exp = decoded.exifExposureSeconds ?? 3.0
                        let tel = bridge.pushLightRGBA16(
                            decoded,
                            exposureSeconds: exp,
                            gyroRateDegPerSec: 0.0,
                            imuRotHintDeg: nil,
                            isImported: true
                        )
                        let img = (tel?.last_accepted == true) ? bridge.copyPreviewImage() : nil
                        cont.resume(returning: (tel, img, decoded.isRawDNG))
                    }
                }

                if result.2 { sawLinearRaw = true }
                if let tel = result.0 {
                    latestTel = tel
                    self.telemetry = tel
                }
                if let img = result.1 {
                    self.stackedImage = img
                }
            }

            // Gently tune stretch: Apple Night Mode HEICs are already tone-mapped, while RAW DNGs benefit from auto-stretch
            if let finalTel = latestTel, finalTel.accepted_frames > 0 {
                if sawLinearRaw {
                    self.autoStretch()
                } else {
                    var gentle = self.processParams
                    gentle.asinh_stretch = 0.20
                    gentle.gradient_removal = 0.35
                    gentle.black_point = 0.005
                    gentle.midtones = 0.48
                    gentle.contrast = 1.05
                    gentle.saturation = 1.15
                    gentle.denoise = 0.15
                    self.processParams = gentle
                }
                let expStr = finalTel.total_exposure_s >= 60.0
                    ? String(format: "%dm %02ds", Int(finalTel.total_exposure_s) / 60, Int(finalTel.total_exposure_s) % 60)
                    : String(format: "%.1fs", finalTel.total_exposure_s)
                self.showToast("Stacked \(finalTel.accepted_frames)/\(items.count) Photos (\(expStr))!")
            } else {
                self.showToast("Could not align selected photos")
            }

            self.isImportingPhotos = false
            self.importProgressText = ""
        }
    }

    func resetStack() {
        isWaitingForRawStill = false
        setRunState(.framing)
        cameraManager.resetRollReference()
        renderQueue.async { [weak self] in
            guard let self, let tel = self.bridge?.resetStack() else { return }
            DispatchQueue.main.async {
                self.telemetry = tel
                self.stackedImage = nil
                self.showToast("Stack cleared")
            }
        }
    }

    func startDarkCalibration(frames: Int = 5) {
        renderQueue.async { [weak self] in
            _ = self?.bridge?.clearDark()
            DispatchQueue.main.async {
                self?.setRunState(.capturingDark(collected: 0, target: frames))
            }
        }
    }

    func startFlatCalibration(frames: Int = 5) {
        renderQueue.async { [weak self] in
            _ = self?.bridge?.clearFlat()
            DispatchQueue.main.async {
                self?.setRunState(.capturingFlat(collected: 0, target: frames))
            }
        }
    }

    func clearDark() {
        renderQueue.async { [weak self] in
            guard let self, let tel = self.bridge?.clearDark() else { return }
            DispatchQueue.main.async {
                self.telemetry = tel
                self.showToast("Master Dark cleared")
            }
        }
    }

    func clearFlat() {
        renderQueue.async { [weak self] in
            guard let self, let tel = self.bridge?.clearFlat() else { return }
            DispatchQueue.main.async {
                self.telemetry = tel
                self.showToast("Master Flat cleared")
            }
        }
    }

    func autoStretch() {
        renderQueue.async { [weak self] in
            guard let self, let bridge = self.bridge, let newParams = bridge.autoStretch() else { return }
            let img = bridge.copyPreviewImage()
            DispatchQueue.main.async {
                self.processParams = newParams
                if let img { self.stackedImage = img }
                self.showToast("Auto-Stretch applied")
            }
        }
    }

    func resetProcessingParams() {
        let vig = processParams.vignette_radius
        var fresh = ProcessParamsModel()
        fresh.vignette_radius = vig
        processParams = fresh
    }

    // MARK: - Planetary / Lunar Actions

    func togglePlanetaryRecording() {
        if isPlanetaryRecording {
            stopPlanetaryRecording()
        } else {
            startPlanetaryRecording()
        }
    }

    func startPlanetaryRecording() {
        showRawLivePreview = true
        planetaryImage = nil
        planetaryFPS = 0.0
        planetaryRecordSeconds = 0.0
        planetaryRecStartTime = CACurrentMediaTime()
        planetaryFpsWindowStart = planetaryRecStartTime
        planetaryFpsFrames = 0
        let cfg = planetaryConfig
        renderQueue.async { [weak self] in
            guard let self, let bridge = self.bridge else { return }
            _ = bridge.setPlanetaryConfig(cfg)
            let tel = bridge.resetPlanetary()
            DispatchQueue.main.async {
                if let tel { self.planetaryTelemetry = tel }
                self.isPlanetaryRecording = true
                self.activePlanetaryRec = true
            }
        }
    }

    func stopPlanetaryRecording() {
        guard isPlanetaryRecording else { return }
        isPlanetaryRecording = false
        activePlanetaryRec = false
        renderQueue.async { [weak self] in
            guard let self, let tel = self.bridge?.planetaryTelemetry() else { return }
            DispatchQueue.main.async {
                self.planetaryTelemetry = tel
                self.showToast("Captured \(tel.captured_frames)f — kept top \(tel.kept_frames) sharpest!")
            }
        }
    }

    func stackBestPlanetaryFrames() {
        guard !isPlanetaryStacking else { return }
        stopPlanetaryRecording()
        let keepPct = planetaryConfig.stack_top_percent
        let drizzle = planetaryConfig.drizzle_15x
        isPlanetaryStacking = true
        showToast(String(format: "Aligning & stacking top %.0f%%...", keepPct))

        let params = planetaryParams
        renderQueue.async { [weak self] in
            guard let self, let bridge = self.bridge else { return }
            _ = bridge.setPlanetaryParams(params)
            let tel = bridge.stackPlanetaryBest(keepPercent: keepPct, drizzle15x: drizzle)
            let img = bridge.copyPlanetaryPreviewImage()
            DispatchQueue.main.async {
                self.isPlanetaryStacking = false
                if let tel { self.planetaryTelemetry = tel }
                if let img {
                    self.planetaryImage = img
                    self.showRawLivePreview = false
                    self.showToast("Stacked \(tel?.stacked_frames ?? 0) sharpest frames!")
                } else {
                    self.showToast("Record a burst first!")
                }
            }
        }
    }

    func autoPlanetaryRGBAlign() {
        renderQueue.async { [weak self] in
            guard let self, let bridge = self.bridge, let aligned = bridge.autoPlanetaryRGBAlign() else { return }
            let img = bridge.copyPlanetaryPreviewImage()
            let tel = bridge.planetaryTelemetry()
            DispatchQueue.main.async {
                self.planetaryParams = aligned
                if let img { self.planetaryImage = img }
                if let tel { self.planetaryTelemetry = tel }
                self.showToast("Auto RGB Dispersion Align applied")
            }
        }
    }

    func resetPlanetaryParams() {
        planetaryParams = PlanetaryProcessParamsModel()
    }

    func resetPlanetaryAll() {
        stopPlanetaryRecording()
        renderQueue.async { [weak self] in
            guard let self, let tel = self.bridge?.resetPlanetary() else { return }
            DispatchQueue.main.async {
                self.planetaryTelemetry = tel
                self.planetaryImage = nil
                self.planetaryRecordSeconds = 0
                self.planetaryFPS = 0
                self.showToast("Planetary capture cleared")
            }
        }
    }

    // MARK: - Telescope Target-Centering Guider & Mount Actions

    func connectMount() {
        mountClient.connect(config: mountConfig)
    }

    func disconnectMount() {
        stopGuider()
        mountClient.disconnect()
    }

    func selectMountProtocol(_ proto: MountProtocolType) {
        mountConfig.proto = proto
        if proto != .dryRun {
            mountConfig.port = proto.defaultPort
        }
        mountClient.connect(config: mountConfig)
    }

    func startGuiderCalibration() {
        let cfg = guideConfig
        renderQueue.async { [weak self] in
            guard let self, let bridge = self.bridge else { return }
            _ = bridge.setGuiderConfig(cfg)
            let tel = bridge.startGuiderCalibration()
            self.guiderNextAllowedTime = 0
            self.activeGuiderEnabled = true
            DispatchQueue.main.async {
                if let tel { self.guideTelemetry = tel }
                self.showToast("Auto-calibrating East & North...")
            }
        }
    }

    func toggleGuider() {
        if guideTelemetry.state.isActive {
            stopGuider()
        } else {
            let cfg = guideConfig
            renderQueue.async { [weak self] in
                guard let self, let bridge = self.bridge else { return }
                _ = bridge.setGuiderConfig(cfg)
                let tel = bridge.startGuider()
                self.guiderNextAllowedTime = 0
                self.activeGuiderEnabled = true
                DispatchQueue.main.async {
                    if let tel { self.guideTelemetry = tel }
                    self.showToast("Target-centering guider ON")
                }
            }
        }
    }

    func stopGuider() {
        activeGuiderEnabled = false
        renderQueue.async { [weak self] in
            guard let self, let tel = self.bridge?.stopGuider() else { return }
            DispatchQueue.main.async {
                self.guideTelemetry = tel
            }
        }
    }

    func recenterGuiderLock() {
        renderQueue.async { [weak self] in
            self?.bridge?.recenterGuiderLock()
            DispatchQueue.main.async {
                self?.showToast("Re-locked current position as center")
            }
        }
    }

    func sendManualMountNudge(raMs: Int, decMs: Int) {
        let cfg = mountConfig
        mountClient.sendPulse(raMs: raMs, decMs: decMs, config: cfg) { [weak self] logMsg in
            DispatchQueue.main.async {
                self?.lastMountPulseLog = logMsg
                self?.showToast(logMsg)
            }
        }
    }

    private func syncGuiderConfigToEngine() {
        let cfg = guideConfig
        renderQueue.async { [weak self] in
            _ = self?.bridge?.setGuiderConfig(cfg)
        }
    }

    // MARK: - Camera & Export Helpers

    func applyCameraControls() {
        cameraManager.autoExposure = autoExposure
        cameraManager.exposureSeconds = exposureSeconds
        cameraManager.isoValue = isoValue
        cameraManager.manualFocus = manualFocus
        cameraManager.focusPosition = focusPosition
        cameraManager.videoZoomFactor = videoZoomFactor
        cameraManager.lockWhiteBalance = lockWhiteBalance
        cameraManager.enableOIS = enableOIS
        cameraManager.applyCameraControls()
    }

    func selectLens(_ lens: AvailableLens) {
        selectedLens = lens
        cameraManager.switchLens(lens)
    }

    func saveToPhotos() {
        if imagingMode == .planetary {
            guard let img = planetaryImage else {
                showToast("Stack planetary frames first")
                return
            }
            UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
            showToast("Saved \(planetaryTelemetry.stacked_frames)-frame planetary stack to Photos!")
        } else {
            guard let img = stackedImage else {
                showToast("No stacked image yet")
                return
            }
            UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
            showToast("Saved \(telemetry.accepted_frames)-frame stack to Photos!")
        }
    }

    func export16BitMasterPNG() {
        let isPlan = (imagingMode == .planetary)
        let count = isPlan ? planetaryTelemetry.stacked_frames : telemetry.accepted_frames
        guard count > 0 else {
            showToast("Stack at least 1 frame first")
            return
        }
        showToast("Encoding 16-bit PNG master...")
        let totalS = telemetry.total_exposure_s
        renderQueue.async { [weak self] in
            guard let self else { return }
            let png16 = isPlan
                ? self.bridge?.exportPlanetaryPNG16Data()
                : self.bridge?.exportPNG16Data()
            guard let png16 else {
                DispatchQueue.main.async { self.showToast("16-bit export failed") }
                return
            }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let dir = docs.appendingPathComponent("Masters", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd_HHmmss"
            let name = isPlan
                ? String(format: "StarStack_Planetary_%@_%df_16bit.png", df.string(from: Date()), count)
                : String(format: "StarStack_DSO_%@_%df_%.0fs_16bit.png", df.string(from: Date()), count, totalS)
            let url = dir.appendingPathComponent(name)
            do {
                try png16.write(to: url, options: .atomic)
                DispatchQueue.main.async {
                    self.exportedFileURL = url
                    self.showToast("Saved 16-bit PNG in Files → StarStack → Masters")
                }
            } catch {
                DispatchQueue.main.async {
                    self.showToast("Failed saving file: \(error.localizedDescription)")
                }
            }
        }
    }

    private func syncConfigToEngine() {
        let cfg = stackConfig
        renderQueue.async { [weak self] in
            _ = self?.bridge?.setConfig(cfg)
        }
    }

    private func syncParamsToEngine() {
        let p = processParams
        renderQueue.async { [weak self] in
            _ = self?.bridge?.setProcessParams(p)
        }
    }

    private func syncPlanetaryConfigToEngine() {
        let cfg = planetaryConfig
        renderQueue.async { [weak self] in
            _ = self?.bridge?.setPlanetaryConfig(cfg)
        }
    }

    private func syncPlanetaryParamsToEngine() {
        let p = planetaryParams
        renderQueue.async { [weak self] in
            _ = self?.bridge?.setPlanetaryParams(p)
        }
    }

    private func scheduleRerender() {
        rerenderWorkItem?.cancel()
        let params = processParams
        let item = DispatchWorkItem { [weak self] in
            guard let self, let bridge = self.bridge else { return }
            _ = bridge.setProcessParams(params)
            if bridge.rerenderPreview(), let img = bridge.copyPreviewImage() {
                DispatchQueue.main.async {
                    self.stackedImage = img
                }
            }
        }
        rerenderWorkItem = item
        renderQueue.asyncAfter(deadline: .now() + 0.045, execute: item)
    }

    private func schedulePlanetaryRerender() {
        planetaryRerenderWorkItem?.cancel()
        let params = planetaryParams
        let item = DispatchWorkItem { [weak self] in
            guard let self, let bridge = self.bridge else { return }
            _ = bridge.setPlanetaryParams(params)
            if bridge.rerenderPlanetaryPreview(), let img = bridge.copyPlanetaryPreviewImage() {
                DispatchQueue.main.async {
                    self.planetaryImage = img
                }
            }
        }
        planetaryRerenderWorkItem = item
        renderQueue.asyncAfter(deadline: .now() + 0.035, execute: item)
    }

    private func showToast(_ msg: String) {
        toastMessage = msg
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if self?.toastMessage == msg {
                self?.toastMessage = nil
            }
        }
    }
}
