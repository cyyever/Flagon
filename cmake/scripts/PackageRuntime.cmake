# Assemble a relocatable runtime after all Wine, DXVK, Mullion and Mesa outputs
# are staged. This script never modifies user installations or global ICDs.
include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
include("${CMAKE_CURRENT_LIST_DIR}/StripArtifacts.cmake")
file(LOCK "${BUILD_ROOT_DIR}/proton-build.lock" GUARD PROCESS TIMEOUT 600)

set(_wine "${INSTALL_DIR}/Wine")
set(_compiler "${INSTALL_DIR}/SteamD3DCompiler")
flagon_run(COMMAND "${PYTHON3_EXECUTABLE}" "${CMAKE_CURRENT_LIST_DIR}/FetchSteamCompiler.py"
    --downloads "${DOWNLOADS_DIR}" --output "${_compiler}")
set(_kk "${INSTALL_DIR}/KosmicKrisp")
file(MAKE_DIRECTORY "${_kk}")
foreach(_file libvulkan_kosmickrisp.dylib kosmickrisp_icd.x86_64.json)
    file(COPY_FILE "${VENDOR_DIR}/kosmickrisp/${_file}" "${_kk}/${_file}" ONLY_IF_DIFFERENT)
endforeach()

foreach(_file lib/wine/x86_64-unix/wine lib/wine/x86_64-unix/ntdll.so bin/wineserver
        lib/wine/i386-windows/ntdll.dll lib/wine/x86_64-windows/ntdll.dll
        lib/wine/x86_64-unix/winemetal.so lib/wine/x86_64-windows/d3d12.dll
        lib/wine/i386-windows/d3d9.dll lib/wine/x86_64-windows/d3d9.dll)
    if(NOT EXISTS "${_wine}/${_file}")
        message(FATAL_ERROR "Runtime staging incomplete: ${_wine}/${_file}")
    endif()
endforeach()

set(_output "${FLAGON_CMAKE_BINARY_DIR}/runtime-bundle")
set(_bundle "${_output}/Game.app")
set(_stamp "${_output}/runtime.stamp")
set(_input_stamp "${_output}/inputs.stamp")
set(_stage "${_output}/.Game-stage.app")
set(_contents "${_stage}/Contents")

# Overlay targets run incremental sub-builds each time. Hash the resulting inputs
# so unchanged builds do not recopy/re-sign hundreds of PE files or the GUI app.
file(GLOB_RECURSE _inputs LIST_DIRECTORIES false RELATIVE "${INSTALL_DIR}"
    "${_wine}/*" "${_kk}/*" "${_compiler}/*")
list(SORT _inputs)
set(_signature "${BUILD_TYPE}\nstrip=${STRIP_ARTIFACTS}\n")
foreach(_rel IN LISTS _inputs)
    if(IS_SYMLINK "${INSTALL_DIR}/${_rel}")
        file(READ_SYMLINK "${INSTALL_DIR}/${_rel}" _hash)
    else()
        file(SHA256 "${INSTALL_DIR}/${_rel}" _hash)
    endif()
    string(APPEND _signature "${_rel}:${_hash}\n")
endforeach()
foreach(_script PackageRuntime.cmake GenerateRuntimeManifest.cmake StripArtifacts.cmake VerifyPEImports.py)
    file(SHA256 "${CMAKE_CURRENT_LIST_DIR}/${_script}" _hash)
    string(APPEND _signature "${_script}:${_hash}\n")
endforeach()
if(STRIP_ARTIFACTS)
    foreach(_tool PE_STRIP_EXECUTABLE NATIVE_STRIP_EXECUTABLE)
        if(NOT EXISTS "${${_tool}}")
            message(FATAL_ERROR "Release strip tool is missing: ${_tool}=${${_tool}}")
        endif()
        file(SHA256 "${${_tool}}" _hash)
        string(APPEND _signature "${_tool}:${_hash}\n")
    endforeach()
endif()
file(SHA256 "${REPO_ROOT}/cmake/SteamD3DCompiler.json" _hash)
string(APPEND _signature "SteamD3DCompiler.json:${_hash}\n")
foreach(_component proton-wine mullion dxvk mesa)
    execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${VENDOR_DIR}/${_component}" rev-parse HEAD
        OUTPUT_VARIABLE _revision OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    string(APPEND _signature "${_component}:${_revision}\n")
endforeach()
file(SHA256 "${INSTALL_DIR}/FlagonWineVersion.plist" _hash)
string(SHA256 _signature "${_signature}${_hash}")
if(EXISTS "${_stamp}" AND EXISTS "${_bundle}/Contents/Resources/RuntimeManifest.plist")
    if(EXISTS "${_input_stamp}")
        file(READ "${_input_stamp}" _previous)
    else()
        file(READ "${_stamp}" _previous)
    endif()
    if(_previous STREQUAL _signature)
        message(STATUS "Runtime bundle is current")
        return()
    endif()
