import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Foundation
import ImageIO
import StarStackFFI
import UIKit

struct DecodedRGBA16Frame {
    let data: Data
    let width: UInt32
    let height: UInt32
    let rowU16Stride: UInt32
    let exifExposureSeconds: Double?
    let isRawDNG: Bool
}

/// Thread-safe Swift wrapper around the Rust 32-bit float RGB live astrophotography engine (`StarStackFFI`).
final class StarStackBridge: @unchecked Sendable {
    private let handle: OpaquePointer

    init?() {
        guard let ptr = starstack_create() else { return nil }
        self.handle = ptr
    }

    deinit {
        starstack_destroy(handle)
    }

    private func decodeJSON<T: Decodable>(_ cStr: UnsafeMutablePointer<CChar>?) -> T? {
        guard let cStr else { return nil }
        defer { starstack_string_free(cStr) }
        let data = Data(bytes: cStr, count: strlen(cStr))
        return try? JSONDecoder().decode(T.self, from: data)
    }

    @discardableResult
    func setConfig(_ cfg: StackConfigModel) -> Bool {
        guard let data = try? JSONEncoder().encode(cfg),
              let str = String(data: data, encoding: .utf8) else { return false }
        return str.withCString { starstack_set_config_json(handle, $0) }
    }

    @discardableResult
    func setProcessParams(_ params: ProcessParamsModel) -> Bool {
        guard let data = try? JSONEncoder().encode(params),
              let str = String(data: data, encoding: .utf8) else { return false }
        return str.withCString { starstack_set_process_params_json(handle, $0) }
    }

    func autoStretch() -> ProcessParamsModel? {
        decodeJSON(starstack_auto_stretch(handle))
    }

    func resetStack() -> StackTelemetryModel? {
        decodeJSON(starstack_reset_stack(handle))
    }

    func clearDark() -> StackTelemetryModel? {
        decodeJSON(starstack_clear_dark(handle))
    }

    func clearFlat() -> StackTelemetryModel? {
        decodeJSON(starstack_clear_flat(handle))
    }

    func telemetry() -> StackTelemetryModel? {
        decodeJSON(starstack_get_telemetry(handle))
    }

