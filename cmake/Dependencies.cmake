# External / vendored dependencies managed via CMake's official ExternalProject module.
#
# All ExternalProject_Add targets use EXCLUDE_FROM_ALL TRUE so normal builds (e.g. `app`)
# never trigger multi-hour vendor rebuilds when stamps already exist on disk, while
# `ensure-<dep>` resolves prerequisites automatically on fresh checkouts and explicit
# `--target <dep>` builds or updates the dependency on demand.

include(ExternalProject)

set(FLAGON_DOWNLOADS_DIR    "${CMAKE_SOURCE_DIR}/build/downloads")
set(FLAGON_LLVM_MINGW_STAMP "${FLAGON_LLVM_HOST_DIR}/.mingw-built")
set(FLAGON_X86_DEPS_STAMP   "${FLAGON_X86_DEPS}/.built")
set(FLAGON_FFMPEG_STAMP     "${FLAGON_FFMPEG_DIR}/lib/libavcodec.a")
set(FLAGON_HOST_CURL_DIR    "${FLAGON_VENDOR_DIR}/host-curl")
set(FLAGON_HOST_CURL_STAMP  "${FLAGON_HOST_CURL_DIR}/.built")
set(_cmake_scripts          "${CMAKE_SOURCE_DIR}/cmake/scripts")
set(_post_step_script       "${_cmake_scripts}/ExternalPostStep.cmake")
set(_ep_root                "${CMAKE_BINARY_DIR}/external")

# Official `cmake -E env --unset=...` clears ambient cross-compilation pollution.
set(_ep_clean_env
    "${CMAKE_COMMAND}" -E env
    --unset=LD_LIBRARY_PATH --unset=LIBRARY_PATH
    --unset=DYLD_LIBRARY_PATH --unset=DYLD_FALLBACK_LIBRARY_PATH
    --unset=CPATH --unset=C_INCLUDE_PATH --unset=CPLUS_INCLUDE_PATH --unset=OBJC_INCLUDE_PATH
    --unset=PKG_CONFIG_PATH --unset=LDFLAGS --unset=CPPFLAGS --unset=CFLAGS --unset=CXXFLAGS --unset=OBJCFLAGS
)

set(_ep_ccache_cmake_args "")
set(_ep_ccache_prefix "")
if(FLAGON_USE_CCACHE)
    set(_ep_ccache_cmake_args
        "-DCMAKE_C_COMPILER_LAUNCHER=${FLAGON_CCACHE_PROGRAM}"
        "-DCMAKE_CXX_COMPILER_LAUNCHER=${FLAGON_CCACHE_PROGRAM}"
    )
    set(_ep_ccache_prefix "${FLAGON_CCACHE_PROGRAM} ")
endif()

# Pinned dependency versions & SHA-256 digests (shared across host-curl, x86-deps, vulkan-validation)
set(_GMP_VER            "6.3.0")
set(_GMP_SHA            "a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898")
set(_NETTLE_VER         "3.10.2")
set(_NETTLE_SHA         "fe9ff51cb1f2abb5e65a6b8c10a92da0ab5ab6eaf26e7fc2b675c45f1fb519b5")
set(_LIBTASN1_VER       "4.21.0")
set(_LIBTASN1_SHA       "1d8a444a223cc5464240777346e125de51d8e6abf0b8bac742ac84609167dc87")
set(_GNUTLS_VER         "3.8.14")
set(_GNUTLS_SHA         "7e2d258071f5db9620aa7ff34259331d004f7beafa3eb18560cfaf60acfbf02a")
set(_FREETYPE_VER       "2.15.0")
set(_FREETYPE_SHA       "93cd47eb719c325107f2d3cf087d06299e944c3b48a40b55537302304dea1dd5")
set(_VULKAN_VER         "vulkan-sdk-1.4.363.0")
set(_VULKAN_HEADERS_SHA "4a078be12bef21cfebc09d878b77a63cff9d68f899254a0b00d0e37ef73e7f7e")
set(_VULKAN_LOADER_SHA  "941eff558fc74f248745fb7df367640cf89a8457f216dae498a74ae14b6ba6f7")
set(_VUL_SHA            "a5308b62e3bac84cf45c4d7dd5b830aabace4847fdb71f4fd7db3be034c2bebf")
set(_SPIRV_HEADERS_SHA  "5b3a0d099f5c7649e29c0938476c462e71d66ad89a0bde42fa1ba3eb476956c9")
set(_SPIRV_TOOLS_SHA    "e6c83a215538fbfd265ccf398d3877985055df1273dbed73912bd05307664688")
set(_VVL_SHA            "36720627913a591ae8ffc0f24b3c04f98af65242c9b7215d1944a85ff5b70e00")
set(_SPIRV_LLVM_VER     "v23.1.4")
set(_SPIRV_LLVM_SHA     "8fdf6e9f1991b883af31e7592bb535f7191a1f24438ad8b833099a0989725e86")
set(_SPIRV_LLVM_HDR_REV "5c6004e758e0c80185ef2cee93ae5c10fa342a5b")
set(_SPIRV_LLVM_HDR_SHA "cc1bdb9d3ecee75c00eab4e60387909d27152ec5f13ac928ee984ae952b6f70c")

function(_flagon_ensure_target dep_name stamp_file)
    if(EXISTS "${stamp_file}")
        add_custom_target(ensure-${dep_name})
    else()
        add_custom_target(ensure-${dep_name} DEPENDS ${dep_name})
    endif()
endfunction()

# ==============================================================================
# 0. llvm-host: Host Clang/Clang++/LLD/LLVM 23 toolchain from cyyever/llvm-project
#    Zero Homebrew LLVM dependency; bootstrapped with macOS CLT (or FreeBSD base) clang.
# ==============================================================================
set(_llvm_host_osx_args "")
if(FLAGON_IS_MACOS)
    set(_llvm_host_osx_args
        -DCMAKE_OSX_ARCHITECTURES=arm64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${FLAGON_MACOS_DEPLOYMENT_TARGET}"
        "-DCMAKE_OSX_SYSROOT=${FLAGON_MACOS_SDK}"
        -DCMAKE_MACOSX_RPATH=ON
        -DCMAKE_INSTALL_RPATH=@loader_path/../lib
        -DCOMPILER_RT_ENABLE_IOS=OFF
        -DCOMPILER_RT_ENABLE_WATCHOS=OFF
        -DCOMPILER_RT_ENABLE_TVOS=OFF
        -DCOMPILER_RT_ENABLE_XROS=OFF
        -DCOMPILER_RT_ENABLE_MACCATALYST=OFF
        -DDARWIN_osx_ARCHS=arm64|x86_64
        -DLIBCXX_ENABLE_VENDOR_AVAILABILITY_ANNOTATIONS=ON
        -DLIBCXX_PSTL_BACKEND=libdispatch
        -DLIBCXX_INSTALL_LIBRARY_DIR=lib/c++
        -DLIBCXXABI_INSTALL_LIBRARY_DIR=lib/c++
        -DLIBUNWIND_INSTALL_LIBRARY_DIR=lib/unwind
    )
