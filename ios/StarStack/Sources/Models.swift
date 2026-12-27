import Foundation

struct AvailableLens: Identifiable, Hashable {
    let id: String
    let deviceID: String
    let displayName: String
}

struct StackConfigModel: Codable, Equatable {
    var max_working_dim: UInt32 = 1280
    var lucky_imaging_enabled: Bool = true
    var max_gyro_rate_deg_s: Double = 1.8
    var max_fwhm_ratio: Double = 1.55
    var sigma_clip_enabled: Bool = true
    var sigma_clip_threshold: Float = 3.6
    var max_shift_px: Double = 340.0
    var max_rotation_deg: Double = 30.0
}

enum DeepSkyCaptureMode: String, CaseIterable, Identifiable {
    case liveVideo = "Live 8-bit"
    case handheldBurst = "Burst OIS"
    case rawStill12Bit = "12-bit RAW"
    var id: String { rawValue }
}

struct ProcessParamsModel: Codable, Equatable {
    var gradient_removal: Float = 0.85
    var auto_color_balance: Bool = true
    var black_point: Float = 0.015
    var asinh_stretch: Float = 0.55
    var midtones: Float = 0.38
    var saturation: Float = 1.25
    var contrast: Float = 1.08
    var denoise: Float = 0.25
    var sharpen: Float = 0.20
    var red_gain: Float = 1.0
    var green_gain: Float = 1.0
    var blue_gain: Float = 1.0
    var vignette_radius: Float = 1.0
}

struct StackTelemetryModel: Codable {
    let width: UInt32
    let height: UInt32
    let accepted_frames: Int
    let rejected_frames: Int
    let total_exposure_s: Double
    let last_status: String
    let last_accepted: Bool
    let detected_stars: Int
    let matched_stars: Int
    let last_fwhm_px: Double?
    let best_fwhm_px: Double?
    let median_fwhm_px: Double?
    let last_shift_px: Double
    let last_rotation_deg: Double
    let alignment_residual_px: Double
    let snr_gain: Double
    let has_master_dark: Bool
    let dark_frame_count: Int
    let has_master_flat: Bool
    let flat_frame_count: Int
    let used_planetary_mode: Bool

    static let empty = StackTelemetryModel(
        width: 0,
        height: 0,
        accepted_frames: 0,
        rejected_frames: 0,
        total_exposure_s: 0,
        last_status: "Frame target, nail focus, then tap START STACK",
        last_accepted: false,
        detected_stars: 0,
        matched_stars: 0,
        last_fwhm_px: nil,
        best_fwhm_px: nil,
        median_fwhm_px: nil,
        last_shift_px: 0,
        last_rotation_deg: 0,
        alignment_residual_px: 0,
        snr_gain: 1.0,
        has_master_dark: false,
        dark_frame_count: 0,
        has_master_flat: false,
        flat_frame_count: 0,
        used_planetary_mode: false
    )
}

struct FocusMeasureModel: Codable {
    let detected_stars: Int
    let median_fwhm_px: Double?
}

enum CaptureRunState: Equatable {
    case framing
    case stacking
    case capturingDark(collected: Int, target: Int)
    case capturingFlat(collected: Int, target: Int)
}

enum DrawerTab: String, CaseIterable, Identifiable {
    case capture = "Capture"
    case stretch = "Stretch"
    case calibrate = "Calibrate"
    case guide = "Guide"
    var id: String { rawValue }
}

enum ImagingMode: String, CaseIterable, Identifiable {
    case deepSky = "Deep Sky"
    case planetary = "Planetary"
    var id: String { rawValue }
}

enum PlanetaryDrawerTab: String, CaseIterable, Identifiable {
    case capture = "Capture"
    case stack = "Stack"
    case wavelets = "Wavelets"
    case guide = "Guide"
    var id: String { rawValue }
}

enum PlanetaryTargetModeModel: String, Codable, CaseIterable, Identifiable {
    case planetAutoTrack = "PlanetAutoTrack"
    case lunarSurface = "LunarSurface"
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .planetAutoTrack: return "Planet (Auto-Track)"
        case .lunarSurface: return "Lunar Surface"
        }
    }
}

struct PlanetaryCaptureConfigModel: Codable, Equatable {
    var target_mode: PlanetaryTargetModeModel = .planetAutoTrack
    var roi_size: UInt32 = 320
    var max_kept_frames: Int = 360
    var stack_top_percent: Float = 30.0
    var drizzle_15x: Bool = false
}

struct PlanetaryProcessParamsModel: Codable, Equatable {
    var wavelet_fine: Float = 0.45
    var wavelet_medium: Float = 0.55
    var wavelet_coarse: Float = 0.25
    var denoise: Float = 0.25
    var red_shift_x: Float = 0.0
    var red_shift_y: Float = 0.0
    var blue_shift_x: Float = 0.0
    var blue_shift_y: Float = 0.0
    var gamma: Float = 1.0
    var brightness: Float = 1.0
    var contrast: Float = 1.05
    var saturation: Float = 1.15
    var auto_white_balance: Bool = true
}

