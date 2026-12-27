//! Sub-pixel star centroiding, FWHM focus measurement, and 2D rigid alignment
//! (translation + Alt-Az field rotation) with planetary/extended-object fallback.

use serde::{Deserialize, Serialize};

/// Extracted star centroid in working pixel coordinates.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct StarSpot {
    pub x: f64,
    pub y: f64,
    pub flux: f64,
    pub peak: f64,
    pub snr: f64,
    pub fwhm_px: f64,
}

/// 2D rigid transform mapping reference coordinates `(rx, ry)` -> current frame `(cx, cy)`:
/// `cx = cos(theta) * (rx - ox) - sin(theta) * (ry - oy) + ox + dx`
/// `cy = sin(theta) * (rx - ox) + cos(theta) * (ry - oy) + oy + dy`
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct RigidTransform2D {
    pub dx: f64,
    pub dy: f64,
    pub theta_rad: f64,
    pub matched_stars: usize,
    pub residual_px: f64,
    pub used_planetary_fallback: bool,
}

impl Default for RigidTransform2D {
    fn default() -> Self {
        Self {
            dx: 0.0,
            dy: 0.0,
            theta_rad: 0.0,
            matched_stars: 0,
            residual_px: 0.0,
            used_planetary_fallback: false,
        }
    }
}

impl RigidTransform2D {
    pub fn identity() -> Self {
        Self::default()
    }

    pub fn shift_magnitude_px(&self) -> f64 {
        (self.dx * self.dx + self.dy * self.dy).sqrt()
    }

    pub fn rotation_deg(&self) -> f64 {
        self.theta_rad.to_degrees()
    }

    /// Map a point `(rx, ry)` in the reference frame into current-frame coordinates `(cx, cy)`.
    #[inline]
    pub fn apply(&self, rx: f64, ry: f64, ox: f64, oy: f64) -> (f64, f64) {
        let c = self.theta_rad.cos();
        let s = self.theta_rad.sin();
        let px = rx - ox;
        let py = ry - oy;
        (c * px - s * py + ox + self.dx, s * px + c * py + oy + self.dy)
    }
}

/// Result of extracting star spots & sharpness metrics from a single frame's luminance.
#[derive(Debug, Clone)]
pub struct FrameAnalysis {
    pub spots: Vec<StarSpot>,
    pub median_fwhm_px: Option<f64>,
    pub bg_median: f32,
    pub noise_sigma: f32,
    /// Bright-region center of mass (for planetary/lunar digiscoping when < 3 stars are visible).
    pub bright_com: Option<(f64, f64, f64)>,
}

