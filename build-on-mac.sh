#!/bin/bash
# Builds an unsigned Nora IPA on this Mac and puts it in ~/Downloads.
# Safe to run again: it picks up where the last run left off.
set -euo pipefail
cd "$(dirname "$0")"

OUT="$HOME/Downloads/Nora-direct-unsigned.ipa"
LOG="$PWD/build/xcodebuild.log"

say()  { printf '\n==> %s\n' "$*"; }
stop() { trap - ERR; printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }
trap 'printf "\nSTOPPED: something failed. Send the last 20 lines above.\n" >&2' ERR

say "Checking Xcode"
if ! xcodebuild -version >/dev/null 2>&1; then
  APP="$(ls -d /Applications/Xcode*.app 2>/dev/null | sort -V | tail -1 || true)"
  [[ -n "$APP" ]] || stop "Xcode isn't installed. Install it from the App Store, open it once, then run this again."
  export DEVELOPER_DIR="$APP/Contents/Developer"
fi
VERSION="$(xcodebuild -version 2>/dev/null | awk 'NR==1 {print $2}' || true)"
[[ -n "$VERSION" ]] || stop "Xcode is installed but not ready. Open it once, accept the terms, then run this again."
echo "Xcode $VERSION"
[[ "${VERSION%%.*}" -ge 26 ]] || stop "This needs Xcode 26 or newer. Update Xcode in the App Store."
xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1 \
  || stop "Open Xcode once, accept the terms, let it finish installing, then run this again."

say "Checking Rust"
[[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
if ! command -v rustup >/dev/null 2>&1; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
  source "$HOME/.cargo/env"
fi
rustup show active-toolchain >/dev/null 2>&1 || rustup default stable
rustc --version

say "Checking XcodeGen"
if ! command -v xcodegen >/dev/null 2>&1; then
  if [[ ! -x .tools/xcodegen/bin/xcodegen ]]; then
    mkdir -p .tools
    curl -fsSL -o .tools/xcodegen.zip https://github.com/yonaskolb/XcodeGen/releases/latest/download/xcodegen.zip
    unzip -qo .tools/xcodegen.zip -d .tools
  fi
  export PATH="$PWD/.tools/xcodegen/bin:$PATH"
fi
xcodegen --version

say "Building the ring code (1 of 2)"
bash scripts/build-core.sh --device

say "Building the app (2 of 2). This part is quiet, so let it run."
(cd ios && xcodegen generate)
mkdir -p build
if ! xcodebuild build \
    -project ios/Nora.xcodeproj -scheme Nora -configuration Release \
    -sdk iphoneos -destination "generic/platform=iOS" \
    -derivedDataPath build/DerivedData \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    >"$LOG" 2>&1; then
  echo
  { grep -E "^(/[^ ]+:[0-9]+:[0-9]+: )?error: " "$LOG" || grep -E "error: " "$LOG"; } | cut -c1-400 | sort -u | head -30 || true
  if grep -qE "is not installed" "$LOG"; then
    stop "Xcode is missing its iOS part. In Xcode, open Settings > Components, install iOS, then run this again."
  fi
  stop "The app didn't build. Send the error lines above."
fi

say "Packaging"
rm -rf ipa && mkdir -p ipa/Payload
cp -R build/DerivedData/Build/Products/Release-iphoneos/Nora.app ipa/Payload/
rm -f "$OUT"
(cd ipa && zip -qry "$OUT" Payload)
ls -lh "$OUT"
printf '\nDONE. Sign this file with iOSGods:\n%s\n' "$OUT"
