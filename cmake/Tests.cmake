# CTest & automated verification targets organized by dependency label.
#
# Run by dependency or tier:
#   ctest --preset default -L host         # fast host-only tests (no Wine/GPU)
#   ctest --preset default -L runtime      # Flagon native C++26 runtime units
#   ctest --preset default -L mullion      # Mullion host sanitizers + D3D12/D3D11VA GPU
#   ctest --preset default -L dxvk         # DXVK host sanitizers + bug repro
#   ctest --preset default -L proton       # Proton Wine contracts + sanitizers
#   ctest --preset default -L kosmickrisp  # KosmicKrisp Vulkan ICD tests

include(CTest)

function(_flagon_add_test name labels)
    cmake_parse_arguments(ARG "" "WORKING_DIRECTORY" "COMMAND" ${ARGN})
    set(_wd "${CMAKE_SOURCE_DIR}")
    if(ARG_WORKING_DIRECTORY)
        set(_wd "${ARG_WORKING_DIRECTORY}")
    endif()
    add_test(NAME "${name}" COMMAND ${ARG_COMMAND} WORKING_DIRECTORY "${_wd}")
    set_tests_properties("${name}" PROPERTIES LABELS "${labels}")
    if(FLAGON_IS_MACOS AND FLAGON_MACOS_SDK)
        set_tests_properties("${name}" PROPERTIES ENVIRONMENT "SDKROOT=${FLAGON_MACOS_SDK}")
    endif()
endfunction()

# --- runtime (Flagon native C++26 libraries) ---
if(FLAGON_IS_MACOS)
    _flagon_add_test(flagon_media_unit "runtime;host"
        WORKING_DIRECTORY "${CMAKE_BINARY_DIR}"
        COMMAND /usr/bin/arch -x86_64 "${FLAGON_MEDIA_TEST_BIN}")
else()
    _flagon_add_test(flagon_media_unit "runtime;host"
        WORKING_DIRECTORY "${CMAKE_BINARY_DIR}"
        COMMAND "${FLAGON_MEDIA_TEST_BIN}")
endif()
_flagon_add_test(flagon_wm_queue_unit "runtime;host"
    COMMAND $<TARGET_FILE:test_wm_queue>)
_flagon_add_test(flagon_http_unit "runtime;host"
    COMMAND $<TARGET_FILE:test_http>)

# --- proton (Wine contracts, sanitizers, loadorder) ---
_flagon_add_test(env_contract "proton;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/env-contract-test.sh")
_flagon_add_test(dxvk_host_sanitizers "dxvk;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/dxvk-host-sanitizers.sh")
_flagon_add_test(dxvk_bug_repro "dxvk;host"
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/dxvk-bug-repro.sh")

if(FLAGON_IS_MACOS)
    _flagon_add_test(msync_host_sanitizers "proton;host"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/msync-host-sanitizers.sh")
    _flagon_add_test(winemac_host_sanitizers "proton;host"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/winemac-host-sanitizers.sh")
    _flagon_add_test(wine_shm_rpc_abi "proton;host"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/wine-shm-rpc-abi.sh")
    _flagon_add_test(build_codegen_contract "proton;installed"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/build-codegen-contract-test.sh")
    _flagon_add_test(proton_ntdll_sync "proton;installed"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/proton-ntdll-sync-test.sh")
    _flagon_add_test(loadorder_builtins "proton;installed"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/loadorder/run.sh")

    # --- mullion (D3D10/11/12/DXGI/D3D11VA -> Metal) ---
    _flagon_add_test(mullion_host_sanitizers "mullion;host"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/mullion-host-sanitizers.sh")
    _flagon_add_test(mullion_d3d12_gpu "mullion;gpu"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/d3d12/run.sh")
    _flagon_add_test(mullion_d3d11va_vt "mullion;gpu"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/d3d11va/run-bench.sh")

    # --- kosmickrisp (Vulkan-on-Metal ICD) ---
    _flagon_add_test(kosmickrisp_shader_cache "kosmickrisp;gpu"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/vulkan/shader-cache-test.sh")
    _flagon_add_test(kosmickrisp_strip_cull "kosmickrisp;gpu"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/vulkan/strip-cull-test.sh")
    _flagon_add_test(kosmickrisp_vulkan_loader "kosmickrisp;gpu"
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/vulkan/vulkan-loader-test.sh")
endif()

# Convenience per-dependency CMake test targets.
foreach(_label host runtime mullion dxvk proton kosmickrisp)
    add_custom_target(test-${_label}
        COMMAND "${CMAKE_CTEST_COMMAND}" --test-dir "${CMAKE_BINARY_DIR}" --output-on-failure -L "${_label}"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Running CTest suite for label '${_label}'"
        USES_TERMINAL
    )
endforeach()

add_custom_target(tidy
    COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/scripts/clang-tidy-scan.sh"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Running clang-tidy scan across Flagon C/C++ sources"
    USES_TERMINAL
)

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
