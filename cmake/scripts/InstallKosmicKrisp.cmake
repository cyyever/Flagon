# Shared by the standalone driver build and Proton staging. Keep the runtime ICD
# outside the Wine tree so updating either component does not remove the other.
cmake_minimum_required(VERSION 3.30)

set(_kk_source_dir "${VENDOR_DIR}/kosmickrisp")
set(_kk_runtime_dir "${INSTALL_DIR}/KosmicKrisp")
set(_kk_runtime_dylib "${_kk_runtime_dir}/libvulkan_kosmickrisp.dylib")
file(MAKE_DIRECTORY "${_kk_runtime_dir}")
file(LOCK "${INSTALL_DIR}/.kosmickrisp-install.lock" GUARD PROCESS TIMEOUT 600)
file(COPY_FILE "${_kk_source_dir}/libvulkan_kosmickrisp.dylib" "${_kk_runtime_dylib}.stage")
file(RENAME "${_kk_runtime_dylib}.stage" "${_kk_runtime_dylib}")

file(READ "${_kk_source_dir}/kosmickrisp_icd.x86_64.json" _kk_runtime_json)
string(REPLACE "\\" "\\\\" _kk_json_path "${_kk_runtime_dylib}")
string(REPLACE "\"" "\\\"" _kk_json_path "${_kk_json_path}")
string(JSON _kk_runtime_json SET "${_kk_runtime_json}" ICD library_path "\"${_kk_json_path}\"")
set(_kk_manifest "${_kk_runtime_dir}/kosmickrisp_icd.x86_64.json")
file(WRITE "${_kk_manifest}.stage" "${_kk_runtime_json}\n")
file(RENAME "${_kk_manifest}.stage" "${_kk_manifest}")

set(_kk_registered "$ENV{HOME}/.local/share/vulkan/icd.d/kosmickrisp_icd.x86_64.json")
get_filename_component(_kk_registration_dir "${_kk_registered}" DIRECTORY)
file(MAKE_DIRECTORY "${_kk_registration_dir}")
file(COPY_FILE "${_kk_manifest}" "${_kk_registered}.stage")
file(RENAME "${_kk_registered}.stage" "${_kk_registered}")
