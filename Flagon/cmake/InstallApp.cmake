# Stage, validate and atomically replace Flagon.app without replacing an active runtime.
cmake_minimum_required(VERSION 3.30)

if(NOT DEFINED APP_BUNDLE OR "${APP_BUNDLE}" STREQUAL "")
    message(FATAL_ERROR "InstallApp.cmake: missing required -DAPP_BUNDLE=...")
endif()
if(NOT DEFINED PYTHON_EXECUTABLE OR "${PYTHON_EXECUTABLE}" STREQUAL "")
    find_program(PYTHON_EXECUTABLE NAMES python3 REQUIRED)
endif()
if(NOT DEFINED INSTALL_DESTINATION)
    set(INSTALL_DESTINATION "/Applications/Flagon.app")
endif()
execute_process(
    COMMAND "${PYTHON_EXECUTABLE}" "${CMAKE_CURRENT_LIST_DIR}/InstallApp.py"
            --source "${APP_BUNDLE}" --destination "${INSTALL_DESTINATION}"
    RESULT_VARIABLE _rc
)
if(NOT _rc EQUAL 0)
    message(FATAL_ERROR "Flagon installation failed; see the error above. The existing app was preserved.")
endif()
