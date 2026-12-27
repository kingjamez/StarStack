# StarStack — iPhone Digiscope Live-Stacking Astrophotography

A standalone SwiftUI + Rust 32-bit float RGB live-stacking app designed to push what is possible with an iPhone mounted at a telescope eyepiece (digiscoping).

## Features
- **32-Bit Float Color Live Stacking (Unlimited Integration):** Three Deep Sky capture pipelines—**Live 8-bit** (continuous `.photo` stream), **Burst OIS** (`0.25s` short-subframe sensor-shift OIS + IMU shake recovery), and **12-bit RAW** (`AVCapturePhotoOutput` Apple ProRAW / Bayer RAW 16-bit RGBA ingestion).
- **Stack Real Apple Night Mode & ProRAW Photos:** Built-in `PhotosPicker` importer lets you pick 2–60 native Camera.app 10s–30s tripod Night Mode or 12-bit ProRAW shots directly from Photos, preserving EXIF exposure times and running full rotation+drift alignment, sigma clipping, `asinh` stretching, and 16-bit PNG export.
- **IMU-Seeded Rotation + Drift Alignment & Smart Ref Auto-Upgrade:** Sub-pixel 2D rigid star alignment (`dx, dy, dtheta`) seeded by gimbal-lock-free 60 Hz IMU optical-axis roll tracking (`±30°` around IMU prior, 2-star + IMU fallback, and automatic Frame #1 upgrade if a shaky start locks poorly).
- **Planetary / Lunar 60 fps Lucky-Imaging Mode:** Uncompressed high-speed auto-tracking ROI capture (`256/320/448 px`), Tenengrad sharpness Quality Curve, Stack Top X% + optional `1.5×` Drizzle, RegiStax 3-layer À Trous Wavelets, and 1-tap Auto RGB Atmospheric Dispersion Align.
- **Lucky-Imaging Rejection & Sigma Clipping:** Rejects gust-shaken frames (CoreMotion gyro RMS + optical FWHM spike check) and clips satellite trails, cosmic rays, and hot pixels via Welford running variance (`N >= 4`).
- **Real-Time Astrophotography Processing:** Instant non-destructive re-rendering of the 32-bit master stack with Auto Stretch, color-preserving `asinh` stretch, MTF midtones, black point, bilinear sky-gradient subtraction & color neutralization, saturation, contrast, star-preserving sky denoise, unsharp-mask sharpen, and fine R/G/B balance.
- **Eyepiece Digiscope Tools:** Manual Focus slider (`0.00–1.00`) + live FWHM Focus Assist, Hardware OIS toggle, Eyepiece Zoom (`1×–3×`), Eyepiece Circular Vignette Crop & alignment reticle, Locked Neutral White Balance (`5200K`), and optional **Master Dark (5f)** & **Master Flat (5f)** calibration frames.
- **Export:** Save stretched JPEG to Photos or lossless **16-bit per-channel RGB PNG** (`Documents/Masters/` in Files.app / AirDrop) for PixInsight, Siril, or Lightroom.

## Building
```bash
# 1. Build Rust core & iOS XCFramework
./ios/build_xcframework.sh

# 2. Open in Xcode
open ios/StarStack/StarStack.xcodeproj
```

## Roadmap / TODO
- [x] **Shared Mount Target-Centering Guider (LX200 / INDI / Alpaca):** Two tracking modes (PHD2-style Multi-Star centroiding + Planetary Disk tracking), 2×2 East/North auto-calibration, live RA/Dec error graph, and configurable cadence (`0.5–10s`).
- [ ] **Auto-Focus via Telescope / Focuser Control:** V-curve HFR/FWHM auto-focus routine commanding motorized focusers over LX200 (`:F+`/`:F-`), INDI (`ABS_FOCUS_POSITION`), or ASCOM Alpaca Focuser.
- [ ] **Multi-Star Diameter (HFR) Focus Meter:** Live multi-star disc diameter overlay tracking the smallest achieved disc size on screen with clear visual/audio/haptic in-focus lock feedback.
- [ ] **Bahtinov Mask Live Analyzer:** Real-time diffraction spike detection measuring center-spike offset error (in pixels & critical focus zone units) with directional "Focus In / Out" indicator.
- [ ] **Printable Bahtinov Mask Generator:** Built-in generator taking telescope aperture, focal length, central obstruction, and Bahtinov factor to export a 1:1 scale printable PDF / SVG directly from the app.
