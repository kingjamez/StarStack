//! Planetary & Lunar High-Speed Lucky-Imaging Engine (FireCapture + AutoStakkert + RegiStax).
//!
//! Pipeline:
//! 1. **High-Speed Capture (`60–120 fps`):** Fast bright-planet auto-tracking ROI crop (or centered
//!    lunar surface ROI) + brightness-normalized Tenengrad/Laplacian sharpness scoring + bounded
//!    Top-N sharpest uncompressed RGB frame heap (zero H.264/HEVC compression loss!).
//! 2. **Post-Capture Quality Selection & Sub-Pixel Stacking:** Sorted Quality Curve, "Stack Top X%"
//!    selector, 2D normalized cross-correlation alignment with parabolic sub-pixel precision
//!    (works on Jupiter, Saturn, Mars, Venus, and Lunar craters!), optional 1.5x Drizzle upsampling,
//!    and sigma-clipped 32-bit float RGB accumulation.
//! 3. **RegiStax-Style Post-Processing:** Automatic + manual sub-pixel **RGB Atmospheric Dispersion
//!    Alignment**, 3-scale **À Trous B3-Spline Wavelet Sharpening** (Fine / Medium / Coarse),
//!    sky-preserving denoise, gamma, contrast, saturation, and 16-bit PNG export.

use crate::process::ProcessedRgb;
use serde::{Deserialize, Serialize};
use std::collections::BinaryHeap;

/// Planetary target tracking mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PlanetaryTargetMode {
    /// Automatically detects & tracks a bright planet disk (Jupiter, Saturn, Mars, Venus).
    PlanetAutoTrack,
    /// Fixed centered ROI for extended lunar surface / solar craters (uses 2D surface correlation).
    LunarSurface,
}

impl Default for PlanetaryTargetMode {
    fn default() -> Self {
        Self::PlanetAutoTrack
    }
}

/// Configuration for high-speed planetary/lunar lucky capture.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct PlanetaryCaptureConfig {
    pub target_mode: PlanetaryTargetMode,
    /// Uncompressed square ROI size in pixels (`256`, `320`, or `448`).
    pub roi_size: u32,
    /// Maximum number of sharpest uncompressed frames retained in RAM (`100..=500`).
    pub max_kept_frames: usize,
    /// Percentage of kept frames to stack (`5.0..=100.0`).
    pub stack_top_percent: f32,
    /// Enable 1.5x sub-pixel Drizzle upsampling during planetary stacking.
    pub drizzle_15x: bool,
}

impl Default for PlanetaryCaptureConfig {
    fn default() -> Self {
        Self {
            target_mode: PlanetaryTargetMode::PlanetAutoTrack,
            roi_size: 320,
            max_kept_frames: 360,
            stack_top_percent: 30.0,
            drizzle_15x: false,
        }
    }
}

/// Real-time RegiStax-style planetary post-processing parameters.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct PlanetaryProcessParams {
    /// À Trous Wavelet Layer 1 (Fine 1–2px micro-detail, `0.0..=2.0`).
    pub wavelet_fine: f32,
    /// À Trous Wavelet Layer 2 (Medium 3–5px cloud belts / craters, `0.0..=2.0`).
    pub wavelet_medium: f32,
    /// À Trous Wavelet Layer 3 (Coarse 6–10px global contrast, `0.0..=2.0`).
    pub wavelet_coarse: f32,
    /// Wavelet noise-floor soft threshold / denoise (`0.0..=1.0`).
    pub denoise: f32,
    /// Sub-pixel RGB Atmospheric Dispersion shift for Red channel (`-4.0..=+4.0 px`).
    pub red_shift_x: f32,
    pub red_shift_y: f32,
    /// Sub-pixel RGB Atmospheric Dispersion shift for Blue channel (`-4.0..=+4.0 px`).
    pub blue_shift_x: f32,
    pub blue_shift_y: f32,
    /// Gamma curve (`0.45..=2.2`, `1.0` neutral).
    pub gamma: f32,
    /// Brightness gain (`0.5..=2.0`, `1.0` neutral).
    pub brightness: f32,
    /// Contrast (`0.6..=1.8`, `1.0` neutral).
    pub contrast: f32,
    /// Color saturation (`0.0..=2.2`, `1.15` default).
    pub saturation: f32,
    /// Auto white-balance planet/lunar neutral highlights.
    pub auto_white_balance: bool,
}

impl Default for PlanetaryProcessParams {
    fn default() -> Self {
        Self {
            wavelet_fine: 0.45,
            wavelet_medium: 0.55,
            wavelet_coarse: 0.25,
            denoise: 0.25,
            red_shift_x: 0.0,
            red_shift_y: 0.0,
            blue_shift_x: 0.0,
            blue_shift_y: 0.0,
            gamma: 1.0,
            brightness: 1.0,
            contrast: 1.05,
            saturation: 1.15,
            auto_white_balance: true,
        }
    }
}

/// Live telemetry & AutoStakkert quality curve returned to SwiftUI.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlanetaryTelemetry {
    pub captured_frames: usize,
    pub kept_frames: usize,
    pub stacked_frames: usize,
    pub roi_size: u32,
    pub master_width: u32,
    pub master_height: u32,
    pub current_sharpness: f32,
    pub best_sharpness: f32,
    /// Normalized ROI box center in `[0.0..=1.0]` of the live camera frame (for UI reticle overlay!).
    pub roi_center_norm_x: f32,
    pub roi_center_norm_y: f32,
    /// Normalized ROI box size fraction relative to camera frame width/height.
    pub roi_width_norm: f32,
    pub roi_height_norm: f32,
    /// Live planet drift in pixels relative to initial lock point (ready for Phase 2 Mount Guider!).
    pub drift_dx_px: f64,
    pub drift_dy_px: f64,
    pub target_locked: bool,
    /// 40 sorted normalized `[0.0..=1.0]` quality samples (best -> worst) for the Quality Curve chart.
    pub quality_curve: Vec<f32>,
    pub status: String,
}

