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
    var max_shift_px: Double = 220.0
    var max_rotation_deg: Double = 20.0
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
    case stretch = "Stretch & Color"
    case calibrate = "Calibrate"
    var id: String { rawValue }
}
