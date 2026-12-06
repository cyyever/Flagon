# Toolchain discovery for macOS (pure Command Line Tools + vendored cyyever/llvm-project fork,
# zero Xcode, zero Homebrew LLVM) and FreeBSD (vendored cyyever/llvm-project fork + native x86_64 host).
# Single source of truth: renders ${CMAKE_BINARY_DIR}/BuildEnv.cmake for all `cmake -P` scripts.

find_package(Git REQUIRED)
find_package(PkgConfig)
find_package(Python3 COMPONENTS Interpreter)
find_package(Perl)

set(FLAGON_SCRIPTS_DIR     "${CMAKE_SOURCE_DIR}/scripts")
set(FLAGON_VENDOR_DIR      "${CMAKE_SOURCE_DIR}/vendor")
set(FLAGON_X86_DEPS        "${FLAGON_VENDOR_DIR}/x86-deps")
set(FLAGON_FFMPEG_DIR      "${FLAGON_VENDOR_DIR}/ffmpeg-x86")
set(FLAGON_LLVM_HOST_DIR   "${FLAGON_VENDOR_DIR}/llvm23-host")
set(FLAGON_LLVM_HOST_BIN   "${FLAGON_LLVM_HOST_DIR}/bin")
set(FLAGON_LLVM_HOST_STAMP "${FLAGON_LLVM_HOST_DIR}/.built")
set(FLAGON_LLVM_MINGW_BIN  "${FLAGON_VENDOR_DIR}/llvm-mingw23/bin")

# Unified x86-64-v3 / Haswell ISA baseline shared by macOS Rosetta 2 and FreeBSD x86_64.
set(FLAGON_X86_64_ARCH_FLAGS "-march=x86-64-v3" "-mprefer-vector-width=128")
set(FLAGON_I386_ARCH_FLAGS   "-march=haswell" "-mprefer-vector-width=128" "-mfpmath=sse")
string(JOIN " " FLAGON_X86_64_ARCH_FLAGS_STR ${FLAGON_X86_64_ARCH_FLAGS})
string(JOIN " " FLAGON_I386_ARCH_FLAGS_STR   ${FLAGON_I386_ARCH_FLAGS})

# Unified build-type profile propagated to CMake, Swift, Meson, Autotools, FFmpeg, LLVM, and Wine.
set(FLAGON_CMAKE_SUB_BUILD_TYPE "${CMAKE_BUILD_TYPE}")
if(CMAKE_BUILD_TYPE STREQUAL "Release")
    set(FLAGON_C_OPT_FLAGS         -O2 -DNDEBUG)
    set(FLAGON_SWIFT_OPT_FLAGS     -O -whole-module-optimization)
    set(FLAGON_MESON_BUILDTYPE     "release")
    set(FLAGON_MESON_NDEBUG        "true")
    set(FLAGON_MESON_STRIP         "true")
    set(FLAGON_LLVM_ASSERTIONS     "OFF")
    set(FLAGON_AUTOTOOLS_OPT_FLAGS "-O2 -DNDEBUG")
    set(FLAGON_WINE_UNIX_OPT_FLAGS "-O2 -DNDEBUG")
    set(FLAGON_WINE_PE_OPT_FLAGS   "-O2 -DNDEBUG")
    set(FLAGON_FFMPEG_DEBUG_FLAGS  "--disable-debug --enable-stripping")
    set(FLAGON_STRIP_BINARIES      TRUE)
elseif(CMAKE_BUILD_TYPE STREQUAL "MinSizeRel")
    set(FLAGON_C_OPT_FLAGS         -Os -DNDEBUG)
    set(FLAGON_SWIFT_OPT_FLAGS     -Osize -whole-module-optimization)
    set(FLAGON_MESON_BUILDTYPE     "minsize")
    set(FLAGON_MESON_NDEBUG        "true")
    set(FLAGON_MESON_STRIP         "true")
    set(FLAGON_LLVM_ASSERTIONS     "OFF")
    set(FLAGON_AUTOTOOLS_OPT_FLAGS "-Os -DNDEBUG")
    set(FLAGON_WINE_UNIX_OPT_FLAGS "-Os -DNDEBUG")
    set(FLAGON_WINE_PE_OPT_FLAGS   "-Os -DNDEBUG")
    set(FLAGON_FFMPEG_DEBUG_FLAGS  "--disable-debug --enable-small --enable-stripping")
    set(FLAGON_STRIP_BINARIES      TRUE)
