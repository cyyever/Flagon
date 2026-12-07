# Invalidate the build dependency only when the installed Wine belongs to a
# different configuration. Unchanged files let Ninja's restat skip Wine entirely.
cmake_minimum_required(VERSION 3.30)

foreach(_variable ENV_FILE INSTALL_STAMP CHECK_STAMP)
    if(NOT DEFINED ${_variable} OR "${${_variable}}" STREQUAL "")
        message(FATAL_ERROR "Missing ${_variable}")
    endif()
endforeach()

file(SHA256 "${ENV_FILE}" _expected)
set(_installed "")
if(EXISTS "${INSTALL_STAMP}")
    file(READ "${INSTALL_STAMP}" _installed)
    string(STRIP "${_installed}" _installed)
endif()
if(NOT _installed STREQUAL _expected OR NOT EXISTS "${CHECK_STAMP}")
    file(WRITE "${CHECK_STAMP}" "${_expected}\n")
endif()
