# Flagon HTTP Runtime — C++26 resilient resumable downloader static library
# statically linked against vendor/curl + static GnuTLS (vendor/host-curl).

set(_curl_prefix  "${FLAGON_HOST_CURL_DIR}")
set(_curl_inc_dir "${_curl_prefix}/include")
set(_curl_lib_dir "${_curl_prefix}/lib")

# Discover installed static libcurl via its official CMake package config (CURL::libcurl).
set(_has_curl_config FALSE)
if(EXISTS "${_curl_lib_dir}/cmake/CURL/CURLConfig.cmake")
    set(_saved_pc_libdir "$ENV{PKG_CONFIG_LIBDIR}")
    set(ENV{PKG_CONFIG_LIBDIR} "${_curl_lib_dir}/pkgconfig")
    set(CMAKE_PREFIX_PATH_SAVE "${CMAKE_PREFIX_PATH}")
    list(PREPEND CMAKE_PREFIX_PATH "${_curl_prefix}")
    find_package(CURL CONFIG QUIET PATHS "${_curl_prefix}" NO_DEFAULT_PATH)
    set(CMAKE_PREFIX_PATH "${CMAKE_PREFIX_PATH_SAVE}")
    if(_saved_pc_libdir)
        set(ENV{PKG_CONFIG_LIBDIR} "${_saved_pc_libdir}")
    else()
        unset(ENV{PKG_CONFIG_LIBDIR})
    endif()
    if(TARGET CURL::libcurl)
        set(_has_curl_config TRUE)
    endif()
endif()

# Swift `swiftc` linker flags for Flagon.app (hides curl/GnuTLS symbols in final Mach-O).
set(_static_lib_names curl gnutls hogweed nettle gmp tasn1)
if(EXISTS "${_curl_lib_dir}/libnghttp2.a")
    list(INSERT _static_lib_names 1 nghttp2)
endif()

if(FLAGON_IS_MACOS)
    set(_swift_link_flags "-L${_curl_lib_dir}")
    foreach(_name IN LISTS _static_lib_names)
        list(APPEND _swift_link_flags -Xlinker "-hidden-l${_name}")
    endforeach()
    list(APPEND _swift_link_flags
        -framework Security
        -framework CoreFoundation
        -framework SystemConfiguration
        -lz
        -lc++
    )
else()
    set(_swift_link_flags "")
    foreach(_name IN LISTS _static_lib_names)
        list(APPEND _swift_link_flags "${_curl_lib_dir}/lib${_name}.a")
    endforeach()
    list(APPEND _swift_link_flags -lz -lpthread -lc++)
endif()

set(FLAGON_HTTP_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/include" PARENT_SCOPE)
set(FLAGON_HTTP_LINK_FLAGS  "${_swift_link_flags}"                PARENT_SCOPE)

set(_cxx26_opts
    -fno-exceptions
    -fno-rtti
    -ftrivial-auto-var-init=zero
    -Wall
    -Wextra
    -Werror
)

# --- Static library linked into Flagon.app ---
add_library(flagon_http STATIC src/downloader.cpp)
add_dependencies(flagon_http ensure-host-curl)
target_include_directories(flagon_http PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_compile_options(flagon_http PRIVATE ${_cxx26_opts})
set_target_properties(flagon_http PROPERTIES
    POSITION_INDEPENDENT_CODE ON
    OUTPUT_NAME flagon_http
)
if(_has_curl_config)
    target_link_libraries(flagon_http PRIVATE CURL::libcurl)
else()
    target_include_directories(flagon_http PRIVATE "${_curl_inc_dir}")
    target_compile_definitions(flagon_http PRIVATE CURL_STATICLIB)
endif()
add_custom_target(flagon-http DEPENDS flagon_http)

# --- ASan + UBSan unit test ---
add_executable(test_http EXCLUDE_FROM_ALL
    tests/test_http.cpp
    src/downloader.cpp
)
add_dependencies(test_http ensure-host-curl)
target_include_directories(test_http PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_compile_options(test_http PRIVATE
    ${_cxx26_opts}
    -UNDEBUG -O1 -g
    -fsanitize=address,undefined
    -fno-omit-frame-pointer
)
target_link_options(test_http PRIVATE -fsanitize=address,undefined)
if(_has_curl_config)
    target_link_libraries(test_http PRIVATE CURL::libcurl)
else()
    set(_fallback_libs "")
    foreach(_name IN LISTS _static_lib_names)
        list(APPEND _fallback_libs "${_curl_lib_dir}/lib${_name}.a")
    endforeach()
    target_include_directories(test_http PRIVATE "${_curl_inc_dir}")
    target_compile_definitions(test_http PRIVATE CURL_STATICLIB)
    target_link_libraries(test_http PRIVATE ${_fallback_libs} ZLIB::ZLIB Threads::Threads)
    if(FLAGON_IS_MACOS)
        target_link_libraries(test_http PRIVATE
            "-framework Security" "-framework CoreFoundation" "-framework SystemConfiguration"
        )
    endif()
endif()
add_custom_target(flagon-http-tests DEPENDS test_http)