elseif(CMAKE_BUILD_TYPE STREQUAL "RelWithDebInfo")
    set(FLAGON_C_OPT_FLAGS         -O2 -g -DNDEBUG)
    set(FLAGON_SWIFT_OPT_FLAGS     -O -g -whole-module-optimization)
    set(FLAGON_MESON_BUILDTYPE     "debugoptimized")
    set(FLAGON_MESON_NDEBUG        "true")
    set(FLAGON_MESON_STRIP         "false")
    set(FLAGON_LLVM_ASSERTIONS     "OFF")
    set(FLAGON_AUTOTOOLS_OPT_FLAGS "-O2 -g -DNDEBUG")
    set(FLAGON_WINE_UNIX_OPT_FLAGS "-O2 -g -DNDEBUG")
    set(FLAGON_WINE_PE_OPT_FLAGS   "-O2 -g -DNDEBUG")
    set(FLAGON_FFMPEG_DEBUG_FLAGS  "--enable-debug=2 --disable-stripping")
    set(FLAGON_STRIP_BINARIES      FALSE)
else()
    set(FLAGON_C_OPT_FLAGS         -O0 -g)
    set(FLAGON_SWIFT_OPT_FLAGS     -Onone -g)
    set(FLAGON_MESON_BUILDTYPE     "debug")
    set(FLAGON_MESON_NDEBUG        "false")
    set(FLAGON_MESON_STRIP         "false")
    set(FLAGON_LLVM_ASSERTIONS     "ON")
    set(FLAGON_AUTOTOOLS_OPT_FLAGS "-O0 -g")
    set(FLAGON_WINE_UNIX_OPT_FLAGS "-O0 -g")
    set(FLAGON_WINE_PE_OPT_FLAGS   "-O0 -g")
    set(FLAGON_FFMPEG_DEBUG_FLAGS  "--enable-debug=3 --disable-stripping")
    set(FLAGON_STRIP_BINARIES      FALSE)
endif()

