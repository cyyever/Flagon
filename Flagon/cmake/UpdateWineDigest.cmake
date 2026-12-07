# Keep the app's expected Wine revision current without rebuilding for unchanged Git state.
cmake_minimum_required(VERSION 3.30)

foreach(_v WINE_SOURCE_DIR DIGEST_FILE GIT_EXECUTABLE)
    if(NOT DEFINED ${_v} OR "${${_v}}" STREQUAL "")
        message(FATAL_ERROR "UpdateWineDigest.cmake: missing -D${_v}=...")
    endif()
endforeach()

execute_process(
    COMMAND "${GIT_EXECUTABLE}" -C "${WINE_SOURCE_DIR}" rev-parse --short=16 HEAD
    OUTPUT_VARIABLE _digest
    OUTPUT_STRIP_TRAILING_WHITESPACE
    COMMAND_ERROR_IS_FATAL ANY
)
file(CONFIGURE OUTPUT "${DIGEST_FILE}" CONTENT "${_digest}\n" @ONLY)
