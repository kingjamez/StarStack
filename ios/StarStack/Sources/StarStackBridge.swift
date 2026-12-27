import CoreVideo
import Foundation
import StarStackFFI
import UIKit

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
        gyroRateDegPerSec: Double
    ) -> StackTelemetryModel? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let w = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let h = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let bpr = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        return decodeJSON(starstack_push_light_bgra(handle, base, w, h, bpr, exposureSeconds, gyroRateDegPerSec))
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
