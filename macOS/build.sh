#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work=${ARCA_WORK:-"$PWD/../../.work/mac"}
out=${ARCA_OUT:-"$PWD/../../Обзор"}
app="$work/production30/ARCA.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources" "$work/cache14" "$out"
work=$(cd "$work" && pwd -P)
cp Info.plist "$app/"
flags=(-module-cache-path "$work/cache14" -target arm64-apple-macos14)
if [[ ! -f "$app/Resources/ARCA.icns" || Icon.swift -nt "$app/Resources/ARCA.icns" ]]; then
  swiftc "${flags[@]}" Icon.swift -o "$work/icon"
  "$work/icon" "$work/ARCA.iconset"
  iconutil -c icns "$work/ARCA.iconset" -o "$app/Resources/ARCA.icns"
fi
swiftc "${flags[@]}" -parse-as-library -j 3 Sources/*.swift -o "$app/MacOS/ARCA"
codesign -fs - "$app/.."
codesign -vv --verify --strict "$app/.."
if [[ ${1:-} == dmg ]]; then
  ln -sfn /Applications "$work/production30/Applications"
  hdiutil create -ov -volname ARCA -format UDZO -srcfolder "$work/production30" "$out/ARCA.dmg"
  hdiutil verify "$out/ARCA.dmg"
  shasum -a 256 "$out/ARCA.dmg"
fi
