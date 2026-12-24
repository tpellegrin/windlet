#!/bin/bash
# Runs `swift test` with either Xcode or the Command Line Tools.
#
# The Command Line Tools ship the Swift Testing macros in a folder SwiftPM does not search,
# so a plain `swift test` fails there. With Xcode this script adds nothing.
set -euo pipefail
cd "$(dirname "$0")/.."

flags=()
plugins="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
if [ -e "$plugins/libTestingMacros.dylib" ]; then
    flags=(-Xswiftc -plugin-path -Xswiftc "$plugins")
fi
# One test at a time. Swift 6.3 runs all tests in one process, where the long simulations would keep
# the XPC tests waiting until they time out.
exec swift test --no-parallel ${flags[@]+"${flags[@]}"} "$@"
