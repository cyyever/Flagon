#!/usr/bin/env bash
# Native sanitizer tests require leak detection, including when a developer's
# shell disables it. Keep symbolizer/suppression settings and append the policy:
# ASan parses common flags from ASAN_OPTIONS, LSAN_OPTIONS, then UBSAN_OPTIONS.
# These options do not load a sanitizer into unsanitized binaries or TSan tests.
export ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}detect_leaks=1:leak_check_at_exit=1:exitcode=77:halt_on_error=1"
_flagon_lsan_suppressions="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lsan-darwin.supp"
export LSAN_OPTIONS="suppressions=${_flagon_lsan_suppressions}:${LSAN_OPTIONS:+$LSAN_OPTIONS:}detect_leaks=1:leak_check_at_exit=1:exitcode=77"
unset _flagon_lsan_suppressions
export UBSAN_OPTIONS="${UBSAN_OPTIONS:+$UBSAN_OPTIONS:}detect_leaks=1:leak_check_at_exit=1:exitcode=77:halt_on_error=1"
