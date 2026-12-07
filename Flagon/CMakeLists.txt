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

# Query Git at build time so branch switches, detached HEADs, and packed refs all
# refresh the expected Wine revision. Unchanged content keeps its timestamp.
set(FLAGON_WINE_DIGEST_FILE "${CMAKE_CURRENT_BINARY_DIR}/wine-digest.txt")
add_custom_target(flagon-wine-digest
    COMMAND "${CMAKE_COMMAND}"
            "-DWINE_SOURCE_DIR=${FLAGON_VENDOR_DIR}/proton-wine"
            "-DDIGEST_FILE=${FLAGON_WINE_DIGEST_FILE}"
            "-DGIT_EXECUTABLE=${GIT_EXECUTABLE}"
            -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/UpdateWineDigest.cmake"
    BYPRODUCTS "${FLAGON_WINE_DIGEST_FILE}"
    COMMENT "Checking Flagon's expected Proton Wine revision"
    VERBATIM
)

set(_swift_flags
    -target "arm64-apple-macosx${FLAGON_SWIFT_DEPLOYMENT_TARGET}"
    -sdk "${FLAGON_SWIFT_SDK}"
    ${FLAGON_SWIFT_PLUGIN_FLAGS}
    -module-cache-path "${CMAKE_CURRENT_BINARY_DIR}/ModuleCache"
    -swift-version 6
    -module-name Flagon
    -parse-as-library
    ${FLAGON_SWIFT_OPT_FLAGS}
    -Xlinker -dead_strip
    -Xlinker -dead_strip_dylibs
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
            "-DFLAGON_WINE_DIGEST_FILE=${FLAGON_WINE_DIGEST_FILE}"
            "-DFLAGON_SWIFT_DEPLOYMENT_TARGET=${FLAGON_SWIFT_DEPLOYMENT_TARGET}"
            "-DGIT_EXECUTABLE=${GIT_EXECUTABLE}"
            -P "${FLAGON_ASSEMBLE_SCRIPT}"
    DEPENDS
        "${FLAGON_BIN_OUT}"
        "${FLAGON_WINE_DIGEST_FILE}"
        "${FLAGON_INFO_PLIST_IN}"
        "${FLAGON_ASSEMBLE_SCRIPT}"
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
    COMMAND "${CMAKE_COMMAND}" "-DAPP_BUNDLE=${FLAGON_APP_BUNDLE}" -P "${FLAGON_INSTALL_SCRIPT}"
    DEPENDS app "${FLAGON_INSTALL_SCRIPT}"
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
