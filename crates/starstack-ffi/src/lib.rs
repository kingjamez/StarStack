//! C-ABI FFI bridge exposing StarStack's 32-bit float RGB astrophotography stacker to Swift/iOS.

use serde::Serialize;
use starstack_core::{
    guider::{GuideConfig, TelescopeGuider},
    planetary::{PlanetaryCaptureConfig, PlanetaryLuckyEngine, PlanetaryProcessParams},
    process::ProcessParams,
    RgbLiveStacker, StackConfig,
};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::Mutex;

struct EngineState {
    stacker: RgbLiveStacker,
    last_preview_jpeg: Vec<u8>,
    last_export_png16: Vec<u8>,
    planetary: PlanetaryLuckyEngine,
    planetary_preview_jpeg: Vec<u8>,
    planetary_export_png16: Vec<u8>,
    guider: TelescopeGuider,
}

pub struct StarStackEngine {
    inner: Mutex<EngineState>,
}

#[derive(Serialize)]
struct FocusMeasureJson {
    detected_stars: usize,
    median_fwhm_px: Option<f64>,
}

fn to_c_json<T: Serialize>(v: &T) -> *mut c_char {
    match serde_json::to_string(v) {
        Ok(s) => CString::new(s).map(CString::into_raw).unwrap_or(std::ptr::null_mut()),
        Err(_) => std::ptr::null_mut(),
    }
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok()
}