struct PlanetaryTelemetryModel: Codable {
    let captured_frames: Int
    let kept_frames: Int
    let stacked_frames: Int
    let roi_size: UInt32
    let master_width: UInt32
    let master_height: UInt32
    let current_sharpness: Float
    let best_sharpness: Float
    let roi_center_norm_x: Float
    let roi_center_norm_y: Float
    let roi_width_norm: Float
    let roi_height_norm: Float
    let drift_dx_px: Double
    let drift_dy_px: Double
    let target_locked: Bool
    let quality_curve: [Float]
    let status: String

    static let empty = PlanetaryTelemetryModel(
        captured_frames: 0,
        kept_frames: 0,
        stacked_frames: 0,
        roi_size: 320,
        master_width: 0,
        master_height: 0,
        current_sharpness: 0,
        best_sharpness: 0,
        roi_center_norm_x: 0.5,
        roi_center_norm_y: 0.5,
        roi_width_norm: 0.3,
        roi_height_norm: 0.3,
        drift_dx_px: 0,
        drift_dy_px: 0,
        target_locked: false,
        quality_curve: [],
        status: "Frame Jupiter, Saturn, or Moon & tap RECORD BURST"
    )
}

// MARK: - Telescope Target-Centering Guider Models (PHD2 Multi-Star + Planetary Disk)

enum GuideTrackModeModel: String, Codable, CaseIterable, Identifiable {
    case multiStarPhd2 = "MultiStarPhd2"
    case planetaryDisk = "PlanetaryDisk"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .multiStarPhd2: return "Multi-Star (PHD2)"
        case .planetaryDisk: return "Planetary Disk"
        }
    }
}

enum GuiderRunStateModel: String, Codable {
    case idle = "Idle"
    case calibratingEast = "CalibratingEast"
    case calibratingNorth = "CalibratingNorth"
    case guiding = "Guiding"

    var isActive: Bool { self != .idle }
    var isCalibrating: Bool { self == .calibratingEast || self == .calibratingNorth }
}

struct GuideConfigModel: Codable, Equatable {
    var track_mode: GuideTrackModeModel = .multiStarPhd2
    var cadence_seconds: Double = 2.0
    var deadband_px: Double = 4.0
    var aggressiveness: Double = 0.65
    var hysteresis: Double = 0.15
    var min_pulse_ms: UInt32 = 40
    var max_pulse_ms: UInt32 = 1800
    var calibration_pulse_ms: UInt32 = 900
    var invert_ra: Bool = false
    var invert_dec: Bool = false
}

struct GuideCalibrationModel: Codable {
    let calibrated: Bool
    let east_px_per_sec: [Double]
    let north_px_per_sec: [Double]
    let camera_angle_deg: Double
    let mirrored: Bool

    static let uncalibrated = GuideCalibrationModel(
        calibrated: false,
        east_px_per_sec: [12.0, 0.0],
        north_px_per_sec: [0.0, -12.0],
        camera_angle_deg: 0.0,
        mirrored: false
    )
}

struct GuidePulseCommandModel: Codable {
    let ra_ms: Int32
    let dec_ms: Int32

    static let zero = GuidePulseCommandModel(ra_ms: 0, dec_ms: 0)
}

struct GuideHistoryPointModel: Codable {
    let ra_err_px: Double
    let dec_err_px: Double
    let ra_pulse_ms: Int32
    let dec_pulse_ms: Int32
}

struct GuideTelemetryModel: Codable {
    let state: GuiderRunStateModel
    let track_mode: GuideTrackModeModel
    let calibration: GuideCalibrationModel
    let locked_stars: Int
    let matched_stars: Int
    let error_x_px: Double
    let error_y_px: Double
    let ra_err_px: Double
    let dec_err_px: Double
    let total_err_px: Double
    let ra_rms_px: Double
    let dec_rms_px: Double
    let total_rms_px: Double
    let pulse: GuidePulseCommandModel
    let last_pulse_label: String
    let lost_ticks: Int
    let history: [GuideHistoryPointModel]
    let status: String

    static let idle = GuideTelemetryModel(
        state: .idle,
        track_mode: .multiStarPhd2,
        calibration: .uncalibrated,
        locked_stars: 0,
        matched_stars: 0,
        error_x_px: 0,
        error_y_px: 0,
        ra_err_px: 0,
        dec_err_px: 0,
        total_err_px: 0,
        ra_rms_px: 0,
        dec_rms_px: 0,
        total_rms_px: 0,
        pulse: .zero,
        last_pulse_label: "Idle",
        lost_ticks: 0,
        history: [],
        status: "Guider idle — connect mount, Auto-Calibrate, or Start"
    )
}