else()
    set(_llvm_host_osx_args
        "-DCMAKE_INSTALL_RPATH=\$ORIGIN/../lib"
    )
endif()

ExternalProject_Add(ep_llvm_host
    PREFIX "${_ep_root}/llvm-host"
    SOURCE_DIR "${FLAGON_VENDOR_DIR}/llvm-project/llvm"
    BINARY_DIR "${FLAGON_VENDOR_DIR}/llvm23-build-host"
    DOWNLOAD_COMMAND ""
    LIST_SEPARATOR |
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS
        -DCMAKE_BUILD_TYPE=Release
        "-DCMAKE_C_COMPILER=${FLAGON_BOOTSTRAP_CC}"
        "-DCMAKE_CXX_COMPILER=${FLAGON_BOOTSTRAP_CXX}"
        "-DCMAKE_INSTALL_PREFIX=${FLAGON_LLVM_HOST_DIR}"
        -DLLVM_TARGETS_TO_BUILD=X86|AArch64
        -DLLVM_ENABLE_PROJECTS=clang|lld|clang-tools-extra
        -DLLVM_ENABLE_RUNTIMES=compiler-rt|libcxx|libcxxabi|libunwind
        -DLLVM_BUILD_LLVM_DYLIB=ON
        -DLLVM_LINK_LLVM_DYLIB=ON
        -DCLANG_LINK_CLANG_DYLIB=ON
        -DLLVM_ENABLE_ZLIB=ON
        -DLLVM_ENABLE_Z3_SOLVER=OFF
        -DLLVM_ENABLE_ZSTD=OFF
        -DLLVM_ENABLE_LIBXML2=OFF
        -DLLVM_ENABLE_TERMINFO=OFF
        -DLLVM_ENABLE_LIBEDIT=OFF
        -DLLVM_ENABLE_CURSES=OFF
        -DLLVM_ENABLE_FFI=OFF
        -DLLVM_ENABLE_CURL=OFF
        -DLLVM_ENABLE_HTTPLIB=OFF
        -DLLVM_ENABLE_TELEMETRY=OFF
        -DLLVM_ENABLE_ASSERTIONS=OFF
        -DLLVM_INCLUDE_TESTS=OFF
        -DLLVM_BUILD_TESTS=OFF
        -DLLVM_INCLUDE_BENCHMARKS=OFF
        -DLLVM_INCLUDE_EXAMPLES=OFF
        -DLLVM_BUILD_EXAMPLES=OFF
        -DLLVM_INCLUDE_DOCS=OFF
        -DLLVM_BUILD_DOCS=OFF
        -DLLVM_ENABLE_BINDINGS=OFF
        -DLLVM_ENABLE_OCAMLDOC=OFF
        -DLLVM_INSTALL_UTILS=OFF
        -DLLVM_OPTIMIZED_TABLEGEN=ON
        -DCLANG_ENABLE_ARCMT=OFF
        -DCLANG_ENABLE_STATIC_ANALYZER=OFF
        -DCLANG_ENABLE_CLANGD=OFF
        -DCLANG_TIDY_ENABLE_STATIC_ANALYZER=OFF
        -DLLVM_ENABLE_LIBPFM=OFF
        -DLLVM_BUILD_LLVM_C_DYLIB=OFF
        -DLLVM_TOOL_LLVM_EXEGESIS_BUILD=OFF
        -DLLVM_TOOL_LLVM_MCA_BUILD=OFF
        -DLLVM_TOOL_LLVM_REDUCE_BUILD=OFF
        -DLLVM_TOOL_LLVM_XRAY_BUILD=OFF
        -DLLVM_TOOL_LLVM_JITLINK_BUILD=OFF
        -DLLVM_TOOL_LLVM_PROFGEN_BUILD=OFF
        -DCOMPILER_RT_BUILD_ORC=OFF
        -DCOMPILER_RT_BUILD_XRAY=OFF
        -DCOMPILER_RT_BUILD_MEMPROF=OFF
        -DCOMPILER_RT_BUILD_CTX_PROFILE=OFF
        -DLIBCXX_ENABLE_TIME_ZONE_DATABASE=OFF
        ${_llvm_host_osx_args}
        ${_ep_ccache_cmake_args}
    BUILD_COMMAND "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}" --target install
    EXCLUDE_FROM_ALL TRUE
)
ExternalProject_Add_Step(ep_llvm_host verify
    COMMAND "${CMAKE_COMMAND}" -DMODE=verify_llvm_host
        "-DPREFIX=${FLAGON_LLVM_HOST_DIR}"
        -P "${_post_step_script}"
    DEPENDEES install
)
add_custom_target(llvm-host DEPENDS ep_llvm_host)
_flagon_ensure_target(llvm-host "${FLAGON_LLVM_HOST_STAMP}")

if(NOT FLAGON_LLVM_HOST_READY)
    return()
endif()

