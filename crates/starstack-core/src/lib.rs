//! StarStack Universal 32-Bit Float Color Live Astrophotography Stacker.
//!
//! Designed for iPhone digiscoping through a telescope eyepiece:
//! - Unlimited multi-minute 32-bit float RGB integration
//! - Rotation + drift invariant 2D rigid star alignment (handles Alt-Az field rotation & unguided drift)
//! - Planetary/lunar center-of-mass fallback when < 3 background stars exist
//! - Lucky-imaging gyro & FWHM sharpness frame rejection
//! - Welford running sigma-clipped satellite/cosmic-ray/hot-pixel rejection (`N >= 4`)
//! - Optional Master Dark & Master Flat calibration frames (flattens circular eyepiece vignetting!)
//! - Instant re-stretching (`asinh`, MTF, gradient removal, color balance, saturation, denoise, sharpen)

pub mod align;
pub mod guider;
pub mod planetary;
pub mod process;

use align::{analyze_luminance, estimate_rigid_alignment, FrameAnalysis, RigidTransform2D};
use process::{process_master_stack, suggest_auto_stretch, ProcessParams, ProcessedRgb};
use serde::{Deserialize, Serialize};

/// Stacker configuration (lucky imaging, alignment bounds, sigma clipping, resolution).
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct StackConfig {
    /// Working maximum dimension (`1280` fast live or `1920` high detail).
    pub max_working_dim: u32,
    /// Enable lucky-imaging blur rejection (gyro rate + optical FWHM spike check).
    pub lucky_imaging_enabled: bool,
    /// Maximum allowed gyro angular rate (deg/s) during an exposure before rejecting the frame.
    pub max_gyro_rate_deg_s: f64,
    /// Maximum FWHM multiplier over running median FWHM before rejecting a gust-shaken frame.
    pub max_fwhm_ratio: f64,
    /// Enable Welford sigma-clipping for satellite trails / cosmic rays once `N >= 4` frames stacked.
    pub sigma_clip_enabled: bool,
    /// Sigma threshold for single-frame bright outlier clipping (default `3.6`).
    pub sigma_clip_threshold: f32,
    /// Maximum allowed translation drift in working pixels before rejecting a frame.
    pub max_shift_px: f64,
    /// Maximum allowed Alt-Az field rotation in degrees relative to the reference frame.
    pub max_rotation_deg: f64,
}

impl Default for StackConfig {
    fn default() -> Self {
        Self {
            max_working_dim: 1280,
            lucky_imaging_enabled: true,
            max_gyro_rate_deg_s: 1.8,
            max_fwhm_ratio: 1.55,
            sigma_clip_enabled: true,
            sigma_clip_threshold: 3.6,
            max_shift_px: 340.0,
            max_rotation_deg: 30.0,
        }
    }
}

/// Live telemetry snapshot returned after every ingested frame or parameter change.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StackTelemetry {
    pub width: u32,
    pub height: u32,
    pub accepted_frames: usize,
    pub rejected_frames: usize,
    pub total_exposure_s: f64,
    pub last_status: String,
    pub last_accepted: bool,
    pub detected_stars: usize,
    pub matched_stars: usize,
    pub last_fwhm_px: Option<f64>,
    pub best_fwhm_px: Option<f64>,
    pub median_fwhm_px: Option<f64>,
    pub last_shift_px: f64,
    pub last_rotation_deg: f64,
    pub alignment_residual_px: f64,
    pub snr_gain: f64,
    pub has_master_dark: bool,
    pub dark_frame_count: usize,
    pub has_master_flat: bool,
    pub flat_frame_count: usize,
    pub used_planetary_mode: bool,
}

struct CalibrationMaster {
    width: u32,
    height: u32,
    count: usize,
    r: Vec<f32>,
    g: Vec<f32>,
    b: Vec<f32>,
}

/// Stateful 32-bit float RGB astrophotography live stacker.
pub struct RgbLiveStacker {
    pub config: StackConfig,
    pub params: ProcessParams,
    width: u32,
    height: u32,

    // Master 32-bit float RGB accumulators & Welford running luminance variance
    sum_r: Vec<f32>,
    sum_g: Vec<f32>,
    sum_b: Vec<f32>,
    weight: Vec<f32>,
    welford_mean_l: Vec<f32>,
    welford_m2_l: Vec<f32>,

    ref_analysis: Option<FrameAnalysis>,
    accepted_frames: usize,
    rejected_frames: usize,
    consecutive_align_failures: usize,
    total_exposure_s: f64,
    fwhm_history: Vec<f64>,
    best_fwhm_px: Option<f64>,

    master_dark: Option<CalibrationMaster>,
    master_flat: Option<CalibrationMaster>,

    last_telemetry: StackTelemetry,
}

impl Default for RgbLiveStacker {
    fn default() -> Self {
        Self::new(StackConfig::default(), ProcessParams::default())
    }
}

impl RgbLiveStacker {
    pub fn new(config: StackConfig, params: ProcessParams) -> Self {
        Self {
            config,
            params,
            width: 0,
            height: 0,
            sum_r: Vec::new(),
            sum_g: Vec::new(),
            sum_b: Vec::new(),
            weight: Vec::new(),
            welford_mean_l: Vec::new(),
            welford_m2_l: Vec::new(),
            ref_analysis: None,
            accepted_frames: 0,
            rejected_frames: 0,
            consecutive_align_failures: 0,
            total_exposure_s: 0.0,
            fwhm_history: Vec::new(),
            best_fwhm_px: None,
            master_dark: None,
            master_flat: None,
            last_telemetry: StackTelemetry {
                width: 0,
                height: 0,
                accepted_frames: 0,
                rejected_frames: 0,
                total_exposure_s: 0.0,
                last_status: "Ready to stack".into(),
                last_accepted: false,
                detected_stars: 0,
                matched_stars: 0,
                last_fwhm_px: None,
                best_fwhm_px: None,
                median_fwhm_px: None,
                last_shift_px: 0.0,
                last_rotation_deg: 0.0,
                alignment_residual_px: 0.0,
                snr_gain: 1.0,
                has_master_dark: false,
                dark_frame_count: 0,
                has_master_flat: false,
                flat_frame_count: 0,
                used_planetary_mode: false,
            },
        }
    }

