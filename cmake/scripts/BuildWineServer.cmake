# Included by StageProton.cmake with Common.cmake and the Wine paths loaded.
# Retain objects and Ninja's header dependencies between staging passes.
message(STATUS "=== Building native arm64 wineserver (fork Clang 23, ${BUILD_JOBS} job(s)) ===")
set(_ws_obj "${_wine_src}/build/server-arm64")
file(MAKE_DIRECTORY "${_ws_obj}")
set(_ws_cc "${CLANG23_BIN}/clang23-macos-arm64")
set(_ws_prefix "")
if(USE_CCACHE)
    set(_ws_prefix "ccache ")
endif()

# Ninja notices changed command lines and dependency mtimes. Also hash the
# compiler/linker payload so replacing a tool in place cannot reuse old objects.
execute_process(COMMAND /usr/bin/xcrun --find ld
    OUTPUT_VARIABLE _ws_ld OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
file(GLOB _ws_tool_libraries LIST_DIRECTORIES false
    "${LLVM_HOST_DIR}/lib/libclang-cpp*.dylib"
    "${LLVM_HOST_DIR}/lib/libLLVM*.dylib"
    "${LLVM_HOST_DIR}/lib/libLTO*.dylib"
    "${LLVM_HOST_DIR}/lib/clang/*/lib/darwin/libclang_rt.osx.a")
set(_ws_tools "${_ws_cc}" "${LLVM_HOST_BIN}/clang" "${_ws_ld}"
    "${MACOS_SDK}/SDKSettings.json" "${MACOS_SDK}/usr/lib/libSystem.tbd"
    ${_ws_tool_libraries})
set(_ws_toolchain "sdk=${MACOS_SDK}\ndeveloper=$ENV{DEVELOPER_DIR}\n")
# The full configure contract hashes SDK and dependency contents as well. A
# changed contract must invalidate this separate cache even if make clean does
# not know about server-arm64, or an SDK file kept its original mtime.
if(EXISTS "${_wine_src}/build/.flagon-configure.json")
    file(READ "${_wine_src}/build/.flagon-configure.json" _ws_config_state)
    string(JSON _ws_build_inputs GET "${_ws_config_state}" build_inputs)
    string(APPEND _ws_toolchain "configure-build-inputs=${_ws_build_inputs}\n")
endif()
set(_ws_seen "")
foreach(_tool IN LISTS _ws_tools)
    file(REAL_PATH "${_tool}" _real_tool)
    if(NOT _real_tool IN_LIST _ws_seen)
        list(APPEND _ws_seen "${_real_tool}")
        file(SHA256 "${_real_tool}" _tool_hash)
        string(APPEND _ws_toolchain "${_real_tool}=${_tool_hash}\n")
    endif()
endforeach()
flagon_write_if_changed("${_ws_obj}/toolchain.stamp" "${_ws_toolchain}")

string(JOIN " " _ws_visibility ${FLAGON_NATIVE_COMPILE_OPTIONS})
string(JOIN " " _ws_link_policy ${FLAGON_NATIVE_LINK_OPTIONS})
set(_ws_cflags  "-std=gnu23 ${WINE_UNIX_OPT_FLAGS} -flto=thin -ftrivial-auto-var-init=zero -Werror=deprecated-declarations -I\"${_wine_src}/build/server\" -I\"${_wine_src}/server\" -I\"${_wine_src}/build/include\" -I\"${_wine_src}/include\" -D__WINESRC__ -DWINE_UNIX_LIB -DBINDIR=\\\"/usr/local/bin\\\" -DDATADIR=\\\"/usr/local/share\\\" ${_ws_visibility} -fno-stack-protector -fno-strict-aliasing")
set(_ws_ninja "rule cc\n  command = ${_ws_prefix}\"${_ws_cc}\" ${_ws_cflags} -MD -MF $out.d -MT $out -c -o $out $in\n  depfile = $out.d\n  deps = gcc\n\nrule link\n  command = \"${_ws_cc}\" -flto=thin ${_ws_link_policy} -o $out $in\n\n")
file(GLOB _ws_srcs "${_wine_src}/server/*.c")
list(SORT _ws_srcs)
if(NOT _ws_srcs)
    message(FATAL_ERROR "No wineserver sources in ${_wine_src}/server")
endif()
set(_ws_objs "")
foreach(_f IN LISTS _ws_srcs)
    get_filename_component(_base "${_f}" NAME_WE)
    set(_obj "${_base}.o")
    string(REPLACE "$" "$$" _ninja_source "${_f}")
    string(REPLACE " " "$ " _ninja_source "${_ninja_source}")
    string(REPLACE ":" "$:" _ninja_source "${_ninja_source}")
    string(APPEND _ws_ninja "build ${_obj}: cc ${_ninja_source} | toolchain.stamp\n")
    list(APPEND _ws_objs "${_obj}")
endforeach()
string(JOIN " " _ws_objs_str ${_ws_objs})
string(APPEND _ws_ninja "\nbuild wineserver: link ${_ws_objs_str} | toolchain.stamp\n")
flagon_write_if_changed("${_ws_obj}/build.ninja" "${_ws_ninja}")
flagon_run(COMMAND ninja -C "${_ws_obj}" -j "${BUILD_JOBS}" wineserver)
execute_process(COMMAND ninja -C "${_ws_obj}" -t compdb cc
    OUTPUT_VARIABLE _ws_compdb COMMAND_ERROR_IS_FATAL ANY)
flagon_write_if_changed("${_ws_obj}/compile_commands.json" "${_ws_compdb}")
file(COPY_FILE "${_ws_obj}/wineserver" "${_wine_stage}/bin/wineserver" ONLY_IF_DIFFERENT)
