# Shared visibility, dead-code elimination, and distribution policy.
# CMake targets use properties/LINKER options; foreign build systems consume
# the equivalent driver option lists below. Never strip build-tree artifacts.
include_guard(GLOBAL)

set(CMAKE_C_VISIBILITY_PRESET hidden)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

set(FLAGON_NATIVE_COMPILE_OPTIONS -fvisibility=hidden)
set(FLAGON_NATIVE_CXX_COMPILE_OPTIONS -fvisibility-inlines-hidden)
set(FLAGON_PE_COMPILE_OPTIONS -ffunction-sections -fdata-sections -fvisibility=hidden)
set(FLAGON_PE_CXX_COMPILE_OPTIONS -fvisibility-inlines-hidden)

if(CMAKE_SCRIPT_MODE_FILE)
    set(_flagon_policy_build_type "${BUILD_TYPE}")
else()
    set(_flagon_policy_build_type "${CMAKE_BUILD_TYPE}")
endif()
set(FLAGON_NATIVE_LINKER_OPTIONS -dead_strip -dead_strip_dylibs)
set(FLAGON_NATIVE_LINK_OPTIONS "")
set(FLAGON_PE_LINK_OPTIONS "")
set(FLAGON_SWIFT_LINK_OPTIONS "")
if(_flagon_policy_build_type MATCHES "^(Release|RelWithDebInfo|MinSizeRel)$")
    foreach(_option IN LISTS FLAGON_NATIVE_LINKER_OPTIONS)
        list(APPEND FLAGON_NATIVE_LINK_OPTIONS "-Wl,${_option}")
        list(APPEND FLAGON_SWIFT_LINK_OPTIONS -Xlinker "${_option}")
    endforeach()
    set(FLAGON_PE_LINK_OPTIONS -Wl,--gc-sections)
endif()
set(FLAGON_STRIP_BINARIES FALSE)
if(_flagon_policy_build_type MATCHES "^(Release|MinSizeRel)$")
    set(FLAGON_STRIP_BINARIES TRUE)
endif()

# Native first-party targets opt in explicitly. Sanitizer test targets keep
# their debug information and do not call this helper for linker pruning.
function(flagon_target_build_policy target)
    set_target_properties(${target} PROPERTIES
        C_VISIBILITY_PRESET hidden
        CXX_VISIBILITY_PRESET hidden
        VISIBILITY_INLINES_HIDDEN ON)
    get_target_property(_type ${target} TYPE)
    if(_type MATCHES "^(EXECUTABLE|SHARED_LIBRARY|MODULE_LIBRARY)$")
        foreach(_option IN LISTS FLAGON_NATIVE_LINKER_OPTIONS)
            target_link_options(${target} PRIVATE
                "$<$<CONFIG:Release,RelWithDebInfo,MinSizeRel>:LINKER:${_option}>")
        endforeach()
    endif()
endfunction()
