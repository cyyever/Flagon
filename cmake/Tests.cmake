# CTest, test-only Vulkan Validation Layers, and verification targets (included only when FLAGON_BUILD_TESTS=ON).
#
# Run by dependency or tier:
#   cmake --preset test && cmake --build --preset tests
#   ctest --preset default -L host         # fast host-only tests (no Wine/GPU)
#   ctest --preset default -L runtime      # Flagon native C++26 runtime units
#   ctest --preset default -L mullion      # Mullion host sanitizers + D3D12/D3D11VA GPU
#   ctest --preset default -L dxvk         # DXVK host sanitizers + bug repro
#   ctest --preset default -L proton       # Proton Wine contracts + sanitizers
#   ctest --preset default -L kosmickrisp  # KosmicKrisp Vulkan ICD + VVL tests

include(CTest)

function(_flagon_add_test name labels)
    cmake_parse_arguments(ARG "" "WORKING_DIRECTORY" "COMMAND" ${ARGN})
    set(_wd "${CMAKE_SOURCE_DIR}")
    if(ARG_WORKING_DIRECTORY)
        set(_wd "${ARG_WORKING_DIRECTORY}")
    endif()
    add_test(NAME "${name}" COMMAND ${ARG_COMMAND} WORKING_DIRECTORY "${_wd}")
    set_tests_properties("${name}" PROPERTIES LABELS "${labels}")
    if(FLAGON_MACOS_SDK)
        set_tests_properties("${name}" PROPERTIES ENVIRONMENT "SDKROOT=${FLAGON_MACOS_SDK}")
    endif()
endfunction()

# --- Test-only Vulkan Validation Layers (x86_64 Khronos VVL for KosmicKrisp/Vulkan tests) ---
set(FLAGON_VVL_DIR   "${FLAGON_VENDOR_DIR}/vulkan-validation")
set(FLAGON_VVL_STAMP "${FLAGON_VVL_DIR}/.built")
set(_vvl_deps        "${_ep_root}/vvl/deps")
set(_vvl_stage       "${_ep_root}/vvl/stage")
string(JOIN " " _vvl_link_policy ${FLAGON_NATIVE_LINK_OPTIONS})
set(_vvl_cmake_common
    "-DCMAKE_BUILD_TYPE=${FLAGON_CMAKE_SUB_BUILD_TYPE}"
    "-DCMAKE_C_COMPILER=${FLAGON_X86_CC}"
    "-DCMAKE_CXX_COMPILER=${FLAGON_X86_CXX}"
    -DCMAKE_OSX_ARCHITECTURES=x86_64
    "-DCMAKE_OSX_DEPLOYMENT_TARGET=${FLAGON_MACOS_DEPLOYMENT_TARGET}"
    "-DCMAKE_C_VISIBILITY_PRESET=${CMAKE_C_VISIBILITY_PRESET}"
    "-DCMAKE_CXX_VISIBILITY_PRESET=${CMAKE_CXX_VISIBILITY_PRESET}"
    "-DCMAKE_VISIBILITY_INLINES_HIDDEN=${CMAKE_VISIBILITY_INLINES_HIDDEN}"
    "-DCMAKE_C_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR}"
    "-DCMAKE_CXX_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR}"
    "-DCMAKE_PREFIX_PATH=${_vvl_deps};${FLAGON_X86_DEPS}"
    "-DCMAKE_FIND_ROOT_PATH=${_vvl_deps};${FLAGON_X86_DEPS}"
    ${_ep_ccache_cmake_args}
)

ExternalProject_Add(ep_vvl_vul
    PREFIX "${_ep_root}/vvl/vul"
    DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    TLS_VERIFY ON
    URL "https://codeload.github.com/KhronosGroup/Vulkan-Utility-Libraries/tar.gz/refs/tags/${_VULKAN_VER}"
    URL_HASH "SHA256=${_VUL_SHA}"
    DOWNLOAD_NAME "Vulkan-Utility-Libraries-${_VULKAN_VER}.tar.gz"
    DEPENDS ensure-x86-deps
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS ${_vvl_cmake_common} "-DCMAKE_INSTALL_PREFIX=${_vvl_deps}"
        -DUPDATE_DEPS=OFF -DBUILD_TESTS=OFF -DBUILD_WERROR=OFF
    BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
    EXCLUDE_FROM_ALL TRUE
)

