# Stage, overlay, sign, and atomically install Proton Wine into ${INSTALL_DIR}/Wine.
# Included at the end of BuildProton.cmake after `make install DESTDIR=${_tmp_install}`.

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
if(FLAGON_IS_MACOS AND
   IS_DIRECTORY "${_mullion_stage}/x86_64-windows" AND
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

# Install the Khronos Vulkan loader under both names winevulkan can request so either resolves KosmicKrisp.
set(_kk_dylib "${VENDOR_DIR}/kosmickrisp/libvulkan_kosmickrisp.dylib")
if(FLAGON_IS_MACOS AND EXISTS "${X86_DEPS}/lib/libvulkan.1.dylib")
    message(STATUS "=== Installing Vulkan loader (KosmicKrisp) ===")
    file(MAKE_DIRECTORY "${_wine_stage}/lib")
    file(REAL_PATH "${X86_DEPS}/lib/libvulkan.1.dylib" _vk_loader_real)
    file(REMOVE "${_wine_stage}/lib/libMoltenVK.dylib" "${_wine_stage}/lib/libvulkan.1.dylib" "${_wine_stage}/lib/libvulkan.dylib")
    file(COPY_FILE "${_vk_loader_real}" "${_wine_stage}/lib/libvulkan.1.dylib")
    execute_process(COMMAND /usr/bin/install_name_tool -add_rpath "@loader_path" "${_wine_stage}/lib/libvulkan.1.dylib" OUTPUT_QUIET ERROR_QUIET)
    flagon_relocate_to_rpath("${_wine_stage}/lib/libvulkan.1.dylib")
    file(CREATE_LINK "libvulkan.1.dylib" "${_wine_stage}/lib/libvulkan.dylib" SYMBOLIC)
    file(CREATE_LINK "libvulkan.1.dylib" "${_wine_stage}/lib/libMoltenVK.dylib" SYMBOLIC)

    if(EXISTS "${_kk_dylib}")
        set(_icd_dir "$ENV{HOME}/.local/share/vulkan/icd.d")
        file(MAKE_DIRECTORY "${_icd_dir}")
        file(COPY_FILE "${VENDOR_DIR}/kosmickrisp/kosmickrisp_icd.x86_64.json"
                       "${_icd_dir}/kosmickrisp_icd.x86_64.json")
    endif()
    message(STATUS "KosmicKrisp loader installed as libvulkan.1.dylib (+ libMoltenVK.dylib symlink)")
endif()

# Patch rpaths on Wine x86_64-unix .so modules so dyld finds bundled dylibs in Wine/lib/.
if(FLAGON_IS_MACOS)
    message(STATUS "=== Patching rpaths on Wine unix modules ===")
    file(GLOB _unix_sos "${_wine_stage}/lib/wine/x86_64-unix/*.so")
    foreach(_so IN LISTS _unix_sos)
        execute_process(
            COMMAND /usr/bin/install_name_tool -add_rpath "@loader_path/../.." "${_so}"
            OUTPUT_QUIET ERROR_QUIET
        )
        flagon_relocate_to_rpath("${_so}")
    endforeach()
endif()

# Patch wine.inf so wineboot writes Graphics=mac explicitly into HKLM.
if(FLAGON_IS_MACOS)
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
endif()

# Build wineserver as native arm64 in parallel via Ninja using fork Clang 23.
if(FLAGON_IS_MACOS)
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
    file(COPY_FILE "${_ws_obj}/wineserver" "${_wine_stage}/bin/wineserver")
    file(REMOVE_RECURSE "${_ws_obj}")
endif()

# Remove Wine SDK/build-time tools not used at runtime.
foreach(_sdk_tool widl winebuild winecpp winedump wineg++ winegcc winemaker wmc wrc function_grep.pl)
    file(REMOVE "${_wine_stage}/bin/${_sdk_tool}")
endforeach()

# Create wine64 symlink for Flagon compatibility.
if(NOT EXISTS "${_wine_stage}/bin/wine64")
    file(CREATE_LINK "wine" "${_wine_stage}/bin/wine64" SYMBOLIC)
endif()

# Install standalone C++26 x87-to-SSE2 runtime accelerator DLL (i386, built by CMake).
file(COPY_FILE
    "${FLAGON_X87JIT_DLL}"
    "${_wine_stage}/lib/wine/i386-windows/whisky_x87jit.dll"
)

# Create minimal Game.app bundle around the Wine loader for macOS Game Mode and sign.
if(FLAGON_IS_MACOS)
    message(STATUS "=== Creating Game.app bundle for macOS Game Mode ===")
    set(_game_app "${_wine_stage}/Game.app")
    file(MAKE_DIRECTORY "${_game_app}/Contents/MacOS")
    file(COPY_FILE "${_wine_stage}/lib/wine/x86_64-unix/wine" "${_game_app}/Contents/MacOS/wine")
    file(WRITE "${_game_app}/Contents/Info.plist" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
\t<key>CFBundleDevelopmentRegion</key>
\t<string>en</string>
\t<key>CFBundleExecutable</key>
\t<string>wine</string>
\t<key>CFBundleIdentifier</key>
\t<string>dev.cyyever.Flagon.wine-game</string>
\t<key>CFBundleInfoDictionaryVersion</key>
\t<string>6.0</string>
\t<key>CFBundleName</key>
\t<string>Flagon Game</string>
\t<key>CFBundlePackageType</key>
\t<string>APPL</string>
\t<key>CFBundleShortVersionString</key>
\t<string>1.0</string>
\t<key>CFBundleVersion</key>
\t<string>1</string>
\t<key>LSApplicationCategoryType</key>
\t<string>public.app-category.games</string>
\t<key>LSSupportsGameMode</key>
\t<true/>
\t<key>LSUIElement</key>
\t<string>1</string>
\t<key>NSPrincipalClass</key>
\t<string>WineApplication</string>
\t<key>NSHighResolutionCapable</key>
\t<true/>
</dict>
</plist>
")
    flagon_run(COMMAND "${CMAKE_COMMAND}" "-DWINE_ROOT=${_wine_stage}" -P "${CMAKE_CURRENT_LIST_DIR}/SignWine.cmake")
endif()

# Determine Wine version from VERSION file (fallback: wine64 --version).
set(_wine_ver "")
if(EXISTS "${_wine_src}/VERSION")
    file(READ "${_wine_src}/VERSION" _ver_file_txt)
    if(_ver_file_txt MATCHES "Wine version ([0-9]+\\.[0-9]+(\\.[0-9]+)?)")
        set(_wine_ver "${CMAKE_MATCH_1}")
    endif()
endif()
if("${_wine_ver}" STREQUAL "")
    execute_process(
        COMMAND "${_wine_stage}/bin/wine64" --version
        OUTPUT_VARIABLE _ver_out
        ERROR_VARIABLE _ver_err
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )
    string(REGEX REPLACE "^wine-([0-9]+\\.[0-9]+(\\.[0-9]+)?).*$" "\\1" _wine_ver "${_ver_out}${_ver_err}")
endif()
string(REPLACE "." ";" _ver_parts "${_wine_ver}")
list(LENGTH _ver_parts _ver_len)
set(_major "0")
set(_minor "0")
set(_patch "0")
if(_ver_len GREATER 0)
    list(GET _ver_parts 0 _major)
endif()
if(_ver_len GREATER 1)
    list(GET _ver_parts 1 _minor)
endif()
if(_ver_len GREATER 2)
    list(GET _ver_parts 2 _patch)
endif()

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

# Atomically replace only after the complete Wine tree and its metadata have been assembled.
file(REMOVE_RECURSE "${INSTALL_DIR}/Wine")
file(RENAME "${_wine_stage}" "${INSTALL_DIR}/Wine")
file(REMOVE "${INSTALL_DIR}/WhiskyWineVersion.plist")
file(RENAME "${_version_stage}" "${INSTALL_DIR}/FlagonWineVersion.plist")

flagon_prewarm_rosetta_aot(
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/ntdll.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/win32u.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/winemac.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/winevulkan.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/winemetal.so"
    "${_kk_dylib}"
)

message(STATUS "=== Done! ===")
message(STATUS "Wine version: ${_wine_ver}")
message(STATUS "Installed to: ${INSTALL_DIR}")
execute_process(COMMAND file "${INSTALL_DIR}/Wine/bin/wine64")
execute_process(COMMAND file "${INSTALL_DIR}/Wine/bin/wineserver")
