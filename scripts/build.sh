#!/bin/zsh
# Usage: scripts/build.sh [Debug|Release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${1:-Release}
# build/AppData, not build/DerivedData: that one belongs to scripts/kit.sh, so both can build at once.
# arm64 for the packages too: Release would also build them for Intel, which MLX worlds can't run on.
xcodebuild -project WorldTrainer.xcodeproj -scheme WorldTrainer -configuration "$CONFIG" \
  -derivedDataPath build/AppData -destination 'platform=macOS,arch=arm64' ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build -quiet \
  2> >(grep -E "error:|BUILD FAILED" >&2)
APP=build/AppData/Build/Products/$CONFIG/WorldTrainer.app
scripts/verify-signing.sh "$APP"
echo "Built $APP"