endif()

file(REMOVE_RECURSE "${_stage}")
file(MAKE_DIRECTORY "${_contents}/MacOS" "${_contents}/Helpers" "${_contents}/Frameworks"
    "${_contents}/Resources/Wine" "${_contents}/Resources/vulkan/icd.d")
file(COPY_FILE "${_wine}/lib/wine/x86_64-unix/wine" "${_contents}/MacOS/wine")
file(COPY_FILE "${_wine}/bin/wineserver" "${_contents}/Helpers/wineserver")
file(GLOB _unix_modules "${_wine}/lib/wine/x86_64-unix/*.so")
file(COPY ${_unix_modules} DESTINATION "${_contents}/Frameworks")
file(COPY_FILE "${_kk}/libvulkan_kosmickrisp.dylib" "${_contents}/Frameworks/libvulkan_kosmickrisp.dylib")
file(COPY "${_wine}/lib/wine/i386-windows" "${_wine}/lib/wine/x86_64-windows"
    "${_wine}/share" DESTINATION "${_contents}/Resources/Wine")
# This is the final self-built overlay set. Strip packaging copies only; the
# Wine/DXVK/Mullion build and staging trees remain available for symbolication.
set(_pe_files "")
foreach(_arch i386-windows x86_64-windows)
    file(GLOB _arch_files LIST_DIRECTORIES false "${_contents}/Resources/Wine/${_arch}/*")
    list(FILTER _arch_files INCLUDE REGEX "\\.(dll|exe|sys|cpl|ocx|acm|drv|ax|com)$")
    list(APPEND _pe_files ${_arch_files})
endforeach()
flagon_strip_release_files(COPY_ROOT "${_stage}" PE_FILES ${_pe_files})
# Keep Microsoft's original bytes and PE signature. These are native DLLs:
# never strip them or apply the Wine-builtin marker used by DXVK/Mullion.
foreach(_arch i386-windows x86_64-windows)
    file(COPY_FILE "${_compiler}/${_arch}/d3dcompiler_47.dll"
        "${_contents}/Resources/Wine/${_arch}/d3dcompiler_47.dll")
endforeach()
file(READ "${REPO_ROOT}/cmake/SteamD3DCompiler.json" _compiler_manifest)
string(JSON _compiler_count LENGTH "${_compiler_manifest}" packages)
math(EXPR _compiler_last "${_compiler_count} - 1")
foreach(_index RANGE 0 ${_compiler_last})
    string(JSON _arch GET "${_compiler_manifest}" packages ${_index} architecture)
    string(JSON _expected GET "${_compiler_manifest}" packages ${_index} dllSHA256)
    file(SHA256 "${_contents}/Resources/Wine/${_arch}/d3dcompiler_47.dll" _actual)
    if(NOT _actual STREQUAL _expected)
        message(FATAL_ERROR "Packaged Microsoft D3DCompiler 47 differs from its pinned bytes: ${_arch}")
    endif()
endforeach()
file(COPY_FILE "${REPO_ROOT}/cmake/SteamD3DCompiler.json"
    "${_contents}/Resources/SteamD3DCompiler.json")
# Check the complete final PE overlay, resolving API sets from this runtime.
# A disabled transitive DLL otherwise breaks applications only when launched.
flagon_run(COMMAND "${PYTHON3_EXECUTABLE}" "${CMAKE_CURRENT_LIST_DIR}/VerifyPEImports.py"
    --runtime-contents "${_contents}")
# wineboot detects runtime updates through wine.inf's timestamp. Include the
# native package revision in its contents so a compiler change cannot be hidden
# by the byte-identical-bundle fast path below; writing it refreshes that time.
file(SHA256 "${REPO_ROOT}/cmake/SteamD3DCompiler.json" _compiler_revision)
file(APPEND "${_contents}/Resources/Wine/share/wine/wine.inf"
    "\n; Flagon Steam D3DCompiler 47 packages: ${_compiler_revision}\n")

