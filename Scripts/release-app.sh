#!/bin/bash
# Turns a committed revision into the ZIP that people download. For the maintainer's own Mac.
#
#   Scripts/release-app.sh prepare --identifier <prefix> --sign "Developer ID Application: …"
#       builds, signs and checks build/release/Windlet.app and packs it for Apple's notary service
#   Scripts/release-app.sh finish <notary log>
#       reviews the log, staples the app, builds the final ZIP and checks a fresh copy out of it
#
# In between, you submit the first ZIP yourself. This script uploads nothing and publishes nothing. It
# never sees a password or an API key: notarytool keeps those in your keychain. See docs/release.md.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "release-app: $*" >&2; exit 1; }

folder=build/release
app="$folder/Windlet.app"
programs=("$app/Contents/MacOS/windletd" "$app/Contents/Helpers/windlet" "$app")
version=$(sed -n 's/.*static let current = "\([0-9.]*\)".*/\1/p' Sources/WindletCore/Version.swift)
submission="$folder/Windlet-$version-for-notarization.zip"
final="$folder/Windlet-$version.zip"

signature() { codesign -d --verbose=4 "$1" 2>&1 | sed -n "s/^$2=//p"; }
digest() { shasum -a 256 "$1" | cut -d ' ' -f 1; }

prepare() {
    Scripts/package-app.sh "$@" --kind release --output "$folder"
    Scripts/check-package.sh "$app"
    for program in "${programs[@]}"; do
        [[ $(signature "$program" Authority) == "Developer ID Application: "* ]] ||
            fail "$program is not signed with a Developer ID"
        [ -n "$(signature "$program" Timestamp)" ] || fail "$program has no secure timestamp"
    done
    rm -f "$submission" "$final"
    ditto -c -k --keepParent "$app" "$submission"

    cat << END

Packed $submission
Nothing has left this Mac. These two commands send it to Apple and fetch the result:

  xcrun notarytool submit "$submission" --keychain-profile <profile> --wait
  xcrun notarytool log <submission id> --keychain-profile <profile> $folder/notary-log.json

Then: Scripts/release-app.sh finish $folder/notary-log.json
END
    if grep -q 'validated: \[SystemCombination\] = \[\]' Sources/WindletCore/Compatibility.swift; then
        echo
        echo "Note: no Mac is validated yet. This release monitors and simulates, but controls no fans."
    fi
}

field() { plutil -extract "$1" raw -o - "$log" 2> /dev/null; }

# Success alone is not enough. The log may contain warnings, and it has to be about this very app.
review() {
    [ "$(field status)" = Accepted ] || fail "Apple did not accept it: $(field statusSummary || echo "see $log")"
    local count index
    count=$(field issues) || count=0
    if [ "$count" != 0 ]; then
        for ((index = 0; index < count; index++)); do
            echo "$(field "issues.$index.severity"): $(field "issues.$index.path"): $(field "issues.$index.message")"
        done
        fail "$count issue(s) in the log; fix them and start over with prepare"
    fi
    local submitted
    if submitted=$(field sha256); then
        [ "$submitted" = "$(digest "$submission")" ] || fail "the log is about another file than $submission"
    fi
    local hash
    for program in "${programs[@]}"; do
        hash=$(signature "$program" CDHash)
        if [ -z "$hash" ] || ! grep -qi "$hash" "$log"; then fail "the ticket does not cover $program"; fi
    done
    echo "The log has no issues and covers all three programs"
}

assess() { # assess <app>
    codesign --verify --strict --deep "$1"
    xcrun stapler validate "$1"
    local answer
    answer=$(spctl --assess --type execute --verbose=2 "$1" 2>&1) || fail "Gatekeeper refuses it: $answer"
    [[ $answer == *"source=Notarized Developer ID"* ]] || fail "Gatekeeper does not see a notarized app: $answer"
}

finish() {
    log=$1
    [ -f "$log" ] || fail "there is no $log"
    [ -d "$app" ] && [ -f "$submission" ] || fail "run prepare first"
    review
    xcrun stapler staple "$app"
    assess "$app"

    # A ZIP cannot be stapled. The one that was submitted holds the app without its ticket.
    rm -f "$final"
    ditto -c -k --keepParent "$app" "$final"
    fresh=$(mktemp -d)
    trap 'rm -rf "$fresh"' EXIT
    ditto -x -k "$final" "$fresh"
    diff -r "$app" "$fresh/Windlet.app"
    assess "$fresh/Windlet.app"
    Scripts/check-package.sh "$fresh/Windlet.app"

    echo
    echo "Final: $final"
    echo "SHA-256: $(digest "$final")"
    echo "Nothing has been published. Next: the download test in docs/release.md"
}

case "${1:-}" in
    prepare)
        shift
        prepare "$@"
        ;;
    finish)
        [ $# -eq 2 ] || fail "finish needs the notary log"
        finish "$2"
        ;;
    *) fail "use prepare or finish; see the top of this script" ;;
esac
