# Build Proton (vendor/proton-wine) x86_64 and delegate staging/packaging to StageProton.cmake.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")

set(ENV{PATH} "${BREW_PREFIX}/bin:$ENV{PATH}")
flagon_require_clang23_wrappers()
flagon_require_llvm_mingw()

set(_wine_src  "${VENDOR_DIR}/proton-wine")
set(_build_dir "${_wine_src}/build")

# Wine's build tree is shared across presets. Select this
# invocation's archives only while holding the build lock, never at configure time.
file(MAKE_DIRECTORY "${BUILD_ROOT_DIR}")
file(LOCK "${BUILD_ROOT_DIR}/proton-build.lock" GUARD PROCESS TIMEOUT 600)
foreach(_runtime media x87-jit)
    string(REPLACE "-" "" _link_name "${_runtime}")
    set(_link "${BUILD_ROOT_DIR}/runtime-${_link_name}")
    file(REMOVE "${_link}")
    file(CREATE_LINK "${FLAGON_CMAKE_BINARY_DIR}/runtime/${_runtime}" "${_link}" SYMBOLIC)
endforeach()

message(STATUS "=== Building Proton (proton-wine) x86_64 from ${_wine_src} ===")

if(NOT EXISTS "${_wine_src}/configure.ac")
    message(FATAL_ERROR "${_wine_src} not initialized. Run: git submodule update --init vendor/proton-wine")
endif()

# Keep only Wine locale resources matching Steam's supported languages (27 of 49 .po files).
set(_steam_wine_po
    bg.po cs.po da.po de.po el.po en.po en_US.po es.po fi.po fr.po
    hu.po it.po ja.po ko.po nb_NO.po nl.po pl.po pt_BR.po pt_PT.po
    ro.po ru.po sv.po th.po tr.po uk.po zh_CN.po zh_TW.po
)
list(JOIN _steam_wine_po " \\\n\t" _po_joined)
flagon_write_if_changed("${_wine_src}/po/Makefile.in" "SOURCES = \\\n\t${_po_joined}\n")

flagon_require_tools(autoreconf)
if(NOT PYTHON3_EXECUTABLE)
    message(FATAL_ERROR "Python3 interpreter not found at configure time.")
endif()
if(NOT PERL_EXECUTABLE)
    message(FATAL_ERROR "Perl interpreter not found at configure time.")
endif()

# Content fingerprints also catch m4/generator edits with preserved mtimes.
file(GLOB_RECURSE _generator_macros "${_wine_src}/*.m4")
set(_generator_inputs configure.ac VERSION server/protocol.def tools/make_requests
    tools/make_specfiles dlls/winevulkan/make_vulkan dlls/winevulkan/vk.xml)
set(_generator_signature "")
foreach(_input IN LISTS _generator_inputs)
    file(SHA256 "${_wine_src}/${_input}" _input_hash)
    string(APPEND _generator_signature "${_input}=${_input_hash}\n")
endforeach()
list(SORT _generator_macros)
foreach(_input IN LISTS _generator_macros)
    file(SHA256 "${_input}" _input_hash)
    string(APPEND _generator_signature "${_input}=${_input_hash}\n")
endforeach()
string(SHA256 _generator_signature "${_generator_signature}")
set(_generator_stamp "${BUILD_ROOT_DIR}/proton-generated-inputs")
set(_previous_generators "")
if(EXISTS "${_generator_stamp}")
    file(READ "${_generator_stamp}" _previous_generators)
endif()
if(NOT _previous_generators STREQUAL _generator_signature OR
   NOT EXISTS "${_wine_src}/configure" OR
   NOT EXISTS "${_wine_src}/include/config.h.in" OR
   NOT EXISTS "${_wine_src}/dlls/winevulkan/vulkan_thunks.c")
    message(STATUS "=== Regenerating Wine build inputs (generator bootstrap) ===")
    file(REMOVE "${_generator_stamp}" "${_wine_src}/configure")
    flagon_run(COMMAND ./tools/make_requests                               WORKING_DIRECTORY "${_wine_src}")
    flagon_run(COMMAND "${PYTHON3_EXECUTABLE}" dlls/winevulkan/make_vulkan WORKING_DIRECTORY "${_wine_src}")
    flagon_run(COMMAND ./tools/make_specfiles                              WORKING_DIRECTORY "${_wine_src}")
    flagon_run(COMMAND autoreconf -f                                       WORKING_DIRECTORY "${_wine_src}")
    file(WRITE "${_generator_stamp}" "${_generator_signature}")
endif()

