#!/bin/bash
# Checks a packaged Windlet.app: contents, signatures, what is linked where, and that it runs.
#
#   Scripts/check-package.sh [path to Windlet.app]
#
# Reads and simulates only. Needs no administrator and changes nothing on this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."

app=${1:-build/development/Windlet.app}
gui="$app/Contents/MacOS/Windlet" service="$app/Contents/MacOS/windletd" cli="$app/Contents/Helpers/windlet"
problems=0

check() { # check <description> <command…>
    local description=$1
    shift
    if "$@" > /dev/null 2>&1; then
        echo "ok       $description"
    else
        echo "PROBLEM  $description"
        problems=$((problems + 1))
    fi
}
not() { ! "$@"; }
value() { plutil -extract "$2" raw -o - "$1"; }
equal() { [ -n "$1" ] && [ "$1" = "$2" ]; }
# Not grep -q: it stops at the first match, and with pipefail the broken pipe then reads as "not found".
has_symbol() { nm -a "$1" 2> /dev/null | grep -c "$2"; }
has_text() { strings - "$1" | grep -cF "$2"; }
signature() { codesign -d --verbose=2 "$1" 2>&1 | sed -n "s/^$2=//p"; }
has_entitlements() { codesign -d --entitlements - --xml "$1" 2> /dev/null | grep -c "<key>"; }
has_hardened_runtime() { codesign -d --verbose=2 "$1" 2>&1 | grep -c "flags=.*runtime"; }
quits_within() { # quits_within <seconds> <pid>, with the exit code of the process
    local waited=0
    while kill -0 "$2" 2> /dev/null; do
        [ "$waited" -lt "$1" ] || { kill -KILL "$2"; return 1; }
        sleep 1
        waited=$((waited + 1))
    done
    wait "$2"
}

[ -d "$app" ] || { echo "There is no $app. Run Scripts/package-app.sh first." >&2; exit 2; }
info="$app/Contents/Info.plist"
identifier=$(value "$info" CFBundleIdentifier)
job="$app/Contents/Library/LaunchDaemons/$identifier.service.plist"

echo "# Contents"
check "the service's launchd job is where macOS looks for it" plutil -lint "$job"
check "the job starts the service inside the app" test -x "$app/$(value "$job" BundleProgram)"
check "the job is named after the app" equal "$(value "$job" Label)" "$identifier.service"
check "the job restarts the service only after a failure" equal "$(value "$job" KeepAlive.SuccessfulExit)" false
check "macOS never ends the app without asking" equal "$(value "$info" NSSupportsSuddenTermination)" false
check "no placeholder is left" not grep -rqE "@[A-Z]+@" "$info" "$job"
check "the original license is included unchanged" cmp LICENSE "$app/Contents/Resources/LICENSE"
revision=$(value "$info" WindletRevision 2> /dev/null) || revision=unknown
echo "note     built from revision $revision"

echo "# Code"
for program in "$gui" "$service" "$cli"; do
    name=$(basename "$program")
    check "$name is built for Apple silicon only" equal "$(lipo -archs "$program")" arm64
    check "$name runs on macOS 13" equal "$(vtool -show-build "$program" | awk '$1 == "minos" { print $2 }')" 13.0
    check "$name contains no path from this Mac" not has_text "$program" "$PWD"
    check "$name does not use the network" not has_symbol "$program" "_getaddrinfo\|NSURLSession\|_nw_connection\|_socket$"
    check "$name starts no other programs" not has_symbol "$program" "_posix_spawn\|_popen\|_system$\|_execv\|_fork$\|NSTask"
    check "$name asks for no entitlements" not has_entitlements "$program"
    check "$name runs with the hardened runtime" has_hardened_runtime "$program"
done
# What these checks look for has to be found where it belongs. Otherwise "not found" means nothing.
check "network use would be noticed" has_symbol /usr/bin/nc "_getaddrinfo"
check "starting programs would be noticed" has_symbol /usr/bin/env "_execv"
check "entitlements would be noticed" has_entitlements /usr/bin/log
# Everything that can change a fan is in one module, and its name stays in every program that links it.
check "windletd can write to the fans" has_text "$service" WindletPrivileged
check "the app cannot" not has_text "$gui" WindletPrivileged
check "the command line tool cannot" not has_text "$cli" WindletPrivileged

echo "# Signatures"
check "the signatures are intact" codesign --verify --strict --deep "$app"
check "the app is signed as $identifier" equal "$(signature "$app" Identifier)" "$identifier"
check "the service is signed as $identifier.service" equal "$(signature "$service" Identifier)" "$identifier.service"
check "the command line tool is signed as $identifier.cli" equal "$(signature "$cli" Identifier)" "$identifier.cli"
team=$(signature "$app" TeamIdentifier)
if [ "$team" = "not set" ]; then
    echo "note     no developer team, so this build monitors and simulates only"
else
    check "it was built from a committed revision" grep -qE '^[0-9a-f]+$' <<< "$revision"
    check "the service is signed by the same team" equal "$(signature "$service" TeamIdentifier)" "$team"
    check "the command line tool is signed by the same team" equal "$(signature "$cli" TeamIdentifier)" "$team"
    check "launchd accepts no other program as the service" \
        equal "$(value "$job" SpawnConstraint.team-identifier)/$(value "$job" SpawnConstraint.signing-identifier)" \
        "$team/$identifier.service"
fi

echo "# Behavior"
refusal=$("$service" 2>&1) && status=0 || status=$?
check "windletd refuses to run by hand" equal "$status:${refusal%%:*}" "0:windletd does not run"
check "the versions agree" equal "$("$cli" --version)" "windlet $(value "$info" CFBundleShortVersionString)"
check "a simulated session ends with macOS in charge" "$cli" simulate lost-sensors
if [ "$team" = "not set" ]; then
    # Never with a signed build: there it might really start a session.
    status=0
    "$cli" adaptive > /dev/null 2>&1 || status=$?
    check "the command line tool offers no fan control" test "$status" -eq 3
fi
if [ -n "${WINDLET_SKIP_APP:-}" ]; then
    echo "skipped  opening the app"
else
    "$gui" --simulate &
    pid=$!
    sleep 4
    check "the app runs its simulation" kill -0 "$pid"
    kill -TERM "$pid"
    check "the app quits in good order" quits_within 10 "$pid"
fi

echo
if [ "$problems" -gt 0 ]; then
    echo "$problems problem(s) in $app"
    exit 1
fi
echo "No problems in $app"
