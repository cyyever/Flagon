# Re-evaluate the GUI source identity without forcing a bundle rebuild when it is unchanged.
cmake_minimum_required(VERSION 3.30)

foreach(_v REPO_ROOT OUTPUT_FILE GIT_EXECUTABLE)
    if(NOT DEFINED ${_v} OR "${${_v}}" STREQUAL "")
        message(FATAL_ERROR "UpdateBuildRevision.cmake: missing -D${_v}")
    endif()
endforeach()

execute_process(
    COMMAND "${GIT_EXECUTABLE}" -C "${REPO_ROOT}" rev-parse --short HEAD
    OUTPUT_VARIABLE _revision OUTPUT_STRIP_TRAILING_WHITESPACE RESULT_VARIABLE _rc
)
if(NOT _rc EQUAL 0 OR "${_revision}" STREQUAL "")
    set(_revision "unknown")
else()
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" -C "${REPO_ROOT}" diff --quiet HEAD --ignore-submodules=dirty
        RESULT_VARIABLE _dirty
    )
    if(NOT _dirty EQUAL 0)
        string(APPEND _revision "-dirty")
    endif()
endif()
set(_previous "")
if(EXISTS "${OUTPUT_FILE}")
    file(READ "${OUTPUT_FILE}" _previous)
endif()
if(NOT "${_previous}" STREQUAL "${_revision}\n")
    file(WRITE "${OUTPUT_FILE}" "${_revision}\n")
endif()
