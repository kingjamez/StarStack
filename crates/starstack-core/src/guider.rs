//! Shared Telescope Target-Centering Guider (PHD2-Style Multi-Star + Planetary Disk Tracking).
//!
//! Designed for short-exposure astrophotography (`10 ms` planetary lucky imaging & `0.5–0.85s` DSO
//! live stacking): keeps the target centered in the eyepiece / ROI box over minutes-to-hours via
//! periodic proportional + hysteresis pulse-guide corrections over LX200, INDI, or ASCOM Alpaca.
//!
//! Features:
//! - **Multi-Star PHD2 Mode:** Tracks SNR-weighted trimmed-mean shift across up to 16 guide stars
//!   simultaneously (reduces seeing scintillation by `sqrt(N)` and ignores blinking/outlier stars).
//! - **Planetary Disk Mode:** Tracks bright planet center-of-mass `(cx, cy)` when zero stars exist.
//! - **2x2 Auto-Calibration:** Measures exact East & North pixel-velocity vectors (`px/sec`),
//!   automatically solving arbitrary camera rotation, eyepiece magnification, and diagonal mirroring!
//! - **Configurable Cadence & Safety:** Adjustable interval (`0.5–10s`), deadband (`px`),
//!   aggressiveness, PHD2 hysteresis, max pulse limit, and runaway auto-pause on lost target.

use crate::align::{analyze_luminance, StarSpot};
use crate::decode_bgra_downsampled;
use serde::{Deserialize, Serialize};

/// Guiding target-tracking algorithm.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum GuideTrackMode {
    /// PHD2-style multi-star centroid tracking (best for Deep Sky & star fields).
    MultiStarPhd2,
    /// Bright planetary disk center-of-mass tracking (best for Jupiter, Saturn, Mars, Venus).
    PlanetaryDisk,
}

impl Default for GuideTrackMode {
    fn default() -> Self {
        Self::MultiStarPhd2
    }
}

/// Current state of the telescope centering guider.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum GuiderRunState {
    Idle,
    CalibratingEast,
    CalibratingNorth,
    Guiding,
}

/// Configurable guiding parameters.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct GuideConfig {
    pub track_mode: GuideTrackMode,
    /// Seconds between guiding calculation & pulse outputs (`0.5..=10.0`, default `2.0`).
    pub cadence_seconds: f64,
    /// Ignore drift smaller than this radius in working pixels (`0.5..=30.0`, default `4.0`).
    pub deadband_px: f64,
    /// Proportional gain fraction applied per correction (`0.1..=1.0`, default `0.65`).
    pub aggressiveness: f64,
    /// PHD2-style hysteresis blending with previous pulse (`0.0..=0.5`, default `0.15`).
    pub hysteresis: f64,
    /// Minimum pulse duration to emit in milliseconds (`20..=200`, default `40`).
    pub min_pulse_ms: u32,
    /// Maximum pulse duration per axis in milliseconds (`200..=5000`, default `1800`).
    pub max_pulse_ms: u32,
    /// Pulse duration used for each auto-calibration nudge (`300..=2500`, default `900`).
    pub calibration_pulse_ms: u32,
    /// Invert RA axis sign if mount wiring is reversed.
    pub invert_ra: bool,
    /// Invert Dec axis sign if mount wiring is reversed.
    pub invert_dec: bool,
}

impl Default for GuideConfig {
    fn default() -> Self {
        Self {
            track_mode: GuideTrackMode::MultiStarPhd2,
            cadence_seconds: 2.0,
            deadband_px: 4.0,
            aggressiveness: 0.65,
            hysteresis: 0.15,
            min_pulse_ms: 40,
            max_pulse_ms: 1800,
            calibration_pulse_ms: 900,
            invert_ra: false,
            invert_dec: false,
        }
    }
}

/// Solved 2x2 camera-to-mount Jacobian matrix mapping mount guide pulses (seconds) -> pixel drift.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct GuideCalibration {
    pub calibrated: bool,
    /// Pixel displacement `(dx, dy)` per 1.0 second of +East guide pulse.
    pub east_px_per_sec: [f64; 2],
    /// Pixel displacement `(dx, dy)` per 1.0 second of +North guide pulse.
    pub north_px_per_sec: [f64; 2],
    /// Derived camera PA angle of East axis in degrees.
    pub camera_angle_deg: f64,
    /// True if optical path is mirrored (e.g. star diagonal).
    pub mirrored: bool,
}

impl Default for GuideCalibration {
    fn default() -> Self {
        // Sensible default fallback (uncalibrated 12 px/sec aligned with screen axes)
        Self {
            calibrated: false,
            east_px_per_sec: [12.0, 0.0],
            north_px_per_sec: [0.0, -12.0],
            camera_angle_deg: 0.0,
            mirrored: false,
        }
    }
}

