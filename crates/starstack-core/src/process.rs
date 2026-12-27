//! Real-time 32-bit float RGB astrophotography processing pipeline:
//! 1. Smooth bilinear per-channel background extraction & light-pollution neutralization
//! 2. Color-preserving `asinh` stretch (PixInsight / Siril style — preserves star & nebula color!)
//! 3. Midtone Transfer Function (MTF) & black-point clipping
//! 4. Luminance-preserving saturation, RGB color balance, and S-curve contrast
//! 5. Sky-aware edge-preserving denoise & unsharp-mask detail sharpening
//! 6. Instant 8-bit PNG/JPEG preview rendering + 16-bit per-channel PNG master export

use image::{ImageBuffer, Rgb};
use serde::{Deserialize, Serialize};
use std::io::Cursor;

/// Interactive real-time astrophotography stretch & image-processing parameters.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct ProcessParams {
    /// Background sky-gradient removal strength (`0.0` off .. `1.0` full bilinear background subtraction).
    pub gradient_removal: f32,
    /// Automatically neutralize R/G/B sky background color casts (light pollution / green tint).
    pub auto_color_balance: bool,
    /// Black point offset relative to background floor (`-0.05 .. +0.35`).
    pub black_point: f32,
    /// Color-preserving `asinh` stretch intensity (`0.0` linear .. `1.0` deep nebula stretch).
    pub asinh_stretch: f32,
    /// Midtone Transfer Function lift (`0.05` bright midtones .. `0.95` dark; `0.50` neutral).
    pub midtones: f32,
    /// Color saturation (`0.0` monochrome, `1.0` natural, `2.2` vivid nebula color).
    pub saturation: f32,
    /// Contrast S-curve (`0.5` flat .. `1.0` neutral .. `1.8` punchy).
    pub contrast: f32,
    /// Sky-preserving edge-aware denoise (`0.0` off .. `1.0` smooth background grain).
    pub denoise: f32,
    /// Unsharp-mask detail sharpening (`0.0` off .. `1.0` crisp nebula/planetary detail).
    pub sharpen: f32,
    /// Fine RGB color balance gains (`0.6 .. 1.6`, default `1.0`).
    pub red_gain: f32,
    pub green_gain: f32,
    pub blue_gain: f32,
    /// Circular eyepiece vignette crop radius as fraction of half-min-dimension (`0.35..1.0`; `1.0` = full frame).
    pub vignette_radius: f32,
}

impl Default for ProcessParams {
    fn default() -> Self {
        Self {
            gradient_removal: 0.85,
            auto_color_balance: true,
            black_point: 0.015,
            asinh_stretch: 0.55,
            midtones: 0.38,
            saturation: 1.25,
            contrast: 1.08,
            denoise: 0.25,
            sharpen: 0.20,
            red_gain: 1.0,
            green_gain: 1.0,
            blue_gain: 1.0,
            vignette_radius: 1.0,
        }
    }
}

/// Processed 32-bit float RGB image (`0.0..=1.0` per channel).
pub struct ProcessedRgb {
    pub width: u32,
    pub height: u32,
    pub r: Vec<f32>,
    pub g: Vec<f32>,
    pub b: Vec<f32>,
}