/// Extract bright star centroids, median FWHM, background noise, and planetary COM from luminance.
pub fn analyze_luminance(
    luma: &[f32],
    width: u32,
    height: u32,
    vignette_radius_frac: f32,
    max_spots: usize,
) -> FrameAnalysis {
    let w = width as usize;
    let h = height as usize;
    let cx = (w as f64 - 1.0) * 0.5;
    let cy = (h as f64 - 1.0) * 0.5;
    let min_dim = (w.min(h) as f64) * 0.5;
    let r_lim = if vignette_radius_frac > 0.15 && vignette_radius_frac < 0.99 {
        (min_dim * vignette_radius_frac as f64).powi(2)
    } else {
        f64::INFINITY
    };

    // Estimate global background median and MAD sigma via strided sampling inside vignette
    let step = ((w * h) / 4096).max(1);
    let mut samples = Vec::with_capacity(4096);
    for idx in (0..luma.len()).step_by(step) {
        let y = idx / w;
        let x = idx % w;
        let dx = x as f64 - cx;
        let dy = y as f64 - cy;
        if dx * dx + dy * dy <= r_lim {
            samples.push(luma[idx]);
        }
    }
    if samples.is_empty() {
        return FrameAnalysis {
            spots: Vec::new(),
            median_fwhm_px: None,
            bg_median: 0.0,
            noise_sigma: 0.002,
            bright_com: None,
        };
    }
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let bg_med = samples[samples.len() / 2];
    let mut devs: Vec<f32> = samples.iter().map(|&v| (v - bg_med).abs()).collect();
    devs.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let mad = devs[devs.len() / 2];
    let noise_sigma = (mad * 1.4826).max(0.0025);

    // Coarse 32x32 local background grid so eyepiece vignetting/skyglow doesn't fool star detection
    let tile = 32usize;
    let tx_n = w.div_ceil(tile);
    let ty_n = h.div_ceil(tile);
    let mut tile_bg = vec![bg_med; tx_n * ty_n];
    let mut tbuf = Vec::with_capacity(128);
    for ty in 0..ty_n {
        let y0 = ty * tile;
        let y1 = (y0 + tile).min(h);
        for tx in 0..tx_n {
            let x0 = tx * tile;
            let x1 = (x0 + tile).min(w);
            tbuf.clear();
            let mut y = y0;
            while y < y1 {
                let mut x = x0;
                while x < x1 {
                    tbuf.push(luma[y * w + x]);
                    x += 4;
                }
                y += 4;
            }
            if !tbuf.is_empty() {
                tbuf.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
                tile_bg[ty * tx_n + tx] = tbuf[tbuf.len() / 2];
            }
        }
    }

    let local_bg = |x: usize, y: usize| -> f32 {
        let tx = (x / tile).min(tx_n - 1);
        let ty = (y / tile).min(ty_n - 1);
        tile_bg[ty * tx_n + tx]
    };

    let thresh = (noise_sigma * 5.0).max(0.014);
    let mut candidates: Vec<StarSpot> = Vec::new();
    let margin = 6usize;

    // Also compute bright-object center of mass for planetary/lunar digiscoping fallback
    let mut com_w = 0.0f64;
    let mut com_x = 0.0f64;
    let mut com_y = 0.0f64;
    let planet_thresh = bg_med + (noise_sigma * 10.0).max(0.08);

    if w > 2 * margin && h > 2 * margin {
        for y in margin..(h - margin) {
            let dy_c = y as f64 - cy;
            let row = y * w;
            for x in margin..(w - margin) {
                let dx_c = x as f64 - cx;
                if dx_c * dx_c + dy_c * dy_c > r_lim {
                    continue;
                }
                let v = luma[row + x];
                if v > planet_thresh {
                    let wt = (v - bg_med) as f64;
                    com_w += wt;
                    com_x += wt * x as f64;
                    com_y += wt * y as f64;
                }

                let bg = local_bg(x, y);
                let ex = v - bg;
                if ex < thresh {
                    continue;
                }

                // Strict 5x5 local peak check
                let mut is_peak = true;
                'peak: for oy in -2isize..=2 {
                    let ny = (y as isize + oy) as usize;
                    let nrow = ny * w;
                    for ox in -2isize..=2 {
                        if ox == 0 && oy == 0 {
                            continue;
                        }
                        let nx = (x as isize + ox) as usize;
                        if luma[nrow + nx] > v
                            || (luma[nrow + nx] == v && (oy < 0 || (oy == 0 && ox < 0)))
                        {
                            is_peak = false;
                            break 'peak;
                        }
                    }
                }
                if !is_peak {
                    continue;
                }

                // Require at least 2 neighboring pixels > 2.2*sigma (rejects isolated 1px hot pixels)
                let skirt = noise_sigma * 2.2;
                let mut n_skirt = 0;
                for oy in -1isize..=1 {
                    for ox in -1isize..=1 {
                        if ox == 0 && oy == 0 {
                            continue;
                        }
                        let nv = luma[((y as isize + oy) as usize) * w + ((x as isize + ox) as usize)];
                        if nv - bg > skirt {
                            n_skirt += 1;
                        }
                    }
                }
                if n_skirt < 2 {
                    continue;
                }

                // Sub-pixel centroid & second-moment FWHM over 9x9 window
                let mut flux = 0.0f64;
                let mut mx = 0.0f64;
                let mut my = 0.0f64;
                let mut m2 = 0.0f64;
                for oy in -4isize..=4 {
                    let ny = (y as isize + oy) as usize;
                    let nrow = ny * w;
                    for ox in -4isize..=4 {
                        let nx = (x as isize + ox) as usize;
                        let e = (luma[nrow + nx] - bg).max(0.0) as f64;
                        if e > (noise_sigma as f64 * 1.5) {
                            flux += e;
                            mx += e * nx as f64;
                            my += e * ny as f64;
                        }
                    }
                }
                if flux <= 0.0 {
                    continue;
                }
                let sx = mx / flux;
                let sy = my / flux;

                for oy in -4isize..=4 {
                    let ny = (y as isize + oy) as usize;
                    let nrow = ny * w;
                    for ox in -4isize..=4 {
                        let nx = (x as isize + ox) as usize;
                        let e = (luma[nrow + nx] - bg).max(0.0) as f64;
                        if e > (noise_sigma as f64 * 1.5) {
                            let d2 = (nx as f64 - sx).powi(2) + (ny as f64 - sy).powi(2);
                            m2 += e * d2;
                        }
                    }
                }
                let sigma_px = ((m2 / flux) * 0.5).sqrt().clamp(0.4, 8.0);
                let fwhm_px = sigma_px * 2.3548;

                // Reject huge diffuse blobs/clouds (FWHM > 14 px)
                if fwhm_px > 14.0 {
                    continue;
                }

                candidates.push(StarSpot {
                    x: sx,
                    y: sy,
                    flux,
                    peak: ex as f64,
                    snr: (ex / noise_sigma) as f64,
                    fwhm_px,
                });
            }
        }
    }

    candidates.sort_by(|a, b| b.flux.partial_cmp(&a.flux).unwrap_or(std::cmp::Ordering::Equal));
    candidates.truncate(max_spots);

    let mut fwhms: Vec<f64> = candidates
        .iter()
        .take(15)
        .filter(|s| s.peak < 0.85 && s.fwhm_px > 0.6)
        .map(|s| s.fwhm_px)
        .collect();
    if fwhms.is_empty() {
        fwhms = candidates.iter().take(10).map(|s| s.fwhm_px).collect();
    }
    let median_fwhm_px = if !fwhms.is_empty() {
        fwhms.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        Some(fwhms[fwhms.len() / 2])
    } else {
        None
    };

    let bright_com = if com_w > 5.0 {
        Some((com_x / com_w, com_y / com_w, com_w))
    } else {
        None
    };

    FrameAnalysis {
        spots: candidates,
        median_fwhm_px,
        bg_median: bg_med,
        noise_sigma,
        bright_com,
    }
}

