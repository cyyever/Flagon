# Pure CMake installer for /Applications/Flagon.app (zero bash, zero PlistBuddy).
# Required -D variables: APP_BUNDLE

cmake_minimum_required(VERSION 3.30)

if(NOT DEFINED APP_BUNDLE OR "${APP_BUNDLE}" STREQUAL "")
    message(FATAL_ERROR "InstallApp.cmake: missing required -DAPP_BUNDLE=...")
endif()

set(_dst "/Applications/Flagon.app")

execute_process(
    COMMAND /usr/bin/pgrep -f "/Applications/Flagon.app/Contents/MacOS/Flagon"
    RESULT_VARIABLE _running
    OUTPUT_QUIET ERROR_QUIET
)
if(_running EQUAL 0)
    message(STATUS "Quitting running Flagon before replacing")
    execute_process(
        COMMAND /usr/bin/osascript -e "tell application \"Flagon\" to quit"
        OUTPUT_QUIET ERROR_QUIET
    )
    foreach(_i RANGE 1 5)
        execute_process(
            COMMAND /usr/bin/pgrep -f "/Applications/Flagon.app/Contents/MacOS/Flagon"
            RESULT_VARIABLE _still
            OUTPUT_QUIET ERROR_QUIET
        )
        if(NOT _still EQUAL 0)
            break()
        endif()
        execute_process(COMMAND /bin/sleep 1)
    endforeach()
endif()

file(REMOVE_RECURSE "${_dst}")
execute_process(
    COMMAND "${CMAKE_COMMAND}" -E copy_directory "${APP_BUNDLE}" "${_dst}"
    RESULT_VARIABLE _cp_rc
)
if(NOT _cp_rc EQUAL 0)
    message(FATAL_ERROR "Failed to copy ${APP_BUNDLE} to ${_dst}")
endif()

set(_sha "unknown")
set(_stamp "unknown")
if(EXISTS "${_dst}/Contents/Info.plist")
    file(READ "${_dst}/Contents/Info.plist" _plist)
    if(_plist MATCHES "<key>FlagonBuildSHA</key>[ \t\r\n]*<string>([^<]*)</string>")
        set(_sha "${CMAKE_MATCH_1}")
    endif()
    if(_plist MATCHES "<key>FlagonBuildDate</key>[ \t\r\n]*<string>([^<]*)</string>")
        set(_stamp "${CMAKE_MATCH_1}")
    endif()
endif()
message(STATUS "Installed Flagon.app (${_sha}, ${_stamp}) to ${_dst}")
