add_library(aurora_core STATIC
        lib/aurora.cpp
        lib/input.cpp
        lib/window.cpp
        lib/logging.cpp
        lib/system_info.cpp
        lib/system_info.hpp
)
add_library(aurora::core ALIAS aurora_core)
set_target_properties(aurora_core PROPERTIES FOLDER "aurora")

target_compile_definitions(aurora_core PUBLIC AURORA TARGET_PC)
target_include_directories(aurora_core PUBLIC include)
target_link_libraries(aurora_core PUBLIC fmt::fmt ${AURORA_SDL3_TARGET} xxhash)
target_link_libraries(aurora_core PRIVATE absl::btree absl::flat_hash_map sqlite3 TracyClient)
if (AURORA_ENABLE_GX AND AURORA_CACHE_USE_ZSTD)
    target_compile_definitions(aurora_core PRIVATE AURORA_CACHE_USE_ZSTD)
    target_link_libraries(aurora_core PRIVATE libzstd_static)
endif ()

if (CMAKE_SYSTEM_NAME STREQUAL Windows)
    # stuff for fetching system info.
    target_link_libraries(aurora_core PRIVATE ntdll dxgi advapi32 user32)
elseif (APPLE)
    target_sources(aurora_core PRIVATE lib/system_info_mac.mm)
endif ()

if (AURORA_ENABLE_GX)
    target_sources(aurora_core PRIVATE lib/imgui.cpp lib/stereo_overlay.cpp)
    target_link_libraries(aurora_core PUBLIC imgui)
endif ()

