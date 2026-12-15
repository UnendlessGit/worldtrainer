#!/bin/zsh
# Builds Release and replaces /Applications/WorldTrainer.app in place.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build.sh Release
SRC=build/AppData/Build/Products/Release/WorldTrainer.app
DST=/Applications/WorldTrainer.app
osascript -e 'tell application id "com.unendless.WorldTrainer" to quit' 2>/dev/null || true
sleep 1
rm -rf "$DST"
# Move, don't copy: a second WorldTrainer.app left in build/ shows up in Spotlight,
# Launchpad and "Open With" next to the real one (often with a stale icon).
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$PWD/$SRC" 2>/dev/null || true
mv "$SRC" "$DST"
"$LSREGISTER" -f "$DST"
touch "$DST"
scripts/verify-signing.sh "$DST"
"$DST/Contents/MacOS/WorldTrainer" --smoke-test
echo "Installed $DST"
