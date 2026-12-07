# Stage Proton Wine in the build directory using its regular bin/lib/share layout.
# Included at the end of BuildProton.cmake after `make install DESTDIR=${_tmp_install}`.

# Read the version from the pinned Wine source before modifying the staged tree.
set(_wine_version_file "${_wine_src}/VERSION")
if(NOT EXISTS "${_wine_version_file}" OR IS_DIRECTORY "${_wine_version_file}")
    message(FATAL_ERROR "Wine source VERSION file is missing: ${_wine_version_file}")
endif()
file(READ "${_wine_version_file}" _ver_file_txt)
string(STRIP "${_ver_file_txt}" _ver_file_txt)
if(NOT _ver_file_txt MATCHES "^Wine version ([0-9]+\\.[0-9]+(\\.[0-9]+)?)$")
    message(FATAL_ERROR "Invalid Wine source VERSION at ${_wine_version_file}; expected 'Wine version <major>.<minor>[.<patch>]', got '${_ver_file_txt}'")
endif()
set(_wine_ver "${CMAKE_MATCH_1}")
string(REPLACE "." ";" _ver_parts "${_wine_ver}")
list(GET _ver_parts 0 _major)
list(GET _ver_parts 1 _minor)
list(LENGTH _ver_parts _ver_len)
set(_patch "0")
if(_ver_len EQUAL 3)
    list(GET _ver_parts 2 _patch)
endif()

file(GLOB_RECURSE _wine_bin_candidates LIST_DIRECTORIES false "${_tmp_install}/wine")
list(FILTER _wine_bin_candidates INCLUDE REGEX "/bin/wine$")
if(NOT _wine_bin_candidates)
    message(FATAL_ERROR "Could not locate installed wine binary under ${_tmp_install}")
endif()
list(GET _wine_bin_candidates 0 _wine_install_bin)
get_filename_component(_wine_bin_dir "${_wine_install_bin}" DIRECTORY)
get_filename_component(_wine_install_root "${_wine_bin_dir}" DIRECTORY)

# Trim development files and strip PE debug sections.
file(GLOB_RECURSE _wine_static_libs "${_wine_install_root}/lib/wine/*.a")
if(_wine_static_libs)
    file(REMOVE ${_wine_static_libs})
endif()
file(REMOVE_RECURSE "${_wine_install_root}/share/man")

if(STRIP_ARTIFACTS)
    message(STATUS "=== Stripping PE debug info ===")
    set(_mingw_strip "${LLVM_MINGW_BIN}/llvm-strip")
    file(GLOB_RECURSE _pe_files
        "${_wine_install_root}/lib/wine/*.dll"
        "${_wine_install_root}/lib/wine/*.exe"
        "${_wine_install_root}/lib/wine/*.sys"
        "${_wine_install_root}/lib/wine/*.cpl"
        "${_wine_install_root}/lib/wine/*.ocx"
        "${_wine_install_root}/lib/wine/*.acm"
        "${_wine_install_root}/lib/wine/*.drv"
        "${_wine_install_root}/lib/wine/*.ax"
        "${_wine_install_root}/lib/wine/*.com"
    )
    list(LENGTH _pe_files _pe_total)
    set(_pe_idx 0)
    while(_pe_idx LESS _pe_total)
        math(EXPR _pe_rem "${_pe_total} - ${_pe_idx}")
        if(_pe_rem GREATER 200)
            set(_pe_chunk 200)
        else()
            set(_pe_chunk ${_pe_rem})
        endif()
        list(SUBLIST _pe_files ${_pe_idx} ${_pe_chunk} _pe_batch)
        flagon_run(COMMAND "${_mingw_strip}" --strip-unneeded ${_pe_batch})
        math(EXPR _pe_idx "${_pe_idx} + ${_pe_chunk}")
    endwhile()
endif()

file(COPY
    "${_wine_install_root}/bin"
    "${_wine_install_root}/lib"
    "${_wine_install_root}/share"
    DESTINATION "${_wine_stage}"
)
file(REMOVE_RECURSE "${_tmp_install}")