if(FLAGON_IS_MACOS)
    set(FLAGON_INSTALL_DIR "$ENV{HOME}/Library/Application Support/dev.cyyever.Flagon/Libraries")

    find_program(_flagon_brew_exe NAMES brew PATHS /opt/homebrew/bin /usr/local/bin)
    if(_flagon_brew_exe)
        execute_process(
            COMMAND "${_flagon_brew_exe}" --prefix
            OUTPUT_VARIABLE FLAGON_BREW_PREFIX
            OUTPUT_STRIP_TRAILING_WHITESPACE
        )
    elseif(IS_DIRECTORY "/opt/homebrew")
        set(FLAGON_BREW_PREFIX "/opt/homebrew")
    else()
        set(FLAGON_BREW_PREFIX "/usr/local")
    endif()

    # --- macOS SDK (prefer Command Line Tools directly, never require Xcode.app) ---
    set(_clt_sdk "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk")
    if(IS_DIRECTORY "${_clt_sdk}/usr/include")
        get_filename_component(FLAGON_MACOS_SDK "${_clt_sdk}" REALPATH)
    else()
        execute_process(
            COMMAND /usr/bin/xcrun --show-sdk-path
            OUTPUT_VARIABLE FLAGON_MACOS_SDK
            OUTPUT_STRIP_TRAILING_WHITESPACE
            RESULT_VARIABLE _sdk_rc
        )
        if(NOT _sdk_rc EQUAL 0 OR NOT IS_DIRECTORY "${FLAGON_MACOS_SDK}/usr/include")
            message(FATAL_ERROR "macOS SDK not found. Install Command Line Tools: xcode-select --install")
        endif()
    endif()
    message(STATUS "macOS SDK (CLT): ${FLAGON_MACOS_SDK}")

    # SwiftUI on macOS 27.2 SDK requires libSwiftUIMacros.dylib which Apple currently omits
    # from Command Line Tools. Prefer CLT's MacOSX26.sdk for Swift when libSwiftUIMacros is
    # absent from CLT so building Flagon.app stays 100% Xcode-free.
    set(FLAGON_SWIFT_SDK "${FLAGON_MACOS_SDK}")
    set(FLAGON_SWIFT_DEPLOYMENT_TARGET "${FLAGON_MACOS_DEPLOYMENT_TARGET}")
    set(FLAGON_SWIFT_PLUGIN_FLAGS "")
    if(EXISTS "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib")
        set(FLAGON_SWIFT_PLUGIN_FLAGS "-plugin-path" "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins")
    elseif(IS_DIRECTORY "/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk/usr/include")
        get_filename_component(FLAGON_SWIFT_SDK "/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk" REALPATH)
        set(FLAGON_SWIFT_DEPLOYMENT_TARGET "26.0")
    endif()
    message(STATUS "Swift SDK (CLT): ${FLAGON_SWIFT_SDK} (target macOS ${FLAGON_SWIFT_DEPLOYMENT_TARGET})")

    find_program(FLAGON_SWIFTC
        NAMES swiftc
        PATHS /Library/Developer/CommandLineTools/usr/bin /usr/bin
        NO_DEFAULT_PATH
    )
    if(NOT FLAGON_SWIFTC)
        find_program(FLAGON_SWIFTC NAMES swiftc REQUIRED)
    endif()
    message(STATUS "Swift compiler:  ${FLAGON_SWIFTC}")

    find_program(FLAGON_PLUTIL          NAMES plutil   PATHS /usr/bin REQUIRED)
    find_program(FLAGON_CODESIGN        NAMES codesign PATHS /usr/bin REQUIRED)
    find_program(FLAGON_AR              NAMES ar       PATHS /Library/Developer/CommandLineTools/usr/bin /usr/bin REQUIRED)
    find_program(FLAGON_MAKE_EXECUTABLE NAMES make     PATHS /Library/Developer/CommandLineTools/usr/bin /usr/bin REQUIRED)

    # Bootstrap compiler for building vendor/llvm23-host from vendor/llvm-project (CLT only, zero Homebrew LLVM).
    find_program(FLAGON_BOOTSTRAP_CC  NAMES clang   PATHS /Library/Developer/CommandLineTools/usr/bin /usr/bin NO_DEFAULT_PATH REQUIRED)
    find_program(FLAGON_BOOTSTRAP_CXX NAMES clang++ PATHS /Library/Developer/CommandLineTools/usr/bin /usr/bin NO_DEFAULT_PATH REQUIRED)

    set(FLAGON_CLANG23   "${FLAGON_LLVM_HOST_BIN}/clang")
    set(FLAGON_CLANGXX23 "${FLAGON_LLVM_HOST_BIN}/clang++")
    set(FLAGON_LLVM_HOST_READY FALSE)
    if(EXISTS "${FLAGON_LLVM_HOST_STAMP}" AND EXISTS "${FLAGON_CLANG23}" AND EXISTS "${FLAGON_CLANGXX23}")
        set(FLAGON_LLVM_HOST_READY TRUE)
        message(STATUS "Clang 23 (fork): ${FLAGON_CLANG23}")
    else()
        message(STATUS "Clang 23 (fork): not yet built at ${FLAGON_LLVM_HOST_DIR} — bootstrap mode enabled (run target 'llvm-host')")
    endif()

    set(FLAGON_CLANG23_WRAPPER_DIR "${CMAKE_SOURCE_DIR}/build/clang23-macos-bin")
    file(MAKE_DIRECTORY "${FLAGON_CLANG23_WRAPPER_DIR}")

    function(_flagon_write_clang_wrapper name tool arch)
        set(_dst "${FLAGON_CLANG23_WRAPPER_DIR}/${name}")
        set(_content "#!/bin/sh\nexec \"${tool}\" -arch ${arch} -mmacosx-version-min=${FLAGON_MACOS_DEPLOYMENT_TARGET} -isysroot \"${FLAGON_MACOS_SDK}\" -ftrivial-auto-var-init=zero -Qunused-arguments \"$@\"\n")
        set(_existing "")
        if(EXISTS "${_dst}")
            file(READ "${_dst}" _existing)
        endif()
        if(NOT _existing STREQUAL _content)
            file(WRITE "${_dst}" "${_content}")
            file(CHMOD "${_dst}" PERMISSIONS OWNER_READ OWNER_WRITE OWNER_EXECUTE GROUP_READ GROUP_EXECUTE WORLD_READ WORLD_EXECUTE)
        endif()
    endfunction()

    _flagon_write_clang_wrapper(clang23-macos-x86_64   "${FLAGON_CLANG23}"   x86_64)
    _flagon_write_clang_wrapper(clangxx23-macos-x86_64 "${FLAGON_CLANGXX23}" x86_64)
    _flagon_write_clang_wrapper(clang23-macos-arm64    "${FLAGON_CLANG23}"   arm64)
    _flagon_write_clang_wrapper(clangxx23-macos-arm64  "${FLAGON_CLANGXX23}" arm64)

    set(FLAGON_X86_CC    "${FLAGON_CLANG23_WRAPPER_DIR}/clang23-macos-x86_64")
    set(FLAGON_X86_CXX   "${FLAGON_CLANG23_WRAPPER_DIR}/clangxx23-macos-x86_64")
    set(FLAGON_ARM64_CC  "${FLAGON_CLANG23_WRAPPER_DIR}/clang23-macos-arm64")
    set(FLAGON_ARM64_CXX "${FLAGON_CLANG23_WRAPPER_DIR}/clangxx23-macos-arm64")
    set(FLAGON_HOST_CXX  "${FLAGON_ARM64_CXX}")

    if(FLAGON_LLVM_HOST_READY)
        # Configure native CMake C/C++ toolchain to match Flagon.app's host ABI (arm64 + Swift SDK).
        set(CMAKE_C_COMPILER            "${FLAGON_CLANG23}" CACHE FILEPATH "Flagon host C compiler" FORCE)
        set(CMAKE_CXX_COMPILER          "${FLAGON_CLANGXX23}" CACHE FILEPATH "Flagon host C++ compiler" FORCE)
        set(CMAKE_OSX_ARCHITECTURES     "arm64" CACHE STRING "Flagon host macOS architecture" FORCE)
        set(CMAKE_OSX_DEPLOYMENT_TARGET "${FLAGON_SWIFT_DEPLOYMENT_TARGET}" CACHE STRING "Flagon host deployment target" FORCE)
        set(CMAKE_OSX_SYSROOT           "${FLAGON_SWIFT_SDK}" CACHE PATH "Flagon host macOS SDK" FORCE)
    endif()
    # Keep CMake package discovery 100% Xcode-free (prefer Command Line Tools SDK).
    list(APPEND CMAKE_IGNORE_PREFIX_PATH "/Applications/Xcode.app")
    list(PREPEND CMAKE_PREFIX_PATH "${FLAGON_SWIFT_SDK}/usr")