impl GuideCalibration {
    /// Compute `(east_sec, north_sec)` pulse durations needed to cancel pixel error `(err_x, err_y)`
    /// (i.e. shift image by `(-err_x, -err_y)`).
    pub fn solve_pulse_seconds(&self, err_x: f64, err_y: f64) -> Option<(f64, f64)> {
        let ex = self.east_px_per_sec[0];
        let ey = self.east_px_per_sec[1];
        let nx = self.north_px_per_sec[0];
        let ny = self.north_px_per_sec[1];
        let det = ex * ny - nx * ey;
        if det.abs() < 1e-3 {
            return None;
        }
        // We want J * [t_E, t_N]^T = [-err_x, -err_y]^T
        let tx = -err_x;
        let ty = -err_y;
        let t_e = (ny * tx - nx * ty) / det;
        let t_n = (-ey * tx + ex * ty) / det;
        Some((t_e, t_n))
    }

    /// Project camera pixel error `(err_x, err_y)` into mount `(ra_err_px, dec_err_px)` along East/North unit axes.
    pub fn project_ra_dec_error_px(&self, err_x: f64, err_y: f64) -> (f64, f64) {
        let e_norm = (self.east_px_per_sec[0].powi(2) + self.east_px_per_sec[1].powi(2))
            .sqrt()
            .max(1e-6);
        let n_norm = (self.north_px_per_sec[0].powi(2) + self.north_px_per_sec[1].powi(2))
            .sqrt()
            .max(1e-6);
        let ra_px = (err_x * self.east_px_per_sec[0] + err_y * self.east_px_per_sec[1]) / e_norm;
        let dec_px = (err_x * self.north_px_per_sec[0] + err_y * self.north_px_per_sec[1]) / n_norm;
        (ra_px, dec_px)
    }
}

/// Mount pulse command produced by a guiding or calibration tick.
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize)]
pub struct GuidePulseCommand {
    /// Positive = East (`:Mge`), Negative = West (`:Mgw`), `0` = no RA pulse.
    pub ra_ms: i32,
    /// Positive = North (`:Mgn`), Negative = South (`:Mgs`), `0` = no Dec pulse.
    pub dec_ms: i32,
}

impl GuidePulseCommand {
    pub fn is_nonzero(&self) -> bool {
        self.ra_ms != 0 || self.dec_ms != 0
    }

    pub fn format_label(&self) -> String {
        let mut parts = Vec::new();
        if self.ra_ms > 0 {
            parts.push(format!("E {}ms", self.ra_ms));
        } else if self.ra_ms < 0 {
            parts.push(format!("W {}ms", -self.ra_ms));
        }
        if self.dec_ms > 0 {
            parts.push(format!("N {}ms", self.dec_ms));
        } else if self.dec_ms < 0 {
            parts.push(format!("S {}ms", -self.dec_ms));
        }
        if parts.is_empty() {
            "On target (0ms)".into()
        } else {
            parts.join(" · ")
        }
    }
}

/// One point in the rolling PHD2-style RA/Dec guiding error graph.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct GuideHistoryPoint {
    pub ra_err_px: f64,
    pub dec_err_px: f64,
    pub ra_pulse_ms: i32,
    pub dec_pulse_ms: i32,
}

/// Complete guider telemetry returned to SwiftUI after each tick.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GuideTelemetry {
    pub state: GuiderRunState,
    pub track_mode: GuideTrackMode,
    pub calibration: GuideCalibration,
    pub locked_stars: usize,
    pub matched_stars: usize,
    pub error_x_px: f64,
    pub error_y_px: f64,
    pub ra_err_px: f64,
    pub dec_err_px: f64,
    pub total_err_px: f64,
    pub ra_rms_px: f64,
    pub dec_rms_px: f64,
    pub total_rms_px: f64,
    pub pulse: GuidePulseCommand,
    pub last_pulse_label: String,
    pub lost_ticks: usize,
    pub history: Vec<GuideHistoryPoint>,
    pub status: String,
}

/// Stateful PHD2 Multi-Star + Planetary Disk Target-Centering Guider.
pub struct TelescopeGuider {
    pub config: GuideConfig,
    pub calibration: GuideCalibration,
    state: GuiderRunState,

    // Lock reference
    ref_w: u32,
    ref_h: u32,
    ref_stars: Vec<StarSpot>,
    ref_planet_xy: Option<(f64, f64)>,

    // Auto-calibration scratch state
    cal_origin_xy: (f64, f64),
    cal_total_pulse_s: f64,
    cal_steps: usize,
    cal_east_vec: [f64; 2],

    // PHD2 hysteresis & stats
    prev_ra_ms: f64,
    prev_dec_ms: f64,
    lost_ticks: usize,
    history: Vec<GuideHistoryPoint>,
    last_telemetry: GuideTelemetry,
}

impl Default for TelescopeGuider {
    fn default() -> Self {
        Self::new(GuideConfig::default())
    }
}