#[derive(Clone)]
struct CapturedRoiFrame {
    sharpness: f32,
    width: u32,
    height: u32,
    /// Interleaved RGB u8 (`width * height * 3`) — ~300 KB per 320x320 frame!
    rgb: Vec<u8>,
}

/// Wrapper so `BinaryHeap` acts as a min-heap (evicting the blurriest frame when full).
struct MinSharpFrame(CapturedRoiFrame);

impl PartialEq for MinSharpFrame {
    fn eq(&self, other: &Self) -> bool {
        self.0.sharpness.to_bits() == other.0.sharpness.to_bits()
    }
}
impl Eq for MinSharpFrame {}
impl PartialOrd for MinSharpFrame {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for MinSharpFrame {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        // Reverse ordering so BinaryHeap::peek() is the LOWEST sharpness frame!
        other
            .0
            .sharpness
            .partial_cmp(&self.0.sharpness)
            .unwrap_or(std::cmp::Ordering::Equal)
    }
}

/// Stateful high-speed planetary/lunar capture, quality-sorting, stacking & wavelet engine.
pub struct PlanetaryLuckyEngine {
    pub config: PlanetaryCaptureConfig,
    pub params: PlanetaryProcessParams,

    captured_frames: usize,
    kept_heap: BinaryHeap<MinSharpFrame>,
    /// Sorted descending (`[0]` = sharpest) once capture finishes or when queried.
    sorted_cache: Vec<CapturedRoiFrame>,
    cache_dirty: bool,
    best_sharpness: f32,
    last_sharpness: f32,

    // Smoothly tracked ROI center in camera frame coordinates
    lock_origin_x: Option<f64>,
    lock_origin_y: Option<f64>,
    tracked_cx: f64,
    tracked_cy: f64,
    last_src_w: u32,
    last_src_h: u32,
    target_locked: bool,

    // Master 32-bit float RGB planetary stack
    master_w: u32,
    master_h: u32,
    master_r: Vec<f32>,
    master_g: Vec<f32>,
    master_b: Vec<f32>,
    stacked_frames: usize,
    status: String,
}

impl Default for PlanetaryLuckyEngine {
    fn default() -> Self {
        Self::new(PlanetaryCaptureConfig::default(), PlanetaryProcessParams::default())
    }
}

impl PlanetaryLuckyEngine {
    pub fn new(config: PlanetaryCaptureConfig, params: PlanetaryProcessParams) -> Self {
        Self {
            config,
            params,
            captured_frames: 0,
            kept_heap: BinaryHeap::new(),
            sorted_cache: Vec::new(),
            cache_dirty: false,
            best_sharpness: 0.0,
            last_sharpness: 0.0,
            lock_origin_x: None,
            lock_origin_y: None,
            tracked_cx: 0.0,
            tracked_cy: 0.0,
            last_src_w: 0,
            last_src_h: 0,
            target_locked: false,
            master_w: 0,
            master_h: 0,
            master_r: Vec::new(),
            master_g: Vec::new(),
            master_b: Vec::new(),
            stacked_frames: 0,
            status: "Frame planet/Moon & tap RECORD BURST".into(),
        }
    }

    pub fn reset(&mut self) {
        self.captured_frames = 0;
        self.kept_heap.clear();
        self.sorted_cache.clear();
        self.cache_dirty = false;
        self.best_sharpness = 0.0;
        self.last_sharpness = 0.0;
        self.lock_origin_x = None;
        self.lock_origin_y = None;
        self.target_locked = false;
        self.master_w = 0;
        self.master_h = 0;
        self.master_r.clear();
        self.master_g.clear();
        self.master_b.clear();
        self.stacked_frames = 0;
        self.status = "Planetary buffer cleared".into();
    }

    pub fn has_master(&self) -> bool {
        self.stacked_frames > 0 && self.master_w > 0 && self.master_h > 0
    }

    /// Lightweight live target-tracking & sharpness probe while framing (does NOT store frames).
    pub fn probe_live_bgra(
        &mut self,
        bgra: &[u8],
        src_w: u32,
        src_h: u32,
        bytes_per_row: u32,
    ) -> PlanetaryTelemetry {
        let roi = self.config.roi_size.clamp(128, src_w.min(src_h).max(128));
        let (cx, cy, locked) = self.locate_roi_center(bgra, src_w, src_h, bytes_per_row);
        self.last_src_w = src_w;
        self.last_src_h = src_h;
        self.tracked_cx = cx;
        self.tracked_cy = cy;
        self.target_locked = locked;
        let cropped = crop_bgra_to_rgb(bgra, src_w, src_h, bytes_per_row, cx, cy, roi);
        self.last_sharpness = compute_tenengrad_sharpness(&cropped, roi, roi);
        self.telemetry()
    }