    func pushLightBGRA(
        _ pixelBuffer: CVPixelBuffer,
        exposureSeconds: Double,
        gyroRateDegPerSec: Double,
        imuRotHintDeg: Double? = nil
    ) -> StackTelemetryModel? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let w = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let h = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let bpr = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        return decodeJSON(starstack_push_light_bgra_imu(
            handle,
            base,
            w,
            h,
            bpr,
            exposureSeconds,
            gyroRateDegPerSec,
            imuRotHintDeg != nil,
            imuRotHintDeg ?? 0.0
        ))
    }

    func pushLightRGBA16(
        _ frame: DecodedRGBA16Frame,
        exposureSeconds: Double,
        gyroRateDegPerSec: Double,
        imuRotHintDeg: Double? = nil,
        isImported: Bool = false
    ) -> StackTelemetryModel? {
        frame.data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt16.self).baseAddress else { return nil }
            return decodeJSON(starstack_push_light_rgba16(
                handle,
                ptr,
                frame.width,
                frame.height,
                frame.rowU16Stride,
                exposureSeconds,
                gyroRateDegPerSec,
                imuRotHintDeg != nil,
                imuRotHintDeg ?? 0.0,
                isImported
            ))
        }
    }

    private static let sharedCIContext: CIContext = {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        return CIContext(options: [
            .workingColorSpace: cs,
            .cacheIntermediates: false,
        ])
    }()

    /// Decodes Apple Night Mode HEIC/JPEG OR 12-bit Apple ProRAW / Bayer RAW DNG data into
    /// a compact 16-bit RGBA (`UInt16` per channel) buffer for zero-quantization stacking.
    static func decodeImageDataToRGBA16(_ data: Data, maxDim: Int) -> DecodedRGBA16Frame? {
        var exifExposure: Double? = nil
        var utiString: String? = nil

        if let src = CGImageSourceCreateWithData(data as CFData, nil) {
            utiString = CGImageSourceGetType(src) as String?
            if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
               let expNum = exif[kCGImagePropertyExifExposureTime] as? Double,
               expNum.isFinite, expNum > 0 {
                exifExposure = expNum
            }
        }

        let isRaw: Bool = {
            guard let u = utiString?.lowercased() else { return false }
            return u.contains("raw") || u.contains("dng")
        }()

        var ciImage: CIImage? = nil
        if isRaw, let rawFilter = CIRAWFilter(imageData: data, identifierHint: utiString) {
            rawFilter.isDraftModeEnabled = false
            rawFilter.sharpnessAmount = 0.0
            rawFilter.luminanceNoiseReductionAmount = 0.12
            rawFilter.colorNoiseReductionAmount = 0.25
            let nativeMax = max(rawFilter.nativeSize.width, rawFilter.nativeSize.height)
            if nativeMax > CGFloat(maxDim), nativeMax > 1 {
                rawFilter.scaleFactor = Float(max(0.15, min(1.0, CGFloat(maxDim) / nativeMax)))
            }
            ciImage = rawFilter.outputImage
        }

        if ciImage == nil {
            ciImage = CIImage(data: data, options: [.applyOrientationProperty: true])
        }
        guard var img = ciImage else { return nil }

        // Normalize origin to (0, 0) and cap max side at `maxDim`
        let ext = img.extent
        guard ext.width >= 8, ext.height >= 8 else { return nil }
        img = img.transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))

        let maxSide = max(ext.width, ext.height)
        if maxSide > CGFloat(maxDim) {
            let s = CGFloat(maxDim) / maxSide
            img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }

        let finalRect = img.extent.integral
        let w = Int(finalRect.width)
        let h = Int(finalRect.height)
        guard w >= 8, h >= 8 else { return nil }

        let rowBytes = w * 8 // 4 x UInt16 = 8 bytes/pixel
        var buf = Data(count: rowBytes * h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        buf.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            sharedCIContext.render(
                img,
                toBitmap: ptr,
                rowBytes: rowBytes,
                bounds: CGRect(x: finalRect.origin.x, y: finalRect.origin.y, width: CGFloat(w), height: CGFloat(h)),
                format: .RGBA16,
                colorSpace: cs
            )
        }

        return DecodedRGBA16Frame(
            data: buf,
            width: UInt32(w),
            height: UInt32(h),
            rowU16Stride: UInt32(w * 4),
            exifExposureSeconds: exifExposure,
            isRawDNG: isRaw
        )
    }

    func pushDarkBGRA(_ pixelBuffer: CVPixelBuffer) -> StackTelemetryModel? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let w = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let h = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let bpr = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        return decodeJSON(starstack_push_dark_bgra(handle, base, w, h, bpr))
    }

    func pushFlatBGRA(_ pixelBuffer: CVPixelBuffer) -> StackTelemetryModel? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let w = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let h = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let bpr = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        return decodeJSON(starstack_push_flat_bgra(handle, base, w, h, bpr))
    }

    func measurePreviewFWHM(_ pixelBuffer: CVPixelBuffer) -> FocusMeasureModel? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let w = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let h = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let bpr = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        return decodeJSON(starstack_measure_preview_fwhm_bgra(handle, base, w, h, bpr))
    }

    @discardableResult
    func rerenderPreview() -> Bool {
        starstack_rerender_preview(handle)
    }

    func copyPreviewImage() -> UIImage? {
        let len = starstack_copy_preview_jpeg(handle, nil, 0)
        guard len > 0 else { return nil }
        var buf = Data(count: Int(len))
        let copied = buf.withUnsafeMutableBytes { raw -> UInt32 in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return starstack_copy_preview_jpeg(handle, ptr, len)
        }
        guard copied == len else { return nil }
        return UIImage(data: buf)
    }

    func exportPNG16Data() -> Data? {
        let len = starstack_render_export_png16(handle)
        guard len > 0 else { return nil }
        var buf = Data(count: Int(len))
        let copied = buf.withUnsafeMutableBytes { raw -> UInt32 in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return starstack_copy_export_png16(handle, ptr, len)
        }
        guard copied == len else { return nil }
        return buf
    }

    // MARK: - Planetary / Lunar High-Speed Lucky-Imaging & Wavelets

    @discardableResult
    func setPlanetaryConfig(_ cfg: PlanetaryCaptureConfigModel) -> Bool {
        guard let data = try? JSONEncoder().encode(cfg),
              let str = String(data: data, encoding: .utf8) else { return false }
        return str.withCString { starstack_planetary_set_config_json(handle, $0) }
    }

    @discardableResult
    func setPlanetaryParams(_ params: PlanetaryProcessParamsModel) -> Bool {
        guard let data = try? JSONEncoder().encode(params),
              let str = String(data: data, encoding: .utf8) else { return false }
        return str.withCString { starstack_planetary_set_params_json(handle, $0) }
    }

    func resetPlanetary() -> PlanetaryTelemetryModel? {
        decodeJSON(starstack_planetary_reset(handle))
    }

    func planetaryTelemetry() -> PlanetaryTelemetryModel? {
        decodeJSON(starstack_planetary_get_telemetry(handle))
    }

    func probePlanetaryBGRA(_ pixelBuffer: CVPixelBuffer) -> PlanetaryTelemetryModel? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let w = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let h = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let bpr = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        return decodeJSON(starstack_planetary_probe_bgra(handle, base, w, h, bpr))
    }

    func pushPlanetaryBGRA(_ pixelBuffer: CVPixelBuffer) -> PlanetaryTelemetryModel? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let w = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let h = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let bpr = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        return decodeJSON(starstack_planetary_push_bgra(handle, base, w, h, bpr))
    }

    func stackPlanetaryBest(keepPercent: Float, drizzle15x: Bool) -> PlanetaryTelemetryModel? {
        decodeJSON(starstack_planetary_stack_best(handle, keepPercent, drizzle15x))
    }

    func autoPlanetaryRGBAlign() -> PlanetaryProcessParamsModel? {
        decodeJSON(starstack_planetary_auto_rgb_align(handle))
    }

    @discardableResult
    func rerenderPlanetaryPreview() -> Bool {
        starstack_planetary_rerender_preview(handle)
    }

    func copyPlanetaryPreviewImage() -> UIImage? {
        let len = starstack_planetary_copy_preview_jpeg(handle, nil, 0)
        guard len > 0 else { return nil }
        var buf = Data(count: Int(len))
        let copied = buf.withUnsafeMutableBytes { raw -> UInt32 in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return starstack_planetary_copy_preview_jpeg(handle, ptr, len)
        }
        guard copied == len else { return nil }
        return UIImage(data: buf)
    }

    func exportPlanetaryPNG16Data() -> Data? {
        let len = starstack_planetary_render_export_png16(handle)
        guard len > 0 else { return nil }
        var buf = Data(count: Int(len))
        let copied = buf.withUnsafeMutableBytes { raw -> UInt32 in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return starstack_planetary_copy_export_png16(handle, ptr, len)
        }
        guard copied == len else { return nil }
        return buf
    }

    // MARK: - Shared Telescope Target-Centering Guider (PHD2 Multi-Star + Planetary)

    @discardableResult
    func setGuiderConfig(_ cfg: GuideConfigModel) -> Bool {
        guard let data = try? JSONEncoder().encode(cfg),
              let str = String(data: data, encoding: .utf8) else { return false }
        return str.withCString { starstack_guider_set_config_json(handle, $0) }
    }

    func startGuiderCalibration() -> GuideTelemetryModel? {
        decodeJSON(starstack_guider_start_calibration(handle))
    }

    func startGuider() -> GuideTelemetryModel? {
        decodeJSON(starstack_guider_start_guiding(handle))
    }

    func stopGuider() -> GuideTelemetryModel? {
        decodeJSON(starstack_guider_stop(handle))
    }

    func recenterGuiderLock() {
        starstack_guider_recenter_lock(handle)
    }

    func guiderTelemetry() -> GuideTelemetryModel? {
        decodeJSON(starstack_guider_get_telemetry(handle))
    }

    func stepGuiderBGRA(_ pixelBuffer: CVPixelBuffer) -> GuideTelemetryModel? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let w = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let h = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let bpr = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        return decodeJSON(starstack_guider_step_bgra(handle, base, w, h, bpr))
    }
}
