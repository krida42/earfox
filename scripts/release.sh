#!/bin/zsh
# Prepares the files of a release to publish on GitHub: scripts/release.sh <output folder>
# The local (ad hoc) signature is forced: a personal certificate would put its owner's name and email
# in the app. The build runs in a temporary copy, so that no personal path ends up in it.
# Xcode adds com.apple.security.get-task-allow to local builds, Release included. It is turned off here: it
# would let an authorized debugger read the memory of the app (API keys, transcripts).
set -euo pipefail
if (( $# != 1 )); then
  echo "Usage: $0 <output folder>" >&2
  exit 2
fi
ROOT=${0:A:h:h}
mkdir -p "$1"
OUT=${1:A}
WORK=$(mktemp -d /private/tmp/earfox-release.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

git -C "$ROOT" archive HEAD | tar -x -C "$WORK"
cd "$WORK"
xcodegen generate --quiet
xcodebuild -project Earfox.xcodeproj -scheme Earfox -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$WORK/dd" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  build > "$OUT/build.log" 2>&1 \
  || { echo "Build failed: see $OUT/build.log" >&2; exit 1; }

APP="$WORK/dd/Build/Products/Release/Earfox.app"
codesign --verify --deep --strict "$APP"
# No pipe to grep -q: it closes the pipe at the first match, and pipefail then hides the match.
SIGNATURE=$(codesign -dvv "$APP" 2>&1)
if [[ $SIGNATURE == *Authority=* ]]; then
  echo "The app is signed with a personal certificate: stopping." >&2
  exit 1
fi
ENTITLEMENTS=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)
if [[ $ENTITLEMENTS == *get-task-allow* ]]; then
  echo "The app lets debuggers attach to it (get-task-allow): stopping." >&2
  exit 1
fi
if [[ $ENTITLEMENTS != *com.apple.security.device.audio-input* ]]; then
  echo "The app is missing its microphone entitlement: stopping." >&2
  exit 1
fi
if grep -rqaF "$HOME" "$APP"; then
  echo "The app contains a personal path ($HOME): stopping." >&2
  exit 1
fi
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$OUT/Earfox.zip"
cd "$OUT"
shasum -a 256 Earfox.zip > Earfox.zip.sha256
echo "Ready: $OUT/Earfox.zip ($(du -h Earfox.zip | cut -f1))"