# Shared ExternalProject GnuTLS 3.8.14 static stack (GMP + Nettle + libtasn1 + GnuTLS).
function(_flagon_add_gnutls_ep ns)
    cmake_parse_arguments(ARG "" "PREFIX;HOST_TRIPLE;BUILD_TRIPLE;CC_CMD;LDFLAGS;CFLAGS" "EXTRA_GNUTLS_ARGS" ${ARGN})
    set(_env ${_ep_clean_env} "PKG_CONFIG_LIBDIR=${ARG_PREFIX}/lib/pkgconfig")
    set(_cfg_common
        "--host=${ARG_HOST_TRIPLE}" "--build=${ARG_BUILD_TRIPLE}" "--prefix=${ARG_PREFIX}"
        --enable-static --disable-shared --with-pic
        "CC=${ARG_CC_CMD}" "CPPFLAGS=-I${ARG_PREFIX}/include"
        "LDFLAGS=${ARG_LDFLAGS}" "CFLAGS=${ARG_CFLAGS}"
    )

    ExternalProject_Add(${ns}_gmp
        PREFIX "${_ep_root}/${ns}/gmp"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://mirrors.tuna.tsinghua.edu.cn/gnu/gmp/gmp-${_GMP_VER}.tar.xz"
            "https://mirrors.ustc.edu.cn/gnu/gmp/gmp-${_GMP_VER}.tar.xz"
        URL_HASH "SHA256=${_GMP_SHA}"
        BUILD_IN_SOURCE TRUE
        CONFIGURE_COMMAND ${_env} ./configure ${_cfg_common} --disable-cxx
        BUILD_COMMAND     ${_env} "${FLAGON_MAKE_EXECUTABLE}" "-j${FLAGON_BUILD_JOBS}"
        INSTALL_COMMAND   ${_env} "${FLAGON_MAKE_EXECUTABLE}" install
        EXCLUDE_FROM_ALL TRUE
    )
    ExternalProject_Add_Step(${ns}_gmp fold_pc
        COMMAND "${CMAKE_COMMAND}" -DMODE=fold_pc "-DPC_FILE=${ARG_PREFIX}/lib/pkgconfig/gmp.pc" -P "${_post_step_script}"
        DEPENDEES install
    )

    ExternalProject_Add(${ns}_nettle
        PREFIX "${_ep_root}/${ns}/nettle"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://mirrors.tuna.tsinghua.edu.cn/gnu/nettle/nettle-${_NETTLE_VER}.tar.gz"
            "https://mirrors.ustc.edu.cn/gnu/nettle/nettle-${_NETTLE_VER}.tar.gz"
        URL_HASH "SHA256=${_NETTLE_SHA}"
        DEPENDS ${ns}_gmp
        BUILD_IN_SOURCE TRUE
        CONFIGURE_COMMAND ${_env} ./configure ${_cfg_common}
            --disable-documentation --disable-openssl --disable-tools --disable-gcov --disable-mini-gmp
        BUILD_COMMAND     ${_env} "${FLAGON_MAKE_EXECUTABLE}" "-j${FLAGON_BUILD_JOBS}"
        INSTALL_COMMAND   ${_env} "${FLAGON_MAKE_EXECUTABLE}" install
        EXCLUDE_FROM_ALL TRUE
    )

    ExternalProject_Add(${ns}_libtasn1
        PREFIX "${_ep_root}/${ns}/libtasn1"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://mirrors.tuna.tsinghua.edu.cn/gnu/libtasn1/libtasn1-${_LIBTASN1_VER}.tar.gz"
            "https://mirrors.ustc.edu.cn/gnu/libtasn1/libtasn1-${_LIBTASN1_VER}.tar.gz"
        URL_HASH "SHA256=${_LIBTASN1_SHA}"
        BUILD_IN_SOURCE TRUE
        CONFIGURE_COMMAND ${_env} ./configure ${_cfg_common} --disable-doc
        BUILD_COMMAND     ${_env} "${FLAGON_MAKE_EXECUTABLE}" "-j${FLAGON_BUILD_JOBS}"
        INSTALL_COMMAND   ${_env} "${FLAGON_MAKE_EXECUTABLE}" install
        EXCLUDE_FROM_ALL TRUE
    )

    string(REGEX REPLACE "\\.[^.]+$" "" _gnutls_minor "${_GNUTLS_VER}")
    ExternalProject_Add(${ns}_gnutls
        PREFIX "${_ep_root}/${ns}/gnutls"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://www.gnupg.org/ftp/gcrypt/gnutls/v${_gnutls_minor}/gnutls-${_GNUTLS_VER}.tar.xz"
        URL_HASH "SHA256=${_GNUTLS_SHA}"
        DEPENDS ${ns}_gmp ${ns}_nettle ${ns}_libtasn1
        BUILD_IN_SOURCE TRUE
        CONFIGURE_COMMAND ${_env} ./configure ${_cfg_common}
            --with-included-unistring
            --without-p11-kit --without-idn --without-tpm --without-tpm2
            --without-brotli --without-zstd --without-zlib --without-leancrypto
            --disable-nls --disable-doc --disable-manpages --disable-tools
            --disable-tests --disable-cxx --disable-libdane
            --disable-srp-authentication --disable-psk-authentication
            --disable-anon-authentication --disable-dtls-srtp-support
            --disable-heartbeat-support --disable-gost --disable-padlock
            --disable-non-suiteb-curves --disable-tls13-interop
            --disable-ssl3-support --disable-ssl2-support --disable-ktls
            --disable-valgrind-tests --disable-seccomp-tests --disable-code-coverage
            --disable-openssl-compatibility --disable-full-test-suite
            ${ARG_EXTRA_GNUTLS_ARGS}
        BUILD_COMMAND     ${_env} "${FLAGON_MAKE_EXECUTABLE}" "-j${FLAGON_BUILD_JOBS}"
        INSTALL_COMMAND   ${_env} "${FLAGON_MAKE_EXECUTABLE}" install
        EXCLUDE_FROM_ALL TRUE
    )
    ExternalProject_Add_Step(${ns}_gnutls fold_pc
        COMMAND "${CMAKE_COMMAND}" -DMODE=fold_pc "-DPC_FILE=${ARG_PREFIX}/lib/pkgconfig/gnutls.pc" -P "${_post_step_script}"
        DEPENDEES install
    )
endfunction()

# ==============================================================================
# 1. host-curl: static host libcurl (vendor/curl) + static GnuTLS stack
# ==============================================================================
if(FLAGON_IS_MACOS)
    set(_hc_cc        "${FLAGON_ARM64_CC}")
    set(_hc_triple    "aarch64-apple-darwin")
    set(_hc_cflags    "-mmacosx-version-min=${FLAGON_SWIFT_DEPLOYMENT_TARGET} -isysroot ${FLAGON_SWIFT_SDK}")
    set(_hc_ldflags   "-L${FLAGON_HOST_CURL_DIR}/lib ${_hc_cflags} -Wl,-dead_strip -Wl,-dead_strip_dylibs")
    set(_hc_cmake_plat
        -DCMAKE_OSX_ARCHITECTURES=arm64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${FLAGON_SWIFT_DEPLOYMENT_TARGET}"
        "-DCMAKE_OSX_SYSROOT=${FLAGON_SWIFT_SDK}"
        -DCURL_CA_NATIVE=ON -DCURL_CA_BUNDLE=none -DCURL_CA_PATH=none
    )
else()
    set(_hc_cc        "${FLAGON_X86_CC}")
    set(_hc_triple    "x86_64-unknown-freebsd")
    set(_hc_cflags    "-ffunction-sections -fdata-sections")
    set(_hc_ldflags   "-L${FLAGON_HOST_CURL_DIR}/lib -Wl,--gc-sections")
    set(_hc_cmake_plat -DCURL_CA_BUNDLE=/usr/local/share/certs/ca-root-nss.crt)
endif()

_flagon_add_gnutls_ep(ep_host
    PREFIX       "${FLAGON_HOST_CURL_DIR}"
    HOST_TRIPLE  "${_hc_triple}"
    BUILD_TRIPLE "${_hc_triple}"
    CC_CMD       "${_ep_ccache_prefix}${_hc_cc} ${_hc_cflags}"
    LDFLAGS      "${_hc_ldflags}"
    CFLAGS       "${FLAGON_AUTOTOOLS_OPT_FLAGS} ${_hc_cflags} -fPIC -fvisibility=hidden"
)