    /// Clear the current light stack (keeps Master Dark & Master Flat intact!).
    pub fn reset_stack(&mut self) {
        self.width = 0;
        self.height = 0;
        self.sum_r.clear();
        self.sum_g.clear();
        self.sum_b.clear();
        self.weight.clear();
        self.welford_mean_l.clear();
        self.welford_m2_l.clear();
        self.ref_analysis = None;
        self.accepted_frames = 0;
        self.rejected_frames = 0;
        self.consecutive_align_failures = 0;
        self.total_exposure_s = 0.0;
        self.fwhm_history.clear();
        self.best_fwhm_px = None;
        self.last_telemetry.accepted_frames = 0;
        self.last_telemetry.rejected_frames = 0;
        self.last_telemetry.total_exposure_s = 0.0;
        self.last_telemetry.last_status = "Stack cleared".into();
        self.last_telemetry.snr_gain = 1.0;
    }

    pub fn clear_dark(&mut self) {
        self.master_dark = None;
        self.last_telemetry.has_master_dark = false;
        self.last_telemetry.dark_frame_count = 0;
    }

    pub fn clear_flat(&mut self) {
        self.master_flat = None;
        self.last_telemetry.has_master_flat = false;
        self.last_telemetry.flat_frame_count = 0;
    }

    pub fn telemetry(&self) -> StackTelemetry {
        self.last_telemetry.clone()
    }

    pub fn has_stack(&self) -> bool {
        self.accepted_frames > 0 && self.width > 0 && self.height > 0
    }

    /// Accumulate a covered-lens Dark calibration sub-frame (BGRA u8) into `master_dark`.
    pub fn push_dark_bgra(
        &mut self,
        bgra: &[u8],
        src_w: u32,
        src_h: u32,
        bytes_per_row: u32,
    ) -> StackTelemetry {
        let (r, g, b, w, h) = decode_bgra_downsampled(bgra, src_w, src_h, bytes_per_row, self.config.max_working_dim);
        let npix = (w as usize) * (h as usize);
        let reset = self
            .master_dark
            .as_ref()
            .map(|d| d.width != w || d.height != h)
            .unwrap_or(true);
        if reset {
            self.master_dark = Some(CalibrationMaster {
                width: w,
                height: h,
                count: 0,
                r: vec![0.0; npix],
                g: vec![0.0; npix],
                b: vec![0.0; npix],
            });
        }
        if let Some(ref mut d) = self.master_dark {
            for i in 0..npix {
                d.r[i] += r[i];
                d.g[i] += g[i];
                d.b[i] += b[i];
            }
            d.count += 1;
            self.last_telemetry.has_master_dark = true;
            self.last_telemetry.dark_frame_count = d.count;
            self.last_telemetry.last_status = format!("Master Dark: {} frames", d.count);
        }
        self.last_telemetry.clone()
    }

    /// Accumulate an evenly lit Flat calibration sub-frame (BGRA u8) into `master_flat`
    /// to flatten circular eyepiece vignetting!
    pub fn push_flat_bgra(
        &mut self,
        bgra: &[u8],
        src_w: u32,
        src_h: u32,
        bytes_per_row: u32,
    ) -> StackTelemetry {
        let (r, g, b, w, h) = decode_bgra_downsampled(bgra, src_w, src_h, bytes_per_row, self.config.max_working_dim);
        let npix = (w as usize) * (h as usize);
        let reset = self
            .master_flat
            .as_ref()
            .map(|f| f.width != w || f.height != h)
            .unwrap_or(true);
        if reset {
            self.master_flat = Some(CalibrationMaster {
                width: w,
                height: h,
                count: 0,
                r: vec![0.0; npix],
                g: vec![0.0; npix],
                b: vec![0.0; npix],
            });
        }
        if let Some(ref mut f) = self.master_flat {
            for i in 0..npix {
                f.r[i] += r[i];
                f.g[i] += g[i];
                f.b[i] += b[i];
            }
            f.count += 1;
            self.last_telemetry.has_master_flat = true;
            self.last_telemetry.flat_frame_count = f.count;
            self.last_telemetry.last_status = format!("Master Flat: {} frames", f.count);
        }
        self.last_telemetry.clone()
    }

    /// Measure live focus FWHM on a single preview frame WITHOUT adding it to the stack.
    pub fn measure_preview_fwhm_bgra(
        &self,
        bgra: &[u8],
        src_w: u32,
        src_h: u32,
        bytes_per_row: u32,
    ) -> (usize, Option<f64>) {
        let (r, g, b, w, h) = decode_bgra_downsampled(bgra, src_w, src_h, bytes_per_row, 960);
        let luma: Vec<f32> = r
            .iter()
            .zip(g.iter())
            .zip(b.iter())
            .map(|((&rv, &gv), &bv)| 0.2126 * rv + 0.7152 * gv + 0.0722 * bv)
            .collect();
        let analysis = analyze_luminance(&luma, w, h, self.params.vignette_radius, 30);
        (analysis.spots.len(), analysis.median_fwhm_px)
    }

    /// Ingest a full-color 8-bit BGRA light sub-frame into the 32-bit float RGB master stack.
    pub fn push_light_bgra(
        &mut self,
        bgra: &[u8],
        src_w: u32,
        src_h: u32,
        bytes_per_row: u32,
        exposure_s: f64,
        gyro_rate_deg_s: f64,
    ) -> StackTelemetry {
        self.push_light_bgra_with_imu(
            bgra,
            src_w,
            src_h,
            bytes_per_row,
            exposure_s,
            gyro_rate_deg_s,
            None,
        )
    }

