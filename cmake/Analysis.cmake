# Explicit analysis targets are available in the normal product configuration.
# They never run as part of the default build and never apply suggested fixes.
set(FLAGON_TIDY_JOBS 1 CACHE STRING "Maximum concurrent clang-tidy translation units")
foreach(_scope runtime wine mullion dxvk mesa core full)
    add_custom_target(tidy-${_scope}
        COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tests/clang-tidy-scan.py" "${_scope}"
            --build-dir "${CMAKE_BINARY_DIR}" --jobs "${FLAGON_TIDY_JOBS}"
            --output-dir "${CMAKE_BINARY_DIR}/analysis"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Running correctness analysis (${_scope}); compilation databases must already exist"
        USES_TERMINAL
        VERBATIM
    )
endforeach()
add_custom_target(tidy DEPENDS tidy-full)
