# Build Proton (vendor/proton-wine) x86_64 and delegate staging/packaging to StageProton.cmake.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")

if(FLAGON_IS_MACOS)
    set(ENV{PATH} "${BREW_PREFIX}/bin:$ENV{PATH}")
    flagon_require_clang23_wrappers()
endif()
flagon_require_llvm_mingw()

set(_wine_src  "${VENDOR_DIR}/proton-wine")
set(_build_dir "${_wine_src}/build")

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
file(WRITE "${_wine_src}/po/Makefile.in" "SOURCES = \\\n\t${_po_joined}\n")

flagon_require_tools(autoreconf)
if(NOT PYTHON3_EXECUTABLE)
    message(FATAL_ERROR "Python3 interpreter not found at configure time.")
endif()
if(NOT PERL_EXECUTABLE)
    message(FATAL_ERROR "Perl interpreter not found at configure time.")
endif()

# Regenerate protocol, Vulkan and configure inputs only when configure is missing
# or generator sources are newer (avoids unnecessary dirtying & rebuilds on incremental runs).
set(_need_regen FALSE)
if(NOT EXISTS "${_wine_src}/configure" OR NOT EXISTS "${_wine_src}/dlls/winevulkan/vulkan_thunks.c")
    set(_need_regen TRUE)
else()
    foreach(_gen_in configure.ac server/protocol.def dlls/winevulkan/vk.xml)
        if(EXISTS "${_wine_src}/${_gen_in}" AND "${_wine_src}/${_gen_in}" IS_NEWER_THAN "${_wine_src}/configure")
            set(_need_regen TRUE)
        endif()
    endforeach()
endif()
if(_need_regen)
    message(STATUS "=== Regenerating Wine build inputs (generator bootstrap) ===")
    file(REMOVE "${_wine_src}/configure")
    flagon_run(COMMAND ./tools/make_requests                                   WORKING_DIRECTORY "${_wine_src}")
    flagon_run(COMMAND "${PYTHON3_EXECUTABLE}" dlls/winevulkan/make_vulkan     WORKING_DIRECTORY "${_wine_src}")
    flagon_run(COMMAND ./tools/make_specfiles                                  WORKING_DIRECTORY "${_wine_src}")
    flagon_run(COMMAND autoreconf -f                                           WORKING_DIRECTORY "${_wine_src}")
endif()

if(NOT EXISTS "${X86_DEPS}/.built")
    message(FATAL_ERROR "x86_64 libraries not found in ${X86_DEPS}. Build target 'x86-deps' first.")
endif()

# Keep the build tree for incremental builds. clean-proton removes it.
file(MAKE_DIRECTORY "${_build_dir}")

flagon_wine_clean_path(_clean_path)

set(_pkg_config "${PKG_CONFIG_EXECUTABLE}")
if(FLAGON_IS_MACOS)
    set(_cc_base    "${CLANG23_BIN}/clang23-macos-x86_64")
    set(_cxx_base   "${CLANG23_BIN}/clangxx23-macos-x86_64")
    set(_make_name  "make")
    set(_default_tmpdir "/private/tmp")
else()
    find_program(_cc_base    NAMES clang23 clang cc REQUIRED)
    find_program(_cxx_base   NAMES clang++23 clang++ c++ REQUIRED)
    find_program(_gmake_exe  NAMES gmake)
    if(_gmake_exe)
        set(_make_name "gmake")
    else()
        set(_make_name "make")
    endif()
    set(_default_tmpdir "/tmp")
endif()

if(DEFINED ENV{TMPDIR} AND NOT "$ENV{TMPDIR}" STREQUAL "")
    set(_tmpdir "$ENV{TMPDIR}")
else()
    set(_tmpdir "${_default_tmpdir}")
endif()

if(USE_CCACHE)
    set(_ccache_val "1")
    set(_cc_cmd  "ccache ${_cc_base} -std=gnu23")
    set(_cxx_cmd "ccache ${_cxx_base} -std=gnu++26")
    message(STATUS "=== Using ccache (FLAGON_CCACHE=0 to disable) ===")
else()
    set(_ccache_val "0")
    set(_cc_cmd  "${_cc_base} -std=gnu23")
    set(_cxx_cmd "${_cxx_base} -std=gnu++26")
