#ifndef UPSCAYL_NATIVE_H
#define UPSCAYL_NATIVE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct UPNativeEngine UPNativeEngine;
typedef void (*UPNativeProgressCallback)(double progress, void *context);

enum {
    UP_NATIVE_DEVICE_AUTOMATIC = 0,
    UP_NATIVE_DEVICE_GPU = 1,
    UP_NATIVE_DEVICE_CPU = 2,
    UP_NATIVE_CANCELLED = 2
};

UPNativeEngine *up_native_create(
    const char *param_path,
    const char *model_path,
    int device,
    int tile_size,
    char *error_message,
    size_t error_capacity
);

int up_native_get_info(
    UPNativeEngine *engine,
    char *device_name,
    size_t device_name_capacity,
    char *backend_name,
    size_t backend_name_capacity,
    int *supports_gpu,
    int *supports_cpu,
    char *error_message,
    size_t error_capacity
);

int up_native_process_png(
    UPNativeEngine *engine,
    const char *input_path,
    int output_scale,
    int tile_size,
    UPNativeProgressCallback progress_callback,
    void *progress_context,
    uint8_t **png_bytes,
    size_t *png_length,
    int *output_width,
    int *output_height,
    char *error_message,
    size_t error_capacity
);

void up_native_cancel(UPNativeEngine *engine);
void up_native_clear_cancel(UPNativeEngine *engine);
void up_native_free_buffer(void *buffer);
void up_native_destroy(UPNativeEngine *engine);

#ifdef __cplusplus
}
#endif

#endif
