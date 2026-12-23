#define STBI_NO_PSD
#define STBI_NO_TGA
#define STBI_NO_GIF
#define STBI_NO_HDR
#define STBI_NO_PIC
#define STBI_NO_STDIO
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

#define STB_IMAGE_RESIZE2_IMPLEMENTATION
#include "stb_image_resize2.h"

#include "UpscaylNative.h"
#include "realesrgan.h"
#include "webp_image.h"

#include <algorithm>
#include <atomic>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <mutex>
#include <new>
#include <string>

namespace {

std::mutex gpu_instance_mutex;
size_t gpu_instance_references = 0;

bool acquire_gpu_instance()
{
    std::lock_guard<std::mutex> lock(gpu_instance_mutex);
    if (gpu_instance_references == 0 && ncnn::create_gpu_instance() != 0)
        return false;
    ++gpu_instance_references;
    return true;
}

void release_gpu_instance()
{
    std::lock_guard<std::mutex> lock(gpu_instance_mutex);
    if (gpu_instance_references > 0 && --gpu_instance_references == 0)
        ncnn::destroy_gpu_instance();
}

void set_error(char *buffer, size_t capacity, const std::string &message)
{
    if (!buffer || capacity == 0)
        return;
    std::snprintf(buffer, capacity, "%s", message.c_str());
}

struct PixelBuffer {
    unsigned char *pixels = nullptr;

    ~PixelBuffer()
    {
        if (pixels)
            stbi_image_free(pixels);
    }
};

struct ProgressContext {
    UPNativeEngine *engine;
    UPNativeProgressCallback callback;
    void *callback_context;
};

int is_cancelled(void *context);
void report_progress(float progress, void *context);

struct PngBuffer {
    unsigned char *bytes = nullptr;
    size_t length = 0;
    size_t capacity = 0;
    size_t limit = 0;
    bool allocation_failed = false;

    ~PngBuffer()
    {
        std::free(bytes);
    }

    unsigned char *release()
    {
        unsigned char *result = bytes;
        bytes = nullptr;
        length = 0;
        capacity = 0;
        return result;
    }
};

void append_png(void *context, void *data, int size)
{
    PngBuffer *buffer = static_cast<PngBuffer *>(context);
    if (buffer->allocation_failed || size <= 0)
        return;

    const size_t appended = static_cast<size_t>(size);
    if (appended > SIZE_MAX - buffer->length)
    {
        buffer->allocation_failed = true;
        return;
    }

    const size_t required = buffer->length + appended;
    if (required > buffer->limit)
    {
        buffer->allocation_failed = true;
        return;
    }

    if (required > buffer->capacity)
    {
        size_t new_capacity = std::max(required, buffer->capacity ? buffer->capacity * 2 : size_t(4096));
        if (new_capacity < required)
            new_capacity = required;
        void *allocation = std::realloc(buffer->bytes, new_capacity);
        if (!allocation)
        {
            buffer->allocation_failed = true;
            return;
        }
        buffer->bytes = static_cast<unsigned char *>(allocation);
        buffer->capacity = new_capacity;
    }
    std::memcpy(buffer->bytes + buffer->length, data, appended);
    buffer->length = required;
}

} // namespace

struct UPNativeEngine {
    std::unique_ptr<RealESRGAN> model;
    std::atomic<bool> cancelled{false};
    std::mutex process_mutex;
    int gpu_id = -1;
    int tile_size = 64;
    bool owns_gpu_instance = false;
};