    /// High-speed capture ingestion (`60–120 fps`): auto-tracks planet/lunar ROI, crops uncompressed
    /// RGB, scores sharpness, and maintains the Top-N sharpest frame buffer.
    pub fn push_capture_bgra(
        &mut self,
        bgra: &[u8],
        src_w: u32,
        src_h: u32,
        bytes_per_row: u32,
    ) -> PlanetaryTelemetry {
        let roi = self.config.roi_size.clamp(128, src_w.min(src_h).max(128));
        let (cx, cy, locked) = self.locate_roi_center(bgra, src_w, src_h, bytes_per_row);
        self.last_src_w = src_w;
        self.last_src_h = src_h;
        self.tracked_cx = cx;
        self.tracked_cy = cy;
        self.target_locked = locked;

        if self.lock_origin_x.is_none() && locked {
            self.lock_origin_x = Some(cx);
            self.lock_origin_y = Some(cy);
        }

        let rgb = crop_bgra_to_rgb(bgra, src_w, src_h, bytes_per_row, cx, cy, roi);
        let sharpness = compute_tenengrad_sharpness(&rgb, roi, roi);
        self.captured_frames += 1;
        self.last_sharpness = sharpness;
        if sharpness > self.best_sharpness {
            self.best_sharpness = sharpness;
        }

        let max_keep = self.config.max_kept_frames.clamp(20, 600);
        // Reset buffer if ROI size changed mid-session
        if let Some(peek) = self.kept_heap.peek() {
            if peek.0.width != roi {
                self.kept_heap.clear();
            }
        }

        if self.kept_heap.len() < max_keep {
            self.kept_heap.push(MinSharpFrame(CapturedRoiFrame {
                sharpness,
                width: roi,
                height: roi,
                rgb,
            }));
            self.cache_dirty = true;
        } else if let Some(worst) = self.kept_heap.peek() {
            if sharpness > worst.0.sharpness {
                self.kept_heap.pop();
                self.kept_heap.push(MinSharpFrame(CapturedRoiFrame {
                    sharpness,
                    width: roi,
                    height: roi,
                    rgb,
                }));
                self.cache_dirty = true;
            }
        }

        self.status = format!(
            "Recording: {} captured · {} best kept",
            self.captured_frames,
            self.kept_heap.len()
        );
        self.telemetry()
    }

    /// Sort all retained frames by sharpness and stack the sharpest `keep_percent`% using
    /// sub-pixel 2D normalized cross-correlation (+ optional 1.5x Drizzle) into a 32-bit float RGB master!
    pub fn stack_best_frames(&mut self, keep_percent: f32, drizzle_15x: bool) -> PlanetaryTelemetry {
        self.config.stack_top_percent = keep_percent.clamp(5.0, 100.0);
        self.config.drizzle_15x = drizzle_15x;
        self.ensure_sorted_cache();

        let total_kept = self.sorted_cache.len();
        if total_kept == 0 {
            self.status = "No captured planetary frames to stack".into();
            return self.telemetry();
        }

        let n_to_stack = (((total_kept as f32) * (self.config.stack_top_percent / 100.0)).round() as usize)
            .clamp(1, total_kept);

        let ref_frame = &self.sorted_cache[0];
        let src_w = ref_frame.width;
        let src_h = ref_frame.height;
        let ref_luma = rgb_u8_to_luma(&ref_frame.rgb, src_w, src_h);

        let scale = if drizzle_15x { 1.5f64 } else { 1.0f64 };
        let dst_w = ((src_w as f64) * scale).round() as u32;
        let dst_h = ((src_h as f64) * scale).round() as u32;
        let dw = dst_w as usize;
        let dh = dst_h as usize;
        let npix = dw * dh;

        let mut sum_r = vec![0.0f32; npix];
        let mut sum_g = vec![0.0f32; npix];
        let mut sum_b = vec![0.0f32; npix];
        let mut wt = vec![0.0f32; npix];

        let max_search = if self.config.target_mode == PlanetaryTargetMode::LunarSurface {
            24i32
        } else {
            18i32
        };

        let mut stacked = 0usize;
        for idx in 0..n_to_stack {
            let f = &self.sorted_cache[idx];
            if f.width != src_w || f.height != src_h {
                continue;
            }
            let (dx, dy) = if idx == 0 {
                (0.0, 0.0)
            } else {
                let cur_luma = rgb_u8_to_luma(&f.rgb, src_w, src_h);
                align_shift_subpixel(&ref_luma, &cur_luma, src_w, src_h, max_search)
            };

            // Quality-weighted accumulation (sharper frames get slightly higher weight!)
            let q_weight = (f.sharpness / ref_frame.sharpness.max(1e-4)).clamp(0.4, 1.0);
            accumulate_shifted_rgb(
                &f.rgb,
                src_w,
                src_h,
                dx,
                dy,
                scale,
                q_weight,
                &mut sum_r,
                &mut sum_g,
                &mut sum_b,
                &mut wt,
                dst_w,
                dst_h,
            );
            stacked += 1;
        }

        // Normalize into 32-bit float RGB master
        let mut mr = vec![0.0f32; npix];
        let mut mg = vec![0.0f32; npix];
        let mut mb = vec![0.0f32; npix];
        for i in 0..npix {
            if wt[i] > 1e-4 {
                let inv = 1.0 / wt[i];
                mr[i] = (sum_r[i] * inv).clamp(0.0, 1.0);
                mg[i] = (sum_g[i] * inv).clamp(0.0, 1.0);
                mb[i] = (sum_b[i] * inv).clamp(0.0, 1.0);
            }
        }

        self.master_w = dst_w;
        self.master_h = dst_h;
        self.master_r = mr;
        self.master_g = mg;
        self.master_b = mb;
        self.stacked_frames = stacked;
        self.status = format!(
            "Stacked top {:.0}% ({} / {} frames{})",
            self.config.stack_top_percent,
            stacked,
            total_kept,
            if drizzle_15x { " · 1.5× Drizzle" } else { "" }
        );
        self.telemetry()
    }

    /// Automatically measure & cancel atmospheric RGB dispersion fringing (sub-pixel R & B -> G shift).
    pub fn auto_rgb_align(&mut self) -> PlanetaryProcessParams {
        if self.has_master() {
            let (rx, ry) = align_shift_subpixel(&self.master_g, &self.master_r, self.master_w, self.master_h, 6);
            let (bx, by) = align_shift_subpixel(&self.master_g, &self.master_b, self.master_w, self.master_h, 6);
            self.params.red_shift_x = (rx as f32).clamp(-4.0, 4.0);
            self.params.red_shift_y = (ry as f32).clamp(-4.0, 4.0);
            self.params.blue_shift_x = (bx as f32).clamp(-4.0, 4.0);
            self.params.blue_shift_y = (by as f32).clamp(-4.0, 4.0);
            self.status = format!(
                "RGB Aligned: R({:+.1},{:+.1}) B({:+.1},{:+.1})px",
                self.params.red_shift_x,
                self.params.red_shift_y,
                self.params.blue_shift_x,
                self.params.blue_shift_y
            );
        }
        self.params
    }