ExternalProject_Add(ep_vvl_spirv_headers
    PREFIX "${_ep_root}/vvl/spirv-headers"
    DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    TLS_VERIFY ON
    URL "https://codeload.github.com/KhronosGroup/SPIRV-Headers/tar.gz/refs/tags/${_VULKAN_VER}"
    URL_HASH "SHA256=${_SPIRV_HEADERS_SHA}"
    DOWNLOAD_NAME "SPIRV-Headers-${_VULKAN_VER}.tar.gz"
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS ${_vvl_cmake_common} "-DCMAKE_INSTALL_PREFIX=${_vvl_deps}" -DSPIRV_HEADERS_ENABLE_TESTS=OFF
    BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
    EXCLUDE_FROM_ALL TRUE
)

ExternalProject_Add(ep_vvl_spirv_tools
    PREFIX "${_ep_root}/vvl/spirv-tools"
    DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    TLS_VERIFY ON
    URL "https://codeload.github.com/KhronosGroup/SPIRV-Tools/tar.gz/refs/tags/${_VULKAN_VER}"
    URL_HASH "SHA256=${_SPIRV_TOOLS_SHA}"
    DOWNLOAD_NAME "SPIRV-Tools-${_VULKAN_VER}.tar.gz"
    DEPENDS ep_vvl_spirv_headers
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS ${_vvl_cmake_common} "-DCMAKE_INSTALL_PREFIX=${_vvl_deps}"
        -DBUILD_SHARED_LIBS=OFF
        "-DSPIRV-Headers_SOURCE_DIR=${_ep_root}/vvl/spirv-headers/src/ep_vvl_spirv_headers"
        -DSPIRV_SKIP_TESTS=ON -DSPIRV_SKIP_EXECUTABLES=ON -DSPIRV_WERROR=OFF -DSPIRV_TOOLS_BUILD_STATIC=ON
    BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
    EXCLUDE_FROM_ALL TRUE
)

ExternalProject_Add(ep_vvl_layers
    PREFIX "${_ep_root}/vvl/layers"
    DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    TLS_VERIFY ON
    URL "https://codeload.github.com/KhronosGroup/Vulkan-ValidationLayers/tar.gz/refs/tags/${_VULKAN_VER}"
    URL_HASH "SHA256=${_VVL_SHA}"
    DOWNLOAD_NAME "Vulkan-ValidationLayers-${_VULKAN_VER}.tar.gz"
    DEPENDS ensure-x86-deps ep_vvl_vul ep_vvl_spirv_tools
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS ${_vvl_cmake_common} "-DCMAKE_INSTALL_PREFIX=${_vvl_stage}"
        "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-headerpad_max_install_names ${_vvl_link_policy}"
        -DUPDATE_DEPS=OFF -DBUILD_TESTS=OFF -DBUILD_WERROR=OFF -DUSE_MIMALLOC=OFF -DVVL_CODEGEN=OFF
    BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
    EXCLUDE_FROM_ALL TRUE
)
ExternalProject_Add_Step(ep_vvl_layers stage
    COMMAND "${CMAKE_COMMAND}" -DMODE=stage_vvl
        "-DSTAGE_DIR=${_vvl_stage}" "-DOUT_DIR=${FLAGON_VVL_DIR}"
        -P "${_post_step_script}"
    DEPENDEES install
)
add_custom_target(vulkan-validation DEPENDS ep_vvl_layers)
_flagon_ensure_target(vulkan-validation "${FLAGON_VVL_STAMP}")

# --- runtime (Flagon native C++26 libraries) ---
_flagon_add_test(flagon_media_unit "runtime;host"
    WORKING_DIRECTORY "${CMAKE_BINARY_DIR}"
    COMMAND /usr/bin/arch -x86_64 "${FLAGON_MEDIA_TEST_BIN}")
_flagon_add_test(flagon_http_unit "runtime;host"
    COMMAND $<TARGET_FILE:test_http>)
# Preserve caller symbolizer/suppression options while enforcing leak checks.
# ASan's common flags are read from these three variables in this order; a
# conflicting inherited LSAN_OPTIONS/UBSAN_OPTIONS must not silently disable it.
set_tests_properties(flagon_media_unit flagon_http_unit
    PROPERTIES ENVIRONMENT_MODIFICATION
    "ASAN_OPTIONS=string_append::detect_leaks=1:leak_check_at_exit=1:exitcode=77:halt_on_error=1;LSAN_OPTIONS=string_prepend:suppressions=${CMAKE_SOURCE_DIR}/tests/lsan-darwin.supp:;LSAN_OPTIONS=string_append::detect_leaks=1:leak_check_at_exit=1:exitcode=77;UBSAN_OPTIONS=string_append::detect_leaks=1:leak_check_at_exit=1:exitcode=77:halt_on_error=1")