impl TelescopeGuider {
    pub fn new(config: GuideConfig) -> Self {
        let cal = GuideCalibration::default();
        Self {
            config,
            calibration: cal,
            state: GuiderRunState::Idle,
            ref_w: 0,
            ref_h: 0,
            ref_stars: Vec::new(),
            ref_planet_xy: None,
            cal_origin_xy: (0.0, 0.0),
            cal_total_pulse_s: 0.0,
            cal_steps: 0,
            cal_east_vec: [12.0, 0.0],
            prev_ra_ms: 0.0,
            prev_dec_ms: 0.0,
            lost_ticks: 0,
            history: Vec::with_capacity(64),
            last_telemetry: GuideTelemetry {
                state: GuiderRunState::Idle,
                track_mode: config.track_mode,
                calibration: cal,
                locked_stars: 0,
                matched_stars: 0,
                error_x_px: 0.0,
                error_y_px: 0.0,
                ra_err_px: 0.0,
                dec_err_px: 0.0,
                total_err_px: 0.0,
                ra_rms_px: 0.0,
                dec_rms_px: 0.0,
                total_rms_px: 0.0,
                pulse: GuidePulseCommand::default(),
                last_pulse_label: "Idle".into(),
                lost_ticks: 0,
                history: Vec::new(),
                status: "Guider idle — calibrate or start guiding".into(),
            },
        }
    }

    pub fn telemetry(&self) -> GuideTelemetry {
        self.last_telemetry.clone()
    }

    pub fn stop(&mut self) -> GuideTelemetry {
        self.state = GuiderRunState::Idle;
        self.prev_ra_ms = 0.0;
        self.prev_dec_ms = 0.0;
        self.lost_ticks = 0;
        self.last_telemetry.state = GuiderRunState::Idle;
        self.last_telemetry.pulse = GuidePulseCommand::default();
        self.last_telemetry.status = "Guider stopped".into();
        self.last_telemetry.clone()
    }

    /// Begin 2x2 East/North auto-calibration (locks on the very next frame, then nudges East & North).
    pub fn start_calibration(&mut self) -> GuideTelemetry {
        self.state = GuiderRunState::CalibratingEast;
        self.ref_stars.clear();
        self.ref_planet_xy = None;
        self.cal_total_pulse_s = 0.0;
        self.cal_steps = 0;
        self.lost_ticks = 0;
        self.history.clear();
        self.last_telemetry.state = self.state;
        self.last_telemetry.pulse = GuidePulseCommand::default();
        self.last_telemetry.status = "Calibrating: locking target before East nudge...".into();
        self.last_telemetry.clone()
    }

    /// Start active closed-loop guiding (locks onto the very next frame as reference center).
    pub fn start_guiding(&mut self) -> GuideTelemetry {
        self.state = GuiderRunState::Guiding;
        self.ref_stars.clear();
        self.ref_planet_xy = None;
        self.prev_ra_ms = 0.0;
        self.prev_dec_ms = 0.0;
        self.lost_ticks = 0;
        self.history.clear();
        self.last_telemetry.state = self.state;
        self.last_telemetry.pulse = GuidePulseCommand::default();
        self.last_telemetry.status = "Guiding: locking reference target...".into();
        self.last_telemetry.clone()
    }

    /// Re-lock the current sky/planet position as zero-error center without stopping guiding.
    pub fn recenter_lock(&mut self) {
        self.ref_stars.clear();
        self.ref_planet_xy = None;
        self.prev_ra_ms = 0.0;
        self.prev_dec_ms = 0.0;
    }

    /// Ingest a live camera BGRA frame (downsampled to <= 960px for < 3ms centroiding) and compute
    /// the next calibration or guiding pulse command!
    pub fn step_bgra(
        &mut self,
        bgra: &[u8],
        src_w: u32,
        src_h: u32,
        bytes_per_row: u32,
    ) -> GuideTelemetry {
        if self.state == GuiderRunState::Idle {
            self.last_telemetry.pulse = GuidePulseCommand::default();
            return self.last_telemetry.clone();
        }
        let (r, g, b, w, h) = decode_bgra_downsampled(bgra, src_w, src_h, bytes_per_row, 960);
        let luma: Vec<f32> = r
            .iter()
            .zip(g.iter())
            .zip(b.iter())
            .map(|((&rv, &gv), &bv)| 0.2126 * rv + 0.7152 * gv + 0.0722 * bv)
            .collect();
        self.step_luma(&luma, w, h)
    }

