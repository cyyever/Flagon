# Flagon macOS SwiftUI Application — built directly with Command Line Tools `swiftc`
# and macOS CLI utilities (plutil, codesign). Zero Xcode.app / SPM dependencies.

file(GLOB_RECURSE FLAGON_SWIFT_SOURCES CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/*.swift"
)
list(SORT FLAGON_SWIFT_SOURCES)

file(GLOB FLAGON_ICON_PNGS CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Assets.xcassets/AppIcon.appiconset/*.png"
)
file(GLOB FLAGON_FONT_FILES CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Fonts/*.ttf"
)

set(FLAGON_BIN_OUT         "${CMAKE_CURRENT_BINARY_DIR}/Flagon")
set(FLAGON_APP_BUNDLE      "${CMAKE_BINARY_DIR}/Flagon.app")
set(FLAGON_INFO_PLIST_IN   "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Info.plist.in")
set(FLAGON_ASSEMBLE_SCRIPT "${CMAKE_CURRENT_SOURCE_DIR}/cmake/AssembleApp.cmake")
set(FLAGON_INSTALL_SCRIPT  "${CMAKE_CURRENT_SOURCE_DIR}/cmake/InstallApp.cmake")
set(FLAGON_BUILD_REVISION  "${CMAKE_CURRENT_BINARY_DIR}/BuildRevision.txt")

# Check Git on each build; a stable revision leaves the byproduct's mtime unchanged.
add_custom_target(flagon-build-revision
    COMMAND "${CMAKE_COMMAND}" "-DREPO_ROOT=${CMAKE_SOURCE_DIR}"
            "-DOUTPUT_FILE=${FLAGON_BUILD_REVISION}" "-DGIT_EXECUTABLE=${GIT_EXECUTABLE}"
            -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/UpdateBuildRevision.cmake"
    BYPRODUCTS "${FLAGON_BUILD_REVISION}"
    VERBATIM
)

set(FLAGON_LICENSE_OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/DistributionMetadata")
add_custom_target(flagon-license-metadata
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/cmake/CollectLicenses.py"
            --output "${FLAGON_LICENSE_OUTPUT}"
    DEPENDS runtime-bundle flagon-build-revision
    BYPRODUCTS "${FLAGON_LICENSE_OUTPUT}/licenses.stamp"
    COMMENT "Collecting license notices and source revisions"
    VERBATIM
)

set(_swift_flags
    -target "arm64-apple-macosx${FLAGON_SWIFT_DEPLOYMENT_TARGET}"
    -sdk "${FLAGON_SWIFT_SDK}"
    ${FLAGON_SWIFT_PLUGIN_FLAGS}
    -module-cache-path "${CMAKE_CURRENT_BINARY_DIR}/ModuleCache"
    -swift-version 6
    -warnings-as-errors
    -module-name Flagon
    -parse-as-library
    ${FLAGON_SWIFT_OPT_FLAGS}
    ${FLAGON_SWIFT_LINK_OPTIONS}
    -j "${FLAGON_BUILD_JOBS}"
    -framework AppKit
    -framework SwiftUI
    -framework Metal
    -framework MetalKit
    -framework CoreText
    -framework UniformTypeIdentifiers
    -framework OSLog
    -import-objc-header "${FLAGON_HTTP_INCLUDE_DIR}/flagon_http.h"
    ${FLAGON_HTTP_LINK_FLAGS}
)

add_custom_command(
    OUTPUT "${FLAGON_BIN_OUT}"
    COMMAND "${FLAGON_SWIFTC}" ${_swift_flags} ${FLAGON_SWIFT_SOURCES} $<TARGET_FILE:flagon_http> -o "${FLAGON_BIN_OUT}"
    DEPENDS ${FLAGON_SWIFT_SOURCES} flagon_http "${FLAGON_HTTP_INCLUDE_DIR}/flagon_http.h" "${FLAGON_HOST_CURL_STAMP}"
    COMMENT "Compiling Flagon Swift binary (${CMAKE_BUILD_TYPE})"
    VERBATIM
)

add_custom_command(
    OUTPUT "${FLAGON_APP_BUNDLE}/Contents/MacOS/Flagon"
    COMMAND "${CMAKE_COMMAND}"
            "-DREPO_ROOT=${CMAKE_SOURCE_DIR}"
            "-DBIN_PATH=${FLAGON_BIN_OUT}"
            "-DINFO_PLIST_IN=${FLAGON_INFO_PLIST_IN}"
            "-DAPP_BUNDLE=${FLAGON_APP_BUNDLE}"
            "-DPROJECT_VERSION=${PROJECT_VERSION}"
            "-DRUNTIME_BUNDLE=${FLAGON_RUNTIME_BUNDLE}"
            "-DBUILD_REVISION_FILE=${FLAGON_BUILD_REVISION}"
            "-DLICENSE_METADATA=${FLAGON_LICENSE_OUTPUT}"
            "-DFLAGON_SWIFT_DEPLOYMENT_TARGET=${FLAGON_SWIFT_DEPLOYMENT_TARGET}"
            "-DSTRIP_ARTIFACTS=${FLAGON_STRIP_BINARIES}"
            "-DNATIVE_STRIP_EXECUTABLE=${FLAGON_NATIVE_STRIP_EXECUTABLE}"
            -P "${FLAGON_ASSEMBLE_SCRIPT}"
    DEPENDS
        "${FLAGON_BIN_OUT}"
        "${FLAGON_RUNTIME_BUNDLE_STAMP}"
        runtime-bundle
        "${FLAGON_BUILD_REVISION}"
        flagon-build-revision
        "${FLAGON_LICENSE_OUTPUT}/licenses.stamp"
        flagon-license-metadata
        "${FLAGON_INFO_PLIST_IN}"
        "${FLAGON_ASSEMBLE_SCRIPT}"
        "${CMAKE_SOURCE_DIR}/cmake/scripts/StripArtifacts.cmake"
        "${FLAGON_NATIVE_STRIP_EXECUTABLE}"
        "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Flagon.entitlements"
        "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Localizable.xcstrings"
        ${FLAGON_FONT_FILES}
        "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Fonts/OFL.txt"
        "${CMAKE_CURRENT_SOURCE_DIR}/Views/Cards/WinePourShader.metal"
        ${FLAGON_ICON_PNGS}
    COMMENT "Assembling ${FLAGON_APP_BUNDLE}"
    VERBATIM
)

add_custom_target(app ALL
    DEPENDS "${FLAGON_APP_BUNDLE}/Contents/MacOS/Flagon"
)

add_custom_target(install-app
    COMMAND "${CMAKE_COMMAND}" "-DAPP_BUNDLE=${FLAGON_APP_BUNDLE}"
            "-DPYTHON_EXECUTABLE=${Python3_EXECUTABLE}" -P "${FLAGON_INSTALL_SCRIPT}"
    DEPENDS app "${FLAGON_INSTALL_SCRIPT}" "${CMAKE_CURRENT_SOURCE_DIR}/cmake/InstallApp.py"
            "${CMAKE_SOURCE_DIR}/cmake/scripts/VerifyRuntimeManifest.py"
    COMMENT "Installing Flagon.app to /Applications/Flagon.app"
    USES_TERMINAL
)

add_custom_target(run
    COMMAND /usr/bin/open /Applications/Flagon.app
    DEPENDS install-app
    COMMENT "Launching /Applications/Flagon.app"
)

# --- Swift formatting / linting (never run automatically during build) ---
add_custom_target(lint
    COMMAND /usr/bin/env swift format lint --strict -r "${CMAKE_CURRENT_SOURCE_DIR}"
    COMMENT "Checking Swift formatting with swift-format"
)

add_custom_target(format
    COMMAND /usr/bin/env swift format --in-place -r "${CMAKE_CURRENT_SOURCE_DIR}"
    COMMENT "Formatting Swift sources in place with swift-format"
)

find_program(FLAGON_SWIFTLINT NAMES swiftlint)
if(FLAGON_SWIFTLINT)
    add_custom_target(lint-swiftlint
        COMMAND "${FLAGON_SWIFTLINT}" lint --strict
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Running strict SwiftLint checks"
    )
endif()
