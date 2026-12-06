# Small post-install/patch helpers invoked by ExternalProject_Add_Step.
# Modes (-DMODE=...):
#   fold_pc        - fold Requires.private / Libs.private into a static .pc file (optional -DINLINE_ZLIB=1)
#   ftmodule       - write pruned FreeType ftmodule.h (Windows/macOS font formats only)
#   cleanup_prefix - remove unused dirs/globs and touch .built stamp
#   stage_vvl      - stage Vulkan Validation Layers dylib + codesign + JSON manifest + .built stamp
#   verify_llvm    - verify installed x86_64 LLVM 23 version/target/assertions and touch .built stamp

cmake_minimum_required(VERSION 3.30)

function(_fold_pc pc_file inline_zlib)
    if(NOT EXISTS "${pc_file}")
        return()
    endif()
    file(READ "${pc_file}" _txt)
    if(inline_zlib)
        string(REGEX REPLACE "(^|\n)Requires:[^\r\n]*" "\\1Requires:" _txt "${_txt}")
        string(REGEX REPLACE "(^|\n)(Libs:[^\r\n]*)" "\\1\\2 -lz" _txt "${_txt}")
    else()
        string(REGEX REPLACE "(^|\n)Requires\\.private:" "\\1Requires:" _txt "${_txt}")
    endif()
    if(_txt MATCHES "(^|\n)Libs\\.private:[ \t]*([^\r\n]+)")
        string(STRIP "${CMAKE_MATCH_2}" _priv)
        if(NOT "${_priv}" STREQUAL "")
            string(REPLACE "\\" "\\\\" _priv_esc "${_priv}")
            string(REGEX REPLACE "(^|\n)(Libs:[^\r\n]*)" "\\1\\2 ${_priv_esc}" _txt "${_txt}")
            string(REGEX REPLACE "(^|\n)Libs\\.private:[^\r\n]*" "\\1Libs.private:" _txt "${_txt}")
        endif()
    endif()
    file(WRITE "${pc_file}" "${_txt}")
endfunction()

if(MODE STREQUAL "fold_pc")
    _fold_pc("${PC_FILE}" "${INLINE_ZLIB}")
elseif(MODE STREQUAL "ftmodule")
    file(WRITE "${SRC_DIR}/include/freetype/config/ftmodule.h"
"FT_USE_MODULE( FT_Module_Class, autofit_module_class )\n"
"FT_USE_MODULE( FT_Driver_ClassRec, tt_driver_class )\n"
"FT_USE_MODULE( FT_Driver_ClassRec, t1_driver_class )\n"
"FT_USE_MODULE( FT_Driver_ClassRec, cff_driver_class )\n"
"FT_USE_MODULE( FT_Driver_ClassRec, winfnt_driver_class )\n"
"FT_USE_MODULE( FT_Module_Class, psaux_module_class )\n"
"FT_USE_MODULE( FT_Module_Class, psnames_module_class )\n"
"FT_USE_MODULE( FT_Module_Class, pshinter_module_class )\n"
"FT_USE_MODULE( FT_Module_Class, sfnt_module_class )\n"
"FT_USE_MODULE( FT_Renderer_Class, ft_smooth_renderer_class )\n"
"FT_USE_MODULE( FT_Renderer_Class, ft_raster1_renderer_class )\n"
    )
elseif(MODE STREQUAL "cleanup_prefix")
    foreach(_rel IN LISTS REMOVE_DIRS)
        file(REMOVE_RECURSE "${PREFIX}/${_rel}")
    endforeach()
    foreach(_pat IN LISTS REMOVE_GLOBS)
        file(GLOB _hits "${PREFIX}/${_pat}")
        if(_hits)
            file(REMOVE ${_hits})
        endif()
    endforeach()
    if(STAMP)
        file(TOUCH "${STAMP}")
    endif()
elseif(MODE STREQUAL "stage_vvl")
    file(MAKE_DIRECTORY "${OUT_DIR}")
    file(GLOB_RECURSE _dylibs "${STAGE_DIR}/*libVkLayer_khronos_validation.dylib")
    file(GLOB_RECURSE _jsons  "${STAGE_DIR}/*VkLayer_khronos_validation.json")
    if(NOT _dylibs OR NOT _jsons)
        message(FATAL_ERROR "Staged Vulkan validation artifacts missing under ${STAGE_DIR}")
    endif()
    list(GET _dylibs 0 _dylib_src)
    list(GET _jsons  0 _json_src)
    set(_dylib_out "${OUT_DIR}/libVkLayer_khronos_validation.dylib")
    set(_json_out  "${OUT_DIR}/VkLayer_khronos_validation.json")
    file(COPY_FILE "${_dylib_src}" "${_dylib_out}")
    execute_process(COMMAND /usr/bin/install_name_tool -id "${_dylib_out}" "${_dylib_out}" RESULT_VARIABLE _rc)
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "install_name_tool failed on ${_dylib_out}")
    endif()
    execute_process(COMMAND /usr/bin/codesign --force --sign - "${_dylib_out}" RESULT_VARIABLE _rc)
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "codesign failed on ${_dylib_out}")
    endif()
    file(READ "${_json_src}" _manifest)
    string(JSON _lib_json STRING_ENCODE "${_dylib_out}")
    string(JSON _manifest SET "${_manifest}" layer library_path "${_lib_json}")
    file(WRITE "${_json_out}" "${_manifest}\n")
    file(TOUCH "${OUT_DIR}/.built")
elseif(MODE STREQUAL "verify_llvm")
    execute_process(COMMAND "${PREFIX}/bin/llvm-config" --version OUTPUT_VARIABLE _ver OUTPUT_STRIP_TRAILING_WHITESPACE)
    execute_process(COMMAND "${PREFIX}/bin/llvm-config" --host-target OUTPUT_VARIABLE _tgt OUTPUT_STRIP_TRAILING_WHITESPACE)
    execute_process(COMMAND "${PREFIX}/bin/llvm-config" --assertion-mode OUTPUT_VARIABLE _asrt OUTPUT_STRIP_TRAILING_WHITESPACE)
    if(NOT _ver MATCHES "^23\\." OR NOT _tgt MATCHES "^x86_64-" OR NOT "${_asrt}" STREQUAL "${EXPECT_ASSERTIONS}")
        message(FATAL_ERROR "LLVM verification failed: version=${_ver} target=${_tgt} assertions=${_asrt}")
    endif()
    file(TOUCH "${PREFIX}/.built")
else()
    message(FATAL_ERROR "ExternalPostStep.cmake: unknown MODE='${MODE}'")
endif()
