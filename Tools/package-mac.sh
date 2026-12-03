#!/bin/bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
    echo 'Usage: package-mac.sh <YaHMac.app> <output.pkg> [Developer ID Installer identity]' >&2
    exit 2
fi

app="$1"
output="$2"
identity="${3:-}"
bundle_plist="$app/Contents/Info.plist"
package_id=dev.d0zingcat.yah.inputmethod.mac.pkg
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$bundle_plist")
minimum_macos=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$bundle_plist")
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle_plist")
if [[ "$bundle_id" != dev.d0zingcat.yah.inputmethod.mac ||
      ! "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ || ! "$minimum_macos" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    echo 'Unexpected YaHMac bundle metadata' >&2
    exit 1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/yah-mac-package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

mkdir "$work/payload"
ditto "$app" "$work/payload/YaHMac.app"
# The input method must remain at a fixed location. Replace the entire bundle on upgrade.
cat > "$work/components.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
    <dict>
        <key>RootRelativeBundlePath</key>
        <string>YaHMac.app</string>
        <key>BundleIsRelocatable</key>
        <false/>
        <key>BundleIsVersionChecked</key>
        <true/>
        <key>BundleHasStrictIdentifier</key>
        <true/>
        <key>BundleOverwriteAction</key>
        <string>upgrade</string>
    </dict>
</array>
</plist>
EOF
pkgbuild --root "$work/payload" --component-plist "$work/components.plist" \
    --identifier "$package_id" --version "$version" --install-location '/Library/Input Methods' \
    "$work/YaHMac-component.pkg"

cat > "$work/Distribution" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<installer-gui-script minSpecVersion="2">
    <title>YaH</title>
    <options customize="never" require-scripts="false" hostArchitectures="x86_64,arm64"/>
    <domains enable_anywhere="false" enable_currentUserHome="true" enable_localSystem="false"/>
    <allowed-os-versions>
        <os-version min="$minimum_macos"/>
    </allowed-os-versions>
    <choices-outline>
        <line choice="yah"/>
    </choices-outline>
    <choice id="yah" visible="false">
        <pkg-ref id="$package_id"/>
    </choice>
    <pkg-ref id="$package_id" version="$version">YaHMac-component.pkg</pkg-ref>
</installer-gui-script>
EOF

mkdir -p "$(dirname "$output")"
signing_options=()
if [[ -n "$identity" ]]; then
    signing_options=(--sign "$identity" --timestamp)
fi
productbuild --distribution "$work/Distribution" --package-path "$work" \
    ${signing_options[@]+"${signing_options[@]}"} "$output"