file(READ "${_kk}/kosmickrisp_icd.x86_64.json" _icd)
string(JSON _icd SET "${_icd}" ICD library_path "\"../../../Frameworks/libvulkan_kosmickrisp.dylib\"")
file(WRITE "${_contents}/Resources/vulkan/icd.d/kosmickrisp.json" "${_icd}\n")
file(WRITE "${_contents}/Info.plist" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
<key>CFBundleExecutable</key><string>wine</string>
<key>CFBundleIdentifier</key><string>dev.cyyever.Flagon.wine-game</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>Flagon Game</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSApplicationCategoryType</key><string>public.app-category.games</string>
<key>LSSupportsGameMode</key><true/>
<key>LSUIElement</key><true/>
<key>NSPrincipalClass</key><string>WineApplication</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
")

# Native code is signed in its final location, after all Mach-O edits. The
# manifest hashes those signed bytes (normalizing the main executable's signature
# because sealing the app rewrites it), and the bundle signature seals it.
file(GLOB _native "${_contents}/Frameworks/*")
list(APPEND _native "${_contents}/MacOS/wine" "${_contents}/Helpers/wineserver")
foreach(_binary IN LISTS _native)
    flagon_relocate_to_rpath("${_binary}")
    execute_process(COMMAND /usr/bin/otool -l "${_binary}" OUTPUT_VARIABLE _loads COMMAND_ERROR_IS_FATAL ANY)
    string(REGEX MATCHALL "path [^\n]+ \\(offset" _rpaths "${_loads}")
    foreach(_rpath IN LISTS _rpaths)
        string(REGEX REPLACE "^path (.*) \\(offset$" "\\1" _rpath "${_rpath}")
        flagon_run(COMMAND /usr/bin/install_name_tool -delete_rpath "${_rpath}" "${_binary}")
    endforeach()
    if(_binary MATCHES "/Frameworks/")
        flagon_run(COMMAND /usr/bin/install_name_tool -add_rpath "@loader_path" "${_binary}")
    endif()
endforeach()
flagon_strip_release_files(COPY_ROOT "${_stage}" NATIVE_FILES ${_native})
foreach(_binary IN LISTS _native)
    flagon_run(COMMAND /usr/bin/codesign --force --sign - --timestamp=none "${_binary}")
    flagon_run(COMMAND /usr/bin/codesign --verify --strict "${_binary}")
endforeach()

flagon_run(COMMAND "${CMAKE_COMMAND}"
    "-DRUNTIME_CONTENTS=${_contents}" "-DSOURCE_DIR=${REPO_ROOT}"
    "-DWINE_VERSION_PLIST=${INSTALL_DIR}/FlagonWineVersion.plist" "-DBUILD_TYPE=${BUILD_TYPE}"
    "-DGIT_EXECUTABLE=${GIT_EXECUTABLE}"
    -P "${CMAKE_CURRENT_LIST_DIR}/GenerateRuntimeManifest.cmake")
flagon_run(COMMAND /usr/bin/codesign --force --sign - --timestamp=none
    --identifier dev.cyyever.Flagon.wine-game "${_stage}")
flagon_run(COMMAND /usr/bin/codesign --verify --deep --strict "${_stage}")

# Staging can differ only in rpaths/signatures normalized by packaging. Preserve
# the published bundle and its dependency stamp when the final payload and seal
# are byte-identical; keep the latest raw input hash in a private cache instead.
set(_identical TRUE)
foreach(_rel Resources/RuntimeManifest.plist MacOS/wine _CodeSignature/CodeResources)
    if(NOT EXISTS "${_bundle}/Contents/${_rel}")
        set(_identical FALSE)
        break()
    endif()
    file(SHA256 "${_contents}/${_rel}" _new_hash)
    file(SHA256 "${_bundle}/Contents/${_rel}" _old_hash)
    if(NOT _new_hash STREQUAL _old_hash)
        set(_identical FALSE)
        break()
    endif()
endforeach()
if(_identical)
    file(REMOVE_RECURSE "${_stage}")
    file(WRITE "${_input_stamp}" "${_signature}")
    message(STATUS "Runtime payload and signature are unchanged; keeping the existing bundle")
    return()
endif()

set(_backup "${_output}/.Game-backup.app")
if(EXISTS "${_backup}")
    message(FATAL_ERROR "Previous interrupted packaging retained ${_backup}; restore or move it before retrying")
endif()
if(EXISTS "${_bundle}")
    file(RENAME "${_bundle}" "${_backup}")
endif()
file(RENAME "${_stage}" "${_bundle}" RESULT _error)
if(NOT _error STREQUAL "0")
    if(EXISTS "${_backup}")
        file(RENAME "${_backup}" "${_bundle}")
    endif()
    message(FATAL_ERROR "Cannot replace runtime bundle: ${_error}")
endif()
file(REMOVE_RECURSE "${_backup}")
file(WRITE "${_stamp}" "${_signature}")
file(WRITE "${_input_stamp}" "${_signature}")
message(STATUS "Packaged runtime: ${_bundle}")
