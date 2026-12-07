# Proton (proton-wine), DXVK (D3D8/D3D9), and Mullion (macOS Metal D3D10/11/12/DXGI).

set(FLAGON_WINE_SRC   "${FLAGON_VENDOR_DIR}/proton-wine")
set(FLAGON_WINE_STAMP "${FLAGON_VENDOR_DIR}/.proton-installed")
set(_cmake_scripts    "${CMAKE_SOURCE_DIR}/cmake/scripts")

add_custom_command(
    OUTPUT "${FLAGON_WINE_STAMP}"
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${FLAGON_SCRIPT_ARGS}
            -P "${_cmake_scripts}/BuildProton.cmake"
    COMMAND ${CMAKE_COMMAND} -E touch "${FLAGON_WINE_STAMP}"
    DEPENDS
        "${FLAGON_MEDIA_LIB}"
        "${FLAGON_WMQUEUE_I386_LIB}"
        "${FLAGON_WMQUEUE_X86_64_LIB}"
        "${FLAGON_X87JIT_DLL}"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building and installing Proton x86_64 + wineserver (${CMAKE_BUILD_TYPE})"
    USES_TERMINAL
)
add_custom_target(proton DEPENDS "${FLAGON_WINE_STAMP}")
add_dependencies(proton ensure-x86-deps ensure-ffmpeg ensure-llvm-mingw)
_flagon_ensure_target(proton "${FLAGON_WINE_STAMP}")

add_custom_target(clean-proton
    COMMAND ${CMAKE_COMMAND} -E rm -rf "${FLAGON_WINE_SRC}/build" "${FLAGON_WINE_STAMP}"
    COMMENT "Removing Proton Wine build tree and stamp (keeps installed Wine)"
)

# --- DXVK (D3D8/D3D9 on Vulkan: KosmicKrisp on macOS, native Mesa on FreeBSD) ---
add_custom_target(dxvk
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${FLAGON_SCRIPT_ARGS}
            -P "${_cmake_scripts}/BuildDxvk.cmake"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building and installing DXVK (d3d8/d3d9 win32 + win64, ${CMAKE_BUILD_TYPE})"
    USES_TERMINAL
)
add_dependencies(dxvk ensure-proton ensure-llvm-mingw)

# --- Mullion (macOS Metal D3D10/D3D11/D3D12/DXGI backend) ---
if(FLAGON_IS_MACOS)
    add_custom_target(mullion
        COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${FLAGON_SCRIPT_ARGS}
                -P "${_cmake_scripts}/BuildMullion.cmake"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Building and installing Mullion Direct3D builtins (${CMAKE_BUILD_TYPE})"
        USES_TERMINAL
    )
    add_dependencies(mullion ensure-proton ensure-llvm-mingw ensure-llvm-x86)
endif()

# --- Submodules (top-level only: never pull Mullion's 3.5 GB tests/engines/unity-graphics) ---
add_custom_target(submodule
    COMMAND "${GIT_EXECUTABLE}" -C "${CMAKE_SOURCE_DIR}" submodule update --init
    COMMENT "Initializing top-level git submodules (non-recursive)"
    USES_TERMINAL
)
