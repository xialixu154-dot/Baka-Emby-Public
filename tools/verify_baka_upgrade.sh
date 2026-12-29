#!/usr/bin/env bash
# Read-only. Requires two APKs and Android Build Tools on PATH.
set -euo pipefail
if [[ $# != 2 || ! -r "$1" || ! -r "$2" ]]; then
  echo 'Usage: bash tools/verify_baka_upgrade.sh original-0.1.4.apk candidate-0.1.5.apk' >&2
  exit 2
fi
signers() {
  apksigner verify --print-certs "$1" | sed -nE 's/^Signer #[0-9]+ certificate SHA-256 digest: ([[:xdigit:]]+)$/\1/p' | sort
}
original="$(signers "$1")"
candidate="$(signers "$2")"
if [[ -z "$original" || "$candidate" != "$original" ]]; then
  echo 'Blocked: missing or different signing certificate' >&2
  exit 1
fi
old="$(aapt dump badging "$1")"
new="$(aapt dump badging "$2")"
if ! grep -q "^package: name='ani.baka.emby' versionCode='5' " <<<"$old" ||
   ! grep -q "^package: name='ani.baka.emby' versionCode='6' versionName='0.1.5'" <<<"$new"; then
  echo 'Blocked: unexpected package name or version' >&2
  exit 1
fi
abis="$(unzip -Z1 "$2" | awk -F/ '$1=="lib" && $3 ~ /\.so$/ {print $2}' | sort -u)"
if [[ "$abis" != arm64-v8a ]]; then
  echo 'Blocked: expected arm64-v8a only' >&2
  exit 1
fi
echo 'Matched APK certificates, package, version 5 -> 6 and arm64-v8a. Device upgrade still needs testing.'