    /// Core guiding tick operating on a normalized float luminance frame (`0.0..=1.0`).
    pub fn step_luma(&mut self, luma: &[f32], w: u32, h: u32) -> GuideTelemetry {
        if self.state == GuiderRunState::Idle {
            self.last_telemetry.pulse = GuidePulseCommand::default();
            return self.last_telemetry.clone();
        }

        // Measure current target features (PHD2 Multi-Star OR Planetary Disk COM)
        let measurement = match self.config.track_mode {
            GuideTrackMode::MultiStarPhd2 => self.measure_multistar(luma, w, h),
            GuideTrackMode::PlanetaryDisk => self.measure_planet_com(luma, w, h),
        };

        // If no lock yet, establish lock on this frame!
        let has_lock = match self.config.track_mode {
            GuideTrackMode::MultiStarPhd2 => !self.ref_stars.is_empty() && self.ref_w == w && self.ref_h == h,
            GuideTrackMode::PlanetaryDisk => self.ref_planet_xy.is_some() && self.ref_w == w && self.ref_h == h,
        };

        if !has_lock {
            return self.establish_initial_lock(luma, w, h);
        }

        let Some((err_x, err_y, matched)) = measurement else {
            self.lost_ticks += 1;
            self.last_telemetry.lost_ticks = self.lost_ticks;
            self.last_telemetry.matched_stars = 0;
            self.last_telemetry.pulse = GuidePulseCommand::default();
            self.last_telemetry.last_pulse_label = "Paused (target lost)".into();
            self.last_telemetry.status = format!(
                "Target lost ({} ticks) — holding pulses",
                self.lost_ticks
            );
            return self.last_telemetry.clone();
        };

        self.lost_ticks = 0;

        match self.state {
            GuiderRunState::Idle => self.last_telemetry.clone(),
            GuiderRunState::CalibratingEast => self.advance_calibration_east(err_x, err_y, matched),
            GuiderRunState::CalibratingNorth => self.advance_calibration_north(err_x, err_y, matched),
            GuiderRunState::Guiding => self.compute_guiding_step(err_x, err_y, matched),
        }
    }

    fn establish_initial_lock(&mut self, luma: &[f32], w: u32, h: u32) -> GuideTelemetry {
        self.ref_w = w;
        self.ref_h = h;
        let pulse_ms = self.config.calibration_pulse_ms.clamp(300, 2500) as i32;

        match self.config.track_mode {
            GuideTrackMode::MultiStarPhd2 => {
                let analysis = analyze_luminance(luma, w, h, 1.0, 16);
                if analysis.spots.is_empty() {
                    self.last_telemetry.pulse = GuidePulseCommand::default();
                    self.last_telemetry.status = "Waiting for guide stars (0 detected)...".into();
                    return self.last_telemetry.clone();
                }
                self.ref_stars = analysis.spots;
                let n = self.ref_stars.len();
                let mut cmd = GuidePulseCommand::default();
                let status = if self.state == GuiderRunState::CalibratingEast {
                    self.cal_origin_xy = (0.0, 0.0);
                    self.cal_total_pulse_s = pulse_ms as f64 / 1000.0;
                    self.cal_steps = 1;
                    cmd.ra_ms = pulse_ms;
                    format!("Calibrating East: locked {n} stars, pulsing E {pulse_ms}ms")
                } else {
                    format!("Multi-Star locked ({n} guide stars)")
                };
                self.update_telemetry_fields(0.0, 0.0, n, cmd, status)
            }
            GuideTrackMode::PlanetaryDisk => {
                let Some((cx, cy)) = find_bright_planet_com(luma, w, h) else {
                    self.last_telemetry.pulse = GuidePulseCommand::default();
                    self.last_telemetry.status = "Searching for bright planet disk...".into();
                    return self.last_telemetry.clone();
                };
                self.ref_planet_xy = Some((cx, cy));
                let mut cmd = GuidePulseCommand::default();
                let status = if self.state == GuiderRunState::CalibratingEast {
                    self.cal_origin_xy = (0.0, 0.0);
                    self.cal_total_pulse_s = pulse_ms as f64 / 1000.0;
                    self.cal_steps = 1;
                    cmd.ra_ms = pulse_ms;
                    format!("Calibrating East: planet locked, pulsing E {pulse_ms}ms")
                } else {
                    "Planetary disk locked — centering active".into()
                };
                self.update_telemetry_fields(0.0, 0.0, 1, cmd, status)
            }
        }
    }