if(NOT EXISTS "${X86_DEPS}/.built")
    message(FATAL_ERROR "x86_64 libraries not found in ${X86_DEPS}. Build target 'x86-deps' first.")
endif()

# Keep the build tree for incremental builds. clean-proton removes it.
file(MAKE_DIRECTORY "${_build_dir}")

flagon_wine_clean_path(_clean_path)

set(_pkg_config "${PKG_CONFIG_EXECUTABLE}")
set(_cc_base    "${CLANG23_BIN}/clang23-macos-x86_64")
set(_cxx_base   "${CLANG23_BIN}/clangxx23-macos-x86_64")
set(_make_name  "make")
set(_default_tmpdir "/private/tmp")

if(DEFINED ENV{TMPDIR} AND NOT "$ENV{TMPDIR}" STREQUAL "")
    set(_tmpdir "$ENV{TMPDIR}")
else()
    set(_tmpdir "${_default_tmpdir}")
endif()

set(_ccache_env_args "")
if(USE_CCACHE)
    set(_cc_cmd  "ccache ${_cc_base} -std=gnu23")
    set(_cxx_cmd "ccache ${_cxx_base} -std=gnu++26")
    message(STATUS "=== Using ccache (CCACHE_DISABLE=1 to disable) ===")
else()
    set(_ccache_env_args "CCACHE_DISABLE=1")
    set(_cc_cmd  "${_cc_base} -std=gnu23")
    set(_cxx_cmd "${_cxx_base} -std=gnu++26")
endif()

# Unified Rosetta 2 / x86-64-v3 + C23 auto-var zero-init flags driven by BUILD_TYPE.
foreach(_options FLAGON_NATIVE_COMPILE_OPTIONS FLAGON_NATIVE_CXX_COMPILE_OPTIONS
        FLAGON_NATIVE_LINK_OPTIONS FLAGON_PE_COMPILE_OPTIONS
        FLAGON_PE_CXX_COMPILE_OPTIONS FLAGON_PE_LINK_OPTIONS)
    if(NOT DEFINED ${_options})
        message(FATAL_ERROR "Build policy ${_options} is missing; rerun CMake configure.")
    endif()
endforeach()
list(JOIN FLAGON_NATIVE_COMPILE_OPTIONS " " _native_compile_flags)
list(JOIN FLAGON_NATIVE_CXX_COMPILE_OPTIONS " " _native_cxx_compile_flags)
list(JOIN FLAGON_NATIVE_LINK_OPTIONS " " _native_link_flags)
list(JOIN FLAGON_PE_COMPILE_OPTIONS " " _pe_compile_flags)
list(JOIN FLAGON_PE_CXX_COMPILE_OPTIONS " " _pe_cxx_compile_flags)
list(JOIN FLAGON_PE_LINK_OPTIONS " " _pe_link_flags)
set(_unix_cflags      "${WINE_UNIX_OPT_FLAGS} -fno-omit-frame-pointer -ftrivial-auto-var-init=zero ${X86_64_ARCH_FLAGS} -I${X86_DEPS}/include -I${X86_DEPS}/include/freetype2 ${_native_compile_flags}")
set(_unix_cxxflags    "${_unix_cflags} ${_native_cxx_compile_flags}")
set(_unix_ldflags     "-L${X86_DEPS}/lib ${_native_link_flags}")
set(_i386_pe_cflags   "${WINE_PE_OPT_FLAGS} -ftrivial-auto-var-init=zero ${I386_ARCH_FLAGS} ${_pe_compile_flags}")
set(_x86_64_pe_cflags "${WINE_PE_OPT_FLAGS} -ftrivial-auto-var-init=zero ${X86_64_ARCH_FLAGS} ${_pe_compile_flags}")
# Wine selects CXXFLAGS instead of CFLAGS for C++ sources; retain the complete
# architecture/optimization policy along with C++-specific visibility options.
set(_i386_pe_cxxflags "${_i386_pe_cflags} ${_pe_cxx_compile_flags}")
set(_x86_64_pe_cxxflags "${_x86_64_pe_cflags} ${_pe_cxx_compile_flags}")
set(_flags_sig "bt=${BUILD_TYPE}|tc=clang23+llvm-mingw23|unix=${_unix_cflags}|unix-cxx=${_unix_cxxflags}|unix-ld=${_unix_ldflags}|i386=${_i386_pe_cflags}|i386-cxx=${_i386_pe_cxxflags}|x86_64=${_x86_64_pe_cflags}|x86_64-cxx=${_x86_64_pe_cxxflags}|pe-ld=${_pe_link_flags}")
set(_flags_stamp      "${_build_dir}/.flagon-cflags")