# --- proton (Wine contracts, sanitizers, loadorder) ---
_flagon_add_test(build_policy "host;bundle"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tests/build-policy-test.py")
_flagon_add_test(proton_build_policy "proton;host"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tests/proton-build-policy-test.py")
_flagon_add_test(meson_build_policy "host;bundle"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tests/meson-build-policy-test.py")
_flagon_add_test(package_stripping "host;bundle"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tests/package-stripping.py"
        --cmake "${CMAKE_COMMAND}" --llvm-bin "${FLAGON_LLVM_HOST_BIN}"
        --native-strip "${FLAGON_NATIVE_STRIP_EXECUTABLE}")
_flagon_add_test(pe_import_closure "proton;installed;bundle"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/cmake/scripts/VerifyPEImports.py")
_flagon_add_test(pe_import_closure_fixtures "host;bundle"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tests/pe-import-closure-test.py")
_flagon_add_test(msi_dialog_dpi "proton;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/msi-dialog-dpi-test.sh")
set_tests_properties(msi_dialog_dpi PROPERTIES TIMEOUT 600)
_flagon_add_test(build_codegen_functions "proton;host"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tests/build-codegen-functions-test.py")
_flagon_add_test(env_contract "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/env-contract-test.sh")
_flagon_add_test(dxvk_host_sanitizers "dxvk;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/dxvk-host-sanitizers.sh")
_flagon_add_test(mesa_lru_allocation "kosmickrisp;host"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/mesa-lru-allocation-test.py")
_flagon_add_test(dxvk_bug_repro "dxvk;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/dxvk-bug-repro.sh")
_flagon_add_test(msync_host_sanitizers "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/msync-host-sanitizers.sh")
_flagon_add_test(wineserver_gui_reap_host_sanitizers "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/wineserver-gui-reap-host-sanitizers.sh")
_flagon_add_test(proton_races_host_sanitizers "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/proton-races-host-sanitizers.sh")
_flagon_add_test(proton_tidy_bugs_host_sanitizers "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/proton-tidy-bugs-host-sanitizers.sh")
_flagon_add_test(winemac_host_sanitizers "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/winemac-host-sanitizers.sh")
_flagon_add_test(winemac_quit "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/winemac-quit-test.sh")
_flagon_add_test(win32u_host_font_cache "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/win32u-host-font-cache-test.sh")
_flagon_add_test(wine_shm_rpc_abi "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/wine-shm-rpc-abi.sh")
_flagon_add_test(wine_pem_import "proton;host"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/wine-pem-import-test.py")
_flagon_add_test(winhttp_cookie "proton;host"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/winhttp-cookie-test.py")
_flagon_add_test(wine_tiff_encoder "proton;host"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/wine-tiff-encoder-test.py")
_flagon_add_test(native_wineserver_cache "proton;host"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/native-wineserver-cache-test.py")
_flagon_add_test(proton_configure_cache "proton;host"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/proton-configure-cache-test.py")
_flagon_add_test(steam_d3dcompiler "proton;host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/steam-d3dcompiler-test.py")
_flagon_add_test(steam_d3dcompiler_runtime "proton;installed"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/steam-d3dcompiler-runtime-test.py")
_flagon_add_test(dsound_enumeration "proton;installed"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/dsound-enumeration-test.py")
set_tests_properties(dsound_enumeration PROPERTIES TIMEOUT 420)
_flagon_add_test(build_codegen_contract "proton;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/build-codegen-contract-test.sh")
_flagon_add_test(proton_ntdll_sync "proton;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/proton-ntdll-sync-test.sh")
_flagon_add_test(proton_ncrypt "proton;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/proton-ncrypt-test.sh")
_flagon_add_test(wineserver_gui_reap_live "proton;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/wineserver-gui-reap-live-test.sh")
_flagon_add_test(winemac_dock_reopen "proton;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/winemac-dock-reopen-test.sh")
_flagon_add_test(winemac_cross_process_cursor "proton;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/winemac-cross-process-cursor-test.sh")
_flagon_add_test(ws2_nla_lookup "proton;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/ws2-nla-lookup-test.sh")
_flagon_add_test(cross_process_dxgi_present "mullion;proton;gpu;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/cross-process-dxgi-present-test.sh")
_flagon_add_test(wmvcore_media "proton;installed"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tests/wmvcore-media-test.py")
set_tests_properties(wmvcore_media PROPERTIES TIMEOUT 420)
_flagon_add_test(loadorder_builtins "proton;installed"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/loadorder/run.sh")
_flagon_add_test(bundle_relocation "installed;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/bundle-relocation-test.py")
set_tests_properties(bundle_relocation PROPERTIES TIMEOUT 480)
_flagon_add_test(app_runtime "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/app-runtime-test.py"
        --swiftc "${FLAGON_SWIFTC}" --sdk "${FLAGON_SWIFT_SDK}")
_flagon_add_test(app_launcher_wrapper "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/app-launcher-wrapper-test.py"
        --swiftc "${FLAGON_SWIFTC}" --sdk "${FLAGON_SWIFT_SDK}")
_flagon_add_test(app_install "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/app-install-test.py")
_flagon_add_test(wine_processes "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/wine-processes-test.py"
        --swiftc "${FLAGON_SWIFTC}" --sdk "${FLAGON_SWIFT_SDK}")
_flagon_add_test(steam_reaper "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/steam-reaper-test.py"
        --swiftc "${FLAGON_SWIFTC}" --sdk "${FLAGON_SWIFT_SDK}")
_flagon_add_test(bottle_storage "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/bottle-storage-test.py"
        --swiftc "${FLAGON_SWIFTC}" --sdk "${FLAGON_SWIFT_SDK}")
_flagon_add_test(process_stream "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/process-stream-test.py"
    --swiftc "${FLAGON_SWIFTC}" --sdk "${FLAGON_SWIFT_SDK}")
_flagon_add_test(launch_coordinator "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/launch-coordinator-test.py"
    --swiftc "${FLAGON_SWIFTC}" --sdk "${FLAGON_SWIFT_SDK}")
_flagon_add_test(program_launch "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/program-launch-test.py"
    --swiftc "${FLAGON_SWIFTC}" --sdk "${FLAGON_SWIFT_SDK}")
_flagon_add_test(app_termination "host;bundle"
    COMMAND /usr/bin/python3 "${CMAKE_SOURCE_DIR}/tests/app-termination-test.py"
    --swiftc "${FLAGON_SWIFTC}" --sdk "${FLAGON_SWIFT_SDK}")
_flagon_add_test(license_bundle "host"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tests/license-bundle-test.py")

# --- mullion (D3D10/11/12/DXGI/D3D11VA -> Metal) ---
_flagon_add_test(mullion_host_sanitizers "mullion;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/mullion-host-sanitizers.sh")
_flagon_add_test(mullion_d3d12_gpu "mullion;gpu"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/d3d12/run.sh")
_flagon_add_test(mullion_d3d11va_vt "mullion;gpu"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/d3d11va/run-bench.sh")

# --- kosmickrisp (Vulkan-on-Metal ICD + optional VVL) ---
_flagon_add_test(kosmickrisp_shader_cache "kosmickrisp;gpu"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/vulkan/shader-cache-test.sh")
_flagon_add_test(kosmickrisp_strip_cull "kosmickrisp;gpu"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/vulkan/strip-cull-test.sh")
_flagon_add_test(kosmickrisp_vulkan_loader "kosmickrisp;gpu"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/vulkan/vulkan-loader-test.sh")

# Convenience per-dependency CMake test targets.
foreach(_label host runtime mullion dxvk proton kosmickrisp)
    add_custom_target(test-${_label}
        COMMAND "${CMAKE_CTEST_COMMAND}" --test-dir "${CMAKE_BINARY_DIR}" --output-on-failure -L "${_label}"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Running CTest suite for label '${_label}'"
        USES_TERMINAL
    )
endforeach()

add_custom_target(check
    COMMAND "${CMAKE_SOURCE_DIR}/tests/run-all.sh"
    DEPENDS flagon-media-tests flagon-http-tests
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Running full Flagon automated regression suite"
    USES_TERMINAL
)

add_custom_target(fuzz
    COMMAND "${CMAKE_SOURCE_DIR}/tests/fuzz/run-fuzz.sh" 30 0
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Running libFuzzer targets (30s each under ASan+UBSan+LSan)"
    USES_TERMINAL
)