namespace {

int is_cancelled(void *context)
{
    const ProgressContext *progress = static_cast<const ProgressContext *>(context);
    return progress->engine->cancelled.load(std::memory_order_relaxed) ? 1 : 0;
}

void report_progress(float progress, void *context)
{
    ProgressContext *state = static_cast<ProgressContext *>(context);
    if (state->callback)
        state->callback(progress * 0.95f, state->callback_context);
}

bool decode_image(
    const char *path,
    PixelBuffer &decoded,
    int &width,
    int &height,
    int &channels,
    std::string &error
)
{
    constexpr size_t maximum_encoded_input = 64u * 1024u * 1024u;
    constexpr size_t maximum_decoded_input = 64u * 1024u * 1024u;
    std::ifstream input(path, std::ios::binary);
    if (!input)
    {
        error = "could not open the input image";
        return false;
    }

    input.seekg(0, std::ios::end);
    const std::streamoff encoded_size = input.tellg();
    if (encoded_size <= 0)
    {
        error = "the input file is empty";
        return false;
    }
    if (static_cast<unsigned long long>(encoded_size) > maximum_encoded_input ||
        encoded_size > INT_MAX)
    {
        error = "the encoded input exceeds the 64 MiB safety limit";
        return false;
    }

    std::unique_ptr<unsigned char, decltype(&std::free)> file_data(
        static_cast<unsigned char *>(std::malloc(static_cast<size_t>(encoded_size))),
        std::free
    );
    if (!file_data)
    {
        error = "not enough memory to read the input image";
        return false;
    }
    input.seekg(0, std::ios::beg);
    input.read(
        reinterpret_cast<char *>(file_data.get()),
        encoded_size
    );
    if (!input)
    {
        error = "could not read the complete input image";
        return false;
    }

    WebPBitstreamFeatures webp_features;
    const VP8StatusCode webp_status = WebPGetFeatures(
        file_data.get(),
        static_cast<size_t>(encoded_size),
        &webp_features
    );
    if (webp_status == VP8_STATUS_OK)
    {
        width = webp_features.width;
        height = webp_features.height;
        channels = webp_features.has_alpha ? 4 : 3;
        if (width <= 0 || height <= 0 ||
            static_cast<size_t>(width) > maximum_decoded_input /
                (static_cast<size_t>(height) * static_cast<size_t>(channels)))
        {
            error = "the decoded WebP exceeds the 64 MiB safety limit";
            return false;
        }
        decoded.pixels = webp_load(
            file_data.get(),
            static_cast<int>(encoded_size),
            &width,
            &height,
            &channels
        );
        if (!decoded.pixels)
        {
            error = "the WebP decoder rejected the image";
            return false;
        }
    }

    if (!decoded.pixels)
    {
        int source_channels = 0;
        if (!stbi_info_from_memory(
                file_data.get(),
                static_cast<int>(encoded_size),
                &width,
                &height,
                &source_channels) ||
            width <= 0 || height <= 0 ||
            source_channels < 1 || source_channels > 4)
        {
            const char *reason = stbi_failure_reason();
            error = reason ? reason : "unsupported or corrupted image";
            return false;
        }
        const int output_channels = source_channels == 1 ? 3 :
            (source_channels == 2 ? 4 : source_channels);
        if (static_cast<size_t>(width) > maximum_decoded_input /
                (static_cast<size_t>(height) * static_cast<size_t>(output_channels)))
        {
            error = "the decoded image exceeds the 64 MiB safety limit";
            return false;
        }
        decoded.pixels = stbi_load_from_memory(
            file_data.get(),
            static_cast<int>(encoded_size),
            &width,
            &height,
            &channels,
            output_channels
        );
        if (!decoded.pixels)
        {
            const char *reason = stbi_failure_reason();
            error = reason ? reason : "unsupported or corrupted image";
            return false;
        }

        channels = output_channels;
    }

    if (width <= 0 || height <= 0 || (channels != 3 && channels != 4))
    {
        error = "the decoded image has invalid dimensions or channel count";
        return false;
    }
    if (width > INT_MAX / 4 || height > INT_MAX / 4)
    {
        error = "the 4x output dimensions exceed the supported image limits";
        return false;
    }
    return true;
}

} // namespace

