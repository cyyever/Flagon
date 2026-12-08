# Pure CMake bundle assembler for Flagon.app (zero Xcode, zero bash, zero jq, zero PlistBuddy).
# Required -D variables:
#   REPO_ROOT, BIN_PATH, INFO_PLIST_IN, APP_BUNDLE, PROJECT_VERSION, FLAGON_SWIFT_DEPLOYMENT_TARGET,
#   RUNTIME_BUNDLE, BUILD_REVISION_FILE, LICENSE_METADATA
#   STRIP_ARTIFACTS, NATIVE_STRIP_EXECUTABLE (when stripping is enabled)

cmake_minimum_required(VERSION 3.30)

foreach(_v REPO_ROOT BIN_PATH INFO_PLIST_IN APP_BUNDLE PROJECT_VERSION FLAGON_SWIFT_DEPLOYMENT_TARGET
           RUNTIME_BUNDLE BUILD_REVISION_FILE LICENSE_METADATA STRIP_ARTIFACTS)
    if(NOT DEFINED ${_v} OR "${${_v}}" STREQUAL "")
        message(FATAL_ERROR "AssembleApp.cmake: missing required -D${_v}=...")
    endif()
endforeach()
include("${REPO_ROOT}/cmake/scripts/StripArtifacts.cmake")

set(CONTENTS   "${APP_BUNDLE}/Contents")
set(MACOS_DIR  "${CONTENTS}/MacOS")
set(RES_DIR    "${CONTENTS}/Resources")
set(FLAGON_RES "${REPO_ROOT}/Flagon/Resources")
set(APPICONSET "${FLAGON_RES}/Assets.xcassets/AppIcon.appiconset")

file(MAKE_DIRECTORY "${MACOS_DIR}" "${RES_DIR}")

# 1. Executable + PkgInfo
file(COPY_FILE "${BIN_PATH}" "${MACOS_DIR}/Flagon")
file(CHMOD "${MACOS_DIR}/Flagon" PERMISSIONS OWNER_READ OWNER_WRITE OWNER_EXECUTE GROUP_READ GROUP_EXECUTE WORLD_READ WORLD_EXECUTE)
file(WRITE "${CONTENTS}/PkgInfo" "APPL????")

# 2. Pack AppIcon.icns from PNGs (Apple ICNS v2 PNG chunks via native CMake hex + /usr/bin/xxd)
function(_be32_hex value out_var)
    math(EXPR _h "${value}" OUTPUT_FORMAT HEXADECIMAL)
    string(SUBSTRING "${_h}" 2 -1 _h)
    string(LENGTH "${_h}" _len)
    while(_len LESS 8)
        set(_h "0${_h}")
        math(EXPR _len "${_len} + 1")
    endwhile()
    set(${out_var} "${_h}" PARENT_SCOPE)
endfunction()

set(_icns_entries
    "69637034:16R64x1.png"   # icp4 (16x16)
    "69633131:16@2x.png"     # ic11 (32x32)
    "69637035:16@2x.png"     # icp5 (32x32)
    "69633132:32@2x.png"     # ic12 (64x64)
    "69633037:128R128x1.png" # ic07 (128x128)
    "69633133:128@2x.png"    # ic13 (256x256)
    "69633038:128@2x.png"    # ic08 (256x256)
    "69633134:256@2x.png"    # ic14 (512x512)
    "69633039:256@2x.png"    # ic09 (512x512)
    "69633130:512@2x.png"    # ic10 (1024x1024)
)

set(_icns_body_hex "")
set(_icns_body_bytes 0)
foreach(_entry IN LISTS _icns_entries)
    string(REGEX REPLACE ":.*" "" _ostype_hex "${_entry}")
    string(REGEX REPLACE "^[^:]+:" "" _png_name "${_entry}")
    set(_png_path "${APPICONSET}/${_png_name}")
    file(SIZE "${_png_path}" _sz)
    math(EXPR _chunk_len "${_sz} + 8")
    math(EXPR _icns_body_bytes "${_icns_body_bytes} + ${_chunk_len}")
    _be32_hex(${_chunk_len} _len_hex)
    file(READ "${_png_path}" _png_hex HEX)
    string(APPEND _icns_body_hex "${_ostype_hex}${_len_hex}${_png_hex}")
endforeach()

math(EXPR _icns_total "${_icns_body_bytes} + 8")
_be32_hex(${_icns_total} _total_hex)
set(_tmp_dir "${APP_BUNDLE}/../.flagon-assemble-tmp")
file(MAKE_DIRECTORY "${_tmp_dir}")
file(WRITE "${_tmp_dir}/AppIcon.hex" "69636e73${_total_hex}${_icns_body_hex}")
execute_process(
    COMMAND /usr/bin/xxd -r -p "${_tmp_dir}/AppIcon.hex" "${RES_DIR}/AppIcon.icns"
    RESULT_VARIABLE _rc
)
if(NOT _rc EQUAL 0)
    message(FATAL_ERROR "Failed to pack AppIcon.icns (xxd exit ${_rc})")
endif()