# Restore DXVK's D3D8/9 DLLs after Wine installs its builtins (from build tree, or preserve existing installed copies).
set(_dxvk_src_dir "${VENDOR_DIR}/dxvk")
set(_dxvk_restored FALSE)
foreach(_dxvk_pair "build.w64:x86_64-windows" "build.w32:i386-windows")
    string(REPLACE ":" ";" _pair_list "${_dxvk_pair}")
    list(GET _pair_list 0 _dxvk_bdir)
    list(GET _pair_list 1 _dxvk_arch)
    foreach(_dxvk_dll d3d9/d3d9.dll d3d8/d3d8.dll)
        get_filename_component(_dxvk_leaf "${_dxvk_dll}" NAME)
        set(_dxvk_build_src "${_dxvk_src_dir}/${_dxvk_bdir}/src/${_dxvk_dll}")
        set(_dxvk_prev_src  "${INSTALL_DIR}/Wine/lib/wine/${_dxvk_arch}/${_dxvk_leaf}")
        set(_dxvk_dst       "${_wine_stage}/lib/wine/${_dxvk_arch}/${_dxvk_leaf}")
        if(EXISTS "${_dxvk_build_src}")
            file(COPY_FILE "${_dxvk_build_src}" "${_dxvk_dst}")
            flagon_mark_wine_builtin("${_dxvk_dst}")
            set(_dxvk_restored TRUE)
        elseif(EXISTS "${_dxvk_prev_src}")
            file(COPY_FILE "${_dxvk_prev_src}" "${_dxvk_dst}")
            set(_dxvk_restored TRUE)
        endif()
    endforeach()
endforeach()
if(_dxvk_restored)
    message(STATUS "DXVK preserved: d3d9/d3d8 (x86_64 + i386)")
endif()

# Restore the Mullion builtins after Wine installs its Direct3D DLLs.
set(_mullion_stage "${VENDOR_DIR}/mullion-install-x86_64")
if(IS_DIRECTORY "${_mullion_stage}/x86_64-windows" AND
   IS_DIRECTORY "${_mullion_stage}/x86_64-unix")
    message(STATUS "=== Restoring Mullion builtins over Wine's Direct3D implementation ===")
    file(GLOB _mullion_dlls "${_mullion_stage}/x86_64-windows/*.dll")
    foreach(_mdll IN LISTS _mullion_dlls)
        get_filename_component(_mleaf "${_mdll}" NAME)
        file(COPY_FILE "${_mdll}" "${_wine_stage}/lib/wine/x86_64-windows/${_mleaf}")
    endforeach()
    if(EXISTS "${_mullion_stage}/x86_64-unix/winemetal.so")
        file(COPY_FILE "${_mullion_stage}/x86_64-unix/winemetal.so"
                       "${_wine_stage}/lib/wine/x86_64-unix/winemetal.so")
    endif()
    foreach(_mreq d3d10core.dll d3d11.dll d3d12.dll d3d12core.dll dxgi.dll nvapi64.dll nvngx.dll winemetal.dll)
        if(NOT EXISTS "${_wine_stage}/lib/wine/x86_64-windows/${_mreq}")
            message(FATAL_ERROR "Mullion stage incomplete: missing ${_mreq}; run 'cmake --build build/cmake --target mullion' first")
        endif()
    endforeach()
    if(NOT EXISTS "${_wine_stage}/lib/wine/x86_64-unix/winemetal.so")
        message(FATAL_ERROR "Mullion stage incomplete: missing winemetal.so; run 'cmake --build build/cmake --target mullion' first")
    endif()
endif()

# Assert GStreamer / GLib / winegstreamer are completely absent from the staged runtime.
file(GLOB_RECURSE _gst_leaks
    "${_wine_stage}/*winegstreamer*"
    "${_wine_stage}/*libgst*"
    "${_wine_stage}/*libglib*"
    "${_wine_stage}/*libgio*"
)
if(_gst_leaks)
    message(FATAL_ERROR "Unexpected GStreamer/GLib artifacts found in ${_wine_stage}: ${_gst_leaks}")
endif()