/// Automatically compute well-balanced `black_point`, `asinh_stretch`, and `midtones`
/// from the current 32-bit float master stack!
pub fn suggest_auto_stretch(
    r: &[f32],
    g: &[f32],
    b: &[f32],
    weight: &[f32],
    width: u32,
    height: u32,
    base: ProcessParams,
) -> ProcessParams {
    let w = width as usize;
    let h = height as usize;
    let cx = (w as f32 - 1.0) * 0.5;
    let cy = (h as f32 - 1.0) * 0.5;
    let min_half = (w.min(h) as f32) * 0.5;
    let r2_lim = if base.vignette_radius < 0.99 {
        (min_half * base.vignette_radius * 0.94).powi(2)
    } else {
        f32::INFINITY
    };

    let step = ((w * h) / 4096).max(1);
    let mut lumas = Vec::with_capacity(4096);
    for i in (0..r.len()).step_by(step) {
        if weight[i] <= 0.0 {
            continue;
        }
        let y = (i / w) as f32 - cy;
        let x = (i % w) as f32 - cx;
        if x * x + y * y > r2_lim {
            continue;
        }
        let inv = 1.0 / weight[i];
        let l = 0.2126 * r[i] * inv + 0.7152 * g[i] * inv + 0.0722 * b[i] * inv;
        lumas.push(l);
    }

    if lumas.len() < 32 {
        return base;
    }
    lumas.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let med = lumas[lumas.len() / 2];
    let p99 = lumas[(lumas.len() * 99) / 100];
    let mut devs: Vec<f32> = lumas.iter().map(|&v| (v - med).abs()).collect();
    devs.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let sigma = (devs[devs.len() / 2] * 1.4826).max(0.0015);

    // Dynamic range above background guides how hard to stretch
    let dynamic_span = (p99 - med).max(sigma * 3.0);
    let stretch = if dynamic_span < 0.04 {
        0.78
    } else if dynamic_span < 0.12 {
        0.62
    } else if dynamic_span < 0.30 {
        0.48
    } else {
        0.32
    };
    let midtones = if dynamic_span < 0.06 { 0.30 } else { 0.38 };

    ProcessParams {
        gradient_removal: 0.85,
        auto_color_balance: true,
        black_point: (sigma * 1.6).clamp(0.004, 0.06),
        asinh_stretch: stretch,
        midtones,
        ..base
    }
}

