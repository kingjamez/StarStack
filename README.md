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
