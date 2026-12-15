#!/bin/zsh
# Runs the WorldKit unit tests (MLX needs xcodebuild so its Metal kernels get built).
set -euo pipefail
cd "$(dirname "$0")/../Packages/WorldKit"
xcodebuild test -scheme WorldKit-Package -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath ../../build/DerivedData "$@" 2>&1 | grep -E "✔|✘|passed|failed|error:|TEST SUCCEEDED|TEST FAILED" | grep -vE "^\s*$" || true