/// Process a 32-bit float accumulated RGB master stack `(sum_r, sum_g, sum_b, weight)`
/// into display-ready float RGB (`0..1`).
pub fn process_master_stack(
    sum_r: &[f32],
    sum_g: &[f32],
    sum_b: &[f32],
    weight: &[f32],
    width: u32,
    height: u32,
    params: &ProcessParams,
) -> ProcessedRgb {
    let w = width as usize;
    let h = height as usize;
    let npix = w * h;

    // 1. Normalize accumulated RGB sums by per-pixel coverage weight
    let mut r = vec![0.0f32; npix];
    let mut g = vec![0.0f32; npix];
    let mut b = vec![0.0f32; npix];
    let mut max_w = 1.0f32;
    for &wt in weight {
        if wt > max_w {
            max_w = wt;
        }
    }

    let cx = (w as f32 - 1.0) * 0.5;
    let cy = (h as f32 - 1.0) * 0.5;
    let min_half = (w.min(h) as f32) * 0.5;
    let vig_r = min_half * params.vignette_radius.clamp(0.35, 1.0);
    let apply_vig = params.vignette_radius < 0.99;

    for i in 0..npix {
        let wt = weight[i];
        if wt > 1e-4 {
            let inv = 1.0 / wt;
            r[i] = (sum_r[i] * inv).clamp(0.0, 2.0);
            g[i] = (sum_g[i] * inv).clamp(0.0, 2.0);
            b[i] = (sum_b[i] * inv).clamp(0.0, 2.0);
        }
    }

    // 2. Smooth bilinear sky-background gradient subtraction & per-channel color neutralization
    let grad = params.gradient_removal.clamp(0.0, 1.0);
    if grad > 0.01 || params.auto_color_balance {
        let bg_r = build_bilinear_background(&r, weight, w, h, cx, cy, vig_r, apply_vig);
        let bg_g = build_bilinear_background(&g, weight, w, h, cx, cy, vig_r, apply_vig);
        let bg_b = build_bilinear_background(&b, weight, w, h, cx, cy, vig_r, apply_vig);

        // Compute global medians of each background map so auto-balance neutralizes color cast
        let med_r = median_slice(&bg_r);
        let med_g = median_slice(&bg_g);
        let med_b = median_slice(&bg_b);
        let target_pedestal = 0.012f32;

        for i in 0..npix {
            if weight[i] <= 1e-4 {
                continue;
            }
            if grad > 0.01 {
                let sub_r = bg_r[i] * grad + if params.auto_color_balance { med_r * (1.0 - grad) } else { 0.0 };
                let sub_g = bg_g[i] * grad + if params.auto_color_balance { med_g * (1.0 - grad) } else { 0.0 };
                let sub_b = bg_b[i] * grad + if params.auto_color_balance { med_b * (1.0 - grad) } else { 0.0 };
                r[i] = (r[i] - sub_r + target_pedestal).max(0.0);
                g[i] = (g[i] - sub_g + target_pedestal).max(0.0);
                b[i] = (b[i] - sub_b + target_pedestal).max(0.0);
            } else if params.auto_color_balance {
                let ref_med = (med_r + med_g + med_b) / 3.0;
                r[i] = (r[i] - (med_r - ref_med)).max(0.0);
                g[i] = (g[i] - (med_g - ref_med)).max(0.0);
                b[i] = (b[i] - (med_b - ref_med)).max(0.0);
            }
        }
    }

    // 3. Apply fine RGB gains, black point, color-preserving `asinh` stretch, MTF, saturation & contrast
    let bp = params.black_point.clamp(-0.05, 0.45);
    let bp_inv = 1.0 / (1.0 - bp).max(0.15);
    let stretch_s = params.asinh_stretch.clamp(0.0, 1.0);
    // Exponential beta from 0 (linear) up to 90 (deep astrophotography stretch)
    let beta = if stretch_s > 0.01 {
        (stretch_s * 4.5).exp() - 1.0
    } else {
        0.0
    };
    let inv_asinh_beta = if beta > 1e-3 { 1.0 / beta.asinh() } else { 1.0 };
    let mtf_m = params.midtones.clamp(0.05, 0.95);
    let sat = params.saturation.clamp(0.0, 2.5);
    let cont = params.contrast.clamp(0.5, 2.0);
    let rg = params.red_gain.clamp(0.5, 1.8);
    let gg = params.green_gain.clamp(0.5, 1.8);
    let bg_gain = params.blue_gain.clamp(0.5, 1.8);

    for i in 0..npix {
        if weight[i] <= 1e-4 {
            r[i] = 0.0;
            g[i] = 0.0;
            b[i] = 0.0;
            continue;
        }

        // Apply manual RGB balance & black point
        let mut rv = ((r[i] * rg - bp) * bp_inv).max(0.0);
        let mut gv = ((g[i] * gg - bp) * bp_inv).max(0.0);
        let mut bv = ((b[i] * bg_gain - bp) * bp_inv).max(0.0);

        // Color-preserving `asinh` stretch (stretches luminance and preserves exact R:G:B hue ratios!)
        if beta > 1e-3 {
            let lum = (0.2126 * rv + 0.7152 * gv + 0.0722 * bv).max(1e-6);
            let lum_stretched = (beta * lum).asinh() * inv_asinh_beta;
            let ratio = lum_stretched / lum;
            rv = (rv * ratio).clamp(0.0, 1.0);
            gv = (gv * ratio).clamp(0.0, 1.0);
            bv = (bv * ratio).clamp(0.0, 1.0);
        } else {
            rv = rv.clamp(0.0, 1.0);
            gv = gv.clamp(0.0, 1.0);
            bv = bv.clamp(0.0, 1.0);
        }

        // Midtone Transfer Function (PixInsight MTF)
        if (mtf_m - 0.5).abs() > 0.005 {
            rv = mtf(rv, mtf_m);
            gv = mtf(gv, mtf_m);
            bv = mtf(bv, mtf_m);
        }

        // Luminance-preserving saturation boost
        if (sat - 1.0).abs() > 0.01 {
            let lum = 0.2126 * rv + 0.7152 * gv + 0.0722 * bv;
            rv = (lum + (rv - lum) * sat).clamp(0.0, 1.0);
            gv = (lum + (gv - lum) * sat).clamp(0.0, 1.0);
            bv = (lum + (bv - lum) * sat).clamp(0.0, 1.0);
        }

        // Smooth S-curve contrast centered at 0.5
        if (cont - 1.0).abs() > 0.01 {
            rv = apply_contrast(rv, cont);
            gv = apply_contrast(gv, cont);
            bv = apply_contrast(bv, cont);
        }

        // Soft circular eyepiece vignette mask
        if apply_vig {
            let y = (i / w) as f32 - cy;
            let x = (i % w) as f32 - cx;
            let dist = (x * x + y * y).sqrt();
            if dist >= vig_r {
                rv = 0.0;
                gv = 0.0;
                bv = 0.0;
            } else if dist > vig_r * 0.94 {
                let fade = ((vig_r - dist) / (vig_r * 0.06)).clamp(0.0, 1.0);
                let smooth = fade * fade * (3.0 - 2.0 * fade);
                rv *= smooth;
                gv *= smooth;
                bv *= smooth;
            }
        }

        // Gently feather partial-overlap rotated borders when stack has >= 3 frames
        if max_w >= 3.0 && weight[i] < max_w * 0.35 {
            let edge_fade = (weight[i] / (max_w * 0.35)).clamp(0.0, 1.0);
            rv *= edge_fade;
            gv *= edge_fade;
            bv *= edge_fade;
        }

        r[i] = rv;
        g[i] = gv;
        b[i] = bv;
    }

    // 4. Optional sky-preserving edge-aware denoise (silences dark sky grain while keeping pinpoint stars!)
    let denoise = params.denoise.clamp(0.0, 1.0);
    if denoise > 0.02 && w >= 4 && h >= 4 {
        apply_star_preserving_denoise(&mut r, &mut g, &mut b, w, h, denoise);
    }

    // 5. Optional crisp unsharp-mask sharpening (nebula filaments & planetary detail)
    let sharpen = params.sharpen.clamp(0.0, 1.0);
    if sharpen > 0.02 && w >= 4 && h >= 4 {
        apply_unsharp_mask(&mut r, &mut g, &mut b, w, h, sharpen);
    }

    ProcessedRgb {
        width,
        height,
        r,
        g,
        b,
    }
}