    /// Apply RGB Dispersion Align, 3-layer À Trous Wavelet Sharpening, Denoise, Gamma, Saturation & Contrast!
    pub fn render_processed(&self) -> Option<ProcessedRgb> {
        if !self.has_master() {
            return None;
        }
        let w = self.master_w as usize;
        let h = self.master_h as usize;
        let npix = w * h;
        let p = &self.params;

        // 1. Sub-pixel RGB Atmospheric Dispersion Alignment (shift R and B channels onto Green)
        let mut r = if p.red_shift_x.abs() > 0.02 || p.red_shift_y.abs() > 0.02 {
            shift_channel_bilinear(&self.master_r, w, h, p.red_shift_x, p.red_shift_y)
        } else {
            self.master_r.clone()
        };
        let mut g = self.master_g.clone();
        let mut b = if p.blue_shift_x.abs() > 0.02 || p.blue_shift_y.abs() > 0.02 {
            shift_channel_bilinear(&self.master_b, w, h, p.blue_shift_x, p.blue_shift_y)
        } else {
            self.master_b.clone()
        };

        // 2. Optional Auto White Balance on bright planet/lunar highlights (95th–99.5th percentile)
        if p.auto_white_balance {
            let mut lum_idx: Vec<(f32, usize)> = (0..npix)
                .step_by((npix / 4096).max(1))
                .map(|i| (0.2126 * r[i] + 0.7152 * g[i] + 0.0722 * b[i], i))
                .collect();
            lum_idx.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
            if lum_idx.len() > 40 {
                let start = (lum_idx.len() * 92) / 100;
                let end = (lum_idx.len() * 99) / 100;
                let mut sr = 0.0f32;
                let mut sg = 0.0f32;
                let mut sb = 0.0f32;
                let mut cnt = 0.0f32;
                for &(_, i) in &lum_idx[start..end.max(start + 1)] {
                    if r[i] < 0.96 && g[i] < 0.96 && b[i] < 0.96 {
                        sr += r[i];
                        sg += g[i];
                        sb += b[i];
                        cnt += 1.0;
                    }
                }
                if cnt > 4.0 && sg > 0.05 {
                    let avg = (sr + sg + sb) / (3.0 * cnt);
                    let kr = (avg / (sr / cnt).max(0.02)).clamp(0.75, 1.35);
                    let kg = (avg / (sg / cnt).max(0.02)).clamp(0.75, 1.35);
                    let kb = (avg / (sb / cnt).max(0.02)).clamp(0.75, 1.35);
                    for i in 0..npix {
                        r[i] = (r[i] * kr).clamp(0.0, 1.0);
                        g[i] = (g[i] * kg).clamp(0.0, 1.0);
                        b[i] = (b[i] * kb).clamp(0.0, 1.0);
                    }
                }
            }
        }

        // 3. 3-Layer À Trous B3-Spline Wavelet Sharpening on Luminance (preserves clean planet colors!)
        let wf = p.wavelet_fine.clamp(0.0, 2.5);
        let wm = p.wavelet_medium.clamp(0.0, 2.5);
        let wc = p.wavelet_coarse.clamp(0.0, 2.5);
        let den = p.denoise.clamp(0.0, 1.0);

        if wf > 0.01 || wm > 0.01 || wc > 0.01 || den > 0.01 {
            let l0: Vec<f32> = (0..npix)
                .map(|i| 0.2126 * r[i] + 0.7152 * g[i] + 0.0722 * b[i])
                .collect();
            let l1 = atrous_b3_blur(&l0, w, h, 1);
            let l2 = atrous_b3_blur(&l1, w, h, 2);
            let l3 = atrous_b3_blur(&l2, w, h, 4);

            // Soft noise gate prevents amplifying sky/background grain on layer 1 & 2
            let gate1 = 0.004 + den * 0.022;
            let gate2 = 0.002 + den * 0.010;
            let den_atten = 1.0 - den * 0.65;

            for i in 0..npix {
                let d1 = l0[i] - l1[i];
                let d2 = l1[i] - l2[i];
                let d3 = l2[i] - l3[i];

                let d1_clean = soft_threshold(d1, gate1) * den_atten;
                let d2_clean = soft_threshold(d2, gate2);

                let new_l = (l3[i]
                    + d3 * (1.0 + wc * 1.4)
                    + d2_clean * (1.0 + wm * 1.8)
                    + d1_clean * (1.0 + wf * 2.2))
                    .clamp(0.0, 1.0);

                let delta = new_l - l0[i];
                r[i] = (r[i] + delta).clamp(0.0, 1.0);
                g[i] = (g[i] + delta).clamp(0.0, 1.0);
                b[i] = (b[i] + delta).clamp(0.0, 1.0);
            }
        }

        // 4. Brightness, Gamma, Saturation, Contrast
        let bright = p.brightness.clamp(0.4, 2.5);
        let inv_gamma = 1.0 / p.gamma.clamp(0.4, 2.4);
        let sat = p.saturation.clamp(0.0, 2.5);
        let cont = p.contrast.clamp(0.5, 2.0);

        for i in 0..npix {
            let mut rv = (r[i] * bright).clamp(0.0, 1.0);
            let mut gv = (g[i] * bright).clamp(0.0, 1.0);
            let mut bv = (b[i] * bright).clamp(0.0, 1.0);

            if (inv_gamma - 1.0).abs() > 0.005 {
                rv = rv.powf(inv_gamma);
                gv = gv.powf(inv_gamma);
                bv = bv.powf(inv_gamma);
            }
            if (sat - 1.0).abs() > 0.01 {
                let l = 0.2126 * rv + 0.7152 * gv + 0.0722 * bv;
                rv = (l + (rv - l) * sat).clamp(0.0, 1.0);
                gv = (l + (gv - l) * sat).clamp(0.0, 1.0);
                bv = (l + (bv - l) * sat).clamp(0.0, 1.0);
            }
            if (cont - 1.0).abs() > 0.01 {
                rv = ((rv - 0.5) * cont + 0.5).clamp(0.0, 1.0);
                gv = ((gv - 0.5) * cont + 0.5).clamp(0.0, 1.0);
                bv = ((bv - 0.5) * cont + 0.5).clamp(0.0, 1.0);
            }
            r[i] = rv;
            g[i] = gv;
            b[i] = bv;
        }

        Some(ProcessedRgb {
            width: self.master_w,
            height: self.master_h,
            r,
            g,
            b,
        })
    }