ExternalProject_Add(ep_host_curl
    PREFIX "${_ep_root}/host-curl/curl"
    SOURCE_DIR "${FLAGON_VENDOR_DIR}/curl"
    DOWNLOAD_COMMAND "${GIT_EXECUTABLE}" -C "${CMAKE_SOURCE_DIR}" submodule update --init --depth 1 vendor/curl
    DEPENDS ep_host_gnutls
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS
        "-DCMAKE_BUILD_TYPE=${FLAGON_CMAKE_SUB_BUILD_TYPE}"
        "-DCMAKE_C_COMPILER=${_hc_cc}"
        "-DCMAKE_C_FLAGS=${_hc_cflags}"
        -DCMAKE_C_VISIBILITY_PRESET=hidden
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
        "-DCMAKE_INSTALL_PREFIX=${FLAGON_HOST_CURL_DIR}"
        "-DCMAKE_PREFIX_PATH=${FLAGON_HOST_CURL_DIR}"
        ${_hc_cmake_plat}
        ${_ep_ccache_cmake_args}
        -DUSE_NGHTTP2=OFF -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON
        -DBUILD_CURL_EXE=OFF -DBUILD_TESTING=OFF -DBUILD_EXAMPLES=OFF
        -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF -DENABLE_CURL_MANUAL=OFF
        -DCURL_USE_OPENSSL=OFF -DCURL_USE_GNUTLS=ON -DCURL_ZLIB=ON
        -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF -DCURL_USE_LIBPSL=OFF
        -DCURL_USE_LIBSSH2=OFF -DCURL_USE_LIBSSH=OFF -DCURL_USE_GSASL=OFF
        -DCURL_USE_GSSAPI=OFF -DUSE_LIBIDN2=OFF -DUSE_APPLE_IDN=OFF
        -DCURL_DISABLE_FTP=ON -DCURL_DISABLE_FILE=ON -DCURL_DISABLE_LDAP=ON
        -DCURL_DISABLE_LDAPS=ON -DCURL_DISABLE_RTSP=ON -DCURL_DISABLE_DICT=ON
        -DCURL_DISABLE_TELNET=ON -DCURL_DISABLE_TFTP=ON -DCURL_DISABLE_POP3=ON
        -DCURL_DISABLE_IMAP=ON -DCURL_DISABLE_SMTP=ON -DCURL_DISABLE_GOPHER=ON
        -DCURL_DISABLE_MQTT=ON -DCURL_DISABLE_WEBSOCKETS=ON
        -DCURL_DISABLE_KERBEROS_AUTH=ON -DCURL_DISABLE_NEGOTIATE_AUTH=ON
        -DCURL_DISABLE_ALTSVC=ON -DCURL_DISABLE_HSTS=OFF
    BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
    EXCLUDE_FROM_ALL TRUE
)
ExternalProject_Add_Step(ep_host_curl finalize
    COMMAND "${CMAKE_COMMAND}"
        -DMODE=cleanup_prefix "-DPREFIX=${FLAGON_HOST_CURL_DIR}"
        "-DREMOVE_DIRS=bin;share" "-DREMOVE_GLOBS=lib/*.la"
        "-DSTAMP=${FLAGON_HOST_CURL_STAMP}"
        -P "${_post_step_script}"
    DEPENDEES install
)
add_custom_target(host-curl DEPENDS ep_host_curl)
_flagon_ensure_target(host-curl "${FLAGON_HOST_CURL_STAMP}")

# ==============================================================================
# 2. x86-deps: x86_64 Wine runtime deps (GnuTLS stack, FreeType, SDL2, Vulkan)
# ==============================================================================
if(FLAGON_IS_MACOS)
    set(_x86_host_triple  "x86_64-apple-darwin")
    set(_x86_build_triple "aarch64-apple-darwin")
    set(_x86_ldflags      "-L${FLAGON_X86_DEPS}/lib -Wl,-headerpad_max_install_names -Wl,-dead_strip -Wl,-dead_strip_dylibs")
    set(_x86_shared_ld    "-Wl,-headerpad_max_install_names -Wl,-dead_strip -Wl,-dead_strip_dylibs")
    set(_x86_cmake_plat
        -DCMAKE_OSX_ARCHITECTURES=x86_64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${FLAGON_MACOS_DEPLOYMENT_TARGET}"
        "-DCMAKE_INSTALL_NAME_DIR=${FLAGON_X86_DEPS}/lib"
    )
    set(_sdl_plat_args -DSDL_LIBUDEV=OFF -DSDL_HIDAPI_LIBUSB=OFF)
    set(_vk_wsi_args
        -DBUILD_WSI_DIRECTFB_SUPPORT=OFF -DBUILD_WSI_XCB_SUPPORT=OFF
        -DBUILD_WSI_XLIB_SUPPORT=OFF -DBUILD_WSI_WAYLAND_SUPPORT=OFF
    )
else()
    set(_x86_host_triple  "x86_64-unknown-freebsd")
    set(_x86_build_triple "x86_64-unknown-freebsd")
    set(_x86_ldflags      "-L${FLAGON_X86_DEPS}/lib -Wl,--gc-sections")
    set(_x86_shared_ld    "-Wl,--gc-sections")
    set(_x86_cmake_plat   "")
    set(_sdl_plat_args    "")
    set(_vk_wsi_args      -DBUILD_WSI_DIRECTFB_SUPPORT=OFF)
endif()

set(_x86_cmake_common
    "-DCMAKE_BUILD_TYPE=${FLAGON_CMAKE_SUB_BUILD_TYPE}"
    "-DCMAKE_C_COMPILER=${FLAGON_X86_CC}"
    "-DCMAKE_CXX_COMPILER=${FLAGON_X86_CXX}"
    "-DCMAKE_C_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR}"
    "-DCMAKE_CXX_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR}"
    -DCMAKE_CXX_STANDARD=26
    -DCMAKE_C_VISIBILITY_PRESET=hidden
    -DCMAKE_CXX_VISIBILITY_PRESET=hidden
    -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
    ${_x86_cmake_plat}
    "-DCMAKE_INSTALL_PREFIX=${FLAGON_X86_DEPS}"
    "-DCMAKE_PREFIX_PATH=${FLAGON_X86_DEPS}"
    "-DCMAKE_FIND_ROOT_PATH=${FLAGON_X86_DEPS}"
    "-DCMAKE_SHARED_LINKER_FLAGS=${_x86_shared_ld}"
    ${_ep_ccache_cmake_args}
)

_flagon_add_gnutls_ep(ep_x86
    PREFIX            "${FLAGON_X86_DEPS}"
    HOST_TRIPLE       "${_x86_host_triple}"
    BUILD_TRIPLE      "${_x86_build_triple}"
    CC_CMD            "${_ep_ccache_prefix}${FLAGON_X86_CC} ${FLAGON_X86_64_ARCH_FLAGS_STR}"
    LDFLAGS           "${_x86_ldflags}"
    CFLAGS            "${FLAGON_AUTOTOOLS_OPT_FLAGS} -fPIC -fvisibility=hidden"
    EXTRA_GNUTLS_ARGS --disable-ocsp
)

