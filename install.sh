#!/bin/bash
# Installs (or updates) Earfox in the Applications folder:
#   curl -fsSL https://raw.githubusercontent.com/krida42/earfox/main/install.sh | bash
#
# It downloads the latest release from GitHub, checks it, copies the app and opens it. No sudo.
# Your recordings and API keys are never touched.
set -euo pipefail

REPO="krida42/earfox"
# For testing: another place to download from, another folder, and no launch at the end.
BASE_URL="${EARFOX_BASE_URL:-https://github.com/$REPO/releases/latest/download}"
MIN_MACOS=26

fail() { echo "✗ $*" >&2; exit 1; }

main() {
  [[ "$(uname -s)" == "Darwin" ]] || fail "Earfox only runs on macOS."
  local version
  version="$(sw_vers -productVersion)"
  (( ${version%%.*} >= MIN_MACOS )) || fail "Earfox needs macOS $MIN_MACOS or later (this Mac runs $version)."

  local dest="${EARFOX_INSTALL_DIR:-}"
  if [[ -z "$dest" ]]; then
    dest="/Applications"
    [[ -w "$dest" ]] || dest="$HOME/Applications"
  fi
  mkdir -p "$dest"
  local app="$dest/Earfox.app"

  # Never replace the app while it runs: a recording could be in progress.
  if pgrep -qf "^$app/Contents/MacOS/Earfox"; then
    fail "Earfox is running. Quit it, then run this command again."
  fi

  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT

  echo "→ Downloading Earfox…"
  curl -fL --progress-bar -o "$TMP/Earfox.zip" "$BASE_URL/Earfox.zip" || fail "Download failed."
  curl -fsSL -o "$TMP/Earfox.zip.sha256" "$BASE_URL/Earfox.zip.sha256" || fail "Checksum download failed."

  echo "→ Checking the download…"
  (cd "$TMP" && shasum -a 256 -c Earfox.zip.sha256 >/dev/null 2>&1) || fail "The download is damaged. Nothing was installed."
  ditto -x -k "$TMP/Earfox.zip" "$TMP/new"
  codesign --verify --deep --strict "$TMP/new/Earfox.app" || fail "The app is damaged. Nothing was installed."

  echo "→ Installing in $dest…"
  # The previous version is put back if the copy fails.
  if [[ -e "$app" ]]; then mv "$app" "$TMP/old.app"; fi
  if ! ditto "$TMP/new/Earfox.app" "$app"; then
    rm -rf "$app"
    if [[ -e "$TMP/old.app" ]]; then mv "$TMP/old.app" "$app"; fi
    fail "Could not copy Earfox to $dest."
  fi

  echo "✓ Earfox $(defaults read "$app/Contents/Info" CFBundleShortVersionString) is installed in $dest."
  if [[ -z "${EARFOX_NO_OPEN:-}" ]]; then open "$app"; fi
}

# Called last, so that a partially downloaded script does nothing.
main