#[no_mangle]
pub unsafe extern "C" fn starstack_create() -> *mut StarStackEngine {
    Box::into_raw(Box::new(StarStackEngine {
        inner: Mutex::new(EngineState {
            stacker: RgbLiveStacker::default(),
            last_preview_jpeg: Vec::new(),
            last_export_png16: Vec::new(),
            planetary: PlanetaryLuckyEngine::default(),
            planetary_preview_jpeg: Vec::new(),
            planetary_export_png16: Vec::new(),
            guider: TelescopeGuider::default(),
        }),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn starstack_destroy(engine: *mut StarStackEngine) {
    if !engine.is_null() {
        drop(Box::from_raw(engine));
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_set_config_json(
    engine: *mut StarStackEngine,
    json_str: *const c_char,
) -> bool {
    if engine.is_null() {
        return false;
    }
    let Some(s) = cstr_to_str(json_str) else {
        return false;
    };
    let Ok(cfg) = serde_json::from_str::<StackConfig>(s) else {
        return false;
    };
    if let Ok(mut guard) = (*engine).inner.lock() {
        guard.stacker.config = cfg;
        true
    } else {
        false
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_set_process_params_json(
    engine: *mut StarStackEngine,
    json_str: *const c_char,
) -> bool {
    if engine.is_null() {
        return false;
    }
    let Some(s) = cstr_to_str(json_str) else {
        return false;
    };
    let Ok(params) = serde_json::from_str::<ProcessParams>(s) else {
        return false;
    };
    if let Ok(mut guard) = (*engine).inner.lock() {
        guard.stacker.params = params;
        true
    } else {
        false
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_auto_stretch(engine: *mut StarStackEngine) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let p = guard.stacker.apply_auto_stretch();
    if let Some(jpg) = guard.stacker.render_preview_jpeg(92) {
        guard.last_preview_jpeg = jpg;
    }
    to_c_json(&p)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_reset_stack(engine: *mut StarStackEngine) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    guard.stacker.reset_stack();
    guard.last_preview_jpeg.clear();
    guard.last_export_png16.clear();
    to_c_json(&guard.stacker.telemetry())
}

#[no_mangle]
pub unsafe extern "C" fn starstack_clear_dark(engine: *mut StarStackEngine) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    guard.stacker.clear_dark();
    to_c_json(&guard.stacker.telemetry())
}

#[no_mangle]
pub unsafe extern "C" fn starstack_clear_flat(engine: *mut StarStackEngine) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    guard.stacker.clear_flat();
    to_c_json(&guard.stacker.telemetry())
}

#[no_mangle]
pub unsafe extern "C" fn starstack_get_telemetry(engine: *mut StarStackEngine) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    to_c_json(&guard.stacker.telemetry())
}

#[no_mangle]
pub unsafe extern "C" fn starstack_push_light_bgra(
    engine: *mut StarStackEngine,
    bgra_ptr: *const u8,
    width: u32,
    height: u32,
    bytes_per_row: u32,
    exposure_s: f64,
    gyro_rate_deg_s: f64,
) -> *mut c_char {
    starstack_push_light_bgra_imu(
        engine,
        bgra_ptr,
        width,
        height,
        bytes_per_row,
        exposure_s,
        gyro_rate_deg_s,
        false,
        0.0,
    )
}

#[no_mangle]
pub unsafe extern "C" fn starstack_push_light_bgra_imu(
    engine: *mut StarStackEngine,
    bgra_ptr: *const u8,
    width: u32,
    height: u32,
    bytes_per_row: u32,
    exposure_s: f64,
    gyro_rate_deg_s: f64,
    has_imu_hint: bool,
    imu_rot_hint_deg: f64,
) -> *mut c_char {
    if engine.is_null() || bgra_ptr.is_null() || width == 0 || height == 0 {
        return std::ptr::null_mut();
    }
    let stride = (bytes_per_row as usize).max((width as usize) * 4);
    let len = stride * (height as usize);
    let slice = std::slice::from_raw_parts(bgra_ptr, len);

    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let hint = if has_imu_hint && imu_rot_hint_deg.is_finite() {
        Some(imu_rot_hint_deg)
    } else {
        None
    };
    let tel = guard.stacker.push_light_bgra_with_imu(
        slice,
        width,
        height,
        bytes_per_row,
        exposure_s,
        gyro_rate_deg_s,
        hint,
    );
    if tel.last_accepted {
        if let Some(jpg) = guard.stacker.render_preview_jpeg(92) {
            guard.last_preview_jpeg = jpg;
        }
    }
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_push_light_rgba16(
    engine: *mut StarStackEngine,
    rgba16_ptr: *const u16,
    width: u32,
    height: u32,
    row_u16_stride: u32,
    exposure_s: f64,
    gyro_rate_deg_s: f64,
    has_imu_hint: bool,
    imu_rot_hint_deg: f64,
    is_imported: bool,
) -> *mut c_char {
    if engine.is_null() || rgba16_ptr.is_null() || width == 0 || height == 0 {
        return std::ptr::null_mut();
    }
    let stride = (row_u16_stride as usize).max((width as usize) * 4);
    let len = stride * (height as usize);
    let slice = std::slice::from_raw_parts(rgba16_ptr, len);

    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let hint = if has_imu_hint && imu_rot_hint_deg.is_finite() {
        Some(imu_rot_hint_deg)
    } else {
        None
    };
    let tel = guard.stacker.push_light_rgba16(
        slice,
        width,
        height,
        row_u16_stride,
        exposure_s,
        gyro_rate_deg_s,
        hint,
        is_imported,
    );
    if tel.last_accepted {
        if let Some(jpg) = guard.stacker.render_preview_jpeg(92) {
            guard.last_preview_jpeg = jpg;
        }
    }
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_push_dark_bgra(
    engine: *mut StarStackEngine,
    bgra_ptr: *const u8,
    width: u32,
    height: u32,
    bytes_per_row: u32,
) -> *mut c_char {
    if engine.is_null() || bgra_ptr.is_null() || width == 0 || height == 0 {
        return std::ptr::null_mut();
    }
    let stride = (bytes_per_row as usize).max((width as usize) * 4);
    let slice = std::slice::from_raw_parts(bgra_ptr, stride * (height as usize));
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard
        .stacker
        .push_dark_bgra(slice, width, height, bytes_per_row);
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_push_flat_bgra(
    engine: *mut StarStackEngine,
    bgra_ptr: *const u8,
    width: u32,
    height: u32,
    bytes_per_row: u32,
) -> *mut c_char {
    if engine.is_null() || bgra_ptr.is_null() || width == 0 || height == 0 {
        return std::ptr::null_mut();
    }
    let stride = (bytes_per_row as usize).max((width as usize) * 4);
    let slice = std::slice::from_raw_parts(bgra_ptr, stride * (height as usize));
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard
        .stacker
        .push_flat_bgra(slice, width, height, bytes_per_row);
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_measure_preview_fwhm_bgra(
    engine: *mut StarStackEngine,
    bgra_ptr: *const u8,
    width: u32,
    height: u32,
    bytes_per_row: u32,
) -> *mut c_char {
    if engine.is_null() || bgra_ptr.is_null() || width == 0 || height == 0 {
        return std::ptr::null_mut();
    }
    let stride = (bytes_per_row as usize).max((width as usize) * 4);
    let slice = std::slice::from_raw_parts(bgra_ptr, stride * (height as usize));
    let Ok(guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let (stars, fwhm) = guard
        .stacker
        .measure_preview_fwhm_bgra(slice, width, height, bytes_per_row);
    to_c_json(&FocusMeasureJson {
        detected_stars: stars,
        median_fwhm_px: fwhm,
    })
}

#[no_mangle]
pub unsafe extern "C" fn starstack_rerender_preview(engine: *mut StarStackEngine) -> bool {
    if engine.is_null() {
        return false;
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return false;
    };
    if let Some(jpg) = guard.stacker.render_preview_jpeg(92) {
        guard.last_preview_jpeg = jpg;
        true
    } else {
        false
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_copy_preview_jpeg(
    engine: *mut StarStackEngine,
    out_buf: *mut u8,
    out_cap: u32,
) -> u32 {
    if engine.is_null() {
        return 0;
    }
    let Ok(guard) = (*engine).inner.lock() else {
        return 0;
    };
    let len = guard.last_preview_jpeg.len() as u32;
    if !out_buf.is_null() && out_cap >= len && len > 0 {
        std::ptr::copy_nonoverlapping(guard.last_preview_jpeg.as_ptr(), out_buf, len as usize);
    }
    len
}

#[no_mangle]
pub unsafe extern "C" fn starstack_render_export_png16(engine: *mut StarStackEngine) -> u32 {
    if engine.is_null() {
        return 0;
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return 0;
    };
    if let Some(png16) = guard.stacker.render_export_png16() {
        let len = png16.len() as u32;
        guard.last_export_png16 = png16;
        len
    } else {
        0
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_copy_export_png16(
    engine: *mut StarStackEngine,
    out_buf: *mut u8,
    out_cap: u32,
) -> u32 {
    if engine.is_null() {
        return 0;
    }
    let Ok(guard) = (*engine).inner.lock() else {
        return 0;
    };
    let len = guard.last_export_png16.len() as u32;
    if !out_buf.is_null() && out_cap >= len && len > 0 {
        std::ptr::copy_nonoverlapping(guard.last_export_png16.as_ptr(), out_buf, len as usize);
    }
    len
}

// MARK: - Planetary / Lunar High-Speed Lucky-Imaging & Wavelets FFI

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_set_config_json(
    engine: *mut StarStackEngine,
    json_str: *const c_char,
) -> bool {
    if engine.is_null() {
        return false;
    }
    let Some(s) = cstr_to_str(json_str) else {
        return false;
    };
    let Ok(cfg) = serde_json::from_str::<PlanetaryCaptureConfig>(s) else {
        return false;
    };
    if let Ok(mut guard) = (*engine).inner.lock() {
        guard.planetary.config = cfg;
        true
    } else {
        false
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_set_params_json(
    engine: *mut StarStackEngine,
    json_str: *const c_char,
) -> bool {
    if engine.is_null() {
        return false;
    }
    let Some(s) = cstr_to_str(json_str) else {
        return false;
    };
    let Ok(params) = serde_json::from_str::<PlanetaryProcessParams>(s) else {
        return false;
    };
    if let Ok(mut guard) = (*engine).inner.lock() {
        guard.planetary.params = params;
        true
    } else {
        false
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_reset(engine: *mut StarStackEngine) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    guard.planetary.reset();
    guard.planetary_preview_jpeg.clear();
    guard.planetary_export_png16.clear();
    let tel = guard.planetary.telemetry();
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_get_telemetry(
    engine: *mut StarStackEngine,
) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard.planetary.telemetry();
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_probe_bgra(
    engine: *mut StarStackEngine,
    bgra_ptr: *const u8,
    width: u32,
    height: u32,
    bytes_per_row: u32,
) -> *mut c_char {
    if engine.is_null() || bgra_ptr.is_null() || width == 0 || height == 0 {
        return std::ptr::null_mut();
    }
    let stride = (bytes_per_row as usize).max((width as usize) * 4);
    let slice = std::slice::from_raw_parts(bgra_ptr, stride * (height as usize));
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard
        .planetary
        .probe_live_bgra(slice, width, height, bytes_per_row);
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_push_bgra(
    engine: *mut StarStackEngine,
    bgra_ptr: *const u8,
    width: u32,
    height: u32,
    bytes_per_row: u32,
) -> *mut c_char {
    if engine.is_null() || bgra_ptr.is_null() || width == 0 || height == 0 {
        return std::ptr::null_mut();
    }
    let stride = (bytes_per_row as usize).max((width as usize) * 4);
    let slice = std::slice::from_raw_parts(bgra_ptr, stride * (height as usize));
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard
        .planetary
        .push_capture_bgra(slice, width, height, bytes_per_row);
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_stack_best(
    engine: *mut StarStackEngine,
    keep_percent: f32,
    drizzle_15x: bool,
) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard
        .planetary
        .stack_best_frames(keep_percent, drizzle_15x);
    if let Some(jpg) = guard.planetary.render_preview_jpeg(94) {
        guard.planetary_preview_jpeg = jpg;
    }
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_auto_rgb_align(
    engine: *mut StarStackEngine,
) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let p = guard.planetary.auto_rgb_align();
    if let Some(jpg) = guard.planetary.render_preview_jpeg(94) {
        guard.planetary_preview_jpeg = jpg;
    }
    to_c_json(&p)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_rerender_preview(
    engine: *mut StarStackEngine,
) -> bool {
    if engine.is_null() {
        return false;
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return false;
    };
    if let Some(jpg) = guard.planetary.render_preview_jpeg(94) {
        guard.planetary_preview_jpeg = jpg;
        true
    } else {
        false
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_copy_preview_jpeg(
    engine: *mut StarStackEngine,
    out_buf: *mut u8,
    out_cap: u32,
) -> u32 {
    if engine.is_null() {
        return 0;
    }
    let Ok(guard) = (*engine).inner.lock() else {
        return 0;
    };
    let len = guard.planetary_preview_jpeg.len() as u32;
    if !out_buf.is_null() && out_cap >= len && len > 0 {
        std::ptr::copy_nonoverlapping(
            guard.planetary_preview_jpeg.as_ptr(),
            out_buf,
            len as usize,
        );
    }
    len
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_render_export_png16(
    engine: *mut StarStackEngine,
) -> u32 {
    if engine.is_null() {
        return 0;
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return 0;
    };
    if let Some(png16) = guard.planetary.render_export_png16() {
        let len = png16.len() as u32;
        guard.planetary_export_png16 = png16;
        len
    } else {
        0
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_planetary_copy_export_png16(
    engine: *mut StarStackEngine,
    out_buf: *mut u8,
    out_cap: u32,
) -> u32 {
    if engine.is_null() {
        return 0;
    }
    let Ok(guard) = (*engine).inner.lock() else {
        return 0;
    };
    let len = guard.planetary_export_png16.len() as u32;
    if !out_buf.is_null() && out_cap >= len && len > 0 {
        std::ptr::copy_nonoverlapping(
            guard.planetary_export_png16.as_ptr(),
            out_buf,
            len as usize,
        );
    }
    len
}

// MARK: - Shared Telescope Target-Centering Guider FFI (PHD2 Multi-Star + Planetary)

#[no_mangle]
pub unsafe extern "C" fn starstack_guider_set_config_json(
    engine: *mut StarStackEngine,
    json_str: *const c_char,
) -> bool {
    if engine.is_null() {
        return false;
    }
    let Some(s) = cstr_to_str(json_str) else {
        return false;
    };
    let Ok(cfg) = serde_json::from_str::<GuideConfig>(s) else {
        return false;
    };
    if let Ok(mut guard) = (*engine).inner.lock() {
        let mode_changed = guard.guider.config.track_mode != cfg.track_mode;
        guard.guider.config = cfg;
        if mode_changed {
            guard.guider.recenter_lock();
        }
        true
    } else {
        false
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_guider_start_calibration(
    engine: *mut StarStackEngine,
) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard.guider.start_calibration();
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_guider_start_guiding(
    engine: *mut StarStackEngine,
) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard.guider.start_guiding();
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_guider_stop(engine: *mut StarStackEngine) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard.guider.stop();
    to_c_json(&tel)
}

#[no_mangle]
pub unsafe extern "C" fn starstack_guider_recenter_lock(engine: *mut StarStackEngine) {
    if engine.is_null() {
        return;
    }
    if let Ok(mut guard) = (*engine).inner.lock() {
        guard.guider.recenter_lock();
    }
}

#[no_mangle]
pub unsafe extern "C" fn starstack_guider_get_telemetry(
    engine: *mut StarStackEngine,
) -> *mut c_char {
    if engine.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    to_c_json(&guard.guider.telemetry())
}

#[no_mangle]
pub unsafe extern "C" fn starstack_guider_step_bgra(
    engine: *mut StarStackEngine,
    bgra_ptr: *const u8,
    width: u32,
    height: u32,
    bytes_per_row: u32,
) -> *mut c_char {
    if engine.is_null() || bgra_ptr.is_null() || width == 0 || height == 0 {
        return std::ptr::null_mut();
    }
    let stride = (bytes_per_row as usize).max((width as usize) * 4);
    let slice = std::slice::from_raw_parts(bgra_ptr, stride * (height as usize));
    let Ok(mut guard) = (*engine).inner.lock() else {
        return std::ptr::null_mut();
    };
    let tel = guard.guider.step_bgra(slice, width, height, bytes_per_row);
    to_c_json(&tel)
}
