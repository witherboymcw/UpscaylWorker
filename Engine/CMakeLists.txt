cmake_minimum_required(VERSION 3.24)

project(UpscaylNative LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(NCNN_VULKAN ON CACHE BOOL "" FORCE)
set(NCNN_VULKAN_ONLINE_SPIRV OFF CACHE BOOL "" FORCE)
set(NCNN_OPENMP OFF CACHE BOOL "" FORCE)
set(NCNN_INSTALL_SDK OFF CACHE BOOL "" FORCE)
set(NCNN_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(NCNN_BUILD_BENCHMARK OFF CACHE BOOL "" FORCE)
set(NCNN_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(NCNN_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(NCNN_PYTHON OFF CACHE BOOL "" FORCE)
set(NCNN_SYSTEM_GLSLANG OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_ANIM_UTILS OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_CWEBP OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_DWEBP OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_GIF2WEBP OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_IMG2WEBP OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_VWEBP OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_WEBPINFO OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_WEBPMUX OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_EXTRAS OFF CACHE BOOL "" FORCE)
set(WEBP_BUILD_WEBP_JS OFF CACHE BOOL "" FORCE)

set(UPSCAYL_SOURCE "${CMAKE_CURRENT_SOURCE_DIR}/ThirdParty/upscayl-ncnn/src")
set(NCNN_SOURCE "${UPSCAYL_SOURCE}/ncnn")
set(WEBP_SOURCE "${UPSCAYL_SOURCE}/libwebp")

if(NOT EXISTS "${NCNN_SOURCE}/CMakeLists.txt" OR NOT EXISTS "${WEBP_SOURCE}/CMakeLists.txt")
    message(FATAL_ERROR "Run Scripts/build-engine.sh to fetch the pinned upstream submodules.")
endif()

find_package(Vulkan REQUIRED)
find_program(GLSLANGVALIDATOR_EXECUTABLE NAMES glslangValidator REQUIRED)

add_subdirectory("${NCNN_SOURCE}" "${CMAKE_CURRENT_BINARY_DIR}/ncnn")
add_subdirectory("${WEBP_SOURCE}" "${CMAKE_CURRENT_BINARY_DIR}/webp")

set(SHADER_HEADERS)
function(upscayl_compile_shader SHADER)
    get_filename_component(SHADER_NAME "${SHADER}" NAME_WE)
    set(SHADER_PATH "${UPSCAYL_SOURCE}/${SHADER}")
    foreach(VARIANT IN ITEMS default fp16s int8s)
        if(VARIANT STREQUAL "default")
            set(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/${SHADER_NAME}.spv.hex.h")
        else()
            set(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/${SHADER_NAME}_${VARIANT}.spv.hex.h")
        endif()
        set(DEFINES)
        if(VARIANT STREQUAL "fp16s")
            list(APPEND DEFINES -DNCNN_fp16_storage=1)
        elseif(VARIANT STREQUAL "int8s")
            list(APPEND DEFINES -DNCNN_fp16_storage=1 -DNCNN_int8_storage=1)
        endif()
        add_custom_command(
            OUTPUT "${OUTPUT}"
            COMMAND "${GLSLANGVALIDATOR_EXECUTABLE}" ${DEFINES} -V -s -x -o "${OUTPUT}" "${SHADER_PATH}"
            DEPENDS "${SHADER_PATH}"
            VERBATIM
        )
        list(APPEND SHADER_HEADERS "${OUTPUT}")
    endforeach()
    set(SHADER_HEADERS "${SHADER_HEADERS}" PARENT_SCOPE)
endfunction()

upscayl_compile_shader(realesrgan_preproc.comp)
upscayl_compile_shader(realesrgan_postproc.comp)
upscayl_compile_shader(realesrgan_preproc_tta.comp)
upscayl_compile_shader(realesrgan_postproc_tta.comp)

add_custom_target(upscayl_shaders DEPENDS ${SHADER_HEADERS})
add_library(UpscaylNative STATIC
    Sources/UpscaylNative/UpscaylNative.cpp
    "${UPSCAYL_SOURCE}/realesrgan.cpp"
)
add_dependencies(UpscaylNative upscayl_shaders)
target_include_directories(UpscaylNative
    PUBLIC Sources/UpscaylNative/include
    PRIVATE
        "${UPSCAYL_SOURCE}"
        "${CMAKE_CURRENT_BINARY_DIR}"
        "${NCNN_SOURCE}/src"
        "${WEBP_SOURCE}/src"
)
target_link_libraries(UpscaylNative PUBLIC ncnn webp ${Vulkan_LIBRARY})

if(APPLE)
    foreach(FRAMEWORK IN ITEMS
        Foundation
        CoreFoundation
        CoreGraphics
        Metal
        QuartzCore
        IOSurface
        CoreVideo
    )
        target_link_libraries(UpscaylNative PUBLIC "-framework ${FRAMEWORK}")
    endforeach()
endif()
