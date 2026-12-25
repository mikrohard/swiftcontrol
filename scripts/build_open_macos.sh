#!/usr/bin/env bash
# Builds BikeControl for macOS from source, for personal use, without an Apple
# developer account: everything unlocked. Signed with your "Apple Development"
# certificate if you have one (macOS then remembers the app's permissions across
# rebuilds), else ad hoc. SIGN_IDENTITY picks another one; "-" is ad hoc.
set -euo pipefail
cd "$(dirname "$0")/.."

command -v flutter >/dev/null || { echo "Flutter is not on PATH: https://docs.flutter.dev/get-started" >&2; exit 1; }
command -v pod >/dev/null || { echo "CocoaPods is missing: brew install cocoapods" >&2; exit 1; }
if [[ "$(printf '%s\n' 1.16.2 "$(pod --version 2>/dev/null | tail -1)" | sort -V | head -1)" != 1.16.2 ]]; then
  echo "CocoaPods 1.16.2 or newer is needed (found $(pod --version 2>/dev/null | tail -1)): brew install cocoapods" >&2
  exit 1
fi

flutter pub get
dart run intl_utils:generate

export FLUTTER_XCODE_CODE_SIGNING_ALLOWED=NO FLUTTER_XCODE_CODE_SIGNING_REQUIRED=NO
flutter build macos --release "$@"

app=$(find build/macos/Build/Products/Release -maxdepth 1 -name '*.app' | head -1)
[[ -n "$app" ]] || { echo "The build produced no app" >&2; exit 1; }

identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/ { print $2; exit }')}
identity=${identity:--}

# Inside out: nested code first, the app last.
while IFS= read -r -d '' code; do
  codesign --force --sign "$identity" "$code"
done < <(find "$app/Contents" -depth \( -name '*.framework' -o -name '*.dylib' -o -name '*.bundle' -o -name '*.xpc' \) -print0)
if [[ -d "$app/Contents/PlugIns" ]]; then
  while IFS= read -r -d '' ext; do
    codesign --force --sign "$identity" --entitlements macos/SafariExtension/SafariExtension.entitlements "$ext"
  done < <(find "$app/Contents/PlugIns" -depth -name '*.appex' -print0)
fi
codesign --force --sign "$identity" --entitlements macos/Runner/OpenBuild.entitlements "$app"
codesign --verify --deep --strict "$app"

echo
echo "Built: $PWD/$app"