/// Estimate the 2D rigid alignment (`dx, dy, theta`) mapping `ref_spots` -> `cur_spots`.
/// Handles both Alt-Az field rotation (up to `max_rot_deg` around optional `imu_rot_hint_deg`)
/// and unguided sidereal drift (up to `max_shift_px`).
/// Falls back to 2-star + IMU rotation lock or planetary/lunar COM shift when `< 3` stars match.
pub fn estimate_rigid_alignment(
    ref_analysis: &FrameAnalysis,
    cur_analysis: &FrameAnalysis,
    width: u32,
    height: u32,
    max_shift_px: f64,
    max_rot_deg: f64,
    imu_rot_hint_deg: Option<f64>,
) -> Option<RigidTransform2D> {
    let ox = (width as f64 - 1.0) * 0.5;
    let oy = (height as f64 - 1.0) * 0.5;
    let ref_spots = &ref_analysis.spots;
    let cur_spots = &cur_analysis.spots;
    let hint_rad = imu_rot_hint_deg.unwrap_or(0.0).to_radians();

    // Planetary / lunar fallback when fewer than 2 stars exist (or < 3 without IMU hint)
    if ref_spots.len() < 2 || cur_spots.len() < 2 || (ref_spots.len() < 3 && imu_rot_hint_deg.is_none()) || (cur_spots.len() < 3 && imu_rot_hint_deg.is_none()) {
        if let (Some((rx, ry, rw)), Some((cx, cy, cw))) =
            (ref_analysis.bright_com, cur_analysis.bright_com)
        {
            let ratio = (cw / rw.max(1e-6)).clamp(0.1, 10.0);
            let dx = cx - rx;
            let dy = cy - ry;
            let shift = (dx * dx + dy * dy).sqrt();
            if shift <= max_shift_px && ratio > 0.35 && ratio < 2.8 {
                return Some(RigidTransform2D {
                    dx,
                    dy,
                    theta_rad: hint_rad,
                    matched_stars: 1,
                    residual_px: 0.0,
                    used_planetary_fallback: true,
                });
            }
        }
        return None;
    }

    let max_rot_rad = max_rot_deg.to_radians();
    let n_ref_pair = ref_spots.len().min(16);
    let n_cur_pair = cur_spots.len().min(18);

    // Precompute reference star-pair chords (length >= 20 px for good angle precision)
    struct PairChord {
        i: usize,
        j: usize,
        len: f64,
        ang: f64,
    }
    let mut ref_pairs = Vec::new();
    for i in 0..n_ref_pair {
        for j in (i + 1)..n_ref_pair {
            let dx = ref_spots[j].x - ref_spots[i].x;
            let dy = ref_spots[j].y - ref_spots[i].y;
            let len = (dx * dx + dy * dy).sqrt();
            if len >= 20.0 {
                ref_pairs.push(PairChord {
                    i,
                    j,
                    len,
                    ang: dy.atan2(dx),
                });
            }
        }
    }

    let mut cur_pairs = Vec::new();
    for a in 0..n_cur_pair {
        for b in (a + 1)..n_cur_pair {
            let dx = cur_spots[b].x - cur_spots[a].x;
            let dy = cur_spots[b].y - cur_spots[a].y;
            let len = (dx * dx + dy * dy).sqrt();
            if len >= 20.0 {
                cur_pairs.push(PairChord {
                    i: a,
                    j: b,
                    len,
                    ang: dy.atan2(dx),
                });
            }
        }
    }

    let mut best_tf: Option<RigidTransform2D> = None;
    let mut best_score: f64 = 0.0;

    let mut eval_candidate = |dx: f64, dy: f64, theta: f64| {
        if wrap_angle(theta - hint_rad).abs() > max_rot_rad {
            return;
        }
        let shift = (dx * dx + dy * dy).sqrt();
        if shift > max_shift_px {
            return;
        }
        let c = theta.cos();
        let s = theta.sin();
        let mut count = 0usize;
        let mut err_sum = 0.0f64;
        for rs in ref_spots.iter() {
            let px = rs.x - ox;
            let py = rs.y - oy;
            let tx = c * px - s * py + ox + dx;
            let ty = s * px + c * py + oy + dy;
            let mut best_d2 = 3.5 * 3.5;
            for cs in cur_spots.iter() {
                let d2 = (cs.x - tx).powi(2) + (cs.y - ty).powi(2);
                if d2 < best_d2 {
                    best_d2 = d2;
                }
            }
            if best_d2 < 3.5 * 3.5 {
                count += 1;
                err_sum += best_d2.sqrt();
            }
        }
        if count >= 3 {
            let score = (count as f64) * 10.0 - (err_sum / count as f64);
            if score > best_score {
                best_score = score;
                best_tf = Some(RigidTransform2D {
                    dx,
                    dy,
                    theta_rad: theta,
                    matched_stars: count,
                    residual_px: err_sum / count as f64,
                    used_planetary_fallback: false,
                });
            }
        }
    };

    // Test zero-drift & pure IMU-roll fast paths first
    eval_candidate(0.0, 0.0, 0.0);
    if imu_rot_hint_deg.is_some() && hint_rad.abs() > 1e-4 {
        eval_candidate(0.0, 0.0, hint_rad);
    }

    // Pair-chord geometric voting (handles arbitrary shift + Alt-Az field rotation + IMU shake roll!)
    for rp in &ref_pairs {
        for cp in &cur_pairs {
            if (rp.len - cp.len).abs() > 2.6 {
                continue;
            }
            // Test both forward (i->a, j->b) and reversed (i->b, j->a) assignments
            for &(ri, ci, ang_diff) in &[
                (rp.i, cp.i, wrap_angle(cp.ang - rp.ang)),
                (rp.i, cp.j, wrap_angle(cp.ang + std::f64::consts::PI - rp.ang)),
            ] {
                if wrap_angle(ang_diff - hint_rad).abs() > max_rot_rad {
                    continue;
                }
                let c = ang_diff.cos();
                let s = ang_diff.sin();
                let px = ref_spots[ri].x - ox;
                let py = ref_spots[ri].y - oy;
                let rx_rot = c * px - s * py + ox;
                let ry_rot = s * px + c * py + oy;
                let dx = cur_spots[ci].x - rx_rot;
                let dy = cur_spots[ci].y - ry_rot;
                eval_candidate(dx, dy, ang_diff);
            }
        }
    }

    // 2-Star + IMU Rotation Fallback when sparse/shaky frames only have 2 matching stars
    if best_tf.is_none() && imu_rot_hint_deg.is_some() {
        let mut best_two: Option<(f64, RigidTransform2D)> = None;
        for rp in &ref_pairs {
            if rp.len < 25.0 {
                continue;
            }
            for cp in &cur_pairs {
                if (rp.len - cp.len).abs() > 2.2 {
                    continue;
                }
                for &(ri, rj, ci, cj, ang_diff) in &[
                    (rp.i, rp.j, cp.i, cp.j, wrap_angle(cp.ang - rp.ang)),
                    (rp.i, rp.j, cp.j, cp.i, wrap_angle(cp.ang + std::f64::consts::PI - rp.ang)),
                ] {
                    let rot_err = wrap_angle(ang_diff - hint_rad).abs();
                    if rot_err > 5.0f64.to_radians() {
                        continue;
                    }
                    let c = ang_diff.cos();
                    let s = ang_diff.sin();
                    let px = ref_spots[ri].x - ox;
                    let py = ref_spots[ri].y - oy;
                    let dx = cur_spots[ci].x - (c * px - s * py + ox);
                    let dy = cur_spots[ci].y - (s * px + c * py + oy);
                    if (dx * dx + dy * dy).sqrt() > max_shift_px {
                        continue;
                    }
                    let cand = RigidTransform2D {
                        dx,
                        dy,
                        theta_rad: ang_diff,
                        matched_stars: 2,
                        residual_px: 0.0,
                        used_planetary_fallback: false,
                    };
                    let (tx2, ty2) = cand.apply(ref_spots[rj].x, ref_spots[rj].y, ox, oy);
                    let err2 = ((cur_spots[cj].x - tx2).powi(2) + (cur_spots[cj].y - ty2).powi(2)).sqrt();
                    if err2 <= 2.0 {
                        let cost = err2 + rot_err.to_degrees() * 0.2;
                        if best_two.as_ref().map(|b| cost < b.0).unwrap_or(true) {
                            best_two = Some((
                                cost,
                                RigidTransform2D {
                                    residual_px: err2 * 0.5,
                                    ..cand
                                },
                            ));
                        }
                    }
                }
            }
        }
        if let Some((_, two_tf)) = best_two {
            return Some(two_tf);
        }
    }

    let mut tf = best_tf?;

    // Two IRLS closed-form 2D Kabsch least-squares refinement passes for sub-0.1px accuracy!
    for &radius in &[3.2f64, 1.9f64] {
        let mut pairs: Vec<(usize, usize, f64)> = Vec::new();
        let mut used_cur = vec![false; cur_spots.len()];
        for (i, rs) in ref_spots.iter().enumerate() {
            let (tx, ty) = tf.apply(rs.x, rs.y, ox, oy);
            let mut best_j = None;
            let mut best_d2 = radius * radius;
            for (j, cs) in cur_spots.iter().enumerate() {
                if used_cur[j] {
                    continue;
                }
                let d2 = (cs.x - tx).powi(2) + (cs.y - ty).powi(2);
                if d2 < best_d2 {
                    best_d2 = d2;
                    best_j = Some(j);
                }
            }
            if let Some(j) = best_j {
                used_cur[j] = true;
                let w = (rs.snr.min(40.0) * cur_spots[j].snr.min(40.0)).sqrt().max(1.0);
                pairs.push((i, j, w));
            }
        }

        if pairs.len() < 3 {
            break;
        }

        // Weighted centroids in centered coordinates
        let mut w_sum = 0.0;
        let mut rmx = 0.0;
        let mut rmy = 0.0;
        let mut cmx = 0.0;
        let mut cmy = 0.0;
        for &(i, j, w) in &pairs {
            w_sum += w;
            rmx += w * (ref_spots[i].x - ox);
            rmy += w * (ref_spots[i].y - oy);
            cmx += w * (cur_spots[j].x - ox);
            cmy += w * (cur_spots[j].y - oy);
        }
        rmx /= w_sum;
        rmy /= w_sum;
        cmx /= w_sum;
        cmy /= w_sum;

        let mut dot = 0.0;
        let mut cross = 0.0;
        for &(i, j, w) in &pairs {
            let rx = (ref_spots[i].x - ox) - rmx;
            let ry = (ref_spots[i].y - oy) - rmy;
            let cx = (cur_spots[j].x - ox) - cmx;
            let cy = (cur_spots[j].y - oy) - cmy;
            dot += w * (rx * cx + ry * cy);
            cross += w * (rx * cy - ry * cx);
        }
        let theta = cross.atan2(dot);
        if wrap_angle(theta - hint_rad).abs() > max_rot_rad {
            break;
        }
        let c = theta.cos();
        let s = theta.sin();
        let dx = cmx - (c * rmx - s * rmy);
        let dy = cmy - (s * rmx + c * rmy);

        let mut res_sum = 0.0;
        let refined = RigidTransform2D {
            dx,
            dy,
            theta_rad: theta,
            matched_stars: pairs.len(),
            residual_px: 0.0,
            used_planetary_fallback: false,
        };
        for &(i, j, _) in &pairs {
            let (tx, ty) = refined.apply(ref_spots[i].x, ref_spots[i].y, ox, oy);
            res_sum += ((cur_spots[j].x - tx).powi(2) + (cur_spots[j].y - ty).powi(2)).sqrt();
        }
        tf = RigidTransform2D {
            residual_px: res_sum / pairs.len() as f64,
            ..refined
        };
    }

    if tf.matched_stars >= 3 && tf.residual_px <= 2.5 {
        Some(tf)
    } else {
        None
    }
}

#[inline]
fn wrap_angle(mut a: f64) -> f64 {
    while a > std::f64::consts::PI {
        a -= 2.0 * std::f64::consts::PI;
    }
    while a < -std::f64::consts::PI {
        a += 2.0 * std::f64::consts::PI;
    }
    a
}
