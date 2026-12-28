#!/bin/bash
# Builds Windlet.app. The default needs no account, no certificate and no administrator.
#
#   Scripts/package-app.sh                        development: monitors and simulates, cannot control fans
#   Scripts/package-app.sh --kind supervised \    for the operator of docs/validation.md
#       --identifier <prefix> --sign <identity>
#   Scripts/package-app.sh --kind release \       for everyone, on validated Macs only
#       --identifier <prefix> --sign "Developer ID Application: …"
#
# --identifier is a bundle identifier under your control, such as com.example.windlet.
# --sign names a certificate in your keychain. This script never handles its private key.
# --output is a folder, build/<kind> by default.
#
# The app names the revision it was built from. A build that can control fans has to come from a
# committed one, so that everybody can tell later which code was tried.
#
# Nothing is installed, registered or uploaded.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "package-app: $*" >&2; exit 1; }

kind=development identifier=local.windlet identity=- output=
while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || fail "$1 needs a value; see the top of this script"
    case "$1" in
        --kind) kind=$2 ;;
        --identifier) identifier=$2 ;;
        --sign) identity=$2 ;;
        --output) output=$2 ;;
        *) fail "unknown option $1" ;;
    esac
    shift 2
done
output=${output:-build/$kind}

flags=()
case "$kind" in
    development)
        [ "$identity" = - ] || fail "development builds are not signed; they never control fans"
        ;;
    supervised) flags=(-Xswiftc -DWINDLET_SUPERVISED_VALIDATION) ;;
    release)
        flags=(-Xswiftc -DWINDLET_RELEASE)
        [[ $identity == "Developer ID Application: "* ]] || fail "a release needs a Developer ID Application certificate"
        ;;
    *) fail "--kind is development, supervised or release" ;;
esac
if [ "$kind" != development ]; then
    [ "$identity" != - ] || fail "a $kind build needs --sign"
    [ "$identifier" != local.windlet ] || fail "a $kind build needs an --identifier of your own"
fi
# The same rule as ServiceIdentifiers.swift. The value ends up in property lists and signatures.
[[ $identifier =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || fail "\"$identifier\" is not a bundle identifier"
version=$(sed -n 's/.*static let current = "\([0-9.]*\)".*/\1/p' Sources/WindletCore/Version.swift)
[ -n "$version" ] || fail "no version in Sources/WindletCore/Version.swift"
revision=$(git rev-parse --short=12 HEAD 2> /dev/null) || revision=unknown
[ -z "$(git status --porcelain 2> /dev/null)" ] || revision+=+changes
if [ "$kind" != development ] && ! [[ $revision =~ ^[0-9a-f]+$ ]]; then
    fail "a $kind build has to come from a committed revision; this folder is at $revision"
fi

echo "Building Windlet $version ($kind) from $revision"
build=(swift build -c release --arch arm64 --scratch-path ".build/package-$kind" ${flags[@]+"${flags[@]}"})
"${build[@]}"
products=$("${build[@]}" --show-bin-path)

app="$output/Windlet.app"
rm -rf "$app"
mkdir -p "$app/Contents/"{MacOS,Helpers,Library/LaunchDaemons,Resources}
cp "$products/WindletApp" "$app/Contents/MacOS/Windlet"
cp "$products/windletd" "$app/Contents/MacOS/windletd"
# Not next to the app itself: most Macs do not tell "Windlet" from "windlet".
cp "$products/windlet" "$app/Contents/Helpers/windlet"
cp LICENSE "$app/Contents/Resources/LICENSE"

fill() {
    sed -e "s/@IDENTIFIER@/$identifier/g" -e "s/@VERSION@/$version/g" -e "s/@REVISION@/$revision/g" "$1" > "$2"
    plutil -lint -s "$2"
}
fill Packaging/Info.plist "$app/Contents/Info.plist"
fill Packaging/service.plist "$app/Contents/Library/LaunchDaemons/$identifier.service.plist"

icons=$(mktemp -d)
trap 'rm -rf "$icons"' EXIT
swiftc -o "$icons/draw" Packaging/icon.swift
"$icons/draw" "$icons/AppIcon.iconset"
iconutil --convert icns --output "$app/Contents/Resources/AppIcon.icns" "$icons/AppIcon.iconset"

# Debug records contain the path of this folder.
strip -S -x "$app/Contents/MacOS/Windlet" "$app/Contents/MacOS/windletd" "$app/Contents/Helpers/windlet"

# From the inside out. The app and the service recognize each other by these identifiers.
options=(--force --options runtime --sign "$identity")
if [ "$identity" = - ]; then options+=(--timestamp=none); else options+=(--timestamp); fi
codesign "${options[@]}" --identifier "$identifier.service" "$app/Contents/MacOS/windletd"
codesign "${options[@]}" --identifier "$identifier.cli" "$app/Contents/Helpers/windlet"
if [ "$kind" != development ]; then
    # The app may sit in a folder that its user can write to, but the service runs as root. This makes
    # launchd refuse any other program in its place.
    team=$(codesign -d --verbose=2 "$app/Contents/MacOS/windletd" 2>&1 | sed -n 's/^TeamIdentifier=//p')
    [[ $team =~ ^[A-Z0-9]{10}$ ]] || fail "\"$identity\" does not belong to a developer team"
    plutil -insert SpawnConstraint \
        -json "{\"team-identifier\": \"$team\", \"signing-identifier\": \"$identifier.service\"}" \
        "$app/Contents/Library/LaunchDaemons/$identifier.service.plist"
fi
codesign "${options[@]}" --identifier "$identifier" "$app"

echo "Created $app"
case "$kind" in
    development) echo "Open it, or run $app/Contents/Helpers/windlet" ;;
    supervised) echo "Follow docs/validation.md before you use it" ;;
    release) echo "Nobody else can use it before it is notarized; see docs/release.md" ;;
esac
