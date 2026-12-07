# Run after signing native payloads and before signing Game.app. The payload ID
# contains relative paths and file bytes, never build paths, timestamps or the
# outer bundle seal. MacOS/wine is hashed with its signature removed from a
# temporary copy: signing Game.app rewrites this executable's resource seal.
# Regenerating this file invalidates an existing bundle seal.
cmake_minimum_required(VERSION 3.30)

foreach(_variable RUNTIME_CONTENTS SOURCE_DIR WINE_VERSION_PLIST BUILD_TYPE)
    if(NOT DEFINED ${_variable} OR "${${_variable}}" STREQUAL "")
        message(FATAL_ERROR "GenerateRuntimeManifest: missing ${_variable}")
    endif()
endforeach()
if(NOT GIT_EXECUTABLE)
    find_program(GIT_EXECUTABLE git REQUIRED)
endif()
file(REAL_PATH "${RUNTIME_CONTENTS}" RUNTIME_CONTENTS)
foreach(_entry MacOS/wine Helpers/wineserver)
    if(NOT EXISTS "${RUNTIME_CONTENTS}/${_entry}" OR IS_DIRECTORY "${RUNTIME_CONTENTS}/${_entry}"
       OR IS_SYMLINK "${RUNTIME_CONTENTS}/${_entry}")
        message(FATAL_ERROR "Missing runtime entry point: ${_entry}")
    endif()
endforeach()

function(_xml_escape value output)
    string(REPLACE "&" "&amp;" _escaped "${value}")
    string(REPLACE "<" "&lt;" _escaped "${_escaped}")
    string(REPLACE ">" "&gt;" _escaped "${_escaped}")
    set(${output} "${_escaped}" PARENT_SCOPE)
endfunction()

set(_version_xml "")
foreach(_part major minor patch preRelease build)
    execute_process(COMMAND /usr/bin/plutil -extract "version.${_part}" raw
        -o - "${WINE_VERSION_PLIST}"
        OUTPUT_VARIABLE _value OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    if(_part MATCHES "^(major|minor|patch)$")
        if(NOT _value MATCHES "^[0-9]+$")
            message(FATAL_ERROR "Invalid Wine version ${_part}: ${_value}")
        endif()
        set(_type integer)
    else()
        set(_type string)
    endif()
    _xml_escape("${_value}" _value)
    string(APPEND _version_xml "<key>${_part}</key><${_type}>${_value}</${_type}>\n")
endforeach()

set(_components_xml "")
foreach(_component wine mullion dxvk kosmickrisp)
    set(_source "${_component}")
    if(_component STREQUAL "wine")
        set(_source proton-wine)
    elseif(_component STREQUAL "kosmickrisp")
        set(_source mesa)
    endif()
    execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${SOURCE_DIR}/vendor/${_source}" rev-parse HEAD
        OUTPUT_VARIABLE _commit OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    string(APPEND _components_xml "<key>${_component}</key><string>${_commit}</string>\n")
endforeach()

# Do not FOLLOW_SYMLINKS: links are checked and hashed as links. In particular,
# Wine's development-tree symlinks must never silently import external payloads.
file(GLOB_RECURSE _paths LIST_DIRECTORIES TRUE RELATIVE "${RUNTIME_CONTENTS}" "${RUNTIME_CONTENTS}/*")
list(SORT _paths)
set(_records "")
set(_bad_links "")
foreach(_relative IN LISTS _paths)
    set(_path "${RUNTIME_CONTENTS}/${_relative}")
    if(_relative MATCHES "^_CodeSignature(/|$)" OR _relative STREQUAL "Resources/RuntimeManifest.plist")
        continue()
    endif()
    if(_relative MATCHES "[\r\n]")
        message(FATAL_ERROR "Unsupported newline in runtime path: ${_relative}")
    endif()
    if(IS_SYMLINK "${_path}")
        file(READ_SYMLINK "${_path}" _target)
        file(REAL_PATH "${_path}" _resolved)
        cmake_path(IS_PREFIX RUNTIME_CONTENTS "${_resolved}" NORMALIZE _inside)
        if(NOT EXISTS "${_path}" OR NOT _inside OR IS_ABSOLUTE "${_target}")
            list(APPEND _bad_links "${_relative} -> ${_target} (resolved: ${_resolved})")
        endif()
        string(APPEND _records "L ${_target} ${_relative}\n")
    elseif(NOT IS_DIRECTORY "${_path}")
        if(_relative STREQUAL "MacOS/wine")
            execute_process(COMMAND /usr/bin/mktemp -d /private/tmp/flagon-manifest.XXXXXX
                OUTPUT_VARIABLE _temporary OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
            file(COPY_FILE "${_path}" "${_temporary}/wine")
            execute_process(COMMAND /usr/bin/codesign --remove-signature "${_temporary}/wine"
                RESULT_VARIABLE _remove_result ERROR_VARIABLE _remove_error)
            if(NOT _remove_result EQUAL 0)
                file(REMOVE_RECURSE "${_temporary}")
                message(FATAL_ERROR "Cannot normalize Wine code signature: ${_remove_error}")
            endif()
            file(SHA256 "${_temporary}/wine" _digest)
            file(REMOVE_RECURSE "${_temporary}")
        else()
            file(SHA256 "${_path}" _digest)
        endif()
        string(APPEND _records "F ${_digest} ${_relative}\n")
    endif()
endforeach()
if(_bad_links)
    list(JOIN _bad_links "\n  " _bad_links)
    message(FATAL_ERROR "Runtime contains dangling, absolute or escaping links:\n  ${_bad_links}")
endif()
string(SHA256 _runtime_id "${_records}")
_xml_escape("${BUILD_TYPE}" _build_type)
file(CONFIGURE OUTPUT "${RUNTIME_CONTENTS}/Resources/RuntimeManifest.plist" CONTENT
"<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
<key>schema</key><integer>1</integer>
<key>entrypoints</key><dict>
<key>wine</key><string>MacOS/wine</string>
<key>wineserver</key><string>Helpers/wineserver</string>
</dict>
<key>wineVersion</key><dict>
${_version_xml}</dict>
<key>components</key><dict>
${_components_xml}</dict>
<key>buildType</key><string>${_build_type}</string>
<key>runtimeID</key><string>${_runtime_id}</string>
</dict></plist>
" @ONLY)
message(STATUS "Runtime payload SHA256: ${_runtime_id}")