if(EXISTS "${_build_dir}/Makefile")
    set(_cur_sig "")
    if(EXISTS "${_flags_stamp}")
        file(READ "${_flags_stamp}" _cur_sig)
        string(STRIP "${_cur_sig}" _cur_sig)
    endif()
    if(NOT "${_cur_sig}" STREQUAL "${_flags_sig}")
        message(STATUS "=== Wine toolchain/flags changed; wiping stale build tree (${_build_dir}) ===")
        file(REMOVE_RECURSE "${_build_dir}")
        file(MAKE_DIRECTORY "${_build_dir}")
    endif()
endif()

# macOS uses CoreAudio, winemac.drv, CoreText, IOKit, and libSystem unwind.
set(_darwin_without_flags
    --without-x
    --without-wayland
    --without-oss
    --without-fontconfig
    --without-dbus
    --without-udev
    --without-unwind
)

set(_clean_env_prefix /usr/bin/arch -x86_64 /usr/bin/env -i
    "HOME=$ENV{HOME}"
    "TMPDIR=${_tmpdir}"
    "PATH=${_clean_path}"
    "DEVELOPER_DIR=$ENV{DEVELOPER_DIR}"
    "MACOSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
    ${_ccache_env_args}
)
set(_install_env_prefix /usr/bin/arch -x86_64 /usr/bin/env
    "PATH=${_clean_path}"
    "DEVELOPER_DIR=$ENV{DEVELOPER_DIR}"
    "MACOSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
    ${_ccache_env_args}
)

set(_pkg_cfg_dirs "${X86_DEPS}/lib/pkgconfig:${X86_DEPS}/share/pkgconfig:${FFMPEG_DIR}/lib/pkgconfig")

# Persistent state contains digests only; do not write environment/argv values.
set(_reset_options "")
# Do not let make regenerate a stale Makefile with the old configure command
# before cleaning; the complete explicit configure command runs immediately next.
set(_reset_command ${_clean_env_prefix} "${_make_name}" -f Makefile -o Makefile clean)
foreach(_arg IN LISTS _reset_command)
    list(APPEND _reset_options "--reset-arg=${_arg}")