    fn advance_calibration_east(
        &mut self,
        err_x: f64,
        err_y: f64,
        matched: usize,
    ) -> GuideTelemetry {
        let dx = err_x - self.cal_origin_xy.0;
        let dy = err_y - self.cal_origin_xy.1;
        let dist = (dx * dx + dy * dy).sqrt();
        let pulse_ms = self.config.calibration_pulse_ms.clamp(300, 2500) as i32;

        if dist < 6.5 && self.cal_steps < 4 {
            self.cal_steps += 1;
            self.cal_total_pulse_s += pulse_ms as f64 / 1000.0;
            let cmd = GuidePulseCommand {
                ra_ms: pulse_ms,
                dec_ms: 0,
            };
            return self.update_telemetry_fields(
                err_x,
                err_y,
                matched,
                cmd,
                format!("Calibrating East step {}/4 (moved {:.1}px)...", self.cal_steps, dist),
            );
        }

        if dist < 1.5 {
            self.state = GuiderRunState::Idle;
            return self.update_telemetry_fields(
                err_x,
                err_y,
                matched,
                GuidePulseCommand::default(),
                "East calibration failed (mount moved < 1.5px — check connection)".into(),
            );
        }

        // Record East velocity vector (px/sec), then transition to North calibration!
        let dt = self.cal_total_pulse_s.max(0.2);
        self.cal_east_vec = [dx / dt, dy / dt];
        self.state = GuiderRunState::CalibratingNorth;
        self.cal_origin_xy = (err_x, err_y);
        self.cal_total_pulse_s = pulse_ms as f64 / 1000.0;
        self.cal_steps = 1;
        let cmd = GuidePulseCommand {
            ra_ms: 0,
            dec_ms: pulse_ms,
        };
        self.update_telemetry_fields(
            err_x,
            err_y,
            matched,
            cmd,
            format!(
                "East calibrated ({:.1} px/s) → pulsing North {}ms...",
                dist / dt,
                pulse_ms
            ),
        )
    }

    fn advance_calibration_north(
        &mut self,
        err_x: f64,
        err_y: f64,
        matched: usize,
    ) -> GuideTelemetry {
        let dx = err_x - self.cal_origin_xy.0;
        let dy = err_y - self.cal_origin_xy.1;
        let dist = (dx * dx + dy * dy).sqrt();
        let pulse_ms = self.config.calibration_pulse_ms.clamp(300, 2500) as i32;

        if dist < 6.5 && self.cal_steps < 4 {
            self.cal_steps += 1;
            self.cal_total_pulse_s += pulse_ms as f64 / 1000.0;
            let cmd = GuidePulseCommand {
                ra_ms: 0,
                dec_ms: pulse_ms,
            };
            return self.update_telemetry_fields(
                err_x,
                err_y,
                matched,
                cmd,
                format!("Calibrating North step {}/4 (moved {:.1}px)...", self.cal_steps, dist),
            );
        }

        if dist < 1.5 {
            self.state = GuiderRunState::Idle;
            return self.update_telemetry_fields(
                err_x,
                err_y,
                matched,
                GuidePulseCommand::default(),
                "North calibration failed (Dec moved < 1.5px — check backlash)".into(),
            );
        }

        let dt = self.cal_total_pulse_s.max(0.2);
        let north_vec = [dx / dt, dy / dt];
        let det = self.cal_east_vec[0] * north_vec[1] - north_vec[0] * self.cal_east_vec[1];
        let angle_deg = self.cal_east_vec[1].atan2(self.cal_east_vec[0]).to_degrees();

        self.calibration = GuideCalibration {
            calibrated: true,
            east_px_per_sec: self.cal_east_vec,
            north_px_per_sec: north_vec,
            camera_angle_deg: angle_deg,
            mirrored: det > 0.0, // Standard unmirrored sky has det < 0 in image Y-down coords
        };

        // Transition immediately into live guiding (re-locking current position as center!)
        self.state = GuiderRunState::Guiding;
        self.ref_stars.clear();
        self.ref_planet_xy = None;
        self.prev_ra_ms = 0.0;
        self.prev_dec_ms = 0.0;
        self.history.clear();
        self.update_telemetry_fields(
            0.0,
            0.0,
            matched,
            GuidePulseCommand::default(),
            format!(
                "Calibrated! PA {:.0}° (E {:.1}, N {:.1} px/s) — Guiding ON",
                angle_deg,
                (self.cal_east_vec[0].powi(2) + self.cal_east_vec[1].powi(2)).sqrt(),
                (north_vec[0].powi(2) + north_vec[1].powi(2)).sqrt(),
            ),
        )
    }

