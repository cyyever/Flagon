# Shared helpers for Flagon's remaining specialized `cmake -P` build scripts
# (Proton Wine, DXVK, Mullion, KosmicKrisp, llvm-mingw).
# All platform, toolchain, SDK, and build-type variables come from BuildEnv.cmake
# generated at configure time by cmake/Toolchain.cmake (single source of truth).

cmake_minimum_required(VERSION 3.30)

get_filename_component(_flagon_repo_root "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
if(NOT DEFINED FLAGON_BUILD_ENV_FILE OR "${FLAGON_BUILD_ENV_FILE}" STREQUAL "")
    set(FLAGON_BUILD_ENV_FILE "${_flagon_repo_root}/build/cmake/BuildEnv.cmake")
endif()
if(NOT EXISTS "${FLAGON_BUILD_ENV_FILE}")
    message(FATAL_ERROR "BuildEnv.cmake not found at ${FLAGON_BUILD_ENV_FILE}; run 'cmake --preset default' first.")
endif()
include("${FLAGON_BUILD_ENV_FILE}")

# Allow explicit CLI/env overrides of parallelism or ccache disable.
if(DEFINED FLAGON_BUILD_JOBS AND NOT "${FLAGON_BUILD_JOBS}" STREQUAL "")
    set(BUILD_JOBS "${FLAGON_BUILD_JOBS}")
elseif(DEFINED ENV{FLAGON_BUILD_JOBS} AND NOT "$ENV{FLAGON_BUILD_JOBS}" STREQUAL "")
    set(BUILD_JOBS "$ENV{FLAGON_BUILD_JOBS}")
elseif(DEFINED ENV{WHISKY_BUILD_JOBS} AND NOT "$ENV{WHISKY_BUILD_JOBS}" STREQUAL "")
    set(BUILD_JOBS "$ENV{WHISKY_BUILD_JOBS}")
endif()

if("$ENV{FLAGON_CCACHE}" STREQUAL "0" OR "$ENV{WHISKY_CCACHE}" STREQUAL "0" OR "$ENV{CCACHE_DISABLE}" STREQUAL "1")
    set(USE_CCACHE FALSE)
    set(ENV{CCACHE_DISABLE} "1")
endif()

if(FLAGON_IS_MACOS)
    set(ENV{MACOSX_DEPLOYMENT_TARGET} "${MACOS_DEPLOYMENT_TARGET}")
    if(IS_DIRECTORY "/Library/Developer/CommandLineTools")
        set(ENV{DEVELOPER_DIR} "/Library/Developer/CommandLineTools")
    endif()
endif()

function(flagon_run)
    cmake_parse_arguments(PARSE_ARGV 0 ARG "" "WORKING_DIRECTORY;ERROR_MSG" "COMMAND")
    set(_opts "")
    if(ARG_WORKING_DIRECTORY)
        list(APPEND _opts WORKING_DIRECTORY "${ARG_WORKING_DIRECTORY}")
    endif()
    execute_process(COMMAND ${ARG_COMMAND} ${_opts} RESULT_VARIABLE _rc)
    if(NOT _rc EQUAL 0)
        if(ARG_ERROR_MSG)
            message(FATAL_ERROR "${ARG_ERROR_MSG} (exit ${_rc})")
        else()
            string(JOIN " " _cmd_str ${ARG_COMMAND})
            message(FATAL_ERROR "Command failed (exit ${_rc}): ${_cmd_str}")
        endif()
    endif()
endfunction()

function(flagon_write_if_changed path content)
    get_filename_component(_dir "${path}" DIRECTORY)
    file(MAKE_DIRECTORY "${_dir}")
    set(_existing "")
    if(EXISTS "${path}")
        file(READ "${path}" _existing)
    endif()
    if(NOT _existing STREQUAL content)
        file(WRITE "${path}" "${content}")
    endif()
endfunction()

function(flagon_require_clang23_wrappers)
    if(NOT EXISTS "${CLANG23_BIN}/clang23-macos-x86_64" OR NOT EXISTS "${CLANG23_BIN}/clangxx23-macos-x86_64")
        message(FATAL_ERROR "Clang 23 wrappers missing at ${CLANG23_BIN}; run 'cmake --preset default' first.")
    endif()
endfunction()

function(flagon_require_llvm_mingw)
    if(NOT EXISTS "${LLVM_MINGW_DIR}/.mingw-built" OR NOT EXISTS "${LLVM_MINGW_BIN}/x86_64-w64-mingw32-clang")
        message(FATAL_ERROR "Pure LLVM 23 PE toolchain missing at ${LLVM_MINGW_DIR}; run 'cmake --build build/cmake --target llvm-mingw'.")
    endif()
endfunction()

function(flagon_check_submodule_pin rel_path label)
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" -C "${REPO_ROOT}" ls-tree HEAD "${rel_path}"
        OUTPUT_VARIABLE _ls_out
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )
    string(REGEX MATCH "[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]+" _expected "${_ls_out}")
    if("${_expected}" STREQUAL "")
        message(FATAL_ERROR "${label} is not a submodule gitlink of this checkout (${rel_path}).")
    endif()
    if(NOT EXISTS "${REPO_ROOT}/${rel_path}/.git")
        message(FATAL_ERROR "${label} source is missing at ${rel_path}; run 'cmake --build build/cmake --target submodule'.")
    endif()
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" -C "${REPO_ROOT}/${rel_path}" rev-parse HEAD
        OUTPUT_VARIABLE _actual
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )
    if(NOT "${_actual}" STREQUAL "${_expected}")
        message(FATAL_ERROR "${label} is checked out at ${_actual}, but this tree pins ${_expected}.")
    endif()
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" -C "${REPO_ROOT}/${rel_path}" submodule status --recursive
        OUTPUT_VARIABLE _sub_status
        ERROR_QUIET
    )
    string(REGEX MATCH "(^|\n)\\+[^\n]+" _drifted "${_sub_status}")
    if(NOT "${_drifted}" STREQUAL "")
        message(FATAL_ERROR "${label} has nested submodules checked out off their pins:\n${_drifted}")
    endif()
