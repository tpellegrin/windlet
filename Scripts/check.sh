#!/bin/bash
# Everything CI checks, on your Mac. Needs no account, no administrator and no compatible fans.
#
#   Scripts/check.sh                     tests, scripts, build variants, package
#   Scripts/check.sh --quick             tests only
#   Scripts/check.sh --output <folder>   puts the app there instead of replacing build/development
set -euo pipefail
cd "$(dirname "$0")/.."

quick='' output=build/development
while [ $# -gt 0 ]; do
    case "$1" in
        --quick) quick=yes ;;
        --output)
            [ $# -ge 2 ] || { echo "check: --output needs a folder" >&2; exit 2; }
            output=$2
            shift
            ;;
        *) echo "check: unknown option $1" >&2; exit 2 ;;
    esac
    shift
done

step() { printf '\n== %s\n' "$*"; }

step "Tests"
Scripts/swift-test.sh
[ -z "$quick" ] || exit 0

step "Scripts"
if command -v shellcheck > /dev/null; then
    shellcheck Scripts/*.sh && echo "No problems"
else
    echo "shellcheck is not installed; skipped"
fi
swiftc -typecheck Scripts/service-probe.swift

step "Fan services for signed builds"
# Tests only ever see the development profile. These two can control fans once signed and approved.
# Without a signature they have to refuse, whoever starts them.
for profile in WINDLET_SUPERVISED_VALIDATION WINDLET_RELEASE; do
    build=(swift build --product windletd --scratch-path ".build/$profile" -Xswiftc "-D$profile")
    "${build[@]}"
    answer=$("$("${build[@]}" --show-bin-path)/windletd" 2>&1)
    echo "$profile: $answer"
    [[ $answer == *"not signed by a developer team"* ]] || { echo "An unsigned $profile build must refuse to run" >&2; exit 1; }
done

step "Package"
Scripts/package-app.sh --output "$output"
Scripts/check-package.sh "$output/Windlet.app"

printf '\nAll checks passed.\n'