# Core Text creates font descriptors before winemac loads AppKit. Keep AppKit's
# initialization dependency even though win32u calls no exported AppKit symbols.
execute_process(
    COMMAND /usr/bin/otool -l "${_wine_stage}/lib/wine/x86_64-unix/win32u.so"
    RESULT_VARIABLE _win32u_load_rc OUTPUT_VARIABLE _win32u_load_commands
    ERROR_VARIABLE _win32u_load_error
)
if(NOT _win32u_load_rc EQUAL 0 OR NOT _win32u_load_commands MATCHES
   "cmd LC_LOAD_DYLIB\n[ \t]+cmdsize [0-9]+\n[ \t]+name /System/Library/Frameworks/AppKit\\.framework/[^ \n]+/AppKit ")
    message(FATAL_ERROR "win32u is missing its required AppKit initialization dependency; retain -needed_framework AppKit. ${_win32u_load_error}")
endif()

# Patch rpaths on Wine x86_64-unix .so modules so dyld finds sibling modules in x86_64-unix/.
message(STATUS "=== Patching rpaths on Wine unix modules ===")
file(GLOB _unix_sos "${_wine_stage}/lib/wine/x86_64-unix/*.so")
foreach(_so IN LISTS _unix_sos)
    execute_process(
        COMMAND /usr/bin/install_name_tool -add_rpath "@loader_path/../.." "${_so}"
        OUTPUT_QUIET ERROR_QUIET
    )
    flagon_relocate_to_rpath("${_so}")
endforeach()

# Patch wine.inf so wineboot writes Graphics=mac explicitly into HKLM.
message(STATUS "=== Patching wine.inf to set Graphics driver = mac ===")
set(_wine_inf "${_wine_stage}/share/wine/wine.inf")
if(EXISTS "${_wine_inf}")
    file(READ "${_wine_inf}" _inf_txt)
    if(NOT _inf_txt MATCHES "(^|\n)\\[Drivers\\]")
        string(REPLACE "\\" "__FLAGON_BSLASH__" _inf_safe "${_inf_txt}")
        string(REPLACE ";" "__FLAGON_SEMI__" _inf_safe "${_inf_safe}")
        string(REPLACE "\n" ";" _inf_lines "${_inf_safe}")
        set(_out_lines "")
        set(_in_base FALSE)
        foreach(_line IN LISTS _inf_lines)
            if(_line MATCHES "^\\[BaseInstall\\]")
                set(_in_base TRUE)
            elseif(_line MATCHES "^\\[")
                set(_in_base FALSE)
            endif()
            list(APPEND _out_lines "${_line}")
            if(_in_base AND _line MATCHES "^AddReg=__FLAGON_BSLASH__\r?$")
                list(APPEND _out_lines "    Drivers,__FLAGON_BSLASH__")
            endif()
        endforeach()
        list(JOIN _out_lines "\n" _inf_new)
        string(REPLACE "__FLAGON_SEMI__" ";" _inf_new "${_inf_new}")
        string(REPLACE "__FLAGON_BSLASH__" "\\" _inf_new "${_inf_new}")
        string(APPEND _inf_new "\n[Drivers]\nHKLM,Software\\Wine\\Drivers,Graphics,,\"mac\"\n")
        file(WRITE "${_wine_inf}" "${_inf_new}")
    endif()
endif()

# Build wineserver as native arm64 in parallel via Ninja using fork Clang 23.
message(STATUS "=== Building native arm64 wineserver (fork Clang 23, ${BUILD_JOBS} job(s)) ===")
set(_ws_obj "${_wine_src}/build/server-arm64")
file(REMOVE_RECURSE "${_ws_obj}")
file(MAKE_DIRECTORY "${_ws_obj}")
set(_ws_cc      "${CLANG23_BIN}/clang23-macos-arm64")
set(_ws_prefix  "")
if(USE_CCACHE)
    set(_ws_prefix "ccache ")