endfunction()

function(flagon_write_mingw_cross_file out_path prefix cpu_family cpu)
    set(_content "[binaries]
c = '${LLVM_MINGW_BIN}/${prefix}-clang'
cpp = '${LLVM_MINGW_BIN}/${prefix}-clang++'
ar = '${LLVM_MINGW_BIN}/${prefix}-ar'
strip = '${LLVM_MINGW_BIN}/${prefix}-strip'
windres = '${LLVM_MINGW_BIN}/${prefix}-windres'

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'windows'
cpu_family = '${cpu_family}'
cpu = '${cpu}'
endian = 'little'
")
    flagon_write_if_changed("${out_path}" "${_content}")
endfunction()

# Stamp "Wine builtin DLL\0" at DOS stub offset 64 (zero Python).
function(flagon_mark_wine_builtin pe_file)
    file(READ "${pe_file}" _lfanew_hex OFFSET 60 LIMIT 4 HEX)
    string(SUBSTRING "${_lfanew_hex}" 0 2 _b0)
    string(SUBSTRING "${_lfanew_hex}" 2 2 _b1)
    string(SUBSTRING "${_lfanew_hex}" 4 2 _b2)
    string(SUBSTRING "${_lfanew_hex}" 6 2 _b3)
    math(EXPR _lfanew "0x${_b3}${_b2}${_b1}${_b0}")
    if(_lfanew LESS 81)
        message(FATAL_ERROR "${pe_file}: e_lfanew (${_lfanew}) < 81")
    endif()
    # "Wine builtin DLL\0" (17 bytes)
    flagon_run(
        COMMAND /bin/sh -c "printf 'Wine builtin DLL\\0' | /bin/dd of=\"$1\" bs=1 seek=64 conv=notrunc 2>/dev/null" _ "${pe_file}"
        ERROR_MSG "Failed to stamp Wine builtin signature on ${pe_file}"
    )
endfunction()

function(flagon_prewarm_rosetta_aot)
    if(NOT CMAKE_HOST_SYSTEM_PROCESSOR STREQUAL "arm64")
        return()
    endif()
    set(_existing "")
    foreach(_f IN LISTS ARGN)
        if(EXISTS "${_f}")
            list(APPEND _existing "${_f}")
        endif()
    endforeach()
    list(LENGTH _existing _count)
    if(_count EQUAL 0)
        return()
    endif()
    set(_tmp "${BUILD_ROOT_DIR}/.rosetta-warm")
    file(MAKE_DIRECTORY "${_tmp}")
    file(WRITE "${_tmp}/warm.c" "#include <dlfcn.h>\nint main(int argc, char **argv) {\n  for (int i = 1; i < argc; ++i) { void *h = dlopen(argv[i], RTLD_LAZY); if (h) dlclose(h); }\n  return 0;\n}\n")
    execute_process(
        COMMAND "${CLANG23_BIN}/clang23-macos-x86_64" -std=gnu23 -O2 "${_tmp}/warm.c" -o "${_tmp}/warm"
        RESULT_VARIABLE _cc_rc
        OUTPUT_QUIET ERROR_QUIET
    )
    if(_cc_rc EQUAL 0)
        message(STATUS "Pre-warming Rosetta AOT cache (${_count} module(s))")
        execute_process(
            COMMAND "${CMAKE_COMMAND}" -E env "DYLD_FALLBACK_LIBRARY_PATH=${INSTALL_DIR}/Wine/lib"
                    /usr/bin/arch -x86_64 "${_tmp}/warm" ${_existing}
            OUTPUT_QUIET ERROR_QUIET
        )
    endif()
    file(REMOVE_RECURSE "${_tmp}")
endfunction()

function(flagon_require_tools)
    foreach(_tool IN LISTS ARGN)
        unset(_found_tool CACHE)
        find_program(_found_tool NAMES "${_tool}" NO_CACHE)
        if(NOT _found_tool)
            message(FATAL_ERROR "${_tool} not found on PATH ($ENV{PATH})")
        endif()
    endforeach()
endfunction()

# Check whether a Mach-O binary references our bundled x86-deps build prefix.
function(flagon_has_bundled_ref macho_file out_var)
    if(NOT FLAGON_IS_MACOS OR NOT EXISTS "${macho_file}")
        set(${out_var} FALSE PARENT_SCOPE)
        return()
    endif()
    execute_process(
        COMMAND /usr/bin/otool -l "${macho_file}"
        OUTPUT_VARIABLE _otool_out
        ERROR_QUIET
    )
    string(FIND "${_otool_out}" "${X86_DEPS}/" _pos)
    if(NOT _pos EQUAL -1)
        set(${out_var} TRUE PARENT_SCOPE)
    else()
        set(${out_var} FALSE PARENT_SCOPE)
    endif()
endfunction()

# Relocate a Mach-O binary's LC_ID_DYLIB, LC_LOAD_DYLIB, and LC_RPATH entries
# pointing into vendor/x86-deps/ to @rpath/<leaf> (and strip build-tree rpaths).
function(flagon_relocate_to_rpath macho_file)
    if(NOT FLAGON_IS_MACOS OR NOT EXISTS "${macho_file}")
        return()
    endif()

    # 1. LC_ID_DYLIB
    execute_process(COMMAND /usr/bin/otool -D "${macho_file}" OUTPUT_VARIABLE _id_out ERROR_QUIET)
    if(_id_out MATCHES "\n([^\r\n]+)")
        string(STRIP "${CMAKE_MATCH_1}" _id)
        cmake_path(IS_PREFIX X86_DEPS "${_id}" NORMALIZE _is_pfx)
        if(_is_pfx)
            cmake_path(GET _id FILENAME _leaf)
            execute_process(COMMAND /usr/bin/install_name_tool -id "@rpath/${_leaf}" "${macho_file}" OUTPUT_QUIET ERROR_QUIET)
        endif()
    endif()

    # 2. LC_LOAD_DYLIB
    execute_process(COMMAND /usr/bin/otool -L "${macho_file}" OUTPUT_VARIABLE _deps_out ERROR_QUIET)
    string(REGEX MATCHALL "\t[^\r\n]+ \\(compatibility" _dep_matches "${_deps_out}")
    foreach(_m IN LISTS _dep_matches)
        string(REGEX REPLACE "^\t(.*) \\(compatibility$" "\\1" _dep "${_m}")
        cmake_path(IS_PREFIX X86_DEPS "${_dep}" NORMALIZE _is_pfx)
        if(_is_pfx)
            cmake_path(GET _dep FILENAME _leaf)
            execute_process(COMMAND /usr/bin/install_name_tool -change "${_dep}" "@rpath/${_leaf}" "${macho_file}" OUTPUT_QUIET ERROR_QUIET)
        endif()
    endforeach()

    # 3. LC_RPATH
    execute_process(COMMAND /usr/bin/otool -l "${macho_file}" OUTPUT_VARIABLE _lc_out ERROR_QUIET)
    string(REGEX MATCHALL "path [^\r\n]+ \\(offset" _rp_matches "${_lc_out}")
    foreach(_m IN LISTS _rp_matches)
        string(REGEX REPLACE "^path (.*) \\(offset$" "\\1" _rp "${_m}")
        cmake_path(IS_PREFIX X86_DEPS "${_rp}" NORMALIZE _is_pfx)
        if(_is_pfx)
            execute_process(COMMAND /usr/bin/install_name_tool -delete_rpath "${_rp}" "${macho_file}" OUTPUT_QUIET ERROR_QUIET)
        endif()
    endforeach()
endfunction()

# Construct clean PATH for x86_64 Wine configure + make.
function(flagon_wine_clean_path out_var)
    flagon_require_llvm_mingw()
    if(FLAGON_IS_MACOS)
        set(_clt_bin "")
        if(IS_DIRECTORY "/Library/Developer/CommandLineTools/usr/bin")
            set(_clt_bin "/Library/Developer/CommandLineTools/usr/bin:")
        endif()
        set(${out_var} "${LLVM_MINGW_BIN}:${BREW_PREFIX}/opt/bison/bin:${BREW_PREFIX}/bin:${_clt_bin}/usr/bin:/bin:/usr/sbin:/sbin" PARENT_SCOPE)
    else()
        set(${out_var} "${LLVM_MINGW_BIN}:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" PARENT_SCOPE)
    endif()
endfunction()

# Idempotently apply patch_dir/*.patch to a git worktree (e.g., vendor/mesa).
function(flagon_apply_patches src_dir patch_dir label)
    if(NOT IS_DIRECTORY "${patch_dir}")
        return()
    endif()
    if(ARGC GREATER 3 AND NOT "${ARGV3}" STREQUAL "")
        flagon_run(COMMAND "${GIT_EXECUTABLE}" -C "${src_dir}" checkout -- .)
        flagon_run(COMMAND "${GIT_EXECUTABLE}" -C "${src_dir}" clean -fdq -e build/)
    endif()

    file(GLOB _patches LIST_DIRECTORIES FALSE "${patch_dir}/*.patch")
    list(SORT _patches)
    foreach(_patch IN LISTS _patches)
        get_filename_component(_pname "${_patch}" NAME)
        execute_process(
            COMMAND "${GIT_EXECUTABLE}" -C "${src_dir}" apply --reverse --check "${_patch}"
            RESULT_VARIABLE _rev_rc
            OUTPUT_QUIET ERROR_QUIET
        )
        if(_rev_rc EQUAL 0)
            message(STATUS "${label} patch already applied: ${_pname}")
        else()
            execute_process(
                COMMAND "${GIT_EXECUTABLE}" -C "${src_dir}" apply --check "${_patch}"
                RESULT_VARIABLE _chk_rc
                OUTPUT_QUIET ERROR_QUIET
            )
            if(_chk_rc EQUAL 0)
                message(STATUS "Applying ${label} patch: ${_pname}")
                flagon_run(COMMAND "${GIT_EXECUTABLE}" -C "${src_dir}" apply "${_patch}")
            else()
                message(FATAL_ERROR "Cannot apply ${_pname} (conflict or partial apply)")
            endif()
        endif()
    endforeach()
endfunction()
