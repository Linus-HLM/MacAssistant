#!/bin/zsh
set -eu

project_dir="$(cd "$(dirname "$0")" && pwd)"
build_dir="$project_dir/.build"
module_cache="$build_dir/command-line-cache/modules"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
target="$(uname -m)-apple-macosx14.0"
bundle="$project_dir/build/MacAssistant.app"
signing_identity="${MAC_ASSISTANT_SIGN_IDENTITY:--}"

mkdir -p "$module_cache"
xcrun --sdk macosx swiftc -O -parse-as-library -swift-version 5 \
  -module-name MacAssistant -target "$target" -sdk "$sdk" \
  -module-cache-path "$module_cache" "$project_dir"/Sources/MacAssistant/*.swift \
  -o "$build_dir/MacAssistant"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$build_dir/MacAssistant" "$bundle/Contents/MacOS/MacAssistant"
install -m 644 "$project_dir/Support/Info.plist" "$bundle/Contents/Info.plist"
install -m 644 "$project_dir/Support/AppIcon.icns" "$bundle/Contents/Resources/AppIcon.icns"
/usr/bin/codesign --force --timestamp=none --sign "$signing_identity" "$bundle"
/usr/bin/codesign --verify --strict "$bundle"
printf '%s\n' "$bundle"
