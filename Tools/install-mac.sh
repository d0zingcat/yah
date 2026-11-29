#!/bin/bash
# Usage: Tools/install-mac.sh builds and installs YaHMac without logging out.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
build_dir=/tmp/yah-mac-build
destination="$HOME/Library/Input Methods/YaHMac.app"

xcodebuild -project "$root/YaH.xcodeproj" -scheme YaHMac -configuration Debug \
    -derivedDataPath "$build_dir" build

identity="$(security find-identity -v -p codesigning | awk '/"Apple Development/ && !/CSSMERR/ {print $2; exit}')"
identity="${identity:--}"
codesign --force --deep --sign "$identity" "$build_dir/Build/Products/Debug/YaHMac.app"

while IFS= read -r pid; do
    kill "$pid"
done < <(ps -axo pid=,command= | awk -v executable="$destination/Contents/MacOS/YaHMac" '
    {
        pid = $1
        sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
        path = tolower(executable)
        process = tolower($0)
        if (process == path || index(process, path " ") == 1) print pid
    }
')

mkdir -p "$(dirname "$destination")"
rm -rf "$destination"
ditto "$build_dir/Build/Products/Debug/YaHMac.app" "$destination"
"$destination/Contents/MacOS/YaHMac" --install
