#!/bin/zsh
# Builds the developer command-line tool (MLX needs xcodebuild so its Metal kernels get built).
# Usage: scripts/kit.sh [Release|Debug] → build/DerivedData/Build/Products/<config>/wtctl
set -euo pipefail
cd "$(dirname "$0")/../Packages/WorldKit"
xcodebuild -scheme wtctl -configuration "${1:-Release}" -destination 'platform=macOS,arch=arm64' -derivedDataPath ../../build/DerivedData build 2>&1 \
  | grep -E "error:|BUILD|fatal" | sort -u || true