else()
    # FreeBSD native x86_64 host
    set(FLAGON_INSTALL_DIR "$ENV{HOME}/.local/share/flagon/Libraries")
    set(FLAGON_BREW_PREFIX "/usr/local")
    set(FLAGON_MACOS_DEPLOYMENT_TARGET "")
    set(FLAGON_MACOS_SDK "")
    set(FLAGON_SWIFT_DEPLOYMENT_TARGET "")
    set(FLAGON_SWIFT_SDK "")
    set(FLAGON_CLANG23_WRAPPER_DIR "")
    find_program(FLAGON_AR              NAMES ar                  REQUIRED)
    find_program(FLAGON_MAKE_EXECUTABLE NAMES gmake make          REQUIRED)
    find_program(FLAGON_BOOTSTRAP_CC    NAMES cc clang            REQUIRED)
    find_program(FLAGON_BOOTSTRAP_CXX   NAMES c++ clang++         REQUIRED)
    set(FLAGON_X86_CC  "${FLAGON_LLVM_HOST_BIN}/clang")
    set(FLAGON_X86_CXX "${FLAGON_LLVM_HOST_BIN}/clang++")
    set(FLAGON_HOST_CXX "${FLAGON_X86_CXX}")
    set(FLAGON_LLVM_HOST_READY FALSE)
    if(EXISTS "${FLAGON_LLVM_HOST_STAMP}" AND EXISTS "${FLAGON_X86_CC}" AND EXISTS "${FLAGON_X86_CXX}")
        set(FLAGON_LLVM_HOST_READY TRUE)
        set(CMAKE_C_COMPILER   "${FLAGON_X86_CC}"  CACHE FILEPATH "Flagon host C compiler" FORCE)
        set(CMAKE_CXX_COMPILER "${FLAGON_X86_CXX}" CACHE FILEPATH "Flagon host C++ compiler" FORCE)
    endif()
