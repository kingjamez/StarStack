#ifndef STARSTACK_FFI_H
#define STARSTACK_FFI_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StarStackEngine StarStackEngine;

StarStackEngine *starstack_create(void);
void starstack_destroy(StarStackEngine *engine);
void starstack_string_free(char *ptr);

bool starstack_set_config_json(StarStackEngine *engine, const char *json_str);
bool starstack_set_process_params_json(StarStackEngine *engine, const char *json_str);
char *starstack_auto_stretch(StarStackEngine *engine);

char *starstack_reset_stack(StarStackEngine *engine);
char *starstack_clear_dark(StarStackEngine *engine);
char *starstack_clear_flat(StarStackEngine *engine);
char *starstack_get_telemetry(StarStackEngine *engine);

char *starstack_push_light_bgra(
    StarStackEngine *engine,
    const uint8_t *bgra_ptr,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    double exposure_s,
    double gyro_rate_deg_s
);

char *starstack_push_light_bgra_imu(
    StarStackEngine *engine,
    const uint8_t *bgra_ptr,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    double exposure_s,
    double gyro_rate_deg_s,
    bool has_imu_hint,
    double imu_rot_hint_deg
);

char *starstack_push_light_rgba16(
    StarStackEngine *engine,
    const uint16_t *rgba16_ptr,
    uint32_t width,
    uint32_t height,
    uint32_t row_u16_stride,
    double exposure_s,
    double gyro_rate_deg_s,
    bool has_imu_hint,
    double imu_rot_hint_deg,
    bool is_imported
);

char *starstack_push_dark_bgra(
    StarStackEngine *engine,
    const uint8_t *bgra_ptr,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row
);

char *starstack_push_flat_bgra(
    StarStackEngine *engine,
    const uint8_t *bgra_ptr,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row
);

char *starstack_measure_preview_fwhm_bgra(
    StarStackEngine *engine,
    const uint8_t *bgra_ptr,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row
);

bool starstack_rerender_preview(StarStackEngine *engine);
uint32_t starstack_copy_preview_jpeg(StarStackEngine *engine, uint8_t *out_buf, uint32_t out_cap);

uint32_t starstack_render_export_png16(StarStackEngine *engine);
uint32_t starstack_copy_export_png16(StarStackEngine *engine, uint8_t *out_buf, uint32_t out_cap);

// Planetary / Lunar High-Speed Lucky-Imaging + Wavelet Post-Processing
bool starstack_planetary_set_config_json(StarStackEngine *engine, const char *json_str);
bool starstack_planetary_set_params_json(StarStackEngine *engine, const char *json_str);
char *starstack_planetary_reset(StarStackEngine *engine);
char *starstack_planetary_get_telemetry(StarStackEngine *engine);
char *starstack_planetary_probe_bgra(
    StarStackEngine *engine,
    const uint8_t *bgra_ptr,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row
);
char *starstack_planetary_push_bgra(
    StarStackEngine *engine,
    const uint8_t *bgra_ptr,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row
);
char *starstack_planetary_stack_best(
    StarStackEngine *engine,
    float keep_percent,
    bool drizzle_15x
);
char *starstack_planetary_auto_rgb_align(StarStackEngine *engine);
bool starstack_planetary_rerender_preview(StarStackEngine *engine);
uint32_t starstack_planetary_copy_preview_jpeg(StarStackEngine *engine, uint8_t *out_buf, uint32_t out_cap);
uint32_t starstack_planetary_render_export_png16(StarStackEngine *engine);
uint32_t starstack_planetary_copy_export_png16(StarStackEngine *engine, uint8_t *out_buf, uint32_t out_cap);

// Shared Telescope Target-Centering Guider (PHD2 Multi-Star + Planetary Disk)
bool starstack_guider_set_config_json(StarStackEngine *engine, const char *json_str);
char *starstack_guider_start_calibration(StarStackEngine *engine);
char *starstack_guider_start_guiding(StarStackEngine *engine);
char *starstack_guider_stop(StarStackEngine *engine);
void starstack_guider_recenter_lock(StarStackEngine *engine);
char *starstack_guider_get_telemetry(StarStackEngine *engine);
char *starstack_guider_step_bgra(
    StarStackEngine *engine,
    const uint8_t *bgra_ptr,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row
);

#ifdef __cplusplus
}
#endif

#endif // STARSTACK_FFI_H
