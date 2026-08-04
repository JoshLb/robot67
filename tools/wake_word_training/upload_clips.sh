#!/bin/bash
# Upload the banked ww67g clips to a fresh session, with the spec §3 guard.
#
# The eight parts total 1,539,662,762 bytes. Measure part 00's real throughput
# before committing to the other seven: if the projected total for all eight
# exceeds MAX_TOTAL_SECONDS, abort BEFORE any more GPU time is spent. Aborting
# after one part costs a setup stage; finding out at minute 35 costs the run.
#
# Runs CONCURRENTLY with the pipeline's setup + audio-prep (~10 min), which is
# what makes the upload close to free. The pipeline blocks on the
# /content/.clips_uploaded sentinel, written last, so the race is safe.
set -uo pipefail

COLAB="${COLAB:-$HOME/.local/bin/colab}"
SESS="${SESS:-ww67h}"
CLIPDIR="${CLIPDIR:-/mnt/c/Users/joshu/ww67-clips}"
MAX_TOTAL_SECONDS="${MAX_TOTAL_SECONDS:-1200}"
EXPECT_BYTES=1539662762

PARTS=$(ls "$CLIPDIR"/clips.part.* 2>/dev/null | sort)
if [ -z "$PARTS" ]; then
  echo "NO_CLIPS_FOUND in $CLIPDIR"
  exit 2
fi

TOTAL_BYTES=$(cat $PARTS | wc -c)
echo "LOCAL_BYTES $TOTAL_BYTES (expect $EXPECT_BYTES)"
if [ "$TOTAL_BYTES" -ne "$EXPECT_BYTES" ]; then
  echo "LOCAL_BYTES_MISMATCH — the banked clips are not intact, stop here"
  exit 2
fi

FIRST=$(echo "$PARTS" | head -1)
BYTES0=$(stat -c %s "$FIRST")

# DRY_RUN-only test seams. FAKE_PART0_SECONDS substitutes a measured upload
# time for the guard; FAKE_FAIL_ON names one part that should report failure
# mid-upload. Both live entirely inside the DRY_RUN branch below so neither
# can affect a real run: an operator who has one exported from a prior test
# invocation and then runs this for real must get the real $COLAB call, not
# a silently-substituted result.
upload_one() {
  local local_path="$1" remote_path="$2"
  if [ -n "${DRY_RUN:-}" ]; then
    if [ -n "${FAKE_FAIL_ON:-}" ] && [ "$(basename "$local_path")" = "$FAKE_FAIL_ON" ]; then
      echo "  DRY_RUN would upload $(basename "$local_path") -> $remote_path (FAKE_FAIL_ON)"
      return 1
    fi
    echo "  DRY_RUN would upload $(basename "$local_path") -> $remote_path"
    return 0
  fi
  "$COLAB" upload -s "$SESS" "$local_path" "$remote_path"
}

# ---- guard: time part 00, project the rest ----
START=$(date +%s)
upload_one "$FIRST" "/content/$(basename "$FIRST")" || {
  echo "UPLOAD_FAILED $(basename "$FIRST")"
  exit 2
}
if [ -n "${DRY_RUN:-}" ] && [ -n "${FAKE_PART0_SECONDS:-}" ]; then
  ELAPSED="$FAKE_PART0_SECONDS"
else
  ELAPSED=$(( $(date +%s) - START ))
fi
[ "$ELAPSED" -lt 1 ] && ELAPSED=1

PROJECTED=$(( ELAPSED * TOTAL_BYTES / BYTES0 ))
echo "UPLOAD_GUARD part0=${ELAPSED}s projected_total=${PROJECTED}s limit=${MAX_TOTAL_SECONDS}s"
if [ "$PROJECTED" -gt "$MAX_TOTAL_SECONDS" ]; then
  echo "UPLOAD_GUARD_ABORT projected ${PROJECTED}s > ${MAX_TOTAL_SECONDS}s"
  echo "  Stop the session. Do NOT allocate more GPU time."
  echo "  Report the measured rate; the Drive-mount fallback is a separate"
  echo "  decision (spec §3), not something to improvise mid-run."
  exit 3
fi

# ---- the remaining seven ----
for p in $(echo "$PARTS" | tail -n +2); do
  base=$(basename "$p")
  upload_one "$p" "/content/$base" || { echo "UPLOAD_FAILED $base"; exit 2; }
  echo "  uploaded $base $(stat -c %s "$p")"
done

# ---- sentinel LAST: this is what unblocks the pipeline's restore stage ----
SENTINEL=$(mktemp)
echo "ok" > "$SENTINEL"
upload_one "$SENTINEL" "/content/.clips_uploaded" || {
  echo "SENTINEL_UPLOAD_FAILED — pipeline will time out waiting"
  exit 2
}
rm -f "$SENTINEL"
if [ -n "${DRY_RUN:-}" ]; then
  echo "UPLOAD_COMPLETE (DRY RUN) parts=$(echo "$PARTS" | wc -l) bytes=$TOTAL_BYTES"
else
  echo "UPLOAD_COMPLETE parts=$(echo "$PARTS" | wc -l) bytes=$TOTAL_BYTES"
fi