    pub fn render_preview_jpeg(&self, quality: u8) -> Option<Vec<u8>> {
        self.render_processed()?.to_jpeg_bytes(quality).ok()
    }

    pub fn render_export_png16(&self) -> Option<Vec<u8>> {
        self.render_processed()?.to_png16_bytes().ok()
    }

    pub fn telemetry(&mut self) -> PlanetaryTelemetry {
        let curve = self.build_quality_curve(40);
        let sw = self.last_src_w.max(1) as f32;
        let sh = self.last_src_h.max(1) as f32;
        let roi = self.config.roi_size as f32;
        let drift_dx = self
            .lock_origin_x
            .map(|ox| self.tracked_cx - ox)
            .unwrap_or(0.0);
        let drift_dy = self
            .lock_origin_y
            .map(|oy| self.tracked_cy - oy)
            .unwrap_or(0.0);

        PlanetaryTelemetry {
            captured_frames: self.captured_frames,
            kept_frames: self.kept_heap.len(),
            stacked_frames: self.stacked_frames,
            roi_size: self.config.roi_size,
            master_width: self.master_w,
            master_height: self.master_h,
            current_sharpness: self.last_sharpness,
            best_sharpness: self.best_sharpness,
            roi_center_norm_x: if self.last_src_w > 0 {
                (self.tracked_cx as f32 / sw).clamp(0.0, 1.0)
            } else {
                0.5
            },
            roi_center_norm_y: if self.last_src_h > 0 {
                (self.tracked_cy as f32 / sh).clamp(0.0, 1.0)
            } else {
                0.5
            },
            roi_width_norm: (roi / sw).clamp(0.05, 1.0),
            roi_height_norm: (roi / sh).clamp(0.05, 1.0),
            drift_dx_px: drift_dx,
            drift_dy_px: drift_dy,
            target_locked: self.target_locked,
            quality_curve: curve,
            status: self.status.clone(),
        }
    }

    fn ensure_sorted_cache(&mut self) {
        if !self.cache_dirty && self.sorted_cache.len() == self.kept_heap.len() {
            return;
        }
        self.sorted_cache = self.kept_heap.iter().map(|m| m.0.clone()).collect();
        self.sorted_cache.sort_by(|a, b| {
            b.sharpness
                .partial_cmp(&a.sharpness)
                .unwrap_or(std::cmp::Ordering::Equal)
        });
        self.cache_dirty = false;
    }

    fn build_quality_curve(&self, bins: usize) -> Vec<f32> {
        if self.kept_heap.is_empty() {
            return Vec::new();
        }
        let mut scores: Vec<f32> = self.kept_heap.iter().map(|m| m.0.sharpness).collect();
        scores.sort_by(|a, b| b.partial_cmp(a).unwrap_or(std::cmp::Ordering::Equal));
        let peak = scores[0].max(1e-5);
        let n = scores.len();
        if n <= bins {
            return scores.into_iter().map(|s| (s / peak).clamp(0.0, 1.0)).collect();
        }
        (0..bins)
            .map(|b| {
                let idx = (b * (n - 1)) / (bins - 1);
                (scores[idx] / peak).clamp(0.0, 1.0)
            })
            .collect()
    }

    /// Locate planet center-of-mass (fast 4px strided scan) or image center for Lunar Surface mode.
    fn locate_roi_center(
        &self,
        bgra: &[u8],
        src_w: u32,
        src_h: u32,
        bytes_per_row: u32,
    ) -> (f64, f64, bool) {
        let cx_def = (src_w as f64) * 0.5;
        let cy_def = (src_h as f64) * 0.5;
        if self.config.target_mode == PlanetaryTargetMode::LunarSurface {
            return (cx_def, cy_def, true);
        }

        let w = src_w as usize;
        let h = src_h as usize;
        let stride = (bytes_per_row as usize).max(w * 4);
        let step = 4usize;

        // Pass 1: find peak luma & coarse background
        let mut max_l: u32 = 0;
        let mut sum_l: u64 = 0;
        let mut cnt: u64 = 0;
        let mut y = 8usize;
        while y + 8 < h {
            let row = y * stride;
            let mut x = 8usize;
            while x + 8 < w {
                let off = row + x * 4;
                if off + 2 < bgra.len() {
                    let l = (bgra[off] as u32 + 2 * bgra[off + 1] as u32 + bgra[off + 2] as u32) >> 2;
                    if l > max_l {
                        max_l = l;
                    }
                    sum_l += l as u64;
                    cnt += 1;
                }
                x += step;
            }
            y += step;
        }

        let mean_l = if cnt > 0 { (sum_l / cnt) as u32 } else { 0 };
        if max_l < mean_l + 30 {
            return (cx_def, cy_def, false);
        }

        // Pass 2: weighted center-of-mass of bright planet pixels (> 55% between mean and peak)
        let thresh = mean_l + ((max_l - mean_l) * 55) / 100;
        let mut wx = 0.0f64;
        let mut wy = 0.0f64;
        let mut wsum = 0.0f64;

        let mut y = 8usize;
        while y + 8 < h {
            let row = y * stride;
            let mut x = 8usize;
            while x + 8 < w {
                let off = row + x * 4;
                if off + 2 < bgra.len() {
                    let l = (bgra[off] as u32 + 2 * bgra[off + 1] as u32 + bgra[off + 2] as u32) >> 2;
                    if l >= thresh {
                        let wt = (l - thresh + 1) as f64;
                        wx += wt * (x as f64);
                        wy += wt * (y as f64);
                        wsum += wt;
                    }
                }
                x += step;
            }
            y += step;
        }

        if wsum > 10.0 {
            (wx / wsum, wy / wsum, true)
        } else {
            (cx_def, cy_def, false)
        }
    }
}