endif()

# Unified Rosetta 2 / x86-64-v3 + C23 auto-var zero-init flags driven by BUILD_TYPE.
set(_unix_cflags      "${WINE_UNIX_OPT_FLAGS} -fno-omit-frame-pointer -ftrivial-auto-var-init=zero ${X86_64_ARCH_FLAGS} -I${X86_DEPS}/include -I${X86_DEPS}/include/freetype2")
set(_i386_pe_cflags   "${WINE_PE_OPT_FLAGS} -ftrivial-auto-var-init=zero ${I386_ARCH_FLAGS}")
set(_x86_64_pe_cflags "${WINE_PE_OPT_FLAGS} -ftrivial-auto-var-init=zero ${X86_64_ARCH_FLAGS}")
set(_flags_sig        "bt=${BUILD_TYPE}|tc=clang23+llvm-mingw23|unix=${_unix_cflags}|i386=${_i386_pe_cflags}|x86_64=${_x86_64_pe_cflags}")
set(_flags_stamp      "${_build_dir}/.whisky-cflags")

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

set(_unix_ldflags "-L${X86_DEPS}/lib")
set(_darwin_without_flags "")
if(FLAGON_IS_MACOS)
    # macOS uses CoreAudio, winemac.drv, CoreText, IOKit, and libSystem unwind.
    # Kept enabled on FreeBSD (which needs OSS, Wayland/X11, Fontconfig, devd/udev, libunwind).
    set(_darwin_without_flags
        --without-x
        --without-wayland
        --without-oss
        --without-fontconfig
        --without-dbus
        --without-udev
        --without-unwind
    )
    set(_unix_ldflags "${_unix_ldflags} -Wl,-dead_strip -Wl,-dead_strip_dylibs")
else()
    set(_unix_cflags  "${_unix_cflags} -ffunction-sections -fdata-sections")
    set(_unix_ldflags "${_unix_ldflags} -Wl,--gc-sections")
endif()

set(_clean_env_prefix /usr/bin/env -i
    "HOME=$ENV{HOME}"
    "TMPDIR=${_tmpdir}"
    "PATH=${_clean_path}"
    "FLAGON_CCACHE=${_ccache_val}"
    "WHISKY_CCACHE=${_ccache_val}"
)
set(_install_env_prefix /usr/bin/env
    "PATH=${_clean_path}"
    "FLAGON_CCACHE=${_ccache_val}"
    "WHISKY_CCACHE=${_ccache_val}"
)
if(FLAGON_IS_MACOS)
    set(_clean_env_prefix /usr/bin/arch -x86_64 ${_clean_env_prefix}
        "DEVELOPER_DIR=$ENV{DEVELOPER_DIR}"
        "MACOSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
    )
    set(_install_env_prefix /usr/bin/arch -x86_64 ${_install_env_prefix}
        "DEVELOPER_DIR=$ENV{DEVELOPER_DIR}"
        "MACOSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
    )
endif()

set(_pkg_cfg_dirs "${X86_DEPS}/lib/pkgconfig:${X86_DEPS}/share/pkgconfig:${FFMPEG_DIR}/lib/pkgconfig")

