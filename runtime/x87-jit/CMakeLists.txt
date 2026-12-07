# Standalone C++26 x87-to-SSE2 translator library exporting a C API (x87-jit.h).
# Built with -std=c++26 -fno-exceptions -fno-rtti so both the static archive and
# flagon_x87jit.dll link with zero C++ runtime dependency.

set(_out "${CMAKE_CURRENT_BINARY_DIR}")
set(FLAGON_X87JIT_I386_LIB "${_out}/libx87jit-i386.a"  PARENT_SCOPE)
set(FLAGON_X87JIT_DLL      "${_out}/flagon_x87jit.dll" PARENT_SCOPE)

# --- Native host static library (for native tests/fuzzers & compile_commands.json) ---
add_library(x87jit_host STATIC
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

# --- 32-bit Windows PE (i686 llvm-mingw23) archive & DLL ---
set(_cxx26_i386
    -std=c++26 ${FLAGON_C_OPT_FLAGS}
    -fno-exceptions -fno-rtti
    -fvisibility=hidden -fvisibility-inlines-hidden
    -Wall -Wextra -Werror
    ${FLAGON_I386_ARCH_FLAGS}
    -ftrivial-auto-var-init=zero -ffunction-sections -fdata-sections
)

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

set(_x87_strip_cmd "")
if(FLAGON_STRIP_BINARIES)
    set(_x87_strip_cmd COMMAND "${FLAGON_LLVM_MINGW_BIN}/llvm-strip" --strip-unneeded "${_out}/flagon_x87jit.dll")
endif()

add_custom_command(
    OUTPUT "${_out}/flagon_x87jit.dll"
    COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-clang"
            -shared ${FLAGON_C_OPT_FLAGS} -Wl,--kill-at -Wl,--gc-sections
            -o "${_out}/flagon_x87jit.dll"
            ${_i386_objs}
            "${CMAKE_CURRENT_SOURCE_DIR}/flagon_x87jit.def"
            -lkernel32
    ${_x87_strip_cmd}
    DEPENDS ${_i386_objs} "${CMAKE_CURRENT_SOURCE_DIR}/flagon_x87jit.def"
    COMMENT "Linking flagon_x87jit.dll (i386 PE C++26, ${CMAKE_BUILD_TYPE})"
    VERBATIM
)

add_custom_target(x87-jit
    DEPENDS x87jit_host "${_out}/libx87jit-i386.a" "${_out}/flagon_x87jit.dll"
)
add_dependencies(x87-jit ensure-llvm-mingw)