ExternalProject_Add(ep_x86_freetype
    PREFIX "${_ep_root}/x86-deps/freetype"
    DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    TLS_VERIFY ON
    URL "https://downloads.sourceforge.net/project/freetype/freetype2/${_FREETYPE_VER}/freetype-${_FREETYPE_VER}.tar.xz"
    URL_HASH "SHA256=${_FREETYPE_SHA}"
    PATCH_COMMAND "${CMAKE_COMMAND}" -DMODE=ftmodule -DSRC_DIR=<SOURCE_DIR> -P "${_post_step_script}"
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS
        ${_x86_cmake_common}
        -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON
        -DFT_REQUIRE_ZLIB=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON
        -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON -DFT_DISABLE_HVF=ON
    BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
    EXCLUDE_FROM_ALL TRUE
)
ExternalProject_Add_Step(ep_x86_freetype fold_pc
    COMMAND "${CMAKE_COMMAND}" -DMODE=fold_pc -DINLINE_ZLIB=1
        "-DPC_FILE=${FLAGON_X86_DEPS}/lib/pkgconfig/freetype2.pc" -P "${_post_step_script}"
    DEPENDEES install
)

ExternalProject_Add(ep_x86_sdl2
    PREFIX "${_ep_root}/x86-deps/sdl2"
    SOURCE_DIR "${FLAGON_VENDOR_DIR}/sdl2"
    DOWNLOAD_COMMAND "${GIT_EXECUTABLE}" -C "${CMAKE_SOURCE_DIR}" submodule update --init --depth 1 vendor/sdl2
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS
        ${_x86_cmake_common}
        -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_STATIC_PIC=ON -DSDL2_DISABLE_SDL2MAIN=ON
        "-DCMAKE_C_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR} -DDYNAPI_NEEDS_DLOPEN=1"
        "-DCMAKE_OBJC_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR} -DDYNAPI_NEEDS_DLOPEN=1"
        -DHAVE_DLOPEN_IN_LIBC=FALSE -DHAVE_DLOPEN_IN_LIBDL=FALSE -DHAVE_PTHREAD_SETNAME_NP=FALSE
        -DSDL_TEST=OFF -DSDL_TESTS=OFF -DSDL_INSTALL_TESTS=OFF
        -DSDL_AUDIO=OFF -DSDL_VIDEO=OFF -DSDL_RENDER=OFF
        -DSDL_DISKAUDIO=OFF -DSDL_DUMMYAUDIO=OFF -DSDL_LIBSAMPLERATE=OFF
        -DSDL_ALSA=OFF -DSDL_JACK=OFF -DSDL_ESD=OFF -DSDL_PIPEWIRE=OFF
        -DSDL_PULSEAUDIO=OFF -DSDL_ARTS=OFF -DSDL_NAS=OFF -DSDL_SNDIO=OFF
        -DSDL_X11=OFF -DSDL_WAYLAND=OFF -DSDL_RPI=OFF -DSDL_VIVANTE=OFF
        -DSDL_KMSDRM=OFF -DSDL_DIRECTFB=OFF -DSDL_DBUS=OFF -DSDL_IBUS=OFF
        -DSDL_SYSTEM_ICONV=OFF -DSDL_LIBICONV=OFF
        -DSDL_POWER=OFF -DSDL_SENSOR=OFF -DSDL_LOCALE=OFF -DSDL_MISC=OFF
        -DSDL_LOADSO=OFF -DSDL_FILESYSTEM=OFF -DSDL_CPUINFO=OFF
        -DSDL_OPENGL=OFF -DSDL_OPENGLES=OFF -DSDL_METAL=OFF -DSDL_RENDER_METAL=OFF
        -DSDL_VULKAN=OFF -DSDL_COCOA=OFF -DSDL_DUMMYVIDEO=OFF -DSDL_OFFSCREEN=OFF
        -DSDL_VIRTUAL_JOYSTICK=OFF
        ${_sdl_plat_args}
    BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
    EXCLUDE_FROM_ALL TRUE
)
ExternalProject_Add_Step(ep_x86_sdl2 fold_pc
    COMMAND "${CMAKE_COMMAND}" -DMODE=fold_pc
        "-DPC_FILE=${FLAGON_X86_DEPS}/lib/pkgconfig/sdl2.pc" -P "${_post_step_script}"
    DEPENDEES install
)

ExternalProject_Add(ep_x86_vulkan_headers
    PREFIX "${_ep_root}/x86-deps/vulkan-headers"
    DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    TLS_VERIFY ON
    URL "https://codeload.github.com/KhronosGroup/Vulkan-Headers/tar.gz/refs/tags/${_VULKAN_VER}"
    URL_HASH "SHA256=${_VULKAN_HEADERS_SHA}"
    DOWNLOAD_NAME "Vulkan-Headers-${_VULKAN_VER}.tar.gz"
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS ${_x86_cmake_common}
    BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
    EXCLUDE_FROM_ALL TRUE
)

ExternalProject_Add(ep_x86_vulkan_loader
    PREFIX "${_ep_root}/x86-deps/vulkan-loader"
    DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    TLS_VERIFY ON
    URL "https://codeload.github.com/KhronosGroup/Vulkan-Loader/tar.gz/refs/tags/${_VULKAN_VER}"
    URL_HASH "SHA256=${_VULKAN_LOADER_SHA}"
    DOWNLOAD_NAME "Vulkan-Loader-${_VULKAN_VER}.tar.gz"
    DEPENDS ep_x86_vulkan_headers
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS
        ${_x86_cmake_common}
        "-DVULKAN_HEADERS_INSTALL_DIR=${FLAGON_X86_DEPS}"
        -DBUILD_TESTS=OFF -DENABLE_WERROR=OFF
        ${_vk_wsi_args}
    BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
    EXCLUDE_FROM_ALL TRUE
)

add_custom_target(x86-deps
    COMMAND "${CMAKE_COMMAND}"
        -DMODE=cleanup_prefix "-DPREFIX=${FLAGON_X86_DEPS}"
        "-DREMOVE_DIRS=bin;loader;share/info;share/doc;share/man;share/vulkan;share/aclocal;share/licenses"
        "-DREMOVE_GLOBS=lib/libSPIRV-Tools*;lib/pkgconfig/SPIRV-Tools*;lib/libSDL2_test.a;lib/libSDL2main.a;lib/*.la"
        "-DSTAMP=${FLAGON_X86_DEPS_STAMP}"
        -P "${_post_step_script}"
    DEPENDS ep_x86_gnutls ep_x86_freetype ep_x86_sdl2 ep_x86_vulkan_loader
    COMMENT "Finalizing x86_64 Wine runtime dependencies (vendor/x86-deps, ${CMAKE_BUILD_TYPE})"
)
_flagon_ensure_target(x86-deps "${FLAGON_X86_DEPS_STAMP}")