    /// Ingest a full-color 8-bit BGRA light sub-frame with an optional IMU camera roll delta hint.
    pub fn push_light_bgra_with_imu(
        &mut self,
        bgra: &[u8],
        src_w: u32,
        src_h: u32,
        bytes_per_row: u32,
        exposure_s: f64,
        gyro_rate_deg_s: f64,
        imu_rot_hint_deg: Option<f64>,
    ) -> StackTelemetry {
        let (r, g, b, w, h) = decode_bgra_downsampled(
            bgra,
            src_w,
            src_h,
            bytes_per_row,
            self.config.max_working_dim,
        );
        self.push_light_rgb_opts(r, g, b, w, h, exposure_s, gyro_rate_deg_s, imu_rot_hint_deg, false)
    }

    /// Ingest a high-bit-depth 16-bit RGBA (`u16` per channel, 0..65535) light frame from
    /// 12-bit RAW / Apple ProRAW still capture OR imported Apple Night Mode Photos!
    pub fn push_light_rgba16(
        &mut self,
        rgba16: &[u16],
        src_w: u32,
        src_h: u32,
        row_u16_stride: u32,
        exposure_s: f64,
        gyro_rate_deg_s: f64,
        imu_rot_hint_deg: Option<f64>,
        is_imported: bool,
    ) -> StackTelemetry {
        let (r, g, b, w, h) = decode_rgba16_downsampled(
            rgba16,
            src_w,
            src_h,
            row_u16_stride,
            self.config.max_working_dim,
        );
        self.push_light_rgb_opts(
            r,
            g,
            b,
            w,
            h,
            exposure_s,
            gyro_rate_deg_s,
            imu_rot_hint_deg,
            is_imported,
        )
    }

    /// Core 32-bit float RGB light-frame ingestion (convenience wrapper).
    pub fn push_light_rgb(
        &mut self,
        r: Vec<f32>,
        g: Vec<f32>,
        b: Vec<f32>,
        w: u32,
        h: u32,
        exposure_s: f64,
        gyro_rate_deg_s: f64,
    ) -> StackTelemetry {
        self.push_light_rgb_opts(r, g, b, w, h, exposure_s, gyro_rate_deg_s, None, false)
    }

