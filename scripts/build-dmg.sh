#!/usr/bin/env bash
set -euo pipefail

# Build a styled, Retina drag-to-Applications Specly.dmg and its .sha256 checksum.
# Usage:
#   scripts/build-dmg.sh <path-to-Specly.app> [output-dmg-path]
#
# Signed + notarized release from this Mac (without these variables nothing is signed, as before):
#   APPLE_SIGNING_IDENTITY="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=<profile> \
#     scripts/build-dmg.sh <path-to-Specly.app> dist/Specly-<version>-arm64.dmg
# NOTARY_PROFILE is a keychain profile from `xcrun notarytool store-credentials`. The app is signed in place.

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <path-to-Specly.app> [output-dmg-path]" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_PATH="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
OUT_DMG="${2:-$SCRIPT_DIR/../dist/Specly.dmg}"
OUT_DIR="$(dirname "$OUT_DMG")"
mkdir -p "$OUT_DIR"
OUT_DMG="$(cd "$OUT_DIR" && pwd)/$(basename "$OUT_DMG")"

if [[ ! -d "$APP_PATH" ]]; then
  echo "Error: app bundle not found at $APP_PATH" >&2
  exit 1
fi

BG_PNG="$SCRIPT_DIR/dmg-assets/background.png"
VOL_ICON="$APP_PATH/Contents/Resources/AppIcon.icns"

rm -f "$OUT_DMG" "$OUT_DMG.sha256"

DMGBUILD_CMD=()
if command -v dmgbuild >/dev/null 2>&1; then
  DMGBUILD_CMD=(dmgbuild)
elif command -v uvx >/dev/null 2>&1; then
  DMGBUILD_CMD=(uvx --from dmgbuild dmgbuild)
elif python3 -c "import dmgbuild" >/dev/null 2>&1; then
  DMGBUILD_CMD=(python3 -m dmgbuild)
else
  echo "Error: dmgbuild not found. Install with 'uv tool install dmgbuild' or 'pip install dmgbuild'." >&2
  exit 1
fi

DEFINES=(
  -D "app=$APP_PATH"
  -D "width=660"
  -D "height=400"
  -D "icon_size=120"
  -D "app_x=175"
  -D "app_y=203"
  -D "apps_x=485"
  -D "apps_y=203"
)

if [[ -f "$BG_PNG" ]]; then
  DEFINES+=(-D "background=$BG_PNG")
fi
if [[ -f "$VOL_ICON" ]]; then
  DEFINES+=(-D "volicon=$VOL_ICON")
fi

# notarize <upload: .zip or .dmg> <app or DMG to staple>
notarize() {
  local result id status
  echo "Notarizing $(basename "$2") (this takes a few minutes)"
  # notarytool also exits 0 for a rejected submission: read the status
  result="$(xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 30m --output-format json)" || true
  id="$(plutil -extract id raw -o - - <<<"$result" 2>/dev/null || true)"
  status="$(plutil -extract status raw -o - - <<<"$result" 2>/dev/null || true)"
  if [[ "$status" != "Accepted" ]]; then
    echo "Error: notarization of $(basename "$2") failed: ${status:-no answer from notarytool}" >&2
    if [[ -n "$id" ]]; then xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true; fi
    return 1
  fi
  xcrun stapler staple "$2"
  xcrun stapler validate "$2"
}

if [[ -n "${NOTARY_PROFILE:-}" && -z "${APPLE_SIGNING_IDENTITY:-}" ]]; then
  echo "Error: NOTARY_PROFILE needs APPLE_SIGNING_IDENTITY (Apple only notarizes Developer ID signed apps)" >&2
  exit 1
fi

if [[ -n "${APPLE_SIGNING_IDENTITY:-}" ]]; then
  echo "Signing $APP_PATH (hardened runtime)"
  SIGN_ARGS=(--force --deep --options runtime --timestamp --sign "$APPLE_SIGNING_IDENTITY")
  if [[ -n "${SPECLY_PROVISION_PROFILE:-}" && -f "${SPECLY_PROVISION_PROFILE}" ]]; then
    cp "${SPECLY_PROVISION_PROFILE}" "$APP_PATH/Contents/embedded.provisionprofile"
    SPECLY_ENTITLEMENTS="${SPECLY_ENTITLEMENTS:-$SCRIPT_DIR/../App/Specly/Specly.entitlements}"
  fi
  if [[ -n "${SPECLY_ENTITLEMENTS:-}" && -f "${SPECLY_ENTITLEMENTS}" ]]; then
    SIGN_ARGS+=(--entitlements "$SPECLY_ENTITLEMENTS")
  fi
  codesign "${SIGN_ARGS[@]}" "$APP_PATH"
  codesign --verify --deep --strict "$APP_PATH"
  if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    ZIP_DIR="$(mktemp -d)"
    ditto -c -k --keepParent "$APP_PATH" "$ZIP_DIR/Specly.zip"
    notarize "$ZIP_DIR/Specly.zip" "$APP_PATH"
    rm -rf "$ZIP_DIR"
  fi
fi

echo "Building styled Retina DMG -> $OUT_DMG"
"${DMGBUILD_CMD[@]}" -s "$SCRIPT_DIR/dmg-settings.py" "${DEFINES[@]}" "Specly" "$OUT_DMG"

if [[ -n "${APPLE_SIGNING_IDENTITY:-}" ]]; then
  codesign --force --timestamp --sign "$APPLE_SIGNING_IDENTITY" "$OUT_DMG"
  if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    notarize "$OUT_DMG" "$OUT_DMG"
  fi
fi

# Write standard shasum-compatible .sha256 file beside the DMG (last: signing and stapling change the file)
(
  cd "$(dirname "$OUT_DMG")"
  shasum -a 256 "$(basename "$OUT_DMG")" > "$(basename "$OUT_DMG").sha256"
)

echo "Done:"
ls -lh "$OUT_DMG" "$OUT_DMG.sha256"
cat "$OUT_DMG.sha256"
