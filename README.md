# StarStack — iPhone Digiscope Live-Stacking Astrophotography

A standalone SwiftUI + Rust 32-bit float RGB live-stacking app designed to push what is possible with an iPhone mounted at a telescope eyepiece (digiscoping).

## Features
- **32-Bit Float Color Live Stacking (Unlimited Integration):** Full-color `BGRA` accumulation with real-time display as frames stack.
- **Rotation + Drift Alignment:** Sub-pixel 2D rigid star alignment (`dx, dy, dtheta`) cancels both unguided Dobsonian drift and Alt-Az field rotation, with an automatic planetary/lunar centroid fallback when `< 3` stars are visible.
- **Lucky-Imaging Rejection & Sigma Clipping:** Rejects gust-shaken frames (CoreMotion gyro RMS + optical FWHM spike check) and clips satellite trails, cosmic rays, and hot pixels via Welford running variance (`N >= 4`).
- **Real-Time Astrophotography Processing:** Instant non-destructive re-rendering of the 32-bit master stack with Auto Stretch, color-preserving `asinh` stretch, MTF midtones, black point, bilinear sky-gradient subtraction & color neutralization, saturation, contrast, star-preserving sky denoise, unsharp-mask sharpen, and fine R/G/B balance.
- **Eyepiece Digiscope Tools:** Manual Focus slider (`0.00–1.00`) + live FWHM Focus Assist, Eyepiece Zoom (`1×–3×`), Eyepiece Circular Vignette Crop & alignment reticle, Locked Neutral White Balance (`5200K`), and optional **Master Dark (5f)** & **Master Flat (5f)** calibration frames.
- **Export:** Save stretched JPEG to Photos or lossless **16-bit per-channel RGB PNG** (`Documents/Masters/` in Files.app / AirDrop) for PixInsight, Siril, or Lightroom.

## Building
```bash
# 1. Build Rust core & iOS XCFramework
./ios/build_xcframework.sh

# 2. Open in Xcode
open ios/StarStack/StarStack.xcodeproj
```

## Roadmap / TODO
- [ ] **Shared Mount Target-Centering Guider (LX200 / INDI / Alpaca):** 10-second 2×2 auto-calibrating pulse guider using live Deep-Sky & Planetary `(dx, dy)` drift on a configurable `1–5s` cadence to keep targets centered in the eyepiece / ROI box.
- [ ] **Auto-Focus via Telescope / Focuser Control:** V-curve HFR/FWHM auto-focus routine commanding motorized focusers over LX200 (`:F+`/`:F-`), INDI (`ABS_FOCUS_POSITION`), or ASCOM Alpaca Focuser.
- [ ] **Multi-Star Diameter (HFR) Focus Meter:** Live multi-star disc diameter overlay tracking the smallest achieved disc size on screen with clear visual/audio/haptic in-focus lock feedback.
- [ ] **Bahtinov Mask Live Analyzer:** Real-time diffraction spike detection measuring center-spike offset error (in pixels & critical focus zone units) with directional "Focus In / Out" indicator.
- [ ] **Printable Bahtinov Mask Generator:** Built-in generator taking telescope aperture, focal length, central obstruction, and Bahtinov factor to export a 1:1 scale printable PDF / SVG directly from the app.
