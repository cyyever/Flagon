# Proton (proton-wine), DXVK (D3D8/D3D9), and Mullion (macOS Metal D3D10/11/12/DXGI).

set(FLAGON_WINE_SRC   "${FLAGON_VENDOR_DIR}/proton-wine")
set(FLAGON_WINE_STAMP "${FLAGON_INSTALL_DIR}/.proton-built")
set(_cmake_scripts    "${CMAKE_SOURCE_DIR}/cmake/scripts")

# Let Ninja check source timestamps instead of rerunning Wine configure/install
# for every dependent target. Git's index also refreshes this list when tracked
# files are added or removed. Generated protocol headers and the pruned locale
# list are outputs of BuildProton, so they must not invalidate their own build.
execute_process(
    COMMAND "${GIT_EXECUTABLE}" -C "${FLAGON_WINE_SRC}" ls-files
    OUTPUT_VARIABLE _wine_tracked
    OUTPUT_STRIP_TRAILING_WHITESPACE
    COMMAND_ERROR_IS_FATAL ANY
)
string(REPLACE "\n" ";" _wine_tracked "${_wine_tracked}")
list(FILTER _wine_tracked EXCLUDE REGEX "(^|/)tests/")
list(FILTER _wine_tracked EXCLUDE REGEX "^(include/wine/server_protocol\\.h|server/request_handlers\\.h|server/request_trace\\.h|po/Makefile\\.in)$")
list(TRANSFORM _wine_tracked PREPEND "${FLAGON_WINE_SRC}/")
execute_process(
    COMMAND "${GIT_EXECUTABLE}" -C "${FLAGON_WINE_SRC}" rev-parse --absolute-git-dir
    OUTPUT_VARIABLE _wine_git_dir
    OUTPUT_STRIP_TRAILING_WHITESPACE
    COMMAND_ERROR_IS_FATAL ANY
)
set(_wine_git_inputs "${_wine_git_dir}/HEAD" "${_wine_git_dir}/index")
execute_process(
    COMMAND "${GIT_EXECUTABLE}" -C "${FLAGON_WINE_SRC}" symbolic-ref -q HEAD
    OUTPUT_VARIABLE _wine_ref
    OUTPUT_STRIP_TRAILING_WHITESPACE
)
if(_wine_ref AND EXISTS "${_wine_git_dir}/${_wine_ref}")
    list(APPEND _wine_git_inputs "${_wine_git_dir}/${_wine_ref}")
endif()
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${_wine_git_inputs})

# Each preset has its own complete staging tree and configuration stamp.
set(_wine_configuration_check "${CMAKE_BINARY_DIR}/proton-configuration.stamp")
add_custom_target(proton-configuration-check
    COMMAND "${CMAKE_COMMAND}"
        "-DENV_FILE=${FLAGON_BUILD_ENV_FILE}"
        "-DINSTALL_STAMP=${FLAGON_WINE_STAMP}"
        "-DCHECK_STAMP=${_wine_configuration_check}"
        -P "${_cmake_scripts}/CheckProtonConfiguration.cmake"
    BYPRODUCTS "${_wine_configuration_check}"
    COMMENT "Checking staged Proton build configuration"
    VERBATIM
)

add_custom_command(
    OUTPUT "${FLAGON_WINE_STAMP}"
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${FLAGON_SCRIPT_ARGS}
            -P "${_cmake_scripts}/BuildProton.cmake"
    COMMAND ${CMAKE_COMMAND} -E touch "${FLAGON_WINE_STAMP}"
    DEPENDS
        "${_wine_configuration_check}"
        ${_wine_tracked}
        ${_wine_git_inputs}
        "${FLAGON_BUILD_ENV_FILE}"
        "${CMAKE_SOURCE_DIR}/cmake/BuildPolicy.cmake"
        "${_cmake_scripts}/BuildProton.cmake"
        "${_cmake_scripts}/ProtonConfigureCache.py"
        "${_cmake_scripts}/StageProton.cmake"
        "${_cmake_scripts}/BuildWineServer.cmake"
        "${_cmake_scripts}/InstallWine.cmake"
        "${_cmake_scripts}/Common.cmake"
        "${_cmake_scripts}/SignWine.cmake"
        "${FLAGON_X86_DEPS}/lib/libvulkan.a"
        "${FLAGON_FFMPEG_STAMP}"
        "${FLAGON_MEDIA_LIB}"
        "${FLAGON_WMQUEUE_I386_LIB}"
        "${FLAGON_WMQUEUE_X86_64_LIB}"
        "${FLAGON_X87JIT_NTDLL_LIB}"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building and staging Proton x86_64 + wineserver (${CMAKE_BUILD_TYPE})"
    USES_TERMINAL
)
add_custom_target(proton DEPENDS "${FLAGON_WINE_STAMP}")
add_dependencies(proton ensure-x86-deps ensure-ffmpeg ensure-llvm-mingw)
add_custom_target(ensure-proton DEPENDS proton)

add_custom_target(clean-proton
    COMMAND ${CMAKE_COMMAND} -E rm -rf "${FLAGON_WINE_SRC}/build" "${FLAGON_WINE_STAMP}"
    COMMENT "Removing Proton Wine build tree and stamp (keeps staged Wine)"
)

# --- DXVK (D3D8/D3D9 on Vulkan -> KosmicKrisp) ---
add_custom_target(dxvk
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${FLAGON_SCRIPT_ARGS}
            -P "${_cmake_scripts}/BuildDxvk.cmake"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building and installing DXVK (d3d8/d3d9 win32 + win64, ${CMAKE_BUILD_TYPE})"
    USES_TERMINAL
)
add_dependencies(dxvk ensure-proton ensure-llvm-mingw)

# --- Mullion (macOS Metal D3D10/D3D11/D3D12/DXGI backend) ---
add_custom_target(mullion
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${FLAGON_SCRIPT_ARGS}
            -P "${_cmake_scripts}/BuildMullion.cmake"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building and installing Mullion Direct3D builtins (${CMAKE_BUILD_TYPE})"
    USES_TERMINAL
)
add_dependencies(mullion ensure-proton ensure-llvm-mingw ensure-llvm-x86)

# Packaging runs after every overlay, and only updates its stamp if runtime
# content or provenance changed. The GUI assembly depends on that stamp.
set(FLAGON_RUNTIME_BUNDLE "${CMAKE_BINARY_DIR}/runtime-bundle/Game.app")
set(FLAGON_RUNTIME_BUNDLE_STAMP "${CMAKE_BINARY_DIR}/runtime-bundle/runtime.stamp")
add_custom_target(runtime-bundle
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${FLAGON_SCRIPT_ARGS}
        -P "${_cmake_scripts}/PackageRuntime.cmake"
    BYPRODUCTS "${FLAGON_RUNTIME_BUNDLE_STAMP}"
    DEPENDS proton mullion dxvk kosmickrisp
    COMMENT "Packaging the self-contained Wine runtime"
    USES_TERMINAL
    VERBATIM
)

# --- Submodules (top-level only: never pull Mullion's 3.5 GB tests/engines/unity-graphics) ---
add_custom_target(submodule
    COMMAND "${GIT_EXECUTABLE}" -C "${CMAKE_SOURCE_DIR}" submodule update --init
    COMMENT "Initializing top-level git submodules (non-recursive)"
    USES_TERMINAL
)