    /// Core 32-bit float RGB light-frame ingestion with IMU roll hint, smart reference
    /// auto-upgrade, and Photos/Night Mode import support.
    #[allow(clippy::too_many_arguments)]
    pub fn push_light_rgb_opts(
        &mut self,
        mut r: Vec<f32>,
        mut g: Vec<f32>,
        mut b: Vec<f32>,
        w: u32,
        h: u32,
        exposure_s: f64,
        gyro_rate_deg_s: f64,
        imu_rot_hint_deg: Option<f64>,
        is_imported: bool,
    ) -> StackTelemetry {
        let npix = (w as usize) * (h as usize);
        let exp = exposure_s.clamp(0.001, 120.0);

        // 1. Lucky-imaging gyro gate (reject wind-shaken / slewed sub-frames, AND wait for
        //    stillness before locking Frame #1 so a shaky start never anchors the stack!)
        if !is_imported && self.config.lucky_imaging_enabled {
            if self.accepted_frames == 0 && gyro_rate_deg_s > self.config.max_gyro_rate_deg_s * 1.25 {
                self.last_telemetry.last_accepted = false;
                self.last_telemetry.last_status = format!(
                    "Hold still for ref ({:.1}°/s)...",
                    gyro_rate_deg_s
                );
                return self.last_telemetry.clone();
            }
            if self.accepted_frames > 0 && gyro_rate_deg_s > self.config.max_gyro_rate_deg_s {
                self.rejected_frames += 1;
                self.last_telemetry.rejected_frames = self.rejected_frames;
                self.last_telemetry.last_accepted = false;
                self.last_telemetry.last_status = format!(
                    "Skipped shake ({:.1}°/s > {:.1}°/s)",
                    gyro_rate_deg_s, self.config.max_gyro_rate_deg_s
                );
                return self.last_telemetry.clone();
            }
        }

        // 2. Apply Master Dark subtraction if captured at matching resolution (skip for already-processed imports)
        if !is_imported {
            if let Some(ref dark) = self.master_dark {
                if dark.width == w && dark.height == h && dark.count > 0 {
                    let inv_c = 1.0 / (dark.count as f32);
                    for i in 0..npix {
                        r[i] = (r[i] - dark.r[i] * inv_c).max(0.0);
                        g[i] = (g[i] - dark.g[i] * inv_c).max(0.0);
                        b[i] = (b[i] - dark.b[i] * inv_c).max(0.0);
                    }
                }
            }
        }

        // 3. Apply Master Flat division if captured at matching resolution (flattens eyepiece vignetting!)
        if !is_imported {
            if let Some(ref flat) = self.master_flat {
                if flat.width == w && flat.height == h && flat.count > 0 {
                    let inv_c = 1.0 / (flat.count as f32);
                    let center_idx = ((h as usize) / 2) * (w as usize) + ((w as usize) / 2);
                    let ref_r = (flat.r[center_idx] * inv_c).max(0.05);
                    let ref_g = (flat.g[center_idx] * inv_c).max(0.05);
                    let ref_b = (flat.b[center_idx] * inv_c).max(0.05);
                    for i in 0..npix {
                        let fr = (flat.r[i] * inv_c / ref_r).clamp(0.25, 2.0);
                        let fg = (flat.g[i] * inv_c / ref_g).clamp(0.25, 2.0);
                        let fb = (flat.b[i] * inv_c / ref_b).clamp(0.25, 2.0);
                        r[i] = (r[i] / fr).min(1.5);
                        g[i] = (g[i] / fg).min(1.5);
                        b[i] = (b[i] / fb).min(1.5);
                    }
                }
            }
        }

        // 4. Analyze luminance for star spots, FWHM focus sharpness, and planetary fallback
        let luma: Vec<f32> = (0..npix)
            .map(|i| 0.2126 * r[i] + 0.7152 * g[i] + 0.0722 * b[i])
            .collect();
        let cur_analysis = analyze_luminance(&luma, w, h, self.params.vignette_radius, 48);
        let cur_fwhm = cur_analysis.median_fwhm_px;

        // 5. Lucky-imaging optical FWHM blur gate (once >= 3 frames establish baseline sharpness)
        if !is_imported && self.config.lucky_imaging_enabled && self.fwhm_history.len() >= 3 {
            if let (Some(fwhm), Some(med_fwhm)) = (cur_fwhm, self.median_fwhm()) {
                if fwhm > med_fwhm * self.config.max_fwhm_ratio {
                    self.rejected_frames += 1;
                    self.last_telemetry.rejected_frames = self.rejected_frames;
                    self.last_telemetry.last_accepted = false;
                    self.last_telemetry.last_fwhm_px = Some(fwhm);
                    self.last_telemetry.detected_stars = cur_analysis.spots.len();
                    self.last_telemetry.last_status = format!(
                        "Skipped blur (FWHM {:.1}px vs {:.1}px)",
                        fwhm, med_fwhm
                    );
                    return self.last_telemetry.clone();
                }
            }
        }

        // 6. Initialize reference frame if stack is empty (or working resolution changed)
        if self.accepted_frames == 0 || self.width != w || self.height != h {
            return self.set_reference_frame(
                r,
                g,
                b,
                luma,
                w,
                h,
                exp,
                cur_analysis,
                format!("Reference frame locked ({}★)", 0),
                true,
            );
        }

        // 7. Compute sub-pixel 2D rigid alignment (drift + Alt-Az field rotation + IMU roll hint!)
        let max_shift = if is_imported {
            self.config.max_shift_px.max((w.max(h) as f64) * 0.45)
        } else {
            self.config.max_shift_px.max((w.max(h) as f64) * 0.30)
        };
        let max_rot = if is_imported {
            self.config.max_rotation_deg.max(35.0)
        } else {
            self.config.max_rotation_deg
        };

        let Some(ref ref_a) = self.ref_analysis else {
            return self.last_telemetry.clone();
        };
        let tf_opt = estimate_rigid_alignment(
            ref_a,
            &cur_analysis,
            w,
            h,
            max_shift,
            max_rot,
            if is_imported { None } else { imu_rot_hint_deg },
        );

        let Some(tf) = tf_opt else {
            self.consecutive_align_failures += 1;

            // Smart Reference Auto-Upgrade: if frame #1 locked while shaky/sparse, promote a
            // cleaner steady frame instead of staying stuck failing to align forever!
            let should_upgrade_ref = !is_imported && self.accepted_frames == 1 && {
                let ref_stars = ref_a.spots.len();
                let cur_stars = cur_analysis.spots.len();
                let much_more_stars = cur_stars >= ref_stars + 4 || (ref_stars < 3 && cur_stars >= 3);
                let much_sharper = match (cur_fwhm, ref_a.median_fwhm_px) {
                    (Some(cf), Some(rf)) => cf < rf * 0.78 && cur_stars >= ref_stars.max(3),
                    _ => false,
                };
                let stuck_on_bad_ref = self.consecutive_align_failures >= 3 && cur_stars >= 3;
                much_more_stars || much_sharper || stuck_on_bad_ref
            };

            if should_upgrade_ref {
                let n_stars = cur_analysis.spots.len();
                return self.set_reference_frame(
                    r,
                    g,
                    b,
                    luma,
                    w,
                    h,
                    exp,
                    cur_analysis,
                    format!("Upgraded ref frame ({n_stars}★)"),
                    false,
                );
            }

            self.rejected_frames += 1;
            self.last_telemetry.rejected_frames = self.rejected_frames;
            self.last_telemetry.last_accepted = false;
            self.last_telemetry.detected_stars = cur_analysis.spots.len();
            self.last_telemetry.last_fwhm_px = cur_fwhm;
            self.last_telemetry.last_status = format!(
                "Alignment failed ({}★ detected)",
                cur_analysis.spots.len()
            );
            return self.last_telemetry.clone();
        };

        // 8. Sub-pixel bilinear RGB warp into reference frame + Welford sigma-clipped accumulation!
        self.consecutive_align_failures = 0;
        self.warp_and_accumulate(&r, &g, &b, &tf, cur_analysis.noise_sigma);

        self.accepted_frames += 1;
        self.total_exposure_s += exp;
        if let Some(f) = cur_fwhm {
            self.fwhm_history.push(f);
            if self.fwhm_history.len() > 64 {
                self.fwhm_history.remove(0);
            }
            self.best_fwhm_px = Some(match self.best_fwhm_px {
                Some(prev) => prev.min(f),
                None => f,
            });
        }

        let mode_label = if tf.used_planetary_fallback {
            "Planetary lock".to_string()
        } else {
            format!(
                "Stacked #{} ({}★, Δ{:.1}px, {:.2}°)",
                self.accepted_frames,
                tf.matched_stars,
                tf.shift_magnitude_px(),
                tf.rotation_deg()
            )
        };

        self.last_telemetry = StackTelemetry {
            width: w,
            height: h,
            accepted_frames: self.accepted_frames,
            rejected_frames: self.rejected_frames,
            total_exposure_s: self.total_exposure_s,
            last_status: mode_label,
            last_accepted: true,
            detected_stars: cur_analysis.spots.len(),
            matched_stars: tf.matched_stars,
            last_fwhm_px: cur_fwhm,
            best_fwhm_px: self.best_fwhm_px,
            median_fwhm_px: self.median_fwhm(),
            last_shift_px: tf.shift_magnitude_px(),
            last_rotation_deg: tf.rotation_deg(),
            alignment_residual_px: tf.residual_px,
            snr_gain: (self.accepted_frames as f64).sqrt(),
            has_master_dark: self.master_dark.is_some(),
            dark_frame_count: self.master_dark.as_ref().map(|d| d.count).unwrap_or(0),
            has_master_flat: self.master_flat.is_some(),
            flat_frame_count: self.master_flat.as_ref().map(|f| f.count).unwrap_or(0),
            used_planetary_mode: tf.used_planetary_fallback,
        };
        self.last_telemetry.clone()
    }