# 3. Bundled font subsets with their license, and runtime-compiled Metal shader source.
file(REMOVE "${RES_DIR}/FlagonSeal.ttf")
file(REMOVE_RECURSE "${RES_DIR}/Fonts")
file(COPY "${FLAGON_RES}/Fonts" DESTINATION "${RES_DIR}")
file(COPY_FILE "${REPO_ROOT}/Flagon/Views/Cards/WinePourShader.metal" "${RES_DIR}/WinePourShader.metal")

# Keep complete upstream license documents and source provenance with the executable.
file(REMOVE_RECURSE "${RES_DIR}/Licenses")
file(COPY "${LICENSE_METADATA}/Licenses" DESTINATION "${RES_DIR}")
foreach(_source_record SOURCE-CODE.txt SourceVersions.json)
    file(COPY_FILE "${LICENSE_METADATA}/${_source_record}" "${RES_DIR}/${_source_record}")
endforeach()

# 4. Compile Localizable.xcstrings JSON -> binary plist <lang>.lproj/Localizable.strings
file(READ "${FLAGON_RES}/Localizable.xcstrings" _xc_json)
string(JSON _str_count LENGTH "${_xc_json}" strings)
set(_langs "")
math(EXPR _str_last "${_str_count} - 1")
foreach(_i RANGE 0 ${_str_last})
    string(JSON _key MEMBER "${_xc_json}" strings ${_i})
    string(JSON _loc_len ERROR_VARIABLE _loc_err LENGTH "${_xc_json}" strings "${_key}" localizations)
    if(_loc_err OR _loc_len EQUAL 0)
        continue()
    endif()
    math(EXPR _loc_last "${_loc_len} - 1")
    foreach(_j RANGE 0 ${_loc_last})
        string(JSON _lang MEMBER "${_xc_json}" strings "${_key}" localizations ${_j})
        string(JSON _val_raw ERROR_VARIABLE _val_err GET_RAW "${_xc_json}" strings "${_key}" localizations "${_lang}" stringUnit value)
        if(_val_err)
            continue()
        endif()
        if(NOT DEFINED "_lang_json_${_lang}")
            set("_lang_json_${_lang}" "{}")
            list(APPEND _langs "${_lang}")
        endif()
        string(JSON "_lang_json_${_lang}" SET "${_lang_json_${_lang}}" "${_key}" "${_val_raw}")
    endforeach()
endforeach()

foreach(_lang IN LISTS _langs)
    file(MAKE_DIRECTORY "${RES_DIR}/${_lang}.lproj")
    set(_json_file "${_tmp_dir}/${_lang}.json")
    file(WRITE "${_json_file}" "${_lang_json_${_lang}}")
    execute_process(
        COMMAND /usr/bin/plutil -convert binary1 -o "${RES_DIR}/${_lang}.lproj/Localizable.strings" "${_json_file}"
        RESULT_VARIABLE _rc
    )
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "plutil failed for ${_lang}.lproj/Localizable.strings (exit ${_rc})")
    endif()
endforeach()

# 5. Render outer app metadata; runtime identity is owned by its embedded manifest.
file(READ "${BUILD_REVISION_FILE}" FLAGON_BUILD_SHA)
string(STRIP "${FLAGON_BUILD_SHA}" FLAGON_BUILD_SHA)

string(TIMESTAMP FLAGON_BUILD_DATE "%Y-%m-%dT%H:%M:%SZ" UTC)

configure_file("${INFO_PLIST_IN}" "${CONTENTS}/Info.plist" @ONLY)

file(REMOVE_RECURSE "${_tmp_dir}")

# 6. Embed the fully staged and signed runtime before signing its enclosing app.
if(NOT EXISTS "${RUNTIME_BUNDLE}/Contents/Resources/RuntimeManifest.plist")
    message(FATAL_ERROR "Runtime bundle is incomplete: ${RUNTIME_BUNDLE}")
endif()
file(MAKE_DIRECTORY "${CONTENTS}/Helpers")
file(REMOVE_RECURSE "${CONTENTS}/Helpers/Game.app")
file(COPY "${RUNTIME_BUNDLE}" DESTINATION "${CONTENTS}/Helpers")
execute_process(
    COMMAND /usr/bin/codesign --verify --deep --strict "${CONTENTS}/Helpers/Game.app"
    COMMAND_ERROR_IS_FATAL ANY
)

# 7. Strip only the copied GUI executable. Its original Swift/native link output
# retains symbols; the embedded runtime was already finalized and signed.
flagon_strip_release_files(COPY_ROOT "${APP_BUNDLE}" NATIVE_FILES "${MACOS_DIR}/Flagon")

# 8. Ad-hoc sign with entitlements
execute_process(
    COMMAND /usr/bin/codesign --force --sign -
            --entitlements "${FLAGON_RES}/Flagon.entitlements"
            "${APP_BUNDLE}"
    RESULT_VARIABLE _cs_rc
)
if(NOT _cs_rc EQUAL 0)
    message(FATAL_ERROR "codesign failed for ${APP_BUNDLE} (exit ${_cs_rc})")
endif()