    fn compute_guiding_step(&mut self, err_x: f64, err_y: f64, matched: usize) -> GuideTelemetry {
        let total_err = (err_x * err_x + err_y * err_y).sqrt();
        // Safety rail: never issue runaway corrections if target jumped > 160 px
        if total_err > 160.0 {
            return self.update_telemetry_fields(
                err_x,
                err_y,
                matched,
                GuidePulseCommand::default(),
                format!("Safety pause: drift {:.0}px > 160px limit", total_err),
            );
        }

        let deadband = self.config.deadband_px.max(0.5);
        let agg = self.config.aggressiveness.clamp(0.1, 1.0);
        let hyst = self.config.hysteresis.clamp(0.0, 0.5);
        let min_ms = self.config.min_pulse_ms.max(15) as f64;
        let max_ms = self.config.max_pulse_ms.max(100) as f64;

        let mut cmd = GuidePulseCommand::default();
        if total_err > deadband {
            if let Some((t_e_s, t_n_s)) = self.calibration.solve_pulse_seconds(err_x, err_y) {
                let raw_ra_ms = t_e_s * 1000.0 * agg;
                let raw_dec_ms = t_n_s * 1000.0 * agg;

                // PHD2-style hysteresis blend
                let mut ra_ms = raw_ra_ms * (1.0 - hyst) + self.prev_ra_ms * hyst;
                let mut dec_ms = raw_dec_ms * (1.0 - hyst) + self.prev_dec_ms * hyst;

                if self.config.invert_ra {
                    ra_ms = -ra_ms;
                }
                if self.config.invert_dec {
                    dec_ms = -dec_ms;
                }

                if ra_ms.abs() >= min_ms {
                    cmd.ra_ms = ra_ms.clamp(-max_ms, max_ms).round() as i32;
                    self.prev_ra_ms = cmd.ra_ms as f64;
                } else {
                    self.prev_ra_ms = 0.0;
                }
                if dec_ms.abs() >= min_ms {
                    cmd.dec_ms = dec_ms.clamp(-max_ms, max_ms).round() as i32;
                    self.prev_dec_ms = cmd.dec_ms as f64;
                } else {
                    self.prev_dec_ms = 0.0;
                }
            }
        } else {
            self.prev_ra_ms = 0.0;
            self.prev_dec_ms = 0.0;
        }

        let (ra_err, dec_err) = self.calibration.project_ra_dec_error_px(err_x, err_y);
        if self.history.len() >= 60 {
            self.history.remove(0);
        }
        self.history.push(GuideHistoryPoint {
            ra_err_px: ra_err,
            dec_err_px: dec_err,
            ra_pulse_ms: cmd.ra_ms,
            dec_pulse_ms: cmd.dec_ms,
        });

        let status = if cmd.is_nonzero() {
            format!("Guiding ({}★): {}", matched, cmd.format_label())
        } else {
            format!("Centered ({}★, {:.1}px ≤ {:.1}px)", matched, total_err, deadband)
        };
        self.update_telemetry_fields(err_x, err_y, matched, cmd, status)
    }

    fn update_telemetry_fields(
        &mut self,
        err_x: f64,
        err_y: f64,
        matched: usize,
        pulse: GuidePulseCommand,
        status: String,
    ) -> GuideTelemetry {
        let (ra_err, dec_err) = self.calibration.project_ra_dec_error_px(err_x, err_y);
        let total_err = (err_x * err_x + err_y * err_y).sqrt();

        let (ra_rms, dec_rms, total_rms) = if self.history.is_empty() {
            (0.0, 0.0, 0.0)
        } else {
            let n = self.history.len() as f64;
            let ra_sq: f64 = self.history.iter().map(|p| p.ra_err_px * p.ra_err_px).sum();
            let dec_sq: f64 = self.history.iter().map(|p| p.dec_err_px * p.dec_err_px).sum();
            let ra_r = (ra_sq / n).sqrt();
            let dec_r = (dec_sq / n).sqrt();
            (ra_r, dec_r, (ra_r * ra_r + dec_r * dec_r).sqrt())
        };

        let locked_n = match self.config.track_mode {
            GuideTrackMode::MultiStarPhd2 => self.ref_stars.len(),
            GuideTrackMode::PlanetaryDisk => usize::from(self.ref_planet_xy.is_some()),
        };

        self.last_telemetry = GuideTelemetry {
            state: self.state,
            track_mode: self.config.track_mode,
            calibration: self.calibration,
            locked_stars: locked_n,
            matched_stars: matched,
            error_x_px: err_x,
            error_y_px: err_y,
            ra_err_px: ra_err,
            dec_err_px: dec_err,
            total_err_px: total_err,
            ra_rms_px: ra_rms,
            dec_rms_px: dec_rms,
            total_rms_px: total_rms,
            pulse,
            last_pulse_label: pulse.format_label(),
            lost_ticks: self.lost_ticks,
            history: self.history.clone(),
            status,
        };
        self.last_telemetry.clone()
    }