    #[allow(clippy::too_many_arguments)]
    fn set_reference_frame(
        &mut self,
        r: Vec<f32>,
        g: Vec<f32>,
        b: Vec<f32>,
        luma: Vec<f32>,
        w: u32,
        h: u32,
        exp: f64,
        cur_analysis: FrameAnalysis,
        status_override: String,
        reset_rejected: bool,
    ) -> StackTelemetry {
        let npix = (w as usize) * (h as usize);
        let cur_fwhm = cur_analysis.median_fwhm_px;
        let n_spots = cur_analysis.spots.len();

        self.width = w;
        self.height = h;
        self.sum_r = r;
        self.sum_g = g;
        self.sum_b = b;
        self.weight = vec![1.0f32; npix];
        self.welford_mean_l = luma;
        self.welford_m2_l = vec![0.0f32; npix];
        self.accepted_frames = 1;
        if reset_rejected {
            self.rejected_frames = 0;
        }
        self.consecutive_align_failures = 0;
        self.total_exposure_s = exp;
        self.fwhm_history.clear();
        if let Some(f) = cur_fwhm {
            self.fwhm_history.push(f);
            self.best_fwhm_px = Some(f);
        } else {
            self.best_fwhm_px = None;
        }
        self.ref_analysis = Some(cur_analysis);

        let status = if status_override.contains("(0★)") {
            format!("Reference frame locked ({}★)", n_spots)
        } else {
            status_override
        };

        self.last_telemetry = StackTelemetry {
            width: w,
            height: h,
            accepted_frames: 1,
            rejected_frames: self.rejected_frames,
            total_exposure_s: exp,
            last_status: status,
            last_accepted: true,
            detected_stars: n_spots,
            matched_stars: n_spots,
            last_fwhm_px: cur_fwhm,
            best_fwhm_px: self.best_fwhm_px,
            median_fwhm_px: cur_fwhm,
            last_shift_px: 0.0,
            last_rotation_deg: 0.0,
            alignment_residual_px: 0.0,
            snr_gain: 1.0,
            has_master_dark: self.master_dark.is_some(),
            dark_frame_count: self.master_dark.as_ref().map(|d| d.count).unwrap_or(0),
            has_master_flat: self.master_flat.is_some(),
            flat_frame_count: self.master_flat.as_ref().map(|f| f.count).unwrap_or(0),
            used_planetary_mode: false,
        };
        self.last_telemetry.clone()
    }

    fn warp_and_accumulate(
        &mut self,
        src_r: &[f32],
        src_g: &[f32],
        src_b: &[f32],
        tf: &RigidTransform2D,
        noise_sigma: f32,
    ) {
        let w = self.width as usize;
        let h = self.height as usize;
        let ox = (w as f64 - 1.0) * 0.5;
        let oy = (h as f64 - 1.0) * 0.5;
        let c = tf.theta_rad.cos();
        let s = tf.theta_rad.sin();
        let max_x = (w as f64) - 1.001;
        let max_y = (h as f64) - 1.001;

        let clip_enabled = self.config.sigma_clip_enabled && self.accepted_frames >= 4;
        let clip_k = self.config.sigma_clip_threshold.max(2.2);
        let min_sigma = noise_sigma.max(0.008);

        for ry in 0..h {
            let py = ry as f64 - oy;
            let row = ry * w;
            // Incremental coordinates along row: cx(rx+1) = cx(rx) + c, cy(rx+1) = cy(rx) + s
            let mut sx = -ox * c - py * s + ox + tf.dx;
            let mut sy = -ox * s + py * c + oy + tf.dy;

            for rx in 0..w {
                if sx >= 0.0 && sx < max_x && sy >= 0.0 && sy < max_y {
                    let x0 = sx as usize;
                    let y0 = sy as usize;
                    let fx = (sx - x0 as f64) as f32;
                    let fy = (sy - y0 as f64) as f32;
                    let i00 = y0 * w + x0;
                    let i10 = i00 + 1;
                    let i01 = i00 + w;
                    let i11 = i01 + 1;

                    let w00 = (1.0 - fx) * (1.0 - fy);
                    let w10 = fx * (1.0 - fy);
                    let w01 = (1.0 - fx) * fy;
                    let w11 = fx * fy;

                    let vr = src_r[i00] * w00 + src_r[i10] * w10 + src_r[i01] * w01 + src_r[i11] * w11;
                    let vg = src_g[i00] * w00 + src_g[i10] * w10 + src_g[i01] * w01 + src_g[i11] * w11;
                    let vb = src_b[i00] * w00 + src_b[i10] * w10 + src_b[i01] * w01 + src_b[i11] * w11;
                    let vl = 0.2126 * vr + 0.7152 * vg + 0.0722 * vb;

                    let idx = row + rx;
                    let cur_w = self.weight[idx];

                    // Welford sigma-clipping for satellite trails / cosmic rays / hot pixels!
                    if clip_enabled && cur_w >= 3.0 {
                        let mean_l = self.welford_mean_l[idx];
                        let var_l = (self.welford_m2_l[idx] / (cur_w - 1.0)).max(0.0);
                        let sig_l = var_l.sqrt().max(min_sigma);
                        if vl > mean_l + clip_k * sig_l && vl > mean_l * 1.45 + 0.03 {
                            sx += c;
                            sy += s;
                            continue;
                        }
                    }

                    // Update Welford running mean & M2 variance
                    let new_w = cur_w + 1.0;
                    let delta = vl - self.welford_mean_l[idx];
                    let new_mean = self.welford_mean_l[idx] + delta / new_w;
                    let delta2 = vl - new_mean;
                    self.welford_mean_l[idx] = new_mean;
                    self.welford_m2_l[idx] += delta * delta2;

                    self.sum_r[idx] += vr;
                    self.sum_g[idx] += vg;
                    self.sum_b[idx] += vb;
                    self.weight[idx] = new_w;
                }
                sx += c;
                sy += s;
            }
        }
    }