endif()
set(_ws_cflags  "-std=gnu23 ${WINE_UNIX_OPT_FLAGS} -flto=thin -ftrivial-auto-var-init=zero -I\"${_wine_src}/build/server\" -I\"${_wine_src}/server\" -I\"${_wine_src}/build/include\" -I\"${_wine_src}/include\" -D__WINESRC__ -DWINE_UNIX_LIB -DBINDIR=\\\"/usr/local/bin\\\" -DDATADIR=\\\"/usr/local/share\\\" -fvisibility=hidden -fno-stack-protector -fno-strict-aliasing")
set(_ws_ninja "rule cc\n  command = ${_ws_prefix}\"${_ws_cc}\" ${_ws_cflags} -c -o $out $in\n\nrule link\n  command = \"${_ws_cc}\" -flto=thin -Wl,-dead_strip -o $out $in\n\n")
file(GLOB _ws_srcs "${_wine_src}/server/*.c")
list(SORT _ws_srcs)
set(_ws_objs "")
foreach(_f IN LISTS _ws_srcs)
    get_filename_component(_base "${_f}" NAME_WE)
    set(_obj "${_base}.o")
    string(APPEND _ws_ninja "build ${_obj}: cc ${_f}\n")
    list(APPEND _ws_objs "${_obj}")
endforeach()
string(JOIN " " _ws_objs_str ${_ws_objs})
string(APPEND _ws_ninja "\nbuild wineserver: link ${_ws_objs_str}\n")
file(WRITE "${_ws_obj}/build.ninja" "${_ws_ninja}")
flagon_run(COMMAND ninja -C "${_ws_obj}" -j "${BUILD_JOBS}" wineserver)
execute_process(COMMAND ninja -C "${_ws_obj}" -t compdb cc
    OUTPUT_FILE "${_ws_obj}/compile_commands.json" COMMAND_ERROR_IS_FATAL ANY)
file(COPY_FILE "${_ws_obj}/wineserver" "${_wine_stage}/bin/wineserver")
# Keep the actual arm64 compilation database for analysis, without retaining
# the temporary object files or another copy of the server executable.
list(TRANSFORM _ws_objs PREPEND "${_ws_obj}/")
file(REMOVE ${_ws_objs} "${_ws_obj}/wineserver")

# Remove Wine SDK/build-time tools not used at runtime.
foreach(_sdk_tool widl winebuild winecpp winedump wineg++ winegcc winemaker wmc wrc function_grep.pl)
    file(REMOVE "${_wine_stage}/bin/${_sdk_tool}")
endforeach()

# Create wine64 symlink for Flagon compatibility.
if(NOT EXISTS "${_wine_stage}/bin/wine64")
    file(CREATE_LINK "wine" "${_wine_stage}/bin/wine64" SYMBOLIC)
endif()

# Sign the regular staging launchers so development tests can use them directly.
flagon_run(COMMAND "${CMAKE_COMMAND}" "-DWINE_ROOT=${_wine_stage}" -P "${CMAKE_CURRENT_LIST_DIR}/SignWine.cmake")

# Record the vendor/proton-wine submodule commit so Flagon.app can verify its Wine build.
execute_process(
    COMMAND "${GIT_EXECUTABLE}" -C "${_wine_src}" rev-parse --short=16 HEAD
    OUTPUT_VARIABLE _patch_digest
    OUTPUT_STRIP_TRAILING_WHITESPACE
    ERROR_QUIET
)

file(WRITE "${_version_stage}" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
\t<key>version</key>
\t<dict>
\t\t<key>major</key>
\t\t<integer>${_major}</integer>
\t\t<key>minor</key>
\t\t<integer>${_minor}</integer>
\t\t<key>patch</key>
\t\t<integer>${_patch}</integer>
\t\t<key>preRelease</key>
\t\t<string></string>
\t\t<key>build</key>
\t\t<string>0</string>
\t</dict>
\t<key>patchSeriesDigest</key>
\t<string>${_patch_digest}</string>
</dict>
</plist>
")

# Keep the previous runtime until both the staged tree and metadata are installed.
set(WINE_STAGE "${_wine_stage}")
set(VERSION_STAGE "${_version_stage}")
include("${CMAKE_CURRENT_LIST_DIR}/InstallWine.cmake")

flagon_prewarm_rosetta_aot(
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/ntdll.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/win32u.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/winemac.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/winevulkan.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/winemetal.so"
)

message(STATUS "=== Done! ===")
message(STATUS "Wine version: ${_wine_ver}")
message(STATUS "Installed to: ${INSTALL_DIR}")
execute_process(COMMAND file "${INSTALL_DIR}/Wine/bin/wine64")
execute_process(COMMAND file "${INSTALL_DIR}/Wine/bin/wineserver")