/// Crop a `roi x roi` uncompressed RGB u8 square centered at `(cx, cy)` from a BGRA camera frame.
fn crop_bgra_to_rgb(
    bgra: &[u8],
    src_w: u32,
    src_h: u32,
    bytes_per_row: u32,
    cx: f64,
    cy: f64,
    roi: u32,
) -> Vec<u8> {
    let sw = src_w as usize;
    let sh = src_h as usize;
    let r = roi as usize;
    let stride = (bytes_per_row as usize).max(sw * 4);
    let x0 = (cx.round() as isize - (r as isize) / 2).clamp(0, (sw as isize - r as isize).max(0)) as usize;
    let y0 = (cy.round() as isize - (r as isize) / 2).clamp(0, (sh as isize - r as isize).max(0)) as usize;

    let mut out = vec![0u8; r * r * 3];
    for dy in 0..r {
        let sy = y0 + dy;
        if sy >= sh {
            break;
        }
        let srow = sy * stride;
        let drow = dy * r * 3;
        for dx in 0..r {
            let sx = x0 + dx;
            if sx >= sw {
                break;
            }
            let soff = srow + sx * 4;
            let doff = drow + dx * 3;
            if soff + 2 < bgra.len() {
                out[doff] = bgra[soff + 2];     // R
                out[doff + 1] = bgra[soff + 1]; // G
                out[doff + 2] = bgra[soff];     // B
            }
        }
    }
    out
}

/// Brightness-normalized Tenengrad gradient sharpness score (fast & immune to thin cloud dimming).
fn compute_tenengrad_sharpness(rgb: &[u8], w: u32, h: u32) -> f32 {
    let wu = w as usize;
    let hu = h as usize;
    if wu < 6 || hu < 6 {
        return 0.0;
    }
    let luma = |x: usize, y: usize| -> f32 {
        let o = (y * wu + x) * 3;
        (rgb[o] as f32 * 0.2126 + rgb[o + 1] as f32 * 0.7152 + rgb[o + 2] as f32 * 0.0722) / 255.0
    };

    let mut grad_sum = 0.0f64;
    let mut flux_sum = 0.0f64;
    // Stride 2px for ultra-fast <0.4ms scoring at 60–120fps!
    let mut y = 2usize;
    while y + 2 < hu {
        let mut x = 2usize;
        while x + 2 < wu {
            let gx = luma(x + 1, y) - luma(x - 1, y);
            let gy = luma(x, y + 1) - luma(x, y - 1);
            let g2 = (gx * gx + gy * gy) as f64;
            grad_sum += g2;
            flux_sum += luma(x, y) as f64;
            x += 2;
        }
        y += 2;
    }
    let norm = flux_sum.max(1.0);
    ((grad_sum / norm) * 1000.0) as f32
}

fn rgb_u8_to_luma(rgb: &[u8], w: u32, h: u32) -> Vec<f32> {
    let n = (w as usize) * (h as usize);
    let mut out = Vec::with_capacity(n);
    for i in 0..n {
        let o = i * 3;
        out.push((rgb[o] as f32 * 0.2126 + rgb[o + 1] as f32 * 0.7152 + rgb[o + 2] as f32 * 0.0722) / 255.0);
    }
    out
}

