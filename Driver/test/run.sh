#!/bin/bash
# Builds the Crosspoint driver and runs the load test against it, twice: against the regular build
# in <repo>/build, and with driver and harness both built with the address and undefined-behaviour
# sanitizers (in a temporary directory). The regular build is then run once more under the system
# leak detector, because the sanitizers on macOS do not report leaks and the driver hands out
# retained CoreFoundation objects. Nothing is installed; the bundle is loaded directly.
#
# Exits non-zero if any run fails.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRIVER_DIR="$(cd "$TEST_DIR/.." && pwd)"
REPO_DIR="$(cd "$DRIVER_DIR/.." && pwd)"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/crosspoint-loadtest.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

SANITIZE_FLAGS="-fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer -g"
HARNESS_FLAGS=(-std=c11 -arch arm64 -mmacosx-version-min=27.0 -Wall -Wextra -Werror
               -framework CoreAudio -framework CoreFoundation)

RESULTS=()
FAILED=0

# run_mode <name> <driver bundle> <harness binary>
run_mode() {
    local name="$1" bundle="$2" harness="$3"
    echo
    echo "=== $name: running load test ==="
    if "$harness" "$bundle"; then
        RESULTS+=("PASS  $name")
    else
        RESULTS+=("FAIL  $name (exit code $?)")
        FAILED=1
    fi
}

echo "=== normal: building ==="
"$DRIVER_DIR/build.sh"
xcrun clang "${HARNESS_FLAGS[@]}" -O2 -o "$WORK_DIR/loadtest" "$TEST_DIR/loadtest.c"
run_mode "normal" "$REPO_DIR/build/CrosspointDriver.driver" "$WORK_DIR/loadtest"

echo
echo "=== sanitizers: building ==="
# shellcheck disable=SC2086
BUILD_DIR="$WORK_DIR/sanitized" EXTRA_CFLAGS="$SANITIZE_FLAGS" CODESIGN_IDENTITY="" "$DRIVER_DIR/build.sh"
# shellcheck disable=SC2086
xcrun clang "${HARNESS_FLAGS[@]}" -O1 $SANITIZE_FLAGS -o "$WORK_DIR/loadtest-sanitized" "$TEST_DIR/loadtest.c"
export ASAN_OPTIONS="abort_on_error=0:halt_on_error=1:detect_stack_use_after_return=1"
export UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1"
run_mode "address + undefined-behaviour sanitizers" "$WORK_DIR/sanitized/CrosspointDriver.driver" "$WORK_DIR/loadtest-sanitized"

# Leak check. `leaks` exits with 0 for no leaks, 1 for leaks and anything else if it could not
# examine the process, which is reported but not counted as a failure of the driver.
echo
echo "=== leak check: running load test under leaks ==="
LEAKS_STATUS=0
leaks -quiet --atExit -- "$WORK_DIR/loadtest" "$REPO_DIR/build/CrosspointDriver.driver" > "$WORK_DIR/leaks.txt" 2>&1 || LEAKS_STATUS=$?
grep -E '^(PASS|FAIL):|leaks for' "$WORK_DIR/leaks.txt" || true
if [[ "$LEAKS_STATUS" -eq 0 ]] && grep -q '^PASS:' "$WORK_DIR/leaks.txt"; then
    RESULTS+=("PASS  leak check")
elif [[ "$LEAKS_STATUS" -le 1 ]]; then
    tail -n 40 "$WORK_DIR/leaks.txt"
    RESULTS+=("FAIL  leak check")
    FAILED=1
else
    RESULTS+=("SKIP  leak check (the leaks tool could not run, exit code $LEAKS_STATUS)")
fi

echo
echo "=== summary ==="
printf '%s\n' "${RESULTS[@]}"
if [[ "$FAILED" -ne 0 ]]; then
    echo "FAIL"
    exit 1
fi
echo "PASS"
