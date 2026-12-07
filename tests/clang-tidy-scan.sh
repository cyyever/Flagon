#!/bin/bash
# Analyze actual product compilation variants; never apply suggested fixes.
# Usage: clang-tidy-scan.sh <runtime|wine|mullion|dxvk|mesa|core|full> [file-regex]
# "wine"/"core" omit Wine PE unless --include-wine-pe is supplied; full includes it.
set -euo pipefail
exec python3 "$(dirname "${BASH_SOURCE[0]}")/clang-tidy-scan.py" "$@"