    fn median_fwhm(&self) -> Option<f64> {
        if self.fwhm_history.is_empty() {
            return None;
        }
        let mut v = self.fwhm_history.clone();
        v.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        Some(v[v.len() / 2])
    }

    /// Compute optimal auto-stretch parameters for the current master stack and apply them.
    pub fn apply_auto_stretch(&mut self) -> ProcessParams {
        if self.has_stack() {
            self.params = suggest_auto_stretch(
                &self.sum_r,
                &self.sum_g,
                &self.sum_b,
                &self.weight,
                self.width,
                self.height,
                self.params,
            );
        }
        self.params
    }

    /// Render the current 32-bit float RGB master stack with `self.params`.
    pub fn render_processed(&self) -> Option<ProcessedRgb> {
        if !self.has_stack() {
            return None;
        }
        Some(process_master_stack(
            &self.sum_r,
            &self.sum_g,
            &self.sum_b,
            &self.weight,
            self.width,
            self.height,
            &self.params,
        ))
    }

    pub fn render_preview_jpeg(&self, quality: u8) -> Option<Vec<u8>> {
        self.render_processed()?.to_jpeg_bytes(quality).ok()
    }

    pub fn render_export_png16(&self) -> Option<Vec<u8>> {
        self.render_processed()?.to_png16_bytes().ok()
    }
}

/// Fast 2x/3x box-averaged downsampling from iOS BGRA `CVPixelBuffer` bytes into float RGB planes.
pub fn decode_bgra_downsampled(
    bgra: &[u8],
    src_w: u32,
    src_h: u32,
    bytes_per_row: u32,
    max_dim: u32,
) -> (Vec<f32>, Vec<f32>, Vec<f32>, u32, u32) {
    let sw = src_w as usize;
    let sh = src_h as usize;
    let stride = (bytes_per_row as usize).max(sw * 4);
    let max_side = src_w.max(src_h).max(1);
    let scale = if max_side > max_dim {
        (max_side as f64) / (max_dim as f64)
    } else {
        1.0
    };
    let dw = ((src_w as f64 / scale).round() as u32).max(1);
    let dh = ((src_h as f64 / scale).round() as u32).max(1);
    let dw_u = dw as usize;
    let dh_u = dh as usize;

    let mut r = vec![0.0f32; dw_u * dh_u];
    let mut g = vec![0.0f32; dw_u * dh_u];
    let mut b = vec![0.0f32; dw_u * dh_u];

    let step = (scale.floor() as usize).max(1);
    let inv255 = 1.0f32 / 255.0;

    for dy in 0..dh_u {
        let sy0 = ((dy as f64) * scale) as usize;
        let sy1 = (sy0 + step).min(sh);
        let out_row = dy * dw_u;
        for dx in 0..dw_u {
            let sx0 = ((dx as f64) * scale) as usize;
            let sx1 = (sx0 + step).min(sw);
            let mut sr = 0u32;
            let mut sg = 0u32;
            let mut sb = 0u32;
            let mut cnt = 0u32;
            for sy in sy0..sy1 {
                let row_off = sy * stride;
                for sx in sx0..sx1 {
                    let off = row_off + sx * 4;
                    if off + 2 < bgra.len() {
                        sb += bgra[off] as u32;
                        sg += bgra[off + 1] as u32;
                        sr += bgra[off + 2] as u32;
                        cnt += 1;
                    }
                }
            }
            if cnt > 0 {
                let norm = inv255 / (cnt as f32);
                r[out_row + dx] = sr as f32 * norm;
                g[out_row + dx] = sg as f32 * norm;
                b[out_row + dx] = sb as f32 * norm;
            }
        }
    }

    (r, g, b, dw, dh)
}

