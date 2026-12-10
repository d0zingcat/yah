#!/bin/bash
set -euo pipefail

if [[ $# != 2 || ! "$1" =~ ^macos-v(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]?)\.(0|[1-9][0-9]?)$ ]]; then
    echo 'Usage: release-mac.sh macos-vX.Y.Z <output directory>' >&2
    exit 2
fi

tag="$1"
version="${tag#macos-v}"
# CFBundleVersion requires a positive first component, including for 0.x releases.
build_version="$(( BASH_REMATCH[1] + 1 )).${BASH_REMATCH[2]}.${BASH_REMATCH[3]}"
team_id=8ZT5SZDD42
release_url="https://github.com/d0zingcat/yah/releases/tag/$tag"
asset_url_prefix="https://github.com/d0zingcat/yah/releases/download/$tag/"
root=$(cd "$(dirname "$0")/.." && pwd)

: "${YAH_MAC_SIGNING_P12_BASE64:?Missing signing certificates}"
: "${YAH_MAC_SIGNING_P12_PASSWORD:?Missing signing certificate password}"
: "${YAH_MAC_NOTARY_KEY_BASE64:?Missing notarization key}"
: "${YAH_MAC_NOTARY_KEY_ID:?Missing notarization key ID}"
: "${YAH_MAC_NOTARY_ISSUER_ID:?Missing notarization issuer ID}"
: "${YAH_SPARKLE_PRIVATE_KEY:?Missing Sparkle private key}"
: "${YAH_SPARKLE_PUBLIC_KEY:?Missing Sparkle public key}"
if [[ ! "$YAH_SPARKLE_PUBLIC_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
    echo 'Invalid Sparkle public key' >&2
    exit 1
fi

mkdir -p "$2"
output=$(cd "$2" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/yah-mac-release.XXXXXXXX")
keychain="$work/signing.keychain-db"
trap 'security delete-keychain "$keychain" 2>/dev/null || true; rm -rf "$work"' EXIT

umask 077
printf '%s' "$YAH_MAC_SIGNING_P12_BASE64" | base64 -D > "$work/certificates.p12"
printf '%s' "$YAH_MAC_NOTARY_KEY_BASE64" | base64 -D > "$work/notary.p8"
printf '%s\n' "$YAH_SPARKLE_PRIVATE_KEY" > "$work/sparkle-key"
unset YAH_MAC_SIGNING_P12_BASE64 YAH_MAC_NOTARY_KEY_BASE64 YAH_SPARKLE_PRIVATE_KEY

keychain_password=$(openssl rand -hex 32)
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$work/certificates.p12" -k "$keychain" -P "$YAH_MAC_SIGNING_P12_PASSWORD" \
    -T /usr/bin/codesign -T /usr/bin/productbuild
unset YAH_MAC_SIGNING_P12_PASSWORD
rm "$work/certificates.p12"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
while IFS='"' read -r _ old_keychain _; do
    search_list+=("$old_keychain")
done < <(security list-keychains -d user)
security list-keychains -d user -s "$keychain" ${search_list[@]+"${search_list[@]}"}

app_identity=$(security find-identity -v -p codesigning "$keychain" | awk -v team="($team_id)\"" \
    '/"Developer ID Application: / && $NF == team { print $2 }')
installer_identity=$(security find-identity -v "$keychain" | awk -F '"' -v team="($team_id)" \
    '$2 ~ /^Developer ID Installer: / && substr($2, length($2) - length(team) + 1) == team { print $2 }')
if [[ ! "$app_identity" =~ ^[A-Fa-f0-9]{40}$ || -z "$installer_identity" || "$installer_identity" == *$'\n'* ]]; then
    echo "Provide one Developer ID Application and one Developer ID Installer identity for $team_id" >&2
    exit 1
fi

# Use ordinary file permissions for the exported app and its package payload.
umask 022
xcodebuild -project "$root/YaH.xcodeproj" -scheme YaHMac -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$work/DerivedData" \
    -archivePath "$work/YaHMac.xcarchive" -disableAutomaticPackageResolution \
    ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO DEVELOPMENT_TEAM="$team_id" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$app_identity" ENABLE_HARDENED_RUNTIME=YES \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build_version" \
    YAH_SPARKLE_PUBLIC_KEY="$YAH_SPARKLE_PUBLIC_KEY" archive

cat > "$work/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>$app_identity</string>
    <key>teamID</key><string>$team_id</string>
</dict>
</plist>
EOF
xcodebuild -exportArchive -archivePath "$work/YaHMac.xcarchive" \
    -exportPath "$work/export" -exportOptionsPlist "$work/ExportOptions.plist"

app="$work/export/YaHMac.app"
plist="$app/Contents/Info.plist"
sparkle_tools="$work/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist") == "$version" ]]
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist") == "$build_version" ]]
[[ $(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$plist") == "$YAH_SPARKLE_PUBLIC_KEY" ]]
[[ $(/usr/libexec/PlistBuddy -c 'Print :SURequireSignedFeed' "$plist") == true ]]
[[ -x "$sparkle_tools/generate_appcast" && -x "$sparkle_tools/sign_update" ]]
lipo "$app/Contents/MacOS/YaHMac" -verify_arch arm64
lipo "$app/Contents/MacOS/YaHMac" -verify_arch x86_64
lipo "$app/Contents/Frameworks/Sparkle.framework/Sparkle" -verify_arch arm64
lipo "$app/Contents/Frameworks/Sparkle.framework/Sparkle" -verify_arch x86_64
codesign --verify --deep --strict --verbose=2 "$app"

notary_args=(--key "$work/notary.p8" --key-id "$YAH_MAC_NOTARY_KEY_ID" --issuer "$YAH_MAC_NOTARY_ISSUER_ID")
notarize() {
    xcrun notarytool submit "$1" "${notary_args[@]}" --wait --timeout 20m --output-format json \
        | tee "$work/notary-result.json"
    jq -e '.status == "Accepted"' "$work/notary-result.json" >/dev/null
}

ditto -c -k --sequesterRsrc --keepParent "$app" "$work/app-for-notarization.zip"
notarize "$work/app-for-notarization.zip"
xcrun stapler staple "$app"
xcrun stapler validate "$app"

mkdir "$work/updates"
archive="$work/updates/YaH-macOS.zip"
feed="$work/updates/appcast.xml"
ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
"$sparkle_tools/generate_appcast" --ed-key-file "$work/sparkle-key" \
    --download-url-prefix "$asset_url_prefix" --link "$release_url" "$work/updates"
# generate_appcast only adds the enclosure signature when the embedded public key matches.
signature=$(xmllint --xpath 'string(//enclosure/@*[local-name()="edSignature"])' "$feed")
[[ -n "$signature" && $(xmllint --xpath 'string(//enclosure/@url)' "$feed") == "${asset_url_prefix}YaH-macOS.zip" ]]
"$sparkle_tools/sign_update" --ed-key-file "$work/sparkle-key" --verify "$feed"
"$sparkle_tools/sign_update" --ed-key-file "$work/sparkle-key" --verify "$archive" "$signature"
rm "$work/sparkle-key"

package="$work/YaH-macOS.pkg"
"$root/Tools/package-mac.sh" "$app" "$package" "$installer_identity"
notarize "$package"
xcrun stapler staple "$package"
xcrun stapler validate "$package"
pkgutil --check-signature "$package"

mv "$package" "$archive" "$feed" "$output/"