endif()

# ccache discovery (official CMAKE_*_COMPILER_LAUNCHER for native targets + env for sub-builds)
set(FLAGON_USE_CCACHE FALSE)
if(FLAGON_CCACHE AND NOT "$ENV{CCACHE_DISABLE}" STREQUAL "1" AND NOT "$ENV{FLAGON_CCACHE}" STREQUAL "0" AND NOT "$ENV{WHISKY_CCACHE}" STREQUAL "0")
    find_program(FLAGON_CCACHE_PROGRAM NAMES ccache PATHS "${FLAGON_BREW_PREFIX}/bin" /usr/bin)
    if(FLAGON_CCACHE_PROGRAM)
        set(FLAGON_USE_CCACHE TRUE)
        set(CMAKE_C_COMPILER_LAUNCHER   "${FLAGON_CCACHE_PROGRAM}")
        set(CMAKE_CXX_COMPILER_LAUNCHER "${FLAGON_CCACHE_PROGRAM}")
    endif()
endif()

if(FLAGON_USE_CCACHE)
    set(_ccache_val "1")
else()
    set(_ccache_val "0")
endif()

set(FLAGON_BUILD_ENV_FILE "${CMAKE_BINARY_DIR}/BuildEnv.cmake")
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/BuildEnv.cmake.in"
    "${FLAGON_BUILD_ENV_FILE}"
    @ONLY
)

set(FLAGON_SCRIPT_ARGS
    "-DFLAGON_BUILD_ENV_FILE=${FLAGON_BUILD_ENV_FILE}"
    "-DFLAGON_BUILD_JOBS=${FLAGON_BUILD_JOBS}"
    "-DFLAGON_BUILD_TYPE=${CMAKE_BUILD_TYPE}"
)

# Pass both FLAGON_* and legacy WHISKY_* env vars (llvm-mingw wrapper scripts read WHISKY_CCACHE).
set(FLAGON_BUILD_ENV
    ${CMAKE_COMMAND} -E env
    "FLAGON_BUILD_JOBS=${FLAGON_BUILD_JOBS}"
    "WHISKY_BUILD_JOBS=${FLAGON_BUILD_JOBS}"
    "FLAGON_CCACHE=${_ccache_val}"
    "WHISKY_CCACHE=${_ccache_val}"
)
if(FLAGON_IS_MACOS)
    list(APPEND FLAGON_BUILD_ENV
        "MACOSX_DEPLOYMENT_TARGET=${FLAGON_MACOS_DEPLOYMENT_TARGET}"
        "SDKROOT=${FLAGON_MACOS_SDK}"
    )
endif()
