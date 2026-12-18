#!/bin/bash
# Warning gate (BUILD-WARNINGS). Compiles Moonport and MoonportTests (`swift build --build-tests`)
# into an EMPTY scratch directory and fails on any warning:
#   - Swift compiler warnings: -warnings-as-errors makes each one an error.
#   - Linker warnings: -fatal_warnings makes ld exit non-zero.
#   - SwiftPM's own warnings and the Package.swift manifest's: grep of the build log.
# The scratch directory must be empty: SwiftPM caches the compiled manifest and relinks only
# what changed, so an incremental build would not print those warnings again.
# CI (.github/workflows/ci.yml) runs this script with --release: it is CI's only compile, and
# CI's test step reuses it (CI-TEST-SPEED). A plain local run checks the debug build.
# Usage: tools/check-warnings.sh [--release] [scratch-dir]
#   --release    build with -c release -Xswiftc -enable-testing, exactly what CI builds and tests.
#                Without it: debug, the configuration of a plain `swift test`.
#   scratch-dir  absent or empty; kept afterwards (CI runs
#                `swift test -c release -Xswiftc -enable-testing --skip-build` on it).
#   Without it a new temporary directory is used and removed at exit.
# Swift 6 language mode (SWIFT6-MODE, Package.swift): concurrency violations are compiler errors, so this
# check needs no staging hook; -warnings-as-errors below covers every remaining warning class.
set -euo pipefail
# Swift module caches: default to /private/tmp (writable in the Codex sandbox); a caller's value wins.
: "${CLANG_MODULE_CACHE_PATH:=/private/tmp/clang-cache}"
: "${SWIFTPM_MODULECACHE_OVERRIDE:=/private/tmp/swiftpm-cache}"
export CLANG_MODULE_CACHE_PATH SWIFTPM_MODULECACHE_OVERRIDE

# CONFIG_FLAGS is never empty: macOS /bin/bash 3.2 treats "${a[@]}" of an empty array as unbound
# under set -u. -c debug is SwiftPM's default, so the debug build is the same as before.
CONFIG=debug
CONFIG_FLAGS=(-c debug)
if [ "${1:-}" = "--release" ]; then
  CONFIG=release
  CONFIG_FLAGS=(-c release -Xswiftc -enable-testing)
  shift
fi
case "${1:-}" in
  -*) echo "usage: tools/check-warnings.sh [--release] [scratch-dir]" >&2; exit 2 ;;
esac

LOG="$(mktemp -t check-warnings)"
REMOVE_SCRATCH=0
if [ $# -ge 1 ]; then
  # A relative scratch-dir is relative to the caller's directory, not the repo root.
  case "$1" in /*) SCRATCH="$1" ;; *) SCRATCH="$PWD/$1" ;; esac
else
  SCRATCH="$(mktemp -d -t check-warnings-build)"
  REMOVE_SCRATCH=1
fi
cd "$(dirname "$0")/.."
cleanup() {
  rm -f "$LOG"
  if [ "$REMOVE_SCRATCH" = 1 ]; then rm -rf "$SCRATCH"; fi
}
trap cleanup EXIT

if [ -e "$SCRATCH" ] && [ -n "$(ls -A "$SCRATCH")" ]; then
  echo "!! $SCRATCH is not empty: the warning check needs a clean build" >&2
  exit 2
fi

echo "== warning check: swift build --build-tests ($CONFIG) into $SCRATCH =="
set +e
swift build --build-tests "${CONFIG_FLAGS[@]}" --scratch-path "$SCRATCH" \
  -Xswiftc -warnings-as-errors \
  -Xlinker -fatal_warnings 2>&1 | tee "$LOG"
BUILD_STATUS=${PIPESTATUS[0]}
set -e

if [ "$BUILD_STATUS" -ne 0 ]; then
  echo "::error::build failed (exit $BUILD_STATUS). Under this check every Swift compiler warning is an error and every linker warning is fatal: see the error lines above" >&2
  exit 1
fi
STRAY="$(grep -E '^(warning: |ld: warning: )|(^|/)Package\.swift:[0-9]+:[0-9]+: warning: ' "$LOG" || true)"
if [ -n "$STRAY" ]; then
  echo "::error::the build printed warnings outside the Swift compiler:" >&2
  echo "$STRAY" >&2
  exit 1
fi
echo "warning check OK ($CONFIG): no warnings in Moonport and MoonportTests"