impl ProcessedRgb {
    /// Encode as 8-bit RGB JPEG (super fast for live UI updates & Photos saving).
    pub fn to_jpeg_bytes(&self, quality: u8) -> Result<Vec<u8>, String> {
        let mut img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::new(self.width, self.height);
        for (i, px) in img.pixels_mut().enumerate() {
            px[0] = (self.r[i].clamp(0.0, 1.0) * 255.0).round() as u8;
            px[1] = (self.g[i].clamp(0.0, 1.0) * 255.0).round() as u8;
            px[2] = (self.b[i].clamp(0.0, 1.0) * 255.0).round() as u8;
        }
        let mut out = Cursor::new(Vec::new());
        let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, quality);
        enc.encode_image(&img).map_err(|e| e.to_string())?;
        Ok(out.into_inner())
    }

    /// Encode as lossless **16-bit per channel RGB PNG** (48-bit color for PixInsight / Siril / Lightroom!).
    pub fn to_png16_bytes(&self) -> Result<Vec<u8>, String> {
        let mut img: ImageBuffer<Rgb<u16>, Vec<u16>> = ImageBuffer::new(self.width, self.height);
        for (i, px) in img.pixels_mut().enumerate() {
            px[0] = (self.r[i].clamp(0.0, 1.0) * 65535.0).round() as u16;
            px[1] = (self.g[i].clamp(0.0, 1.0) * 65535.0).round() as u16;
            px[2] = (self.b[i].clamp(0.0, 1.0) * 65535.0).round() as u16;
        }
        let mut out = Cursor::new(Vec::new());
        img.write_to(&mut out, image::ImageFormat::Png)
            .map_err(|e| e.to_string())?;
        Ok(out.into_inner())
    }
}