    /// PHD2-style multi-star shift estimation: matches current stars to locked reference stars via
    /// consensus translation voting + SNR-weighted trimmed mean (immune to seeing & outlier stars!).
    fn measure_multistar(&self, luma: &[f32], w: u32, h: u32) -> Option<(f64, f64, usize)> {
        if self.ref_stars.is_empty() || self.ref_w != w || self.ref_h != h {
            return None;
        }
        let analysis = analyze_luminance(luma, w, h, 1.0, 28);
        let cur = &analysis.spots;
        if cur.is_empty() {
            return None;
        }

        // Collect all plausible star-pair shifts within ±90 px
        let mut shifts: Vec<(f64, f64, f64)> = Vec::new();
        for rs in &self.ref_stars {
            for cs in cur {
                let dx = cs.x - rs.x;
                let dy = cs.y - rs.y;
                if dx.abs() <= 90.0 && dy.abs() <= 90.0 {
                    let wt = (rs.snr.min(50.0) * cs.snr.min(50.0)).sqrt().max(1.0);
                    shifts.push((dx, dy, wt));
                }
            }
        }
        if shifts.is_empty() {
            return None;
        }

        // Single-star fallback if only 1 reference star exists
        if self.ref_stars.len() == 1 {
            let best = shifts
                .iter()
                .min_by(|a, b| (a.0 * a.0 + a.1 * a.1).partial_cmp(&(b.0 * b.0 + b.1 * b.1)).unwrap())?;
            return Some((best.0, best.1, 1));
        }

        // Consensus peak: pick the candidate shift with highest nearby star support (radius 3.5 px)
        let mut best_dx = 0.0;
        let mut best_dy = 0.0;
        let mut best_support = -1.0f64;
        for &(dx0, dy0, _) in &shifts {
            let mut sup = 0.0f64;
            for &(dx1, dy1, w1) in &shifts {
                if (dx1 - dx0).powi(2) + (dy1 - dy0).powi(2) <= 3.5 * 3.5 {
                    sup += w1;
                }
            }
            if sup > best_support {
                best_support = sup;
                best_dx = dx0;
                best_dy = dy0;
            }
        }

        // Compute SNR-weighted mean of unique 1-to-1 inliers within 3.2 px of consensus
        let mut sum_w = 0.0;
        let mut sum_dx = 0.0;
        let mut sum_dy = 0.0;
        let mut matched = 0usize;
        let mut used = vec![false; cur.len()];

        for rs in &self.ref_stars {
            let mut best_j = None;
            let mut best_d2 = 3.2 * 3.2;
            for (j, cs) in cur.iter().enumerate() {
                if used[j] {
                    continue;
                }
                let d2 = (cs.x - (rs.x + best_dx)).powi(2) + (cs.y - (rs.y + best_dy)).powi(2);
                if d2 < best_d2 {
                    best_d2 = d2;
                    best_j = Some(j);
                }
            }
            if let Some(j) = best_j {
                used[j] = true;
                let wt = (rs.snr.min(50.0) * cur[j].snr.min(50.0)).sqrt().max(1.0);
                sum_w += wt;
                sum_dx += wt * (cur[j].x - rs.x);
                sum_dy += wt * (cur[j].y - rs.y);
                matched += 1;
            }
        }

        if matched == 0 || sum_w <= 0.0 {
            return None;
        }
        Some((sum_dx / sum_w, sum_dy / sum_w, matched))
    }

    fn measure_planet_com(&self, luma: &[f32], w: u32, h: u32) -> Option<(f64, f64, usize)> {
        let (rx, ry) = self.ref_planet_xy?;
        if self.ref_w != w || self.ref_h != h {
            return None;
        }
        let (cx, cy) = find_bright_planet_com(luma, w, h)?;
        Some((cx - rx, cy - ry, 1))
    }
}