message(STATUS "=== Configuring Wine (x86_64) ===")
flagon_run(
    COMMAND ${_clean_env_prefix}
        "CC=${_cc_cmd}"
        "CXX=${_cxx_cmd}"
        "OBJC=${_cc_cmd}"
        "OBJCFLAGS=${_unix_cflags}"
        "PKG_CONFIG=${_pkg_config}"
        "PKG_CONFIG_PATH=${_pkg_cfg_dirs}"
        "PKG_CONFIG_LIBDIR=${_pkg_cfg_dirs}"
        "LDFLAGS=${_unix_ldflags}"
        "CFLAGS=${_unix_cflags}"
        "CXXFLAGS=${_unix_cflags} -fvisibility-inlines-hidden"
        "i386_CFLAGS=${_i386_pe_cflags}"
        "x86_64_CFLAGS=${_x86_64_pe_cflags}"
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
            --disable-rasapi32
            --disable-rasdlg
            --disable-mapi32
            --disable-winemapi
            --disable-winscard
            --disable-scarddlg
            --disable-ctapi32
            --disable-odbc32
            --disable-odbcbcp
            --disable-odbccp32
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
if(FLAGON_IS_MACOS)
    file(READ "${_build_dir}/include/config.h" _wine_config_h)
    if(NOT _wine_config_h MATCHES "#define HAVE_MTLDEVICE_REGISTRYID 1")
        message(FATAL_ERROR
            "Proton configure failed to detect HAVE_MTLDEVICE_REGISTRYID! "
            "Check OBJC compiler wrapper in ${_build_dir}/config.log — without Metal GPU "
            "registry IDs winemac.drv returns 0 adapters and breaks display/DPI queries.")
    endif()
endif()
file(WRITE "${_flags_stamp}" "${_flags_sig}\n")

# Ensure C++26 runtime/media and x87-jit archives exist (when BuildProton.cmake is invoked standalone).
if(NOT EXISTS "${FLAGON_MEDIA_LIB}" OR NOT EXISTS "${FLAGON_WMQUEUE_I386_LIB}" OR
   NOT EXISTS "${FLAGON_WMQUEUE_X86_64_LIB}" OR NOT EXISTS "${FLAGON_X87JIT_DLL}")
    message(STATUS "=== Building C++26 runtime/media engine & x87-jit via CMake ===")
    flagon_run(
        COMMAND "${CMAKE_COMMAND}" --build "${FLAGON_CMAKE_BINARY_DIR}"
                --target flagon-media flagon-wmqueue x87-jit --parallel "${BUILD_JOBS}"
    )
endif()

# Wine's makedep does not track UNIX_LIBS or EXTRADLLFLAGS static archives as
# prerequisites; invalidate winedmo.so / wmvcore.dll whenever our C++26 .a
# libraries are newer so incremental Wine builds never silently ship stale code.
set(_ffmpeg_lib "${FFMPEG_DIR}/lib/libavcodec.a")
set(_winedmo_so "${_build_dir}/dlls/winedmo/winedmo.so")
set(_wmvcore_32 "${_build_dir}/dlls/wmvcore/i386-windows/wmvcore.dll")
set(_wmvcore_64 "${_build_dir}/dlls/wmvcore/x86_64-windows/wmvcore.dll")

if(EXISTS "${_winedmo_so}")
    if("${FLAGON_MEDIA_LIB}" IS_NEWER_THAN "${_winedmo_so}" OR "${_ffmpeg_lib}" IS_NEWER_THAN "${_winedmo_so}")
        file(REMOVE "${_winedmo_so}")
    endif()
endif()
if(EXISTS "${_wmvcore_32}" AND "${FLAGON_WMQUEUE_I386_LIB}" IS_NEWER_THAN "${_wmvcore_32}")
    file(REMOVE "${_wmvcore_32}")
endif()
if(EXISTS "${_wmvcore_64}" AND "${FLAGON_WMQUEUE_X86_64_LIB}" IS_NEWER_THAN "${_wmvcore_64}")
    file(REMOVE "${_wmvcore_64}")
endif()

message(STATUS "=== Building Wine (x86_64) with ${BUILD_JOBS} core(s) ===")
flagon_run(
    COMMAND ${_clean_env_prefix} "${_make_name}" "-j${BUILD_JOBS}"
    WORKING_DIRECTORY "${_build_dir}"
)

message(STATUS "=== Installing to ${INSTALL_DIR} ===")
file(MAKE_DIRECTORY "${INSTALL_DIR}")
set(_tmp_install   "${BUILD_ROOT_DIR}/.proton-tmpinstall")
set(_wine_stage    "${INSTALL_DIR}/.Wine-stage")
set(_version_stage "${INSTALL_DIR}/.WhiskyWineVersion.plist.stage")
file(REMOVE_RECURSE "${_tmp_install}" "${_wine_stage}" "${_version_stage}")
file(MAKE_DIRECTORY "${_tmp_install}" "${_wine_stage}")

flagon_run(
    COMMAND ${_install_env_prefix} "${_make_name}" install "DESTDIR=${_tmp_install}"
    WORKING_DIRECTORY "${_build_dir}"
)

include("${CMAKE_CURRENT_LIST_DIR}/StageProton.cmake")