# ==============================================================================
# 3. ffmpeg: allowlist-pruned x86_64 static FFmpeg n9.1
# ==============================================================================
set(_ff_decoders
    h264 hevc vp8 vp9 av1 theora mpeg1video mpeg2video mpeg4 msmpeg4v1 msmpeg4v2 msmpeg4v3
    wmv1 wmv2 wmv3 wmv3image vc1 vc1image indeo3 indeo4 indeo5 cinepak mjpeg bink smacker rawvideo png
    aac aac_latm mp1 mp2 mp3 wmav1 wmav2 wmapro wmalossless wmavoice xma1 xma2
    vorbis opus flac ac3 eac3 binkaudio_dct binkaudio_rdft adpcm_ms adpcm_ima_wav
    pcm_u8 pcm_s8 pcm_s16le pcm_s16be pcm_s24le pcm_s24be pcm_s32le pcm_s32be pcm_s64le pcm_s64be
    pcm_f32le pcm_f32be pcm_f64le pcm_f64be pcm_alaw pcm_mulaw
)
set(_ff_demuxers
    asf asf_o avi mov matroska ogg wav mp3 flac mpegps mpegts mpegvideo m4v h264 hevc
    aac ac3 eac3 bink smacker ivf aiff webm_dash_manifest
)
set(_ff_parsers h264 hevc vp8 vp9 av1 mpegvideo mpeg4video vc1 mpegaudio aac aac_latm vorbis opus flac ac3 mjpeg)
set(_ff_bsfs h264_mp4toannexb hevc_mp4toannexb aac_adtstoasc vp9_superframe av1_frame_merge av1_frame_split extract_extradata null)
string(JOIN "," _ff_dec_csv ${_ff_decoders})
string(JOIN "," _ff_dmx_csv ${_ff_demuxers})
string(JOIN "," _ff_prs_csv ${_ff_parsers})
string(JOIN "," _ff_bsf_csv ${_ff_bsfs})
separate_arguments(_ff_dbg_list UNIX_COMMAND "${FLAGON_FFMPEG_DEBUG_FLAGS}")
set(_ff_simd "")
if(FLAGON_IS_MACOS)
    set(_ff_simd --disable-avx512 --disable-avx512icl --disable-xop --disable-fma4)
endif()

ExternalProject_Add(ep_ffmpeg
    PREFIX "${_ep_root}/ffmpeg"
    GIT_REPOSITORY "https://github.com/FFmpeg/FFmpeg.git"
    GIT_TAG "n9.1"
    GIT_SHALLOW TRUE
    SOURCE_DIR "${FLAGON_VENDOR_DIR}/ffmpeg"
    CONFIGURE_COMMAND <SOURCE_DIR>/configure
        "--prefix=${FLAGON_FFMPEG_DIR}"
        --arch=x86_64
        "--cc=${_ep_ccache_prefix}${FLAGON_X86_CC} ${FLAGON_X86_64_ARCH_FLAGS_STR}"
        --extra-cflags=-fvisibility=hidden
        --enable-static --disable-shared --enable-pic --disable-programs --disable-doc
        ${_ff_dbg_list} ${_ff_simd}
        --disable-avdevice --disable-avfilter --disable-network --disable-autodetect
        --enable-zlib --disable-everything --enable-protocol=file,pipe
        "--enable-decoder=${_ff_dec_csv}"
        "--enable-demuxer=${_ff_dmx_csv}"
        "--enable-parser=${_ff_prs_csv}"
        "--enable-bsf=${_ff_bsf_csv}"
    BUILD_COMMAND   "${FLAGON_MAKE_EXECUTABLE}" "-j${FLAGON_BUILD_JOBS}"
    INSTALL_COMMAND "${FLAGON_MAKE_EXECUTABLE}" install
    EXCLUDE_FROM_ALL TRUE
)
ExternalProject_Add_Step(ep_ffmpeg cleanup
    COMMAND "${CMAKE_COMMAND}" -E rm -rf "${FLAGON_FFMPEG_DIR}/share"
    DEPENDEES install
)
add_custom_target(ffmpeg DEPENDS ep_ffmpeg)
_flagon_ensure_target(ffmpeg "${FLAGON_FFMPEG_STAMP}")

# ==============================================================================
# 4. llvm-mingw: pure LLVM 23 Windows PE cross-toolchain (using fork llvm-host)
# ==============================================================================
add_custom_target(llvm-mingw
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${FLAGON_SCRIPT_ARGS}
            -P "${_cmake_scripts}/BuildLlvmMingw.cmake"
    DEPENDS ensure-llvm-host
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building LLVM 23 Windows PE sysroots and ABI v2 runtimes (vendor/llvm23)"
    USES_TERMINAL
)
_flagon_ensure_target(llvm-mingw "${FLAGON_LLVM_MINGW_STAMP}")

