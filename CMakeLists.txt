cmake_minimum_required(VERSION 3.30)

project(Flagon VERSION 1.0.0 LANGUAGES NONE)

set(FLAGON_IS_MACOS   FALSE)
set(FLAGON_IS_FREEBSD FALSE)
if(APPLE)
    set(FLAGON_IS_MACOS TRUE)
elseif(CMAKE_SYSTEM_NAME STREQUAL "FreeBSD")
    set(FLAGON_IS_FREEBSD TRUE)
else()
    message(FATAL_ERROR "Flagon supports macOS and FreeBSD (detected: ${CMAKE_SYSTEM_NAME}).")
endif()

# === Global Options ===
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE "Release" CACHE STRING "Build type (Release, RelWithDebInfo, MinSizeRel, Debug)" FORCE)
endif()
set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS Release RelWithDebInfo MinSizeRel Debug)
if(NOT CMAKE_BUILD_TYPE MATCHES "^(Release|RelWithDebInfo|MinSizeRel|Debug)$")
    message(FATAL_ERROR "Unsupported CMAKE_BUILD_TYPE='${CMAKE_BUILD_TYPE}'. Expected Release, RelWithDebInfo, MinSizeRel, or Debug.")
endif()
message(STATUS "Flagon build type: ${CMAKE_BUILD_TYPE}")

include(ProcessorCount)
ProcessorCount(_flagon_ncpu)
if(NOT _flagon_ncpu OR _flagon_ncpu EQUAL 0)
    set(_flagon_ncpu 1)
endif()

set(FLAGON_BUILD_JOBS "${_flagon_ncpu}" CACHE STRING "Default parallelism for sub-builds and Swift/Wine compilation")
if(FLAGON_IS_MACOS)
    set(FLAGON_MACOS_DEPLOYMENT_TARGET "27.0" CACHE STRING "Minimum macOS deployment target")
endif()
option(FLAGON_CCACHE "Use ccache when available for C/C++ sub-builds" ON)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
set(CMAKE_C_VISIBILITY_PRESET hidden)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)
set(CMAKE_CXX_STANDARD 26)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_CXX_SCAN_FOR_MODULES OFF)

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/cmake")

include(Toolchain)
if(NOT FLAGON_LLVM_HOST_READY)
    include(Dependencies)
    message(STATUS "Bootstrap mode active: build 'llvm-host' then re-run 'cmake --preset default' to enable all targets.")
    return()
endif()
enable_language(C CXX)

find_package(Threads REQUIRED)
find_package(ZLIB REQUIRED)
if(FLAGON_IS_MACOS)
    include(CheckCSourceCompiles)
    set(CMAKE_REQUIRED_FLAGS "-arch x86_64 -isysroot \"${FLAGON_MACOS_SDK}\" -mmacosx-version-min=${FLAGON_MACOS_DEPLOYMENT_TARGET}")
    check_c_source_compiles("int main(void){return 0;}" FLAGON_X86_64_LINK_OK)
    unset(CMAKE_REQUIRED_FLAGS)
    if(NOT FLAGON_X86_64_LINK_OK)
        message(FATAL_ERROR "Fork Clang 23 (${FLAGON_CLANG23}) cannot link x86_64 binaries against ${FLAGON_MACOS_SDK}; update Command Line Tools.")
    endif()
endif()

include(Dependencies)

add_subdirectory(runtime/http)
if(FLAGON_IS_MACOS)
    add_subdirectory(Flagon)
endif()
add_subdirectory(runtime/media)
add_subdirectory(runtime/x87-jit)

include(Proton)
include(Tests)

if(FLAGON_IS_MACOS)
    add_custom_target(all-stack
        DEPENDS install-app proton mullion
        COMMENT "Build and install Flagon.app, Proton Wine, and Mullion"
    )
else()
    add_custom_target(all-stack
        DEPENDS proton dxvk
        COMMENT "Build and install Proton Wine and DXVK"
    )
endif()
