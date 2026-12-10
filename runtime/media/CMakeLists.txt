# Flagon Media Engine — C++26 + RAII FFmpeg demuxer, transform, decoder, and
# reader pipeline library exporting a pure C ABI (flagon_media.h) for winedmo.so.

set(_out "${CMAKE_CURRENT_BINARY_DIR}")

set(FLAGON_MEDIA_LIB          "${_out}/libflagon_media.a"        PARENT_SCOPE)
set(FLAGON_MEDIA_TEST_BIN     "${_out}/test_media"               PARENT_SCOPE)

set(_cxx26_common -std=c++26 -fno-exceptions -fno-rtti -Wall -Wextra -Werror)
set(_lib_flags    ${_cxx26_common} ${FLAGON_C_OPT_FLAGS} -fPIC ${FLAGON_X86_64_ARCH_FLAGS}
    ${FLAGON_NATIVE_COMPILE_OPTIONS} ${FLAGON_NATIVE_CXX_COMPILE_OPTIONS})
set(_san_flags    ${_cxx26_common} -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer)
set(_ffmpeg_inc   "-I${FLAGON_FFMPEG_DIR}/include")
set(_ffmpeg_link
    "${FLAGON_FFMPEG_DIR}/lib/libavformat.a"
    "${FLAGON_FFMPEG_DIR}/lib/libavcodec.a"
    "${FLAGON_FFMPEG_DIR}/lib/libswscale.a"
    "${FLAGON_FFMPEG_DIR}/lib/libswresample.a"
    "${FLAGON_FFMPEG_DIR}/lib/libavutil.a"
    -lz -lm -lpthread
)

function(_flagon_media_x86_obj stem suffix)
    set(_obj "${_out}/${stem}${suffix}.o")
    add_custom_command(
        OUTPUT "${_obj}"
        COMMAND "${FLAGON_X86_CXX}" ${ARGN} "-I${CMAKE_CURRENT_SOURCE_DIR}" "${_ffmpeg_inc}"
                -c "${CMAKE_CURRENT_SOURCE_DIR}/${stem}.cpp" -o "${_obj}"
        DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/${stem}.cpp"
            "${CMAKE_CURRENT_SOURCE_DIR}/flagon_media.h"
            "${CMAKE_CURRENT_SOURCE_DIR}/ffmpeg_raii.hpp"
            "${FLAGON_FFMPEG_STAMP}"
        COMMENT "Compiling runtime/media/${stem}.cpp (x86_64 C++26${suffix})"
        VERBATIM
    )
endfunction()

# --- Unix x86_64 static library for winedmo.so ---
_flagon_media_x86_obj(transform "" ${_lib_flags})
_flagon_media_x86_obj(decoder   "" ${_lib_flags})
_flagon_media_x86_obj(demuxer   "" ${_lib_flags})
_flagon_media_x86_obj(reader    "" ${_lib_flags})

add_custom_command(
    OUTPUT "${_out}/libflagon_media.a"
    COMMAND "${FLAGON_AR}" rcs "${_out}/libflagon_media.a"
            "${_out}/transform.o" "${_out}/decoder.o" "${_out}/demuxer.o" "${_out}/reader.o"
    DEPENDS "${_out}/transform.o" "${_out}/decoder.o" "${_out}/demuxer.o" "${_out}/reader.o"
    COMMENT "Archiving libflagon_media.a"
    VERBATIM
)
add_custom_target(flagon-media DEPENDS "${_out}/libflagon_media.a")
add_dependencies(flagon-media ensure-ffmpeg)

if(FLAGON_BUILD_TESTS)
    # --- ASan + UBSan unit tests ---
    _flagon_media_x86_obj(transform "-san" ${_san_flags})
    _flagon_media_x86_obj(decoder   "-san" ${_san_flags})
    _flagon_media_x86_obj(demuxer   "-san" ${_san_flags})
    _flagon_media_x86_obj(reader    "-san" ${_san_flags})

    add_custom_command(
        OUTPUT "${_out}/test_media"
        COMMAND "${FLAGON_X86_CXX}" ${_san_flags} "-I${CMAKE_CURRENT_SOURCE_DIR}" "${_ffmpeg_inc}"
                "${CMAKE_CURRENT_SOURCE_DIR}/test_media.cpp"
                "${_out}/transform-san.o" "${_out}/decoder-san.o" "${_out}/demuxer-san.o" "${_out}/reader-san.o"
                ${_ffmpeg_link} -o "${_out}/test_media"
        DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/test_media.cpp"
            "${CMAKE_CURRENT_SOURCE_DIR}/flagon_media.h"
            "${CMAKE_CURRENT_SOURCE_DIR}/ffmpeg_raii.hpp"
            "${_out}/transform-san.o"
            "${_out}/decoder-san.o"
            "${_out}/demuxer-san.o"
            "${_out}/reader-san.o"
        COMMENT "Linking test_media (x86_64 ASan+UBSan)"
        VERBATIM
    )

    add_custom_target(flagon-media-tests
        DEPENDS "${_out}/test_media"
    )
    add_dependencies(flagon-media-tests ensure-ffmpeg)
endif()