#[inline]
fn mtf(x: f32, m: f32) -> f32 {
    if x <= 0.0 {
        return 0.0;
    }
    if x >= 1.0 {
        return 1.0;
    }
    let num = (m - 1.0) * x;
    let den = (2.0 * m - 1.0) * x - m;
    if den.abs() < 1e-6 {
        x
    } else {
        (num / den).clamp(0.0, 1.0)
    }
}

#[inline]
fn apply_contrast(x: f32, c: f32) -> f32 {
    let centered = (x - 0.5) * c + 0.5;
    centered.clamp(0.0, 1.0)
}

fn median_slice(v: &[f32]) -> f32 {
    if v.is_empty() {
        return 0.0;
    }
    let step = (v.len() / 1024).max(1);
    let mut s: Vec<f32> = v.iter().step_by(step).copied().collect();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    s[s.len() / 2]
}

/// Build a smooth bilinear-interpolated 8x8 coarse sky-background model from 25th-percentile tile
/// values inside the valid eyepiece vignette circle (never subtracts extended nebulae!).
fn build_bilinear_background(
    chan: &[f32],
    weight: &[f32],
    w: usize,
    h: usize,
    cx: f32,
    cy: f32,
    vig_r: f32,
    apply_vig: bool,
) -> Vec<f32> {
    let gx = 8usize;
    let gy = 8usize;
    let tile_w = (w as f32) / (gx as f32);
    let tile_h = (h as f32) / (gy as f32);
    let vig_r2 = (vig_r * 0.94).powi(2);

    let mut grid = vec![f32::NAN; gx * gy];
    let mut buf = Vec::with_capacity(256);
    let mut valid_vals = Vec::with_capacity(gx * gy);

    for ty in 0..gy {
        let y0 = ((ty as f32) * tile_h) as usize;
        let y1 = ((((ty + 1) as f32) * tile_h) as usize).min(h);
        for tx in 0..gx {
            let x0 = ((tx as f32) * tile_w) as usize;
            let x1 = ((((tx + 1) as f32) * tile_w) as usize).min(w);
            buf.clear();
            let mut y = y0;
            while y < y1 {
                let dy = y as f32 - cy;
                let mut x = x0;
                while x < x1 {
                    let idx = y * w + x;
                    if weight[idx] > 1e-4 {
                        let dx = x as f32 - cx;
                        if !apply_vig || dx * dx + dy * dy <= vig_r2 {
                            buf.push(chan[idx]);
                        }
                    }
                    x += 4;
                }
                y += 4;
            }
            if buf.len() >= 12 {
                buf.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
                // 30th percentile avoids stars AND bright nebula cores!
                let v = buf[(buf.len() * 30) / 100];
                grid[ty * gx + tx] = v;
                valid_vals.push(v);
            }
        }
    }

    let fallback = if !valid_vals.is_empty() {
        valid_vals.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        valid_vals[valid_vals.len() / 2]
    } else {
        0.0
    };
    for v in &mut grid {
        if !v.is_finite() {
            *v = fallback;
        }
    }

    let mut out = vec![0.0f32; w * h];
    for y in 0..h {
        let fy = ((y as f32 + 0.5) / tile_h - 0.5).clamp(0.0, (gy - 1) as f32);
        let y0 = fy.floor() as usize;
        let y1 = (y0 + 1).min(gy - 1);
        let wy = fy - y0 as f32;
        let row = y * w;
        for x in 0..w {
            let fx = ((x as f32 + 0.5) / tile_w - 0.5).clamp(0.0, (gx - 1) as f32);
            let x0 = fx.floor() as usize;
            let x1 = (x0 + 1).min(gx - 1);
            let wx = fx - x0 as f32;
            let v00 = grid[y0 * gx + x0];
            let v10 = grid[y0 * gx + x1];
            let v01 = grid[y1 * gx + x0];
            let v11 = grid[y1 * gx + x1];
            let top = v00 + wx * (v10 - v00);
            let bot = v01 + wx * (v11 - v01);
            out[row + x] = top + wy * (bot - top);
        }
    }
    out
}

