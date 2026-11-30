#!/bin/bash
# Runs every test there is: the Swift packages, the browser extension, and the driver's load test.
#
#   Scripts/test.sh              everything
#   Scripts/test.sh --no-driver  without the driver's load test, which builds the driver three
#                                times and takes the longest
#
# Nothing is installed and nothing needs the administrator password. Exits non-zero if any part
# fails, after running the others.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

DRIVER=1
for argument in "$@"; do
    case "$argument" in
        --no-driver) DRIVER=0 ;;
        *) echo "Unknown option: $argument" >&2; exit 2 ;;
    esac
done

RESULTS=()
FAILED=0

run() {
    local name="$1"
    shift
    echo
    echo "==> $name"
    if "$@"; then
        RESULTS+=("passed  $name")
    else
        RESULTS+=("FAILED  $name")
        FAILED=1
    fi
}

run "Swift packages" swift test
if command -v node >/dev/null; then
    run "Extension: restart" node Extension/test/restart.test.js Extension/background.js
    run "Extension: tab volume and YouTube" node Extension/test/youtube.test.js Extension
    run "Extension: synced sites" node Extension/test/sites.test.js Extension
else
    RESULTS+=("skipped Extension (node is not installed)")
fi
if [[ "$DRIVER" -eq 1 ]]; then
    run "Driver load test" Driver/test/run.sh
else
    RESULTS+=("skipped Driver load test (--no-driver)")
fi

echo
for line in "${RESULTS[@]}"; do echo "$line"; done
exit "$FAILED"