/// Box-averaged downsampling from 16-bit RGBA (`u16` per channel, 0..65535) into float RGB planes.
/// Preserves full 12-bit/16-bit dynamic range from Apple ProRAW / Bayer RAW / Night Mode DNGs!
pub fn decode_rgba16_downsampled(
    rgba16: &[u16],
    src_w: u32,
    src_h: u32,
    row_u16_stride: u32,
    max_dim: u32,
) -> (Vec<f32>, Vec<f32>, Vec<f32>, u32, u32) {
    let sw = src_w as usize;
    let sh = src_h as usize;
    let stride = (row_u16_stride as usize).max(sw * 4);
    let max_side = src_w.max(src_h).max(1);
    let scale = if max_side > max_dim {
        (max_side as f64) / (max_dim as f64)
    } else {
        1.0
    };
    let dw = ((src_w as f64 / scale).round() as u32).max(1);
    let dh = ((src_h as f64 / scale).round() as u32).max(1);
    let dw_u = dw as usize;
    let dh_u = dh as usize;

    let mut r = vec![0.0f32; dw_u * dh_u];
    let mut g = vec![0.0f32; dw_u * dh_u];
    let mut b = vec![0.0f32; dw_u * dh_u];

    let step = (scale.floor() as usize).max(1);
    let inv65535 = 1.0f32 / 65535.0;

    for dy in 0..dh_u {
        let sy0 = ((dy as f64) * scale) as usize;
        let sy1 = (sy0 + step).min(sh);
        let out_row = dy * dw_u;
        for dx in 0..dw_u {
            let sx0 = ((dx as f64) * scale) as usize;
            let sx1 = (sx0 + step).min(sw);
            let mut sr = 0u64;
            let mut sg = 0u64;
            let mut sb = 0u64;
            let mut cnt = 0u32;
            for sy in sy0..sy1 {
                let row_off = sy * stride;
                for sx in sx0..sx1 {
                    let off = row_off + sx * 4;
                    if off + 2 < rgba16.len() {
                        sr += rgba16[off] as u64;
                        sg += rgba16[off + 1] as u64;
                        sb += rgba16[off + 2] as u64;
                        cnt += 1;
                    }
                }
            }
            if cnt > 0 {
                let norm = inv65535 / (cnt as f32);
                r[out_row + dx] = sr as f32 * norm;
                g[out_row + dx] = sg as f32 * norm;
                b[out_row + dx] = sb as f32 * norm;
            }
        }
    }

    (r, g, b, dw, dh)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_synthetic_color_sky(
        w: u32,
        h: u32,
        dx: f64,
        dy: f64,
        theta_deg: f64,
        seed: u64,
        add_satellite_streak: bool,
    ) -> (Vec<f32>, Vec<f32>, Vec<f32>) {
        let wu = w as usize;
        let hu = h as usize;
        let ox = (w as f64 - 1.0) * 0.5;
        let oy = (h as f64 - 1.0) * 0.5;
        let c = theta_deg.to_radians().cos();
        let s = theta_deg.to_radians().sin();

        let mut rng = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let mut next_f = || -> f32 {
            rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (((rng >> 33) as f64) / ((1u64 << 31) as f64)) as f32
        };

        let mut r = vec![0.0f32; wu * hu];
        let mut g = vec![0.0f32; wu * hu];
        let mut b = vec![0.0f32; wu * hu];

        // Orange skyglow gradient + read noise
        for y in 0..hu {
            for x in 0..wu {
                let idx = y * wu + x;
                let grad = 0.04 + 0.03 * (y as f32 / hu as f32);
                let n = (next_f() + next_f() - 1.0) * 0.015;
                r[idx] = (grad * 1.25 + n).clamp(0.0, 1.0);
                g[idx] = (grad * 1.00 + n).clamp(0.0, 1.0);
                b[idx] = (grad * 0.85 + n).clamp(0.0, 1.0);
            }
        }

        // Faint H-alpha red + OIII blue emission nebula near center (barely visible in 1 frame!)
        let neb_x = ox + 10.0;
        let neb_y = oy - 8.0;
        let nx = c * (neb_x - ox) - s * (neb_y - oy) + ox + dx;
        let ny = s * (neb_x - ox) + c * (neb_y - oy) + oy + dy;
        for y in 0..hu {
            for x in 0..wu {
                let d2 = ((x as f64 - nx).powi(2) + (y as f64 - ny).powi(2)) as f32;
                let glow = (-d2 / (2.0 * 24.0 * 24.0)).exp();
                let idx = y * wu + x;
                r[idx] = (r[idx] + glow * 0.055).min(1.0);
                b[idx] = (b[idx] + glow * 0.035).min(1.0);
            }
        }

        // 16 colorful reference stars (blue-white & golden)
        let stars: [(f64, f64, f32, f32, f32); 16] = [
            (70.0, 60.0, 0.85, 0.80, 0.95),
            (130.0, 80.0, 0.95, 0.72, 0.45),
            (240.0, 65.0, 0.75, 0.85, 0.98),
            (310.0, 95.0, 0.90, 0.88, 0.85),
            (95.0, 165.0, 0.82, 0.90, 0.98),
            (185.0, 145.0, 0.95, 0.92, 0.88),
            (270.0, 155.0, 0.90, 0.68, 0.40),
            (345.0, 175.0, 0.72, 0.82, 0.95),
            (80.0, 235.0, 0.88, 0.86, 0.84),
            (165.0, 225.0, 0.78, 0.88, 0.98),
            (255.0, 240.0, 0.92, 0.82, 0.60),
            (330.0, 250.0, 0.80, 0.85, 0.95),
            (115.0, 285.0, 0.70, 0.78, 0.92),
            (210.0, 280.0, 0.88, 0.76, 0.55),
            (295.0, 290.0, 0.76, 0.84, 0.96),
            (150.0, 120.0, 0.65, 0.75, 0.90),
        ];

        for &(sx0, sy0, cr, cg, cb) in &stars {
            let sx = c * (sx0 - ox) - s * (sy0 - oy) + ox + dx;
            let sy = s * (sx0 - ox) + c * (sy0 - oy) + oy + dy;
            let x0 = (sx as isize - 6).max(0) as usize;
            let x1 = (sx as isize + 6).min(wu as isize - 1) as usize;
            let y0 = (sy as isize - 6).max(0) as usize;
            let y1 = (sy as isize + 6).min(hu as isize - 1) as usize;
            for y in y0..=y1 {
                for x in x0..=x1 {
                    let d2 = ((x as f64 - sx).powi(2) + (y as f64 - sy).powi(2)) as f32;
                    let psf = (-d2 / (2.0 * 1.35 * 1.35)).exp();
                    let idx = y * wu + x;
                    r[idx] = (r[idx] + cr * psf).min(1.0);
                    g[idx] = (g[idx] + cg * psf).min(1.0);
                    b[idx] = (b[idx] + cb * psf).min(1.0);
                }
            }
        }

        // Optional bright satellite trail crossing frame
        if add_satellite_streak {
            for k in 40..360 {
                let x = k;
                let y = 110 + (k / 5);
                if x < wu && y < hu {
                    let idx = y * wu + x;
                    r[idx] = 0.95;
                    g[idx] = 0.95;
                    b[idx] = 0.95;
                }
            }
        }

        (r, g, b)
    }

    #[test]
    fn stacks_rotating_drifting_color_nebula_clips_satellite_and_exports_16bit_png() {
        let w = 400u32;
        let h = 320u32;
        let mut stacker = RgbLiveStacker::default();

        for i in 0..10 {
            let dx = (i as f64) * 1.8;
            let dy = -(i as f64) * 1.2;
            let rot = (i as f64) * 0.65; // 5.85° total Alt-Az field rotation!
            let sat = i == 6; // satellite crosses frame #7
            let (r, g, b) = make_synthetic_color_sky(w, h, dx, dy, rot, (i + 1) as u64, sat);
            let tel = stacker.push_light_rgb(r, g, b, w, h, 0.85, 0.1);
            assert!(tel.last_accepted, "Frame {i} rejected: {}", tel.last_status);
            if i > 0 {
                assert!(tel.matched_stars >= 10, "Frame {i} only matched {}", tel.matched_stars);
                assert!(tel.alignment_residual_px < 0.6, "Residual too high: {}", tel.alignment_residual_px);
            }
        }

        assert_eq!(stacker.telemetry().accepted_frames, 10);
        // Check satellite pixel was sigma-clipped out (should be near sky background, NOT bright!)
        let sat_idx = (110 + 180 / 5) * (w as usize) + 180;
        let sat_luma = stacker.sum_g[sat_idx] / stacker.weight[sat_idx];
        assert!(sat_luma < 0.14, "Satellite trail not sigma-clipped! luma={sat_luma}");

        // Auto-stretch, JPEG preview & 16-bit PNG export must succeed cleanly
        stacker.apply_auto_stretch();
        let jpg = stacker.render_preview_jpeg(90).expect("jpeg preview");
        let png16 = stacker.render_export_png16().expect("16-bit png export");
        assert!(jpg.len() > 2_000);
        assert!(png16.len() > 10_000);
    }

    #[test]
    fn planetary_fallback_aligns_drifting_planet_with_zero_stars() {
        let w = 240u32;
        let h = 240u32;
        let mut stacker = RgbLiveStacker::default();
        for i in 0..5 {
            let px = 110.0 + (i as f64) * 4.0;
            let py = 120.0 - (i as f64) * 3.0;
            let mut r = vec![0.02f32; (w * h) as usize];
            let mut g = vec![0.02f32; (w * h) as usize];
            let mut b = vec![0.02f32; (w * h) as usize];
            for y in 0..h {
                for x in 0..w {
                    let d = ((x as f64 - px).powi(2) + (y as f64 - py).powi(2)).sqrt();
                    if d < 16.0 {
                        let idx = (y * w + x) as usize;
                        r[idx] = 0.85;
                        g[idx] = 0.75;
                        b[idx] = 0.55;
                    }
                }
            }
            let tel = stacker.push_light_rgb(r, g, b, w, h, 0.05, 0.0);
            assert!(tel.last_accepted, "Planet frame {i} failed: {}", tel.last_status);
        }
        assert_eq!(stacker.telemetry().accepted_frames, 5);
        assert!(stacker.telemetry().used_planetary_mode);
    }

    #[test]
    fn rgba16_ingestion_and_imported_night_mode_stack() {
        let w = 400u32;
        let h = 320u32;
        let mut stacker = RgbLiveStacker::default();
        for i in 0..4 {
            let (r, g, b) = make_synthetic_color_sky(w, h, i as f64 * 12.0, -(i as f64) * 8.0, i as f64 * 5.0, (i + 20) as u64, false);
            let mut rgba16 = vec![0u16; (w * h * 4) as usize];
            for idx in 0..(w * h) as usize {
                rgba16[idx * 4] = (r[idx].clamp(0.0, 1.0) * 65535.0) as u16;
                rgba16[idx * 4 + 1] = (g[idx].clamp(0.0, 1.0) * 65535.0) as u16;
                rgba16[idx * 4 + 2] = (b[idx].clamp(0.0, 1.0) * 65535.0) as u16;
                rgba16[idx * 4 + 3] = 65535;
            }
            // Simulate 30s Apple Night Mode imported shots
            let tel = stacker.push_light_rgba16(&rgba16, w, h, w * 4, 30.0, 0.0, None, true);
            assert!(tel.last_accepted, "Imported RGBA16 frame {i} rejected: {}", tel.last_status);
        }
        assert_eq!(stacker.telemetry().accepted_frames, 4);
        assert!((stacker.telemetry().total_exposure_s - 120.0).abs() < 0.01);
    }

    #[test]
    fn imu_rotation_hint_recovers_large_shake_rotation() {
        let w = 400u32;
        let h = 320u32;
        let mut stacker = RgbLiveStacker::default();
        stacker.config.max_rotation_deg = 15.0; // narrow optical window

        let (r0, g0, b0) = make_synthetic_color_sky(w, h, 0.0, 0.0, 0.0, 1, false);
        let t0 = stacker.push_light_rgb_opts(r0, g0, b0, w, h, 0.25, 0.1, Some(0.0), false);
        assert!(t0.last_accepted);

        // Rotate 28° (far beyond max_rotation_deg=15°), but IMU reports ~27° roll!
        let (r1, g1, b1) = make_synthetic_color_sky(w, h, 14.0, -10.0, 28.0, 2, false);
        let t1 = stacker.push_light_rgb_opts(r1, g1, b1, w, h, 0.25, 0.2, Some(27.0), false);
        assert!(t1.last_accepted, "IMU-assisted recovery failed: {}", t1.last_status);
        assert!((t1.last_rotation_deg - 28.0).abs() < 0.5);
    }

    #[test]
    fn auto_upgrades_shaky_first_reference_frame() {
        let w = 400u32;
        let h = 320u32;
        let mut stacker = RgbLiveStacker::default();

        // Frame #1: empty/shaky dark frame with 0 stars
        let blank = vec![0.04f32; (w * h) as usize];
        let t0 = stacker.push_light_rgb_opts(blank.clone(), blank.clone(), blank, w, h, 0.25, 0.2, Some(0.0), false);
        assert_eq!(t0.accepted_frames, 1);
        assert_eq!(t0.detected_stars, 0);

        // Frame #2: crisp sky with 16 stars -> must auto-upgrade ref frame instead of failing!
        let (r1, g1, b1) = make_synthetic_color_sky(w, h, 0.0, 0.0, 0.0, 10, false);
        let t1 = stacker.push_light_rgb_opts(r1, g1, b1, w, h, 0.25, 0.1, Some(0.0), false);
        assert!(t1.last_accepted);
        assert!(t1.last_status.contains("Upgraded ref frame"), "Unexpected status: {}", t1.last_status);
        assert!(t1.detected_stars >= 12);

        // Frame #3: aligns cleanly to upgraded ref frame!
        let (r2, g2, b2) = make_synthetic_color_sky(w, h, 5.0, -4.0, 1.5, 11, false);
        let t2 = stacker.push_light_rgb_opts(r2, g2, b2, w, h, 0.25, 0.1, Some(1.5), false);
        assert!(t2.last_accepted);
        assert_eq!(t2.accepted_frames, 2);
    }
}