endforeach()
message(STATUS "=== Configuring Wine (x86_64) ===")
# msi and unicows require odbccp32 and rasapi32 respectively, even without
# Unix ODBC or RAS support. Keep those PE DLLs enabled.
flagon_run(
    COMMAND "${PYTHON3_EXECUTABLE}" "${CMAKE_CURRENT_LIST_DIR}/ProtonConfigureCache.py"
        --source "${_wine_src}"
        --tree "${LLVM_MINGW_DIR}" --tree "${LLVM_HOST_DIR}" --tree "${CLANG23_BIN}"
        --tree "${MACOS_SDK}" --tree "${X86_DEPS}" --tree "${FFMPEG_DIR}"
        --tree "${_pkg_config}"
        --tree "${REPO_ROOT}/cmake/BuildPolicy.cmake"
        --tool-path "${_clean_path}"
        --output "${_build_dir}/Makefile" --output "${_build_dir}/config.status"
        --output "${_build_dir}/include/config.h"
        --stamp "${_build_dir}/.flagon-configure.json" --cwd "${_build_dir}"
        ${_reset_options}
        -- ${_clean_env_prefix}
        "CC=${_cc_cmd}"
        "CXX=${_cxx_cmd}"
        "OBJC=${_cc_cmd}"
        "OBJCFLAGS=${_unix_cflags}"
        "PKG_CONFIG=${_pkg_config}"
        "PKG_CONFIG_PATH=${_pkg_cfg_dirs}"
        "PKG_CONFIG_LIBDIR=${_pkg_cfg_dirs}"
        "LDFLAGS=${_unix_ldflags}"
        "CFLAGS=${_unix_cflags}"
        "CXXFLAGS=${_unix_cxxflags}"
        "i386_CFLAGS=${_i386_pe_cflags}"
        "i386_CXXFLAGS=${_i386_pe_cxxflags}"
        "i386_LDFLAGS=${_pe_link_flags}"
        "x86_64_CFLAGS=${_x86_64_pe_cflags}"
        "x86_64_CXXFLAGS=${_x86_64_pe_cxxflags}"
        "x86_64_LDFLAGS=${_pe_link_flags}"
        "CPPFLAGS=-I${X86_DEPS}/include -I${X86_DEPS}/include/freetype2"
        ../configure
            --enable-archs=i386,x86_64
            --with-mingw=llvm-mingw
            --with-vulkan
            --without-gstreamer
            ${_darwin_without_flags}
            --disable-tests
            --disable-winedbg
            --without-usb
            --without-v4l2
            --without-gphoto
            --disable-win16
            --disable-winebth.sys
            --disable-clock
            --disable-eject
            --disable-msinfo32
            --disable-oleview
            --disable-progman
            --disable-tabtip
            --disable-uninstaller
            --disable-view
            --disable-whoami
            --disable-winefile
            --disable-winemine
            --disable-winver
            --disable-write
            --disable-wusa
            --disable-light.msstyles
            --disable-wordpad
            --disable-notepad
            --disable-winhlp32
            --disable-hh
            --disable-iexplore
            --disable-taskmgr
            --disable-twain_32
            --disable-twaindsm
            --disable-wiaservc
            --disable-printui
            --disable-spoolsv
            --disable-wineps.drv
            --disable-localspl
            --disable-xpsprint
            --disable-xpssvcs
            --disable-prntvpt
            --disable-sti
            --disable-tapi32
            --disable-rasdlg
            --disable-mapi32
            --disable-winemapi
            --disable-winscard
            --disable-scarddlg
            --disable-ctapi32
            --disable-odbc32
            --disable-odbcbcp
            --disable-odbccu32
            --disable-msado15
            --disable-oledb32
            --disable-msdasql
            --disable-activeds
            --disable-activeds.tlb
            --disable-adsldp
            --disable-adsldpc
            --disable-winsqlite3
            --disable-sapi
            --disable-windows.media.speech
            --disable-wmp
            --disable-wmplayer
            --disable-opencl
            --disable-qcap
            --disable-kerberos
            --disable-wscript
            --disable-cscript
            --disable-winemenubuilder
            --disable-dxdiag
            --disable-klist
            --disable-cabarc
            --disable-netstat
            --disable-msidb
            --disable-systeminfo
            --disable-schtasks
            --disable-wmic
            --disable-fsutil
            --disable-ngen
            --disable-mshtml
            --disable-mshtml.tlb
            --disable-npmshtml
            --disable-jscript
            --disable-vbscript
            --disable-scrrun
            --disable-wshom.ocx
            --disable-mshta
            --disable-ieproxy
            --disable-inetcomm
            --disable-msvcrtd
            --disable-crtdll
            --disable-msvcrt20
            --disable-msvcrt40
            --disable-msvcirt
            --disable-msvcp60
            --disable-msvcp70
            --disable-msvcp71
            --disable-msvcr70
            --disable-msvcr71
            --disable-msvcm80
            --disable-msvcm90
            --disable-msvcp120_app
            --disable-msvcr120_app
            --without-opencl
            --without-alsa
            --without-pulse
            --without-inotify
            --without-capi
            --without-sane
            --without-netapi
            --without-cups
            --without-krb5
            --without-gssapi
            --without-pcap
            --without-pcsclite
            --without-gettext
            --without-gettextpo
            --without-gcrypt
            --without-hwloc
            --without-piper
            --without-vosk
    WORKING_DIRECTORY "${_build_dir}"
)
file(READ "${_build_dir}/include/config.h" _wine_config_h)
if(NOT _wine_config_h MATCHES "#define HAVE_MTLDEVICE_REGISTRYID 1")
    message(FATAL_ERROR
        "Proton configure failed to detect HAVE_MTLDEVICE_REGISTRYID! "
        "Check OBJC compiler wrapper in ${_build_dir}/config.log — without Metal GPU "
        "registry IDs winemac.drv returns 0 adapters and breaks display/DPI queries.")
endif()
if(NOT _wine_config_h MATCHES "#define HAVE_STATIC_VULKAN 1")
    message(FATAL_ERROR
        "Proton configure failed to detect HAVE_STATIC_VULKAN! "
        "Rebuild 'x86-deps' so ${X86_DEPS}/lib/libvulkan.a exists.")
endif()
file(WRITE "${_flags_stamp}" "${_flags_sig}\n")

# Ensure C++26 runtime/media and x87-jit archives exist (when BuildProton.cmake is invoked standalone).
if(NOT EXISTS "${FLAGON_MEDIA_LIB}" OR NOT EXISTS "${FLAGON_WMQUEUE_I386_LIB}" OR
   NOT EXISTS "${FLAGON_WMQUEUE_X86_64_LIB}" OR NOT EXISTS "${FLAGON_X87JIT_NTDLL_LIB}")
    message(STATUS "=== Building C++26 runtime/media engine & x87-jit via CMake ===")
    flagon_run(
        COMMAND "${CMAKE_COMMAND}" --build "${FLAGON_CMAKE_BINARY_DIR}"
                --target flagon-media flagon-wmqueue x87-jit --parallel "${BUILD_JOBS}"
    )
