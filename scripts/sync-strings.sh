#!/bin/zsh
# Updates Earfox/Resources/Localizable.xcstrings with the strings extracted by the compiler.
#
#   scripts/sync-strings.sh <DerivedData folder>     for example: scripts/sync-strings.sh build/dd
#
# Build with that folder first (`xcodebuild … -derivedDataPath <folder>`; SWIFT_EMIT_LOC_STRINGS produces one
# .stringsdata per Swift file of the app), then run this script: new strings are added to the catalog (to be
# translated), those gone from the code are marked "stale", and existing translations are kept.
# The folder is required: an old build, or one from another working folder, would bring back outdated strings.
set -euo pipefail
if (( $# != 1 )); then
  echo "Usage: $0 <DerivedData folder of the build> (for example build/dd)" >&2
  exit 2
fi
ROOT=${0:A:h:h}
DD=${1:A}
CATALOG=$ROOT/Earfox/Resources/Localizable.xcstrings
if [[ ! -d $DD ]]; then
  echo "Folder not found: $DD" >&2
  exit 1
fi

# First objects folder found, whatever the configuration (Debug, Release) or architecture.
objects=($DD/Build/Intermediates.noindex/Earfox.build/*/Earfox.build/Objects-normal/*(N/))
if (( ${#objects} == 0 )); then
  echo "No Objects-normal folder in $DD: build the app with that folder first." >&2
  exit 1
fi
OBJECTS=$objects[1]

files=($OBJECTS/*.stringsdata(N))
if (( ${#files} == 0 )); then
  echo "No .stringsdata in $OBJECTS: build the app first." >&2
  exit 1
fi
if [[ ! -f $CATALOG ]]; then
  print -r -- '{ "sourceLanguage" : "fr", "strings" : { }, "version" : "1.0" }' > $CATALOG
fi
args=()
for f in $files; do args+=(--stringsdata $f); done
xcrun xcstringstool sync $CATALOG $args
echo "$(xcrun xcstringstool print $CATALOG | grep -c .) lines in the catalog ($#files files read in $OBJECTS)."
