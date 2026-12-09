#!/bin/zsh
set -eu

repo_dir=${0:A:h:h}
app="$repo_dir/build/XM5 Teams Mute.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$repo_dir/src/Info.plist" "$app/Contents/Info.plist"
cp "$repo_dir/scripts/watch-xm5.zsh" "$app/Contents/Resources/watch-xm5.zsh"

xcrun clang -fobjc-arc -framework Cocoa -framework IOBluetooth \
    -framework ApplicationServices "$repo_dir/src/bridge.m" \
    -o "$app/Contents/MacOS/XM5TeamsMute"

codesign --force --sign - "$app"
printf '%s\n' "$app"