endif()

# Wine's makedep does not track UNIX_LIBS or EXTRADLLFLAGS static archives as
# prerequisites; invalidate modules whenever our static .a libraries are newer
# so incremental Wine builds never silently ship stale code.
set(_ffmpeg_lib "${FFMPEG_DIR}/lib/libavcodec.a")
set(_ffmpeg_fmt_lib "${FFMPEG_DIR}/lib/libavformat.a")
set(_vulkan_lib "${X86_DEPS}/lib/libvulkan.a")
set(_winedmo_so "${_build_dir}/dlls/winedmo/winedmo.so")
set(_win32u_so  "${_build_dir}/dlls/win32u/win32u.so")
set(_wmvcore_32 "${_build_dir}/dlls/wmvcore/i386-windows/wmvcore.dll")
set(_wmvcore_64 "${_build_dir}/dlls/wmvcore/x86_64-windows/wmvcore.dll")
set(_ntdll_32   "${_build_dir}/dlls/ntdll/i386-windows/ntdll.dll")

if(EXISTS "${_winedmo_so}")
    if("${FLAGON_MEDIA_LIB}" IS_NEWER_THAN "${_winedmo_so}" OR
       "${_ffmpeg_lib}" IS_NEWER_THAN "${_winedmo_so}" OR
       "${_ffmpeg_fmt_lib}" IS_NEWER_THAN "${_winedmo_so}")
        file(REMOVE "${_winedmo_so}")
    endif()
endif()
if(EXISTS "${_win32u_so}" AND EXISTS "${_vulkan_lib}" AND "${_vulkan_lib}" IS_NEWER_THAN "${_win32u_so}")
    file(REMOVE "${_win32u_so}")
endif()
if(EXISTS "${_wmvcore_32}" AND "${FLAGON_WMQUEUE_I386_LIB}" IS_NEWER_THAN "${_wmvcore_32}")
    file(REMOVE "${_wmvcore_32}")
endif()
if(EXISTS "${_wmvcore_64}" AND "${FLAGON_WMQUEUE_X86_64_LIB}" IS_NEWER_THAN "${_wmvcore_64}")
    file(REMOVE "${_wmvcore_64}")
endif()
if(EXISTS "${_ntdll_32}" AND "${FLAGON_X87JIT_NTDLL_LIB}" IS_NEWER_THAN "${_ntdll_32}")
    file(REMOVE "${_ntdll_32}")
endif()

# Refresh makedep's header graph after ordinary source changes even when configure
# is reused. This also handles newly added includes in existing translation units.
flagon_run(COMMAND ${_clean_env_prefix} "${_make_name}" depend
    WORKING_DIRECTORY "${_build_dir}")

message(STATUS "=== Building Wine (x86_64) with ${BUILD_JOBS} core(s) ===")
flagon_run(
    COMMAND ${_clean_env_prefix} "${_make_name}" "-j${BUILD_JOBS}"
    WORKING_DIRECTORY "${_build_dir}"
)

# makedep may legitimately refresh Makefile after a new include/source edge.
# Retain its successful graph without accepting changes to configure outputs.
flagon_run(COMMAND "${PYTHON3_EXECUTABLE}" "${CMAKE_CURRENT_LIST_DIR}/ProtonConfigureCache.py"
    --record-makefile "${_build_dir}/.flagon-configure.json" "${_build_dir}/Makefile")

message(STATUS "=== Installing to ${INSTALL_DIR} ===")
file(MAKE_DIRECTORY "${INSTALL_DIR}")
set(_tmp_install   "${FLAGON_CMAKE_BINARY_DIR}/.proton-tmpinstall")
set(_wine_stage    "${INSTALL_DIR}/.Wine-stage")
set(_version_stage "${INSTALL_DIR}/.FlagonWineVersion.plist.stage")
file(REMOVE_RECURSE "${_tmp_install}" "${_wine_stage}" "${_version_stage}")
file(MAKE_DIRECTORY "${_tmp_install}" "${_wine_stage}")

flagon_run(
    COMMAND ${_install_env_prefix} "${_make_name}" install "DESTDIR=${_tmp_install}"
    WORKING_DIRECTORY "${_build_dir}"
)

include("${CMAKE_CURRENT_LIST_DIR}/StageProton.cmake")

# Only record the configuration after successful staging.
file(SHA256 "${FLAGON_BUILD_ENV_FILE}" _installed_configuration)
file(WRITE "${INSTALL_DIR}/.proton-built" "${_installed_configuration}\n")
