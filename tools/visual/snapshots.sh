#!/bin/bash
# tools/visual/snapshots.sh — offscreen snapshot suite.
# Renders dark and light states in isolated SwiftPM workers using the frozen order,
# compares each PNG with Tests/Snapshots/<state>.png and writes a run directory.
#
#   tools/visual/snapshots.sh [--out DIR] [--process-name MoonportTests.NAME] [--only PATTERN ...]
#   tools/visual/snapshots.sh --bless RUN_DIR [STATE ...] [--allow-dirty]
#   tools/visual/snapshots.sh -h
#
# --bless refuses a run whose build-info.txt git_commit ends in -dirty (rendered from uncommitted changes);
# --allow-dirty overrides that, only for a change the block's spec names as intended.
# --process-name (verification only) runs the test process under that name, so its defaults domain is that isolated
# domain instead of the shared swiftpm-testing-helper one.
# --only PATTERN (repeatable) renders only states whose full name, including -dark/-light, matches a shell glob of * and ?:
# 'content-memory-*', '*-light', '*-ru-*'. ORPHAN-REF and MANIFEST-ORPHAN then cover only matching names, the
# run is marked FILTERED, and --bless of that run never touches other references. The full run stays the
# visual-baseline and release-prep check.
#
# Exit (run):   0 every state same | 2 any CHANGED, SIZE-CHANGED, NO-REF, ORPHAN-REF, MANIFEST-ORPHAN
#               (contact-sheet.png written when a state differs) | 64 usage or --only matched no state |
#               65 main display backing scale is not 2 | 70 build, test or runtime error.
# Exit (bless): 0 blessed | 1 refused (incomplete results, dirty run without --allow-dirty, no build-info
#               git_commit, unknown state, RENDER-FAILED state).
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
REF_DIR="$ROOT/Tests/Snapshots"
MANIFEST="$REF_DIR/manifest.txt"

usage() { sed -n 2,23p "$0" | sed 's/^# \{0,1\}//'; }

# SNAPSHOT-FILTER: 0 when state $1 matches one of the following shell globs as a whole name (rule of SnapshotEnv.selects).
matches_any() { local s="$1" p; shift; for p in "$@"; do case "$s" in $p) return 0 ;; esac; done; return 1; }
only_lines() { awk '/^# only: /{sub(/^# only: /, ""); print}' "$1"; }