/// Fast 3x3 edge-preserving bilateral filter focused on dark/midtone sky background
/// so bright pinpoint stars stay crisp while noisy dark sky turns silky smooth!
fn apply_star_preserving_denoise(
    r: &mut [f32],
    g: &mut [f32],
    b: &mut [f32],
    w: usize,
    h: usize,
    amount: f32,
) {
    let r0 = r.to_vec();
    let g0 = g.to_vec();
    let b0 = b.to_vec();
    let range_sigma = 0.04 + 0.08 * amount;
    let inv_2sig2 = 0.5 / (range_sigma * range_sigma);

    for y in 1..(h - 1) {
        let row = y * w;
        for x in 1..(w - 1) {
            let idx = row + x;
            let cr = r0[idx];
            let cg = g0[idx];
            let cb = b0[idx];
            let cl = 0.2126 * cr + 0.7152 * cg + 0.0722 * cb;
            // Skip bright star cores (> 0.65) so stars never blur
            if cl > 0.65 {
                continue;
            }
            let mut sr = 0.0f32;
            let mut sg = 0.0f32;
            let mut sb = 0.0f32;
            let mut sw = 0.0f32;
            for oy in -1isize..=1 {
                let nrow = ((y as isize + oy) as usize) * w;
                for ox in -1isize..=1 {
                    let ni = nrow + (x as isize + ox) as usize;
                    let nr = r0[ni];
                    let ng = g0[ni];
                    let nb = b0[ni];
                    let d2 = (nr - cr).powi(2) + (ng - cg).powi(2) + (nb - cb).powi(2);
                    let wt = (-d2 * inv_2sig2).exp();
                    sr += nr * wt;
                    sg += ng * wt;
                    sb += nb * wt;
                    sw += wt;
                }
            }
            if sw > 1e-5 {
                let inv = 1.0 / sw;
                // Weight blend higher in dark sky, lower in bright nebulae
                let blend = amount * (1.0 - (cl / 0.65).powi(2));
                r[idx] = cr * (1.0 - blend) + (sr * inv) * blend;
                g[idx] = cg * (1.0 - blend) + (sg * inv) * blend;
                b[idx] = cb * (1.0 - blend) + (sb * inv) * blend;
            }
        }
    }
}

/// Crisp luminance-based unsharp mask that boosts nebula filaments & planetary detail without
/// amplifying sky noise (noise-gated threshold).
fn apply_unsharp_mask(
    r: &mut [f32],
    g: &mut [f32],
    b: &mut [f32],
    w: usize,
    h: usize,
    amount: f32,
) {
    let npix = w * h;
    let mut lum = vec![0.0f32; npix];
    for i in 0..npix {
        lum[i] = 0.2126 * r[i] + 0.7152 * g[i] + 0.0722 * b[i];
    }
    let gain = amount * 1.15;
    let noise_gate = 0.015f32;

    for y in 1..(h - 1) {
        let row = y * w;
        for x in 1..(w - 1) {
            let idx = row + x;
            let blur = (lum[idx - w - 1]
                + 2.0 * lum[idx - w]
                + lum[idx - w + 1]
                + 2.0 * lum[idx - 1]
                + 4.0 * lum[idx]
                + 2.0 * lum[idx + 1]
                + lum[idx + w - 1]
                + 2.0 * lum[idx + w]
                + lum[idx + w + 1])
                * (1.0 / 16.0);
            let diff = lum[idx] - blur;
            if diff.abs() > noise_gate {
                let delta = diff * gain;
                r[idx] = (r[idx] + delta).clamp(0.0, 1.0);
                g[idx] = (g[idx] + delta).clamp(0.0, 1.0);
                b[idx] = (b[idx] + delta).clamp(0.0, 1.0);
            }
        }
    }
}
