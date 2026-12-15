#!/bin/zsh
# Verifies that a WorldTrainer build carries the stable signing identity. The app and its training
# engine only talk to each other when both match the requirement checked here.
set -euo pipefail
cd "$(dirname "$0")/.."
APP=${1:-build/AppData/Build/Products/Release/WorldTrainer.app}
TEAM=V5S6J7KC33
fail() { echo "✗ $1" >&2; exit 1; }

codesign --verify --deep --strict "$APP" || fail "codesign verification failed for $APP"
check() {
  local target=$1 ident=$2
  local dr; dr=$(codesign -d -r- "$target" 2>&1 | grep '^designated')
  [[ $dr == *"identifier \"$ident\""* ]] || fail "$target: identifier is not $ident ($dr)"
  [[ $dr == *"leaf[subject.OU] = $TEAM"* ]] || fail "$target: requirement not pinned to team $TEAM ($dr)"
  local info; info=$(codesign -dvv "$target" 2>&1)
  [[ $info == *"TeamIdentifier=$TEAM"* ]] || fail "$target: wrong team"
  [[ $info == *"flags=0x10000(runtime)"* ]] || fail "$target: hardened runtime missing"
  [[ $info != *"Signature=adhoc"* ]] || fail "$target: ad-hoc signed"
  echo "✓ $ident  $(echo $info | grep -m1 '^Authority=')"
}
check "$APP" com.unendless.WorldTrainer
check "$APP/Contents/XPCServices/WorldTrainerEngine.xpc" com.unendless.WorldTrainer.Engine