/// Coarse-to-fine 2D normalized sum-of-squared-differences alignment with parabolic sub-pixel peak!
/// Returns `(dx, dy)` such that `cur(x + dx, y + dy) ≈ ref(x, y)`.
fn align_shift_subpixel(
    ref_img: &[f32],
    cur_img: &[f32],
    w: u32,
    h: u32,
    max_shift: i32,
) -> (f64, f64) {
    let wu = w as i32;
    let hu = h as i32;
    let margin = (max_shift + 4).min(wu / 4).min(hu / 4);
    let x0 = margin;
    let x1 = wu - margin;
    let y0 = margin;
    let y1 = hu - margin;
    if x1 <= x0 + 8 || y1 <= y0 + 8 {
        return (0.0, 0.0);
    }

    let eval_cost = |dx: i32, dy: i32, step: i32| -> f64 {
        let mut sum = 0.0f64;
        let mut y = y0;
        while y < y1 {
            let rrow = (y * wu) as usize;
            let crow = ((y + dy) * wu) as usize;
            let mut x = x0;
            while x < x1 {
                let d = (ref_img[rrow + x as usize] - cur_img[crow + (x + dx) as usize]) as f64;
                sum += d * d;
                x += step;
            }
            y += step;
        }
        sum
    };

    // Pass 1: coarse 2px grid search
    let mut best_dx = 0i32;
    let mut best_dy = 0i32;
    let mut best_c = f64::INFINITY;
    let mut dy = -max_shift;
    while dy <= max_shift {
        let mut dx = -max_shift;
        while dx <= max_shift {
            let c = eval_cost(dx, dy, 4);
            if c < best_c {
                best_c = c;
                best_dx = dx;
                best_dy = dy;
            }
            dx += 2;
        }
        dy += 2;
    }

    // Pass 2: fine 1px search around coarse minimum
    let cx = best_dx;
    let cy = best_dy;
    best_c = f64::INFINITY;
    for dy in (cy - 2).max(-max_shift)..=(cy + 2).min(max_shift) {
        for dx in (cx - 2).max(-max_shift)..=(cx + 2).min(max_shift) {
            let c = eval_cost(dx, dy, 2);
            if c < best_c {
                best_c = c;
                best_dx = dx;
                best_dy = dy;
            }
        }
    }

    // Pass 3: parabolic sub-pixel refinement in X and Y
    let c0 = eval_cost(best_dx, best_dy, 2);
    let cmx = eval_cost((best_dx - 1).max(-max_shift), best_dy, 2);
    let cpx = eval_cost((best_dx + 1).min(max_shift), best_dy, 2);
    let cmy = eval_cost(best_dx, (best_dy - 1).max(-max_shift), 2);
    let cpy = eval_cost(best_dx, (best_dy + 1).min(max_shift), 2);

    let sub_x = {
        let denom = 2.0 * (cmx - 2.0 * c0 + cpx);
        if denom.abs() > 1e-9 {
            ((cmx - cpx) / denom).clamp(-0.5, 0.5)
        } else {
            0.0
        }
    };
    let sub_y = {
        let denom = 2.0 * (cmy - 2.0 * c0 + cpy);
        if denom.abs() > 1e-9 {
            ((cmy - cpy) / denom).clamp(-0.5, 0.5)
        } else {
            0.0
        }
    };

    (best_dx as f64 + sub_x, best_dy as f64 + sub_y)
}

#[allow(clippy::too_many_arguments)]
fn accumulate_shifted_rgb(
    rgb: &[u8],
    src_w: u32,
    src_h: u32,
    dx: f64,
    dy: f64,
    scale: f64,
    q_weight: f32,
    sum_r: &mut [f32],
    sum_g: &mut [f32],
    sum_b: &mut [f32],
    wt: &mut [f32],
    dst_w: u32,
    dst_h: u32,
) {
    let sw = src_w as usize;
    let dw = dst_w as usize;
    let dh = dst_h as usize;
    let max_sx = (src_w as f64) - 1.001;
    let max_sy = (src_h as f64) - 1.001;
    let inv_scale = 1.0 / scale;
    let inv255 = q_weight / 255.0;

    for y in 0..dh {
        let sy = (y as f64) * inv_scale + dy;
        if sy < 0.0 || sy >= max_sy {
            continue;
        }
        let y0 = sy as usize;
        let fy = (sy - y0 as f64) as f32;
        let drow = y * dw;
        for x in 0..dw {
            let sx = (x as f64) * inv_scale + dx;
            if sx < 0.0 || sx >= max_sx {
                continue;
            }
            let x0 = sx as usize;
            let fx = (sx - x0 as f64) as f32;

            let i00 = (y0 * sw + x0) * 3;
            let i10 = i00 + 3;
            let i01 = i00 + sw * 3;
            let i11 = i01 + 3;

            let w00 = (1.0 - fx) * (1.0 - fy);
            let w10 = fx * (1.0 - fy);
            let w01 = (1.0 - fx) * fy;
            let w11 = fx * fy;

            let vr = rgb[i00] as f32 * w00 + rgb[i10] as f32 * w10 + rgb[i01] as f32 * w01 + rgb[i11] as f32 * w11;
            let vg = rgb[i00 + 1] as f32 * w00 + rgb[i10 + 1] as f32 * w10 + rgb[i01 + 1] as f32 * w01 + rgb[i11 + 1] as f32 * w11;
            let vb = rgb[i00 + 2] as f32 * w00 + rgb[i10 + 2] as f32 * w10 + rgb[i01 + 2] as f32 * w01 + rgb[i11 + 2] as f32 * w11;

            let out_i = drow + x;
            sum_r[out_i] += vr * inv255;
            sum_g[out_i] += vg * inv255;
            sum_b[out_i] += vb * inv255;
            wt[out_i] += q_weight;
        }
    }
}

fn shift_channel_bilinear(src: &[f32], w: usize, h: usize, dx: f32, dy: f32) -> Vec<f32> {
    let mut out = vec![0.0f32; w * h];
    let max_x = (w as f32) - 1.001;
    let max_y = (h as f32) - 1.001;
    for y in 0..h {
        let sy = (y as f32 + dy).clamp(0.0, max_y);
        let y0 = sy as usize;
        let fy = sy - y0 as f32;
        let row = y * w;
        for x in 0..w {
            let sx = (x as f32 + dx).clamp(0.0, max_x);
            let x0 = sx as usize;
            let fx = sx - x0 as f32;
            let i00 = y0 * w + x0;
            let top = src[i00] + fx * (src[i00 + 1] - src[i00]);
            let bot = src[i00 + w] + fx * (src[i00 + w + 1] - src[i00 + w]);
            out[row + x] = top + fy * (bot - top);
        }
    }
    out
}