OUT=""
BLESS_DIR=""
BLESS_STATES=()
MODE=run
ALLOW_DIRTY=0
PROC_NAME=""
ONLY=()

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --out) [ $# -ge 2 ] || { usage >&2; exit 64; }; OUT="$2"; shift 2 ;;
    --process-name) [ $# -ge 2 ] || { usage >&2; exit 64; }; PROC_NAME="$2"; shift 2 ;;
    --only) [ $# -ge 2 ] || { usage >&2; exit 64; }; ONLY+=("$2"); shift 2 ;;
    --allow-dirty) ALLOW_DIRTY=1; shift ;;
    --bless)
      [ $# -ge 2 ] || { usage >&2; exit 64; }
      MODE=bless; BLESS_DIR="$2"; shift 2
      while [ $# -gt 0 ]; do
        if [ "$1" = --allow-dirty ]; then ALLOW_DIRTY=1; else BLESS_STATES+=("$1"); fi
        shift
      done ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 64 ;;
  esac
done
if [ "$ALLOW_DIRTY" = 1 ] && [ "$MODE" != bless ]; then
  echo "--allow-dirty applies only to --bless" >&2; usage >&2; exit 64
fi
if [ -n "$PROC_NAME" ]; then
  if [ "$MODE" != run ]; then echo "--process-name applies only to a run" >&2; usage >&2; exit 64; fi
  if ! [[ "$PROC_NAME" =~ ^MoonportTests\.[A-Za-z0-9._-]+$ ]]; then
    echo "--process-name must be MoonportTests.<letters, digits, . _ ->: $PROC_NAME" >&2; exit 64
  fi
fi
if [ ${#ONLY[@]} -gt 0 ]; then
  if [ "$MODE" != run ]; then echo "--only applies only to a run" >&2; usage >&2; exit 64; fi
  for p in "${ONLY[@]}"; do
    case "$p" in ''|*$'\t'*|*$'\n'*) echo "--only pattern must be non-empty, without tab or newline: '$p'" >&2; exit 64 ;; esac
    case "$p" in *'['*|*']'*|*'\'*) echo "--only pattern may use only * and ? as wildcards (no [ ] or \\): '$p'" >&2; exit 64 ;; esac
  done
fi

# ---------------------------------------------------------------------------
# --bless
# ---------------------------------------------------------------------------
if [ "$MODE" = bless ]; then
  RES="$BLESS_DIR/results.tsv"
  if [ ! -f "$RES" ] || ! grep -q '^# complete ' "$RES"; then
    echo "REFUSED: bless: $RES missing or incomplete (no '# complete' line)" >&2; exit 1
  fi
  INFO="$BLESS_DIR/build-info.txt"
  GIT_COMMIT="$(awk -F': ' '/^git_commit:/{print $2}' "$INFO" 2>/dev/null | head -1 | tr -d ' \r')"
  if [ -z "$GIT_COMMIT" ]; then
    echo "REFUSED: bless: $INFO missing or has no git_commit line (not a snapshots.sh run directory)" >&2; exit 1
  fi
  case "$GIT_COMMIT" in
    *-dirty)
      if [ "$ALLOW_DIRTY" != 1 ]; then
        echo "REFUSED: bless: $INFO records git_commit $GIT_COMMIT: the run was rendered from uncommitted changes, so its PNGs may match no commit. Commit the change and run tools/visual/snapshots.sh again, or add --allow-dirty when the block's spec names this change as intended." >&2
        exit 1
      fi
      echo "WARNING: bless: run rendered from uncommitted changes ($GIT_COMMIT), allowed by --allow-dirty" >&2 ;;
  esac
  REC_ONLY=()
  while IFS= read -r p; do REC_ONLY+=("$p"); done < <(only_lines "$RES")
  [ ${#REC_ONLY[@]} -eq 0 ] || echo "bless: filtered run (only: ${REC_ONLY[*]}); references outside the filter are not touched" >&2
  if [ ${#BLESS_STATES[@]} -eq 0 ]; then
    while IFS= read -r st; do BLESS_STATES+=("$st"); done < <(
      awk -F'\t' 'NR>1 && $1 !~ /^#/ && ($8=="CHANGED"||$8=="SIZE-CHANGED"||$8=="NO-REF"||$8=="ORPHAN-REF"){print $1}' "$RES")
  fi
  for st in ${BLESS_STATES[@]+"${BLESS_STATES[@]}"}; do
    if ! awk -F'\t' -v s="$st" 'NR>1 && $1==s{f=1} END{exit !f}' "$RES"; then
      echo "REFUSED: bless: state not found in results.tsv: $st" >&2; exit 1
    fi
    v="$(awk -F'\t' -v s="$st" 'NR>1 && $1==s{print $8}' "$RES")"
    if [ "$v" = RENDER-FAILED ]; then
      echo "REFUSED: bless: $st is RENDER-FAILED in results.tsv (no usable current/$st.png)" >&2; exit 1
    fi
    if [ "$v" = ORPHAN-REF ] && [ ${#REC_ONLY[@]} -gt 0 ] && ! matches_any "$st" "${REC_ONLY[@]}"; then
      echo "REFUSED: bless: $st is ORPHAN-REF outside the run's filter (${REC_ONLY[*]})" >&2; exit 1
    fi
  done
  MACOS_V="$(awk -F': ' '/^macos:/{print $2}' "$INFO" | head -1)"
  XCODE_V="$(awk -F': ' '/^xcodebuild_version:/{print $2}' "$INFO" | head -1)"
  TODAY="$(date +%Y-%m-%d)"
  mkdir -p "$REF_DIR"
  [ -f "$MANIFEST" ] || printf '# state\tblessed\tmacos\txcode\tcommit\n' > "$MANIFEST"
  for st in ${BLESS_STATES[@]+"${BLESS_STATES[@]}"}; do
    verdict="$(awk -F'\t' -v s="$st" 'NR>1 && $1==s{print $8}' "$RES")"
    if [ "$verdict" = "ORPHAN-REF" ]; then
      rm -f "$REF_DIR/$st.png"
      TMPM="$(mktemp)"
      awk -v s="$st" -F'\t' '$1!=s{print}' "$MANIFEST" > "$TMPM"; mv "$TMPM" "$MANIFEST"
    else
      cp "$BLESS_DIR/current/$st.png" "$REF_DIR/$st.png"
      NEWLINE="$(printf '%s\t%s\t%s\t%s\t%s' "$st" "$TODAY" "$MACOS_V" "$XCODE_V" "$GIT_COMMIT")"
      if grep -q "^$st"$'\t' "$MANIFEST" 2>/dev/null; then
        TMPM="$(mktemp)"
        awk -v s="$st" -v nl="$NEWLINE" -F'\t' 'BEGIN{OFS="\t"} $1==s{print nl; next} {print}' "$MANIFEST" > "$TMPM"
        mv "$TMPM" "$MANIFEST"
      else
        echo "$NEWLINE" >> "$MANIFEST"
      fi
    fi
    echo "blessed: $st"
  done
  exit 0
fi

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------
umask 077
[ -n "$OUT" ] || OUT="$ROOT/tools/visual/out/snap-$(date +%Y%m%d-%H%M%S)"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
PYTHON=/usr/bin/python3
DRIVER="$ROOT/tools/visual/snapshot_default.py"
if [ -e "$OUT" ] || [ -L "$OUT" ]; then echo "output directory already exists: $OUT" >&2; exit 64; fi
OUT="$(cd "$ROOT" && "$PYTHON" -IB -c 'import runpy, sys; sys.exit(runpy.run_path(sys.argv[1])["prepare_output"](sys.argv[2]))' "$DRIVER" "$OUT")"
rc=$?
case "$rc" in 0) ;; 64) exit 64 ;; *) exit 70 ;; esac
"$ROOT/tools/keep-latest.sh" --exclude "$OUT" "$ROOT/tools/visual/out" '^snap-[0-9]{8}-[0-9]{6}$' 5 > "$OUT/prune.log" 2>&1 || true

VISUAL="$ROOT/tools/visual"
if ! (cd "$ROOT" && /usr/bin/xcrun swift build --build-tests) > "$OUT/build.log" 2>&1; then
  echo "ERROR: swift build --build-tests failed" >&2; tail -20 "$OUT/build.log" >&2; exit 70
fi
if ! /usr/bin/xcrun swiftc -O -o "$OUT/.bin/vbtool" "$VISUAL/vbtool.swift" -framework AppKit > "$OUT/vbtool-build.log" 2>&1; then
  echo "ERROR: vbtool compile failed" >&2; tail -20 "$OUT/vbtool-build.log" >&2; exit 70
fi
if ! /usr/bin/xcrun swiftc -O -o "$OUT/.bin/preflight" "$VISUAL/OffscreenPreflight.swift" > "$OUT/preflight-build.log" 2>&1; then
  echo "ERROR: preflight compile failed" >&2; tail -20 "$OUT/preflight-build.log" >&2; exit 70
fi
if ! /usr/bin/xcrun swiftc -O -o "$OUT/.bin/check" "$VISUAL/SnapshotBatteryWorkerCheck.swift" \
  "$VISUAL/SnapshotBatteryWorkerCheckSelfTest.swift" "$VISUAL/SnapshotBatteryWorkerCheckRegression.swift" > "$OUT/check-build.log" 2>&1; then
  echo "ERROR: snapshot checker compile failed" >&2; tail -20 "$OUT/check-build.log" >&2; exit 70
fi

GIT_COMMIT="$(git -C "$ROOT" rev-parse --short HEAD)" || exit 70
GIT_STATUS="$(git -C "$ROOT" status --porcelain)" || exit 70
if [ -n "$GIT_STATUS" ]; then GIT_COMMIT="${GIT_COMMIT}-dirty"; fi
XCODEBUILD_V="$(/usr/bin/xcodebuild -version 2>/dev/null | head -1)"
[ -n "$XCODEBUILD_V" ] || XCODEBUILD_V="none (CLT only)"
{
  echo "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "git_commit: $GIT_COMMIT"
  echo "macos: $(sw_vers -productVersion)"
  echo "xcodebuild_version: $XCODEBUILD_V"
  echo "swift_version: $(/usr/bin/xcrun swift --version 2>&1 | head -1)"
  echo "process_name: ${PROC_NAME:-swiftpm-testing-helper}"
  echo "rule: channel_tolerance=24 max_changed_pixels=0"
  if [ ${#ONLY[@]} -gt 0 ]; then echo "filter: only ${ONLY[*]}"; else echo "filter: none (full suite)"; fi
} > "$OUT/build-info.txt" || exit 70

cd "$ROOT" || exit 70
exec "$PYTHON" -IB "$DRIVER" "$OUT" "$PROC_NAME" ${ONLY[@]+"${ONLY[@]}"}