if (AURORA_ENABLE_GX)
    target_compile_definitions(aurora_core PUBLIC AURORA_ENABLE_GX WEBGPU_DAWN)
    target_sources(aurora_core PRIVATE lib/webgpu/gpu.cpp lib/webgpu/gpu_cache.cpp lib/dawn/BackendBinding.cpp)
    # The translation unit supplies C ABI fallback stubs when Dawn D3D12 is
    # unavailable. Keep those symbols linkable on every Windows GX build so an
    # OpenXR-enabled runtime can fail back to desktop mode at runtime instead
    # of producing unresolved interop references.
    if (CMAKE_SYSTEM_NAME STREQUAL Windows)
        target_sources(aurora_core PRIVATE lib/webgpu/d3d12_interop.cpp lib/webgpu/vulkan_win32_interop.cpp)
    endif ()
    # Android/Vulkan counterpart: the AHardwareBuffer stereo bridge. The file
    # compiles to C ABI stubs on every other platform so the runtime's OpenXR
    # integration links everywhere.
    target_sources(aurora_core PRIVATE lib/webgpu/vulkan_interop.cpp)
    # Direct presentation on the Quest: the eyes drawn into the OpenXR swapchain images on Dawn's
    # own device, through the Vulkan entry points of a Dawn built with Aurora's patches; the value
    # is the package's ABI version (include/aurora/dawn_vulkan_abi.h). Stubs elsewhere.
    target_sources(aurora_core PRIVATE lib/webgpu/vulkan_direct_interop.cpp)
    if (AURORA_DAWN_VULKAN_ABI)
        target_compile_definitions(aurora_core PRIVATE AURORA_DAWN_VULKAN=${AURORA_DAWN_VULKAN_ABI})
    endif ()
    # Apple/Metal counterpart for the Apple Vision Pro build: the IOSurface
    # stereo bridge (aurora/metal_interop.h). Stubs off Apple or without the
    # Dawn Metal backend.
    target_sources(aurora_core PRIVATE lib/webgpu/metal_interop.cpp)
    target_link_libraries(aurora_core PRIVATE dawn::webgpu_dawn)
    # Fragment density maps for foveated eye rendering, from a Dawn built with Aurora's patches; the
    # value is the package's ABI version (include/aurora/dawn_fdm_abi.h).
    target_sources(aurora_core PRIVATE lib/webgpu/fdm.cpp)
    if (AURORA_DAWN_FDM_ABI)
        target_compile_definitions(aurora_core PRIVATE AURORA_DAWN_FDM=${AURORA_DAWN_FDM_ABI})
    endif ()
    # Rasterization rate maps for the Apple Vision Pro's foveated eyes, from a Dawn built with
    # Aurora's Metal patch; the value is the package's ABI version (include/aurora/dawn_rrm_abi.h).
    # Stubs elsewhere.
    target_sources(aurora_core PRIVATE lib/webgpu/rrm.cpp)
    if (AURORA_DAWN_RRM_ABI)
        target_compile_definitions(aurora_core PRIVATE AURORA_DAWN_RRM=${AURORA_DAWN_RRM_ABI})
    endif ()
    if (APPLE AND DAWN_ENABLE_METAL)
        find_library(AURORA_METALFX_FRAMEWORK MetalFX)
    endif ()
    # MetalFX upscales the flat window on macOS. visionOS presents through the OpenXR eyes and
    # its SDK has MetalFX but not the IOSurface umbrella header metalfx.mm imports, so it takes
    # the stub (the F10 bar then shows the option as unavailable).
    if (APPLE AND DAWN_ENABLE_METAL AND AURORA_METALFX_FRAMEWORK
        AND NOT CMAKE_SYSTEM_NAME STREQUAL "visionOS")
        target_sources(aurora_core PRIVATE lib/webgpu/metalfx.mm)
        set_source_files_properties(lib/webgpu/metalfx.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
        target_link_options(aurora_core PUBLIC "LINKER:-weak_framework,MetalFX")
        target_link_libraries(aurora_core PRIVATE "-framework IOSurface")
    else ()
        target_sources(aurora_core PRIVATE lib/webgpu/metalfx_stub.cpp)
    endif ()
    if (DAWN_ENABLE_VULKAN)
        target_compile_definitions(aurora_core PRIVATE DAWN_ENABLE_BACKEND_VULKAN)
    endif ()
    if (DAWN_ENABLE_METAL)
        target_compile_definitions(aurora_core PRIVATE DAWN_ENABLE_BACKEND_METAL)
        target_sources(aurora_core PRIVATE lib/dawn/MetalBinding.mm)
        set_source_files_properties(lib/dawn/MetalBinding.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
        target_link_options(aurora_core PUBLIC
            "LINKER:-weak_framework,Metal"
            "LINKER:-U,_OBJC_CLASS_$_MTLLogStateDescriptor")
        # metal_interop.cpp retains IOSurfaces and MTLSharedEvents through CoreFoundation.
        target_link_libraries(aurora_core PUBLIC "-framework IOSurface" "-framework CoreFoundation"
                                                 "-framework QuartzCore")
    endif ()
    if (APPLE AND CMAKE_SYSTEM_NAME STREQUAL "visionOS")
        # MetalBinding.mm makes its own CAMetalLayer there (no UIKit window exists).
        target_compile_definitions(aurora_core PRIVATE AURORA_VISIONOS=1)
    endif ()
    if (DAWN_ENABLE_D3D11)
        target_compile_definitions(aurora_core PRIVATE DAWN_ENABLE_BACKEND_D3D11)
    endif ()
    if (DAWN_ENABLE_D3D12)
        target_compile_definitions(aurora_core PRIVATE DAWN_ENABLE_BACKEND_D3D12)
    endif ()
    if (DAWN_ENABLE_DESKTOP_GL OR DAWN_ENABLE_OPENGLES)
        target_compile_definitions(aurora_core PRIVATE DAWN_ENABLE_BACKEND_OPENGL)
        if (DAWN_ENABLE_DESKTOP_GL)
            target_compile_definitions(aurora_core PRIVATE DAWN_ENABLE_BACKEND_DESKTOP_GL)
        endif ()
        if (DAWN_ENABLE_OPENGLES)
            target_compile_definitions(aurora_core PRIVATE DAWN_ENABLE_BACKEND_OPENGLES)
        endif ()
    endif ()
    if (DAWN_ENABLE_NULL)
        target_compile_definitions(aurora_core PRIVATE DAWN_ENABLE_BACKEND_NULL)
    endif ()
endif ()