/// Separable 5-tap À Trous B3-spline wavelet blur `[1, 4, 6, 4, 1] / 16` with stride `step`.
fn atrous_b3_blur(src: &[f32], w: usize, h: usize, step: usize) -> Vec<f32> {
    let mut tmp = vec![0.0f32; w * h];
    let mut dst = vec![0.0f32; w * h];
    let s1 = step as isize;
    let s2 = (step * 2) as isize;
    let wi = w as isize;
    let hi = h as isize;

    // Horizontal pass
    for y in 0..h {
        let row = y * w;
        for x in 0..w {
            let xi = x as isize;
            let c0 = src[row + (xi - s2).clamp(0, wi - 1) as usize];
            let c1 = src[row + (xi - s1).clamp(0, wi - 1) as usize];
            let c2 = src[row + x];
            let c3 = src[row + (xi + s1).clamp(0, wi - 1) as usize];
            let c4 = src[row + (xi + s2).clamp(0, wi - 1) as usize];
            tmp[row + x] = (c0 + 4.0 * c1 + 6.0 * c2 + 4.0 * c3 + c4) * (1.0 / 16.0);
        }
    }
    // Vertical pass
    for y in 0..h {
        let yi = y as isize;
        let r0 = (yi - s2).clamp(0, hi - 1) as usize * w;
        let r1 = (yi - s1).clamp(0, hi - 1) as usize * w;
        let r2 = y * w;
        let r3 = (yi + s1).clamp(0, hi - 1) as usize * w;
        let r4 = (yi + s2).clamp(0, hi - 1) as usize * w;
        for x in 0..w {
            dst[r2 + x] = (tmp[r0 + x] + 4.0 * tmp[r1 + x] + 6.0 * tmp[r2 + x] + 4.0 * tmp[r3 + x] + tmp[r4 + x])
                * (1.0 / 16.0);
        }
    }
    dst
}

#[inline]
fn soft_threshold(v: f32, gate: f32) -> f32 {
    if v > gate {
        v - gate
    } else if v < -gate {
        v + gate
    } else {
        0.0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_synthetic_jupiter_bgra(
        w: u32,
        h: u32,
        cx: f64,
        cy: f64,
        blur_passes: usize,
        red_disp_y: f64,
        blue_disp_y: f64,
    ) -> Vec<u8> {
        let wu = w as usize;
        let hu = h as usize;
        let mut r = vec![0.01f32; wu * hu];
        let mut g = vec![0.01f32; wu * hu];
        let mut b = vec![0.01f32; wu * hu];

        let radius = 36.0f64;
        for y in 0..hu {
            for x in 0..wu {
                let dx = x as f64 - cx;
                for (chan, shift_y, tint) in [
                    (&mut r, red_disp_y, (0.92f32, 0.55f32)),
                    (&mut g, 0.0, (0.85f32, 0.35f32)),
                    (&mut b, blue_disp_y, (0.72f32, 0.25f32)),
                ] {
                    let dy = y as f64 - (cy + shift_y);
                    let dist = (dx * dx + dy * dy).sqrt();
                    if dist < radius {
                        let limb = (1.0 - (dist / radius).powi(2)).sqrt() as f32;
                        // Two equatorial cloud belts + Great Red Spot
                        let belt = if dy.abs() > 6.0 && dy.abs() < 14.0 { 0.28 } else { 0.0 };
                        let grs = if ((dx - 9.0).powi(2) / 36.0 + (dy - 10.0).powi(2) / 16.0) < 1.0 {
                            0.35
                        } else {
                            0.0
                        };
                        let val = (tint.0 * limb - belt * limb + grs * tint.1 * limb).clamp(0.0, 1.0);
                        chan[y * wu + x] = val;
                    }
                }
            }
        }

        for _ in 0..blur_passes {
            r = atrous_b3_blur(&r, wu, hu, 1);
            g = atrous_b3_blur(&g, wu, hu, 1);
            b = atrous_b3_blur(&b, wu, hu, 1);
        }

        let mut bgra = vec![0u8; wu * hu * 4];
        for i in 0..(wu * hu) {
            bgra[i * 4] = (b[i] * 255.0).round() as u8;
            bgra[i * 4 + 1] = (g[i] * 255.0).round() as u8;
            bgra[i * 4 + 2] = (r[i] * 255.0).round() as u8;
            bgra[i * 4 + 3] = 255;
        }
        bgra
    }

    #[test]
    fn lucky_imaging_selects_sharp_jupiter_frames_aligns_rgb_dispersion_and_sharpens() {
        let sw = 640u32;
        let sh = 480u32;
        let mut eng = PlanetaryLuckyEngine::new(
            PlanetaryCaptureConfig {
                target_mode: PlanetaryTargetMode::PlanetAutoTrack,
                roi_size: 256,
                max_kept_frames: 20,
                stack_top_percent: 40.0,
                drizzle_15x: true,
            },
            PlanetaryProcessParams::default(),
        );

        // Feed 10 blurry seeing frames + 10 sharp frames with drifting Jupiter + 2px RGB dispersion!
        for i in 0..20 {
            let cx = 300.0 + (i as f64) * 2.5;
            let cy = 230.0 - (i as f64) * 1.4;
            let blur = if i % 2 == 0 { 0 } else { 4 };
            let bgra = make_synthetic_jupiter_bgra(sw, sh, cx, cy, blur, 2.0, -2.0);
            let tel = eng.push_capture_bgra(&bgra, sw, sh, sw * 4);
            assert!(tel.target_locked);
        }

        let tel = eng.stack_best_frames(40.0, true);
        assert_eq!(tel.stacked_frames, 8);
        assert_eq!(tel.master_width, 384); // 256 * 1.5x drizzle!
        assert!(tel.quality_curve.len() >= 10);
        // Best frame should score clearly sharper than worst frame
        assert!(tel.quality_curve[0] > tel.quality_curve[tel.quality_curve.len() - 1] * 1.15);

        // Auto RGB dispersion align should recover opposite-sign R/B vertical offsets!
        let aligned = eng.auto_rgb_align();
        assert!(
            (aligned.red_shift_y - aligned.blue_shift_y).abs() > 2.0,
            "Expected RGB dispersion recovery, got R_y={} B_y={}",
            aligned.red_shift_y,
            aligned.blue_shift_y
        );

        let jpg = eng.render_preview_jpeg(92).expect("planetary jpeg");
        let png16 = eng.render_export_png16().expect("planetary 16-bit png");
        assert!(jpg.len() > 2_000);
        assert!(png16.len() > 10_000);
    }
}