extern "C" UPNativeEngine *up_native_create(
    const char *param_path,
    const char *model_path,
    int device,
    int tile_size,
    char *error_message,
    size_t error_capacity
)
{
    if (!param_path || !model_path)
    {
        set_error(error_message, error_capacity, "model paths are missing");
        return nullptr;
    }
    if (device != UP_NATIVE_DEVICE_AUTOMATIC &&
        device != UP_NATIVE_DEVICE_GPU &&
        device != UP_NATIVE_DEVICE_CPU)
    {
        set_error(error_message, error_capacity, "unknown device selection");
        return nullptr;
    }
    if (tile_size != 0 && tile_size != 64 && tile_size != 128 &&
        tile_size != 256 && tile_size != 512)
    {
        set_error(error_message, error_capacity, "unsupported tile size");
        return nullptr;
    }
    if (device == UP_NATIVE_DEVICE_CPU)
    {
        set_error(error_message, error_capacity, "this build does not include the NCNN CPU backend");
        return nullptr;
    }

    if (!acquire_gpu_instance())
    {
        set_error(error_message, error_capacity, "MoltenVK could not initialize a Vulkan instance");
        return nullptr;
    }

    const int gpu_count = ncnn::get_gpu_count();
    if (gpu_count <= 0)
    {
        release_gpu_instance();
        set_error(error_message, error_capacity, "no Vulkan-compatible Metal GPU was found");
        return nullptr;
    }

    int gpu_id = ncnn::get_default_gpu_index();
    if (gpu_id < 0 || gpu_id >= gpu_count)
        gpu_id = 0;

    std::unique_ptr<UPNativeEngine> engine(new (std::nothrow) UPNativeEngine());
    if (!engine)
    {
        release_gpu_instance();
        set_error(error_message, error_capacity, "not enough memory to create the inference engine");
        return nullptr;
    }
    engine->owns_gpu_instance = true;
    engine->gpu_id = gpu_id;
    engine->tile_size = tile_size == 0 ? 64 : tile_size;
    engine->model.reset(new (std::nothrow) RealESRGAN(gpu_id));
    if (!engine->model)
    {
        release_gpu_instance();
        set_error(error_message, error_capacity, "not enough memory to create the NCNN model");
        return nullptr;
    }

    engine->model->scale = 4;
    engine->model->tilesize = engine->tile_size;
    engine->model->prepadding = 10;

    const int load_status = engine->model->load(param_path, model_path);
    if (load_status != 0)
    {
        engine.reset();
        release_gpu_instance();
        set_error(
            error_message,
            error_capacity,
            "could not load digital-art-4x.param/bin (NCNN status " +
                std::to_string(load_status) + ")"
        );
        return nullptr;
    }

    engine->cancelled.store(false, std::memory_order_relaxed);
    return engine.release();
}

extern "C" int up_native_get_info(
    UPNativeEngine *engine,
    char *device_name,
    size_t device_name_capacity,
    char *backend_name,
    size_t backend_name_capacity,
    int *supports_gpu,
    int *supports_cpu,
    char *error_message,
    size_t error_capacity
)
{
    if (!engine || !engine->model)
    {
        set_error(error_message, error_capacity, "the inference engine is not initialized");
        return -1;
    }

    const ncnn::GpuInfo &info = ncnn::get_gpu_info(engine->gpu_id);
    set_error(device_name, device_name_capacity, info.device_name());
    set_error(backend_name, backend_name_capacity, "NCNN Vulkan via MoltenVK/Metal");
    if (supports_gpu)
        *supports_gpu = 1;
    if (supports_cpu)
        *supports_cpu = 0;
    return 0;
}

