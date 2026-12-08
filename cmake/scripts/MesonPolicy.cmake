# Serialize the shared CMake policy lists for Meson's array-valued options.
include_guard(GLOBAL)

function(flagon_meson_array out_var)
    set(_items "")
    foreach(_option IN LISTS ARGN)
        string(REPLACE "\\" "\\\\" _option "${_option}")
        string(REPLACE "'" "\\'" _option "${_option}")
        list(APPEND _items "'${_option}'")
    endforeach()
    string(JOIN ", " _joined ${_items})
    set(${out_var} "[${_joined}]" PARENT_SCOPE)
endfunction()