# ==============================================================================
# 5. macOS-only vendor deps: llvm-x86, kosmickrisp, vulkan-validation
# ==============================================================================
if(FLAGON_IS_MACOS)
    set(FLAGON_LLVM_X86_DIR   "${FLAGON_LLVM_HOST_DIR}/x86_64-apple-darwin")
    set(FLAGON_LLVM_X86_STAMP "${FLAGON_LLVM_X86_DIR}/.built")
    set(FLAGON_KK_STAMP       "${FLAGON_VENDOR_DIR}/kosmickrisp/libvulkan_kosmickrisp.dylib")
    set(FLAGON_VVL_DIR        "${FLAGON_VENDOR_DIR}/vulkan-validation")
    set(FLAGON_VVL_STAMP      "${FLAGON_VVL_DIR}/.built")

    # 5a. llvm-x86: 52 static LLVM 23 libraries required by Mullion's airconv
    set(_mullion_llvm_libs
        LLVMPasses LLVMIRPrinter LLVMHipStdPar LLVMCoroutines LLVMipo
        LLVMInstrumentation LLVMVectorize LLVMSandboxIR LLVMLinker LLVMFrontendOpenMP
        LLVMFrontendDirective LLVMFrontendAtomic LLVMFrontendOffloading LLVMObjectYAML
        LLVMGlobalISel LLVMSelectionDAG LLVMCodeGen LLVMTarget LLVMScalarOpts
        LLVMInstCombine LLVMObjCARCOpts LLVMCodeGenTypes LLVMCGData LLVMCFGuard
        LLVMAggressiveInstCombine LLVMTransformUtils LLVMBitWriter LLVMAnalysis
        LLVMProfileData LLVMSymbolize LLVMDebugInfoBTF LLVMDebugInfoPDB
        LLVMDebugInfoMSF LLVMDebugInfoCodeView LLVMDebugInfoGSYM LLVMDebugInfoDWARF
        LLVMObject LLVMTextAPI LLVMMCParser LLVMIRReader LLVMAsmParser LLVMMC
        LLVMDebugInfoDWARFLowLevel LLVMBitReader LLVMFrontendHLSL LLVMCore LLVMRemarks
        LLVMBitstreamReader LLVMBinaryFormat LLVMTargetParser LLVMSupport LLVMDemangle
    )
    set(_llvm_install_targets install-llvm-headers install-llvm-config)
    foreach(_lib IN LISTS _mullion_llvm_libs)
        list(APPEND _llvm_install_targets "install-${_lib}")
    endforeach()

    ExternalProject_Add(ep_llvm_x86
        PREFIX "${_ep_root}/llvm-x86"
        SOURCE_DIR "${FLAGON_VENDOR_DIR}/llvm-project/llvm"
        BINARY_DIR "${FLAGON_VENDOR_DIR}/llvm23-build-x86_64"
        DOWNLOAD_COMMAND ""
        DEPENDS ensure-llvm-host
        CMAKE_GENERATOR Ninja
        CMAKE_ARGS
            "-DCMAKE_BUILD_TYPE=${FLAGON_CMAKE_SUB_BUILD_TYPE}"
            "-DCMAKE_C_COMPILER=${FLAGON_X86_CC}"
            "-DCMAKE_CXX_COMPILER=${FLAGON_X86_CXX}"
            -DCMAKE_CXX_STANDARD=26
            -DCMAKE_C_VISIBILITY_PRESET=hidden
            -DCMAKE_CXX_VISIBILITY_PRESET=hidden
            -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
            "-DCMAKE_INSTALL_PREFIX=${FLAGON_LLVM_X86_DIR}"
            -DCMAKE_OSX_ARCHITECTURES=x86_64
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=${FLAGON_MACOS_DEPLOYMENT_TARGET}"
            "-DCMAKE_OSX_SYSROOT=${FLAGON_MACOS_SDK}"
            "-DCMAKE_C_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR}"
            "-DCMAKE_CXX_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR}"
            -DLLVM_HOST_TRIPLE=x86_64-apple-darwin
            -DLLVM_DEFAULT_TARGET_TRIPLE=x86_64-apple-darwin
            -DLLVM_TARGETS_TO_BUILD=
            -DLLVM_ENABLE_PROJECTS=
            "-DLLVM_ENABLE_ASSERTIONS=${FLAGON_LLVM_ASSERTIONS}"
            -DLLVM_ENABLE_RTTI=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF
            -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_LIBEDIT=OFF
            -DLLVM_ENABLE_CURL=OFF -DLLVM_ENABLE_HTTPLIB=OFF
            -DLLVM_ENABLE_FFI=OFF -DLLVM_ENABLE_DIA_SDK=OFF -DLLVM_ENABLE_LIBPFM=OFF
            -DLLVM_ENABLE_Z3_SOLVER=OFF -DLLVM_ENABLE_TELEMETRY=OFF -DLLVM_ENABLE_BACKTRACES=OFF
            -DLLVM_ENABLE_CRASH_OVERRIDES=OFF -DLLVM_ENABLE_OCAMLDOC=OFF -DLLVM_ENABLE_BINDINGS=OFF
            -DLLVM_ENABLE_PLUGINS=OFF -DLLVM_BUILD_LLVM_DYLIB=OFF -DLLVM_LINK_LLVM_DYLIB=OFF
            -DLLVM_BUILD_TOOLS=ON -DLLVM_INCLUDE_TESTS=OFF -DLLVM_BUILD_TESTS=OFF
            -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_BUILD_EXAMPLES=OFF
            -DLLVM_INCLUDE_DOCS=OFF -DLLVM_BUILD_DOCS=OFF -DLLVM_INCLUDE_UTILS=OFF
            -DLLVM_BUILD_UTILS=OFF -DLLVM_OPTIMIZED_TABLEGEN=ON
        BUILD_COMMAND ""
        INSTALL_COMMAND "${CMAKE_COMMAND}" -E env CCACHE_DISABLE=1
            "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}" --target ${_llvm_install_targets}
        EXCLUDE_FROM_ALL TRUE
    )
    ExternalProject_Add_Step(ep_llvm_x86 verify
        COMMAND "${CMAKE_COMMAND}" -DMODE=verify_llvm
            "-DPREFIX=${FLAGON_LLVM_X86_DIR}"
            "-DEXPECT_ASSERTIONS=${FLAGON_LLVM_ASSERTIONS}"
            -P "${_post_step_script}"
        DEPENDEES install
    )
    add_custom_target(llvm-x86 DEPENDS ep_llvm_x86)
    _flagon_ensure_target(llvm-x86 "${FLAGON_LLVM_X86_STAMP}")

    # 5b. vulkan-validation: x86_64 Khronos Vulkan Validation Layers
    set(_vvl_deps  "${_ep_root}/vvl/deps")
    set(_vvl_stage "${_ep_root}/vvl/stage")
    set(_vvl_cmake_common
        "-DCMAKE_BUILD_TYPE=${FLAGON_CMAKE_SUB_BUILD_TYPE}"
        "-DCMAKE_C_COMPILER=${FLAGON_X86_CC}"
        "-DCMAKE_CXX_COMPILER=${FLAGON_X86_CXX}"
        -DCMAKE_OSX_ARCHITECTURES=x86_64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${FLAGON_MACOS_DEPLOYMENT_TARGET}"
        -DCMAKE_C_VISIBILITY_PRESET=hidden
        -DCMAKE_CXX_VISIBILITY_PRESET=hidden
        -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
        "-DCMAKE_C_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR}"
        "-DCMAKE_CXX_FLAGS=${FLAGON_X86_64_ARCH_FLAGS_STR}"
        "-DCMAKE_PREFIX_PATH=${_vvl_deps};${FLAGON_X86_DEPS}"
        "-DCMAKE_FIND_ROOT_PATH=${_vvl_deps};${FLAGON_X86_DEPS}"
        ${_ep_ccache_cmake_args}
    )

    ExternalProject_Add(ep_vvl_vul
        PREFIX "${_ep_root}/vvl/vul"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://codeload.github.com/KhronosGroup/Vulkan-Utility-Libraries/tar.gz/refs/tags/${_VULKAN_VER}"
        URL_HASH "SHA256=${_VUL_SHA}"
        DOWNLOAD_NAME "Vulkan-Utility-Libraries-${_VULKAN_VER}.tar.gz"
        DEPENDS ensure-x86-deps
        CMAKE_GENERATOR Ninja
        CMAKE_ARGS ${_vvl_cmake_common} "-DCMAKE_INSTALL_PREFIX=${_vvl_deps}"
            -DUPDATE_DEPS=OFF -DBUILD_TESTS=OFF -DBUILD_WERROR=OFF
        BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
        INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
        EXCLUDE_FROM_ALL TRUE
    )

    ExternalProject_Add(ep_vvl_spirv_headers
        PREFIX "${_ep_root}/vvl/spirv-headers"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://codeload.github.com/KhronosGroup/SPIRV-Headers/tar.gz/refs/tags/${_VULKAN_VER}"
        URL_HASH "SHA256=${_SPIRV_HEADERS_SHA}"
        DOWNLOAD_NAME "SPIRV-Headers-${_VULKAN_VER}.tar.gz"
        CMAKE_GENERATOR Ninja
        CMAKE_ARGS ${_vvl_cmake_common} "-DCMAKE_INSTALL_PREFIX=${_vvl_deps}" -DSPIRV_HEADERS_ENABLE_TESTS=OFF
        BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
        INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
        EXCLUDE_FROM_ALL TRUE
    )

    # 5c. spirv-llvm-translator: LLVMSPIRVLib built against fork vendor/llvm23 (for Mesa mesa_clc)
    set(FLAGON_SPIRV_LLVM_STAMP "${FLAGON_LLVM_HOST_DIR}/lib/pkgconfig/LLVMSPIRVLib.pc")
    ExternalProject_Add(ep_spirv_llvm_headers
        PREFIX "${_ep_root}/spirv-llvm-headers"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://codeload.github.com/KhronosGroup/SPIRV-Headers/tar.gz/${_SPIRV_LLVM_HDR_REV}"
        URL_HASH "SHA256=${_SPIRV_LLVM_HDR_SHA}"
        DOWNLOAD_NAME "SPIRV-Headers-5c6004e7.tar.gz"
        CONFIGURE_COMMAND ""
        BUILD_COMMAND ""
        INSTALL_COMMAND ""
        EXCLUDE_FROM_ALL TRUE
    )
    ExternalProject_Add(ep_spirv_llvm_translator
        PREFIX "${_ep_root}/spirv-llvm-translator"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://codeload.github.com/KhronosGroup/SPIRV-LLVM-Translator/tar.gz/refs/tags/${_SPIRV_LLVM_VER}"
        URL_HASH "SHA256=${_SPIRV_LLVM_SHA}"
        DOWNLOAD_NAME "SPIRV-LLVM-Translator-${_SPIRV_LLVM_VER}.tar.gz"
        DEPENDS ensure-llvm-host ep_spirv_llvm_headers
        CMAKE_GENERATOR Ninja
        CMAKE_ARGS
            -DCMAKE_BUILD_TYPE=Release
            "-DCMAKE_C_COMPILER=${FLAGON_ARM64_CC}"
            "-DCMAKE_CXX_COMPILER=${FLAGON_ARM64_CXX}"
            -DCMAKE_OSX_ARCHITECTURES=arm64
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=${FLAGON_MACOS_DEPLOYMENT_TARGET}"
            "-DCMAKE_OSX_SYSROOT=${FLAGON_MACOS_SDK}"
            "-DCMAKE_INSTALL_PREFIX=${FLAGON_LLVM_HOST_DIR}"
            -DCMAKE_MACOSX_RPATH=ON
            -DCMAKE_INSTALL_RPATH=@loader_path/../lib
            "-DCMAKE_INSTALL_NAME_DIR=${FLAGON_LLVM_HOST_DIR}/lib"
            "-DLLVM_DIR=${FLAGON_LLVM_HOST_DIR}/lib/cmake/llvm"
            "-DLLVM_EXTERNAL_SPIRV_HEADERS_SOURCE_DIR=${_ep_root}/spirv-llvm-headers/src/ep_spirv_llvm_headers"
            -DLLVM_SPIRV_BUILD_EXTERNAL=YES
            -DLLVM_SPIRV_INCLUDE_TESTS=OFF
            -DBUILD_SHARED_LIBS=ON
            ${_ep_ccache_cmake_args}
        BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
        INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
        EXCLUDE_FROM_ALL TRUE
    )
    add_custom_target(spirv-llvm-translator DEPENDS ep_spirv_llvm_translator)
    _flagon_ensure_target(spirv-llvm-translator "${FLAGON_SPIRV_LLVM_STAMP}")

    # 5d. kosmickrisp: 2-phase arm64+x86_64 Meson Vulkan-on-Metal driver
    add_custom_target(kosmickrisp
        COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${FLAGON_SCRIPT_ARGS}
                -P "${_cmake_scripts}/BuildKosmicKrisp.cmake"
        DEPENDS ensure-x86-deps ensure-llvm-host ensure-spirv-llvm-translator
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Building Mesa KosmicKrisp Vulkan-on-Metal driver (${CMAKE_BUILD_TYPE})"
        USES_TERMINAL
    )

    ExternalProject_Add(ep_vvl_spirv_tools
        PREFIX "${_ep_root}/vvl/spirv-tools"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://codeload.github.com/KhronosGroup/SPIRV-Tools/tar.gz/refs/tags/${_VULKAN_VER}"
        URL_HASH "SHA256=${_SPIRV_TOOLS_SHA}"
        DOWNLOAD_NAME "SPIRV-Tools-${_VULKAN_VER}.tar.gz"
        DEPENDS ep_vvl_spirv_headers
        CMAKE_GENERATOR Ninja
        CMAKE_ARGS ${_vvl_cmake_common} "-DCMAKE_INSTALL_PREFIX=${_vvl_deps}"
            -DBUILD_SHARED_LIBS=OFF
            "-DSPIRV-Headers_SOURCE_DIR=${_ep_root}/vvl/spirv-headers/src/ep_vvl_spirv_headers"
            -DSPIRV_SKIP_TESTS=ON -DSPIRV_SKIP_EXECUTABLES=ON -DSPIRV_WERROR=OFF -DSPIRV_TOOLS_BUILD_STATIC=ON
        BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
        INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
        EXCLUDE_FROM_ALL TRUE
    )

    ExternalProject_Add(ep_vvl_layers
        PREFIX "${_ep_root}/vvl/layers"
        DOWNLOAD_DIR "${FLAGON_DOWNLOADS_DIR}"
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        TLS_VERIFY ON
        URL "https://codeload.github.com/KhronosGroup/Vulkan-ValidationLayers/tar.gz/refs/tags/${_VULKAN_VER}"
        URL_HASH "SHA256=${_VVL_SHA}"
        DOWNLOAD_NAME "Vulkan-ValidationLayers-${_VULKAN_VER}.tar.gz"
        DEPENDS ensure-x86-deps ep_vvl_vul ep_vvl_spirv_tools
        CMAKE_GENERATOR Ninja
        CMAKE_ARGS ${_vvl_cmake_common} "-DCMAKE_INSTALL_PREFIX=${_vvl_stage}"
            "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-headerpad_max_install_names -Wl,-dead_strip -Wl,-dead_strip_dylibs"
            -DUPDATE_DEPS=OFF -DBUILD_TESTS=OFF -DBUILD_WERROR=OFF -DUSE_MIMALLOC=OFF -DVVL_CODEGEN=OFF
        BUILD_COMMAND   "${CMAKE_COMMAND}" --build <BINARY_DIR> --parallel "${FLAGON_BUILD_JOBS}"
        INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
        EXCLUDE_FROM_ALL TRUE
    )
    ExternalProject_Add_Step(ep_vvl_layers stage
        COMMAND "${CMAKE_COMMAND}" -DMODE=stage_vvl
            "-DSTAGE_DIR=${_vvl_stage}" "-DOUT_DIR=${FLAGON_VVL_DIR}"
            -P "${_post_step_script}"
        DEPENDEES install
    )
    add_custom_target(vulkan-validation DEPENDS ep_vvl_layers)
    _flagon_ensure_target(vulkan-validation "${FLAGON_VVL_STAMP}")
endif()
