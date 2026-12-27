import Combine
import CoreVideo
import Foundation
import SwiftUI
import UIKit

@MainActor
final class StarStackViewModel: ObservableObject {
    @Published var runState: CaptureRunState = .framing
    @Published var telemetry: StackTelemetryModel = .empty
    @Published var stackedImage: UIImage? = nil
    @Published var showRawLivePreview: Bool = false
    @Published var showEyepieceReticle: Bool = true
    @Published var redNightChrome: Bool = true

    @Published var liveFocusStars: Int = 0
    @Published var liveFocusFwhm: Double? = nil
    @Published var liveGyroRms: Double = 0.0
    @Published var toastMessage: String? = nil
    @Published var exportedFileURL: URL? = nil

    @Published var stackConfig = StackConfigModel() {
        didSet { syncConfigToEngine() }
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
    @Published var minExposureSeconds: Double = 0.005
    @Published var maxExposureSeconds: Double = 0.85
    @Published var minISO: Float = 54
    @Published var maxISO: Float = 6400
    @Published var manualFocus: Bool = true
    @Published var focusPosition: Float = 1.0
    @Published var videoZoomFactor: CGFloat = 1.0
    @Published var maxZoomFactor: CGFloat = 3.0
    @Published var lockWhiteBalance: Bool = true

    let cameraManager = CameraManager()
    private let bridge: StarStackBridge?
    private let renderQueue = DispatchQueue(label: "com.starstack.render", qos: .userInitiated)
    private var rerenderWorkItem: DispatchWorkItem?
    private var lastFrameProcessTime: CFTimeInterval = 0
    private var lastFocusMeasureTime: CFTimeInterval = 0

    nonisolated(unsafe) private var activeRunState: CaptureRunState = .framing
    nonisolated(unsafe) private var isBusyProcessingFrame = false

    init() {
        self.bridge = StarStackBridge()
        bindCamera()
        syncConfigToEngine()
        syncParamsToEngine()
        cameraManager.startCamera()
    }

    private func bindCamera() {
        cameraManager.$availableLenses.assign(to: &$availableLenses)
        cameraManager.$selectedLens.assign(to: &$selectedLens)
        cameraManager.$minExposureSeconds.assign(to: &$minExposureSeconds)
        cameraManager.$maxExposureSeconds.assign(to: &$maxExposureSeconds)
        cameraManager.$minISO.assign(to: &$minISO)
        cameraManager.$maxISO.assign(to: &$maxISO)
        cameraManager.$maxZoomFactor.assign(to: &$maxZoomFactor)

        cameraManager.onColorFrame = { [weak self] pb, actualExp, gyro in
            guard let self, let bridge = self.bridge else { return }
            let now = CACurrentMediaTime()
            let state = self.activeRunState

            switch state {
            case .framing:
                // Lightweight live FWHM focus assist every 0.65s while framing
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
                let minInterval = actualExp >= 0.35 ? actualExp * 0.75 : 0.30
                guard !self.isBusyProcessingFrame, (now - self.lastFrameProcessTime) >= minInterval else { return }
                self.lastFrameProcessTime = now
                self.isBusyProcessingFrame = true
                if let tel = bridge.pushLightBGRA(pb, exposureSeconds: actualExp, gyroRateDegPerSec: gyro) {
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

    private func setRunState(_ newState: CaptureRunState) {
        runState = newState
        activeRunState = newState
    }

    func toggleStacking() {
        switch runState {
        case .stacking:
            setRunState(.framing)
        default:
            showRawLivePreview = false
            setRunState(.stacking)
        }
    }

    func resetStack() {
        setRunState(.framing)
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

    func applyCameraControls() {
        cameraManager.autoExposure = autoExposure
        cameraManager.exposureSeconds = exposureSeconds
        cameraManager.isoValue = isoValue
        cameraManager.manualFocus = manualFocus
        cameraManager.focusPosition = focusPosition
        cameraManager.videoZoomFactor = videoZoomFactor
        cameraManager.lockWhiteBalance = lockWhiteBalance
        cameraManager.applyCameraControls()
    }

    func selectLens(_ lens: AvailableLens) {
        selectedLens = lens
        cameraManager.switchLens(lens)
    }

    func saveToPhotos() {
        guard let img = stackedImage else {
            showToast("No stacked image yet")
            return
        }
        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
        showToast("Saved \(telemetry.accepted_frames)-frame stack to Photos!")
    }

    func export16BitMasterPNG() {
        guard telemetry.accepted_frames > 0 else {
            showToast("Stack at least 1 frame first")
            return
        }
        showToast("Encoding 16-bit PNG master...")
        let count = telemetry.accepted_frames
        let totalS = telemetry.total_exposure_s
        renderQueue.async { [weak self] in
            guard let self, let png16 = self.bridge?.exportPNG16Data() else {
                DispatchQueue.main.async { self?.showToast("16-bit export failed") }
                return
            }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let dir = docs.appendingPathComponent("Masters", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd_HHmmss"
            let name = String(format: "StarStack_%@_%df_%.0fs_16bit.png", df.string(from: Date()), count, totalS)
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

    /// Debounced live re-render when dragging any Stretch / Color / Denoise / Sharpen slider!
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
