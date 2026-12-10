# Flagon Media Engine — C++26 + RAII FFmpeg transform & decoder library.
# Exports a pure C ABI (flagon_media.h) for winedmo.so and a C++26 PE queue (wm_queue.h)
# for wmvcore.dll (both i386 and x86_64).

set(_out "${CMAKE_CURRENT_BINARY_DIR}")

set(FLAGON_MEDIA_LIB          "${_out}/libflagon_media.a"        PARENT_SCOPE)
set(FLAGON_WMQUEUE_I386_LIB   "${_out}/libflagon_wmqueue-i386.a" PARENT_SCOPE)
set(FLAGON_WMQUEUE_X86_64_LIB "${_out}/libflagon_wmqueue-x86_64.a" PARENT_SCOPE)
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

add_custom_command(
    OUTPUT "${_out}/libflagon_media.a"
    COMMAND "${FLAGON_AR}" rcs "${_out}/libflagon_media.a"
            "${_out}/transform.o" "${_out}/decoder.o" "${_out}/demuxer.o"
    DEPENDS "${_out}/transform.o" "${_out}/decoder.o" "${_out}/demuxer.o"
    COMMENT "Archiving libflagon_media.a"
    VERBATIM
)
add_custom_target(flagon-media DEPENDS "${_out}/libflagon_media.a")
add_dependencies(flagon-media ensure-ffmpeg)

# --- Windows PE static libraries (i386 + x86_64) for wmvcore.dll ---
function(_flagon_wmqueue_pe arch triple)
    set(_obj "${_out}/wm_queue-${arch}.o")
    set(_lib "${_out}/libflagon_wmqueue-${arch}.a")
    add_custom_command(
        OUTPUT "${_obj}"
        COMMAND "${FLAGON_LLVM_MINGW_BIN}/${triple}-clang++"
                ${_cxx26_common} ${FLAGON_C_OPT_FLAGS} ${ARGN}
                -ftrivial-auto-var-init=zero ${FLAGON_PE_COMPILE_OPTIONS} ${FLAGON_PE_CXX_COMPILE_OPTIONS}
                "-I${CMAKE_CURRENT_SOURCE_DIR}"
                -c "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.cpp" -o "${_obj}"
        DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.cpp"
            "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.h"
            "${FLAGON_LLVM_MINGW_STAMP}"
        COMMENT "Compiling runtime/media/wm_queue.cpp (${arch} PE C++26)"
        VERBATIM
    )
    add_custom_command(
        OUTPUT "${_lib}"
        COMMAND "${FLAGON_LLVM_MINGW_BIN}/${triple}-ar" rcs "${_lib}" "${_obj}"
        DEPENDS "${_obj}"
        VERBATIM
    )
endfunction()

_flagon_wmqueue_pe(i386   i686-w64-mingw32   ${FLAGON_I386_ARCH_FLAGS})
_flagon_wmqueue_pe(x86_64 x86_64-w64-mingw32 ${FLAGON_X86_64_ARCH_FLAGS})
add_custom_target(flagon-wmqueue
    DEPENDS "${_out}/libflagon_wmqueue-i386.a" "${_out}/libflagon_wmqueue-x86_64.a"
)
add_dependencies(flagon-wmqueue ensure-llvm-mingw)

if(FLAGON_BUILD_TESTS)
    # --- ASan + UBSan unit tests ---
    _flagon_media_x86_obj(transform "-san" ${_san_flags})
    _flagon_media_x86_obj(decoder   "-san" ${_san_flags})
    _flagon_media_x86_obj(demuxer   "-san" ${_san_flags})

    add_custom_command(
        OUTPUT "${_out}/test_media"
        COMMAND "${FLAGON_X86_CXX}" ${_san_flags} "-I${CMAKE_CURRENT_SOURCE_DIR}" "${_ffmpeg_inc}"
                "${CMAKE_CURRENT_SOURCE_DIR}/test_media.cpp"
                "${_out}/transform-san.o" "${_out}/decoder-san.o" "${_out}/demuxer-san.o"
                ${_ffmpeg_link} -o "${_out}/test_media"
        DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/test_media.cpp"
            "${CMAKE_CURRENT_SOURCE_DIR}/flagon_media.h"
            "${CMAKE_CURRENT_SOURCE_DIR}/ffmpeg_raii.hpp"
            "${_out}/transform-san.o"
            "${_out}/decoder-san.o"
            "${_out}/demuxer-san.o"
        COMMENT "Linking test_media (x86_64 ASan+UBSan)"
        VERBATIM
    )

    add_executable(test_wm_queue EXCLUDE_FROM_ALL
        test_wm_queue.cpp
        wm_queue.cpp
    )
    target_include_directories(test_wm_queue PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
    target_compile_options(test_wm_queue PRIVATE
        -fno-exceptions -fno-rtti -ftrivial-auto-var-init=zero
        -Wall -Wextra -Werror
        -UNDEBUG -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer
    )
    target_link_options(test_wm_queue PRIVATE -fsanitize=address,undefined)

    add_custom_target(flagon-media-tests
        DEPENDS "${_out}/test_media" test_wm_queue
    )
    add_dependencies(flagon-media-tests ensure-ffmpeg)
endif()
