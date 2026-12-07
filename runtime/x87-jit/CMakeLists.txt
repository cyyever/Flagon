# Standalone C++26 x87-to-SSE2 translator library exporting a C API (x87-jit.h).
# Built with -std=c++26 -fno-exceptions -fno-rtti so libx87jit-i386-ntdll.a links
# directly into i386 ntdll.dll with zero kernel32 / C++ runtime / separate DLL dependency.

set(_out "${CMAKE_CURRENT_BINARY_DIR}")

set(FLAGON_X87JIT_NTDLL_LIB "${_out}/libx87jit-i386-ntdll.a" PARENT_SCOPE)
set(FLAGON_X87JIT_I386_LIB  "${_out}/libx87jit-i386.a"       PARENT_SCOPE)

# --- 32-bit Windows PE (i686 llvm-mingw23) static archive for ntdll.dll ---
set(_cxx26_i386
    -std=c++26 ${FLAGON_C_OPT_FLAGS}
    -fno-exceptions -fno-rtti
    -fvisibility=hidden -fvisibility-inlines-hidden
    -Wall -Wextra -Werror
    ${FLAGON_I386_ARCH_FLAGS}
    -ftrivial-auto-var-init=zero -ffunction-sections -fdata-sections
)

set(_ntdll_objs "")
foreach(_src decode block scan)
    set(_obj "${_out}/${_src}-i386-ntdll.o")
    list(APPEND _ntdll_objs "${_obj}")
    add_custom_command(
        OUTPUT "${_obj}"
        COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-clang++" ${_cxx26_i386}
                -DX87JIT_NTDLL_STATIC
                "-I${CMAKE_CURRENT_SOURCE_DIR}"
                -c "${CMAKE_CURRENT_SOURCE_DIR}/${_src}.cpp" -o "${_obj}"
        DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/${_src}.cpp"
            "${CMAKE_CURRENT_SOURCE_DIR}/ir.h"
            "${CMAKE_CURRENT_SOURCE_DIR}/x87-jit.h"
            "${FLAGON_LLVM_MINGW_STAMP}"
        VERBATIM
    )
endforeach()

add_custom_command(
    OUTPUT "${_out}/libx87jit-i386-ntdll.a"
    COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-ar" rcs "${_out}/libx87jit-i386-ntdll.a" ${_ntdll_objs}
    DEPENDS ${_ntdll_objs}
    COMMENT "Archiving libx87jit-i386-ntdll.a (i386 PE C++26, ${CMAKE_BUILD_TYPE})"
    VERBATIM
)

set(_x87_depends "${_out}/libx87jit-i386-ntdll.a")

if(FLAGON_BUILD_TESTS)
    # --- Native host static library (for native tests/fuzzers) ---
    add_library(x87jit_host STATIC EXCLUDE_FROM_ALL
        decode.cpp
        block.cpp
        scan.cpp
    )
    target_include_directories(x87jit_host PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
    target_compile_options(x87jit_host PRIVATE
        -fno-exceptions -fno-rtti -ftrivial-auto-var-init=zero
        -Wall -Wextra -Werror
    )
    set_target_properties(x87jit_host PROPERTIES OUTPUT_NAME x87jit-host)

    # --- Standalone i386 static library for tests/rosetta-x87/run-jit.sh (uses kernel32 VirtualAlloc) ---
    set(_i386_objs "")
    foreach(_src decode jit block scan)
        set(_obj "${_out}/${_src}-i386.o")
        list(APPEND _i386_objs "${_obj}")
        add_custom_command(
            OUTPUT "${_obj}"
            COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-clang++" ${_cxx26_i386}
                    "-I${CMAKE_CURRENT_SOURCE_DIR}"
                    -c "${CMAKE_CURRENT_SOURCE_DIR}/${_src}.cpp" -o "${_obj}"
            DEPENDS
                "${CMAKE_CURRENT_SOURCE_DIR}/${_src}.cpp"
                "${CMAKE_CURRENT_SOURCE_DIR}/ir.h"
                "${CMAKE_CURRENT_SOURCE_DIR}/x87-jit.h"
                "${FLAGON_LLVM_MINGW_STAMP}"
            VERBATIM
        )
    endforeach()

    add_custom_command(
        OUTPUT "${_out}/libx87jit-i386.a"
        COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-ar" rcs "${_out}/libx87jit-i386.a" ${_i386_objs}
        DEPENDS ${_i386_objs}
        VERBATIM
    )
    list(APPEND _x87_depends x87jit_host "${_out}/libx87jit-i386.a")
endif()

add_custom_target(x87-jit DEPENDS ${_x87_depends})
add_dependencies(x87-jit ensure-llvm-mingw)