/// Find the sub-pixel brightness-weighted center-of-mass of a bright planet disk.
fn find_bright_planet_com(luma: &[f32], w: u32, h: u32) -> Option<(f64, f64)> {
    let wu = w as usize;
    let hu = h as usize;
    if wu < 16 || hu < 16 {
        return None;
    }
    let mut peak = 0.0f32;
    let mut sum = 0.0f64;
    let mut cnt = 0usize;
    for y in (4..(hu - 4)).step_by(2) {
        let row = y * wu;
        for x in (4..(wu - 4)).step_by(2) {
            let v = luma[row + x];
            if v > peak {
                peak = v;
            }
            sum += v as f64;
            cnt += 1;
        }
    }
    let mean = (sum / cnt.max(1) as f64) as f32;
    if peak < mean + 0.14 {
        return None;
    }
    let thresh = mean + (peak - mean) * 0.50;
    let mut wx = 0.0f64;
    let mut wy = 0.0f64;
    let mut ws = 0.0f64;
    for y in 4..(hu - 4) {
        let row = y * wu;
        for x in 4..(wu - 4) {
            let v = luma[row + x];
            if v >= thresh {
                let wt = (v - thresh) as f64 + 1e-4;
                wx += wt * (x as f64);
                wy += wt * (y as f64);
                ws += wt;
            }
        }
    }
    if ws > 0.5 {
        Some((wx / ws, wy / ws))
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn render_starfield(w: u32, h: u32, dx: f64, dy: f64) -> Vec<f32> {
        let wu = w as usize;
        let hu = h as usize;
        let mut luma = vec![0.02f32; wu * hu];
        let stars = [
            (60.0, 50.0, 0.85f32),
            (130.0, 75.0, 0.90),
            (220.0, 60.0, 0.78),
            (85.0, 145.0, 0.92),
            (175.0, 130.0, 0.84),
            (255.0, 160.0, 0.88),
            (110.0, 210.0, 0.80),
            (205.0, 200.0, 0.95),
        ];
        for &(sx0, sy0, amp) in &stars {
            let sx = sx0 + dx;
            let sy = sy0 + dy;
            for y in ((sy as isize - 5).max(0) as usize)..=((sy as isize + 5).min(hu as isize - 1) as usize) {
                for x in ((sx as isize - 5).max(0) as usize)..=((sx as isize + 5).min(wu as isize - 1) as usize) {
                    let d2 = ((x as f64 - sx).powi(2) + (y as f64 - sy).powi(2)) as f32;
                    luma[y * wu + x] = (luma[y * wu + x] + amp * (-d2 / (2.0 * 1.3 * 1.3)).exp()).min(1.0);
                }
            }
        }
        luma
    }

    #[test]
    fn autocalibrates_rotated_mount_and_centers_multistar_drift() {
        let w = 320u32;
        let h = 240u32;
        let mut guider = TelescopeGuider::new(GuideConfig {
            track_mode: GuideTrackMode::MultiStarPhd2,
            deadband_px: 2.0,
            aggressiveness: 0.75,
            hysteresis: 0.0,
            calibration_pulse_ms: 1000,
            ..Default::default()
        });

        // Simulate a camera rotated by 35° with diagonal mirror parity!
        let true_east = (14.0, 9.8);   // px/sec
        let true_north = (9.8, -14.0); // px/sec (mirrored!)
        let mut cur_x = 0.0;
        let mut cur_y = 0.0;

        // 1. Start calibration -> frame 0 locks stars & requests East 1000ms pulse
        guider.start_calibration();
        let t0 = guider.step_luma(&render_starfield(w, h, cur_x, cur_y), w, h);
        assert_eq!(t0.pulse.ra_ms, 1000);
        cur_x += true_east.0;
        cur_y += true_east.1;

        // 2. Frame 1 measures East vector & requests North 1000ms pulse
        let t1 = guider.step_luma(&render_starfield(w, h, cur_x, cur_y), w, h);
        assert_eq!(t1.pulse.dec_ms, 1000);
        cur_x += true_north.0;
        cur_y += true_north.1;

        // 3. Frame 2 completes calibration & enters Guiding!
        let t2 = guider.step_luma(&render_starfield(w, h, cur_x, cur_y), w, h);
        assert!(t2.calibration.calibrated);
        assert_eq!(t2.state, GuiderRunState::Guiding);

        // 4. Lock guiding reference at (cur_x, cur_y), then inject a (+12, -8) px drift!
        let _lock = guider.step_luma(&render_starfield(w, h, cur_x, cur_y), w, h);
        let mut drift_x = 12.0;
        let mut drift_y = -8.0;
        for _ in 0..4 {
            let tg = guider.step_luma(&render_starfield(w, h, cur_x + drift_x, cur_y + drift_y), w, h);
            assert!(tg.matched_stars >= 6);
            // Apply mount response to our simulated pulse!
            drift_x += (tg.pulse.ra_ms as f64 / 1000.0) * true_east.0 + (tg.pulse.dec_ms as f64 / 1000.0) * true_north.0;
            drift_y += (tg.pulse.ra_ms as f64 / 1000.0) * true_east.1 + (tg.pulse.dec_ms as f64 / 1000.0) * true_north.1;
        }
        let residual = (drift_x * drift_x + drift_y * drift_y).sqrt();
        assert!(residual < 1.5, "Expected drift centered < 1.5px, got {residual:.2}px");
    }

    #[test]
    fn planetary_disk_guiding_tracks_drifting_planet_and_emits_corrective_pulse() {
        let w = 240u32;
        let h = 240u32;
        let make_planet = |px: f64, py: f64| -> Vec<f32> {
            let mut l = vec![0.02f32; (w * h) as usize];
            for y in 0..h {
                for x in 0..w {
                    let d = ((x as f64 - px).powi(2) + (y as f64 - py).powi(2)).sqrt();
                    if d < 18.0 {
                        l[(y * w + x) as usize] = 0.88;
                    }
                }
            }
            l
        };

        let mut guider = TelescopeGuider::new(GuideConfig {
            track_mode: GuideTrackMode::PlanetaryDisk,
            deadband_px: 2.0,
            aggressiveness: 0.8,
            hysteresis: 0.0,
            ..Default::default()
        });
        guider.calibration = GuideCalibration {
            calibrated: true,
            east_px_per_sec: [15.0, 0.0],
            north_px_per_sec: [0.0, -15.0],
            camera_angle_deg: 0.0,
            mirrored: false,
        };
        guider.start_guiding();
        let _ = guider.step_luma(&make_planet(120.0, 120.0), w, h);
        // Planet drifts +10 px right (East) and +6 px down (South) -> needs West (-) & North (+) pulses!
        let t = guider.step_luma(&make_planet(130.0, 126.0), w, h);
        assert!(t.pulse.ra_ms < -300, "Expected West (-) pulse, got {}", t.pulse.ra_ms);
        assert!(t.pulse.dec_ms > 200, "Expected North (+) pulse, got {}", t.pulse.dec_ms);
    }
}