extern "C" int up_native_process_png(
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
)
{
    if (png_bytes)
        *png_bytes = nullptr;
    if (png_length)
        *png_length = 0;
    if (!engine || !engine->model || !input_path || !png_bytes ||
        !png_length || !output_width || !output_height)
    {
        set_error(error_message, error_capacity, "inference arguments are incomplete");
        return -1;
    }
    if (output_scale != 2 && output_scale != 4)
    {
        set_error(error_message, error_capacity, "output scale must be 2 or 4");
        return -1;
    }
    if (tile_size != 0 && tile_size != 64 && tile_size != 128 &&
        tile_size != 256 && tile_size != 512)
    {
        set_error(error_message, error_capacity, "unsupported tile size");
        return -1;
    }

    std::lock_guard<std::mutex> process_lock(engine->process_mutex);

    PixelBuffer input;
    int width = 0;
    int height = 0;
    int channels = 0;
    std::string decode_error;
    if (!decode_image(input_path, input, width, height, channels, decode_error))
    {
        set_error(error_message, error_capacity, decode_error);
        return -1;
    }

    constexpr size_t maximum_output_bytes = 256u * 1024u * 1024u;
    const size_t full_output_width = static_cast<size_t>(width) * 4;
    const size_t full_output_height = static_cast<size_t>(height) * 4;
    if (full_output_width > maximum_output_bytes / static_cast<size_t>(channels) ||
        full_output_height > maximum_output_bytes /
            (full_output_width * static_cast<size_t>(channels)))
    {
        set_error(error_message, error_capacity, "the full 4x output exceeds the 256 MiB safety limit");
        return -1;
    }

    ncnn::Mat input_image(width, height, input.pixels, static_cast<size_t>(channels), channels);
    ncnn::Mat output_image(width * 4, height * 4, static_cast<size_t>(channels), channels);
    if (output_image.empty())
    {
        set_error(error_message, error_capacity, "not enough memory for the 4x output image");
        return -1;
    }

    ProgressContext progress_state{engine, progress_callback, progress_context};
    engine->model->tilesize = tile_size == 0 ? engine->tile_size : tile_size;
    const int process_status = engine->model->process(
        input_image,
        output_image,
        is_cancelled,
        &progress_state,
        report_progress,
        &progress_state
    );
    if (process_status == UP_NATIVE_CANCELLED ||
        engine->cancelled.load(std::memory_order_relaxed))
    {
        set_error(error_message, error_capacity, "upscaling was cancelled");
        return UP_NATIVE_CANCELLED;
    }
    if (process_status != 0 || output_image.empty())
    {
        set_error(error_message, error_capacity, "NCNN failed to produce an output image");
        return -1;
    }

    const int scaled_width = width * output_scale;
    const int scaled_height = height * output_scale;
    const unsigned char *pixels = static_cast<const unsigned char *>(output_image.data);
    std::unique_ptr<unsigned char, decltype(&std::free)> resized_pixels(nullptr, std::free);
    if (output_scale == 2)
    {
        const size_t resized_size =
            static_cast<size_t>(scaled_width) *
            static_cast<size_t>(scaled_height) *
            static_cast<size_t>(channels);
        resized_pixels.reset(static_cast<unsigned char *>(std::malloc(resized_size)));
        if (!resized_pixels)
        {
            set_error(error_message, error_capacity, "not enough memory for the 2x output image");
            return -1;
        }
        if (!stbir_resize_uint8_srgb(
                pixels,
                width * 4,
                height * 4,
                0,
                resized_pixels.get(),
                scaled_width,
                scaled_height,
                0,
                static_cast<stbir_pixel_layout>(channels)))
        {
            set_error(error_message, error_capacity, "the upstream 4x-to-2x resize failed");
            return -1;
        }
        pixels = resized_pixels.get();
    }

    if (engine->cancelled.load(std::memory_order_relaxed))
    {
        set_error(error_message, error_capacity, "upscaling was cancelled");
        return UP_NATIVE_CANCELLED;
    }

    PngBuffer png;
    png.limit = maximum_output_bytes + 1024u * 1024u;
    stbi_write_png_compression_level = 9;
    const int write_status = stbi_write_png_to_func(
        append_png,
        &png,
        scaled_width,
        scaled_height,
        channels,
        pixels,
        0
    );
    if (write_status == 0 || png.allocation_failed || png.length == 0)
    {
        set_error(error_message, error_capacity, "the upstream PNG encoder failed");
        return -1;
    }
    if (engine->cancelled.load(std::memory_order_relaxed))
    {
        set_error(error_message, error_capacity, "upscaling was cancelled");
        return UP_NATIVE_CANCELLED;
    }
    if (progress_callback)
    {
        progress_callback(1.0, progress_context);
        if (engine->cancelled.load(std::memory_order_relaxed))
        {
            set_error(error_message, error_capacity, "upscaling was cancelled");
            return UP_NATIVE_CANCELLED;
        }
    }

    *png_length = png.length;
    *png_bytes = png.release();
    *output_width = scaled_width;
    *output_height = scaled_height;
    return 0;
}

extern "C" void up_native_cancel(UPNativeEngine *engine)
{
    if (engine)
        engine->cancelled.store(true, std::memory_order_relaxed);
}

extern "C" void up_native_clear_cancel(UPNativeEngine *engine)
{
    if (engine)
        engine->cancelled.store(false, std::memory_order_relaxed);
}

extern "C" void up_native_free_buffer(void *buffer)
{
    std::free(buffer);
}

extern "C" void up_native_destroy(UPNativeEngine *engine)
{
    if (!engine)
        return;
    const bool owns_gpu_instance = engine->owns_gpu_instance;
    engine->model.reset();
    delete engine;
    if (owns_gpu_instance)
        release_gpu_instance();
}
