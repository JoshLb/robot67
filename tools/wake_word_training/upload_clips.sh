#!/bin/bash
# Upload the banked ww67g clips to a fresh session, with the spec §3 guard.
#
# The eight parts total 1,539,662,762 bytes. They are NOT uploaded as eight
# requests: on 2026-08-04 a 209,715,200-byte body was rejected by the Colab
# proxy with `SSLEOFError(8, 'EOF occurred in violation of protocol')`, twice,
# reproducibly, while a 25MiB body went through in 18.5s. So each part is
# sliced into CHUNK_BYTES pieces and uploaded one piece at a time.
#
# The VM side does `cat /content/clips.part.* | tar -xzf -` and never counts
# files, so the only contract that matters is that the chunk names glob-match
# `clips.part.*` and, in lexical order, reproduce the original byte stream.
# `clips.part.NN.KKK` does both, which is why the pipeline needs no change.
#
# Measure the first chunk's real throughput before committing to the rest: if
# the projection for the remaining bytes exceeds MAX_TOTAL_SECONDS, abort
# BEFORE any more GPU time is spent. Aborting early costs a setup stage;
# finding out at minute 35 costs the run.
#
# Every chunk that lands is recorded in a per-session manifest, so a rerun
# resumes instead of re-pushing what already arrived.
#
# Runs CONCURRENTLY with the pipeline's setup + audio-prep (~10 min), which is
# what makes the upload close to free. The pipeline blocks on the
# /content/.clips_uploaded sentinel, written last, so the race is safe.
set -uo pipefail

COLAB="${COLAB:-$HOME/.local/bin/colab}"
SESS="${SESS:-ww67h}"
CLIPDIR="${CLIPDIR:-/mnt/c/Users/joshu/ww67-clips}"
MAX_TOTAL_SECONDS="${MAX_TOTAL_SECONDS:-1200}"
# 25MiB. Proven to pass the proxy; 200MiB is proven to fail it.
CHUNK_BYTES="${CHUNK_BYTES:-26214400}"
RETRIES="${RETRIES:-3}"
RETRY_SLEEP="${RETRY_SLEEP:-5}"
# Overridable ONLY so the hermetic tests can run at a sane scale. This is not
# a real integrity escape hatch: the VM-side pipeline re-checks the same total
# at RESTORE_INPUT_BYTES with the value hardcoded, and aborts on mismatch, so
# an operator who overrides this locally is still caught before training.
EXPECT_BYTES="${EXPECT_BYTES:-1539662762}"

# Generalised for the ww67i rescue. The banked augmented features are four
# .npy files with no shared prefix and a 122MB largest member, so they need
# exactly the chunking the clips need — a glob pattern is the knob that fits
# both. TAG keeps the two resume manifests apart within one session name.
PATTERN="${PATTERN:-clips.part.*}"
TAG="${TAG:-clips}"
SENTINEL_REMOTE="${SENTINEL_REMOTE:-/content/.clips_uploaded}"

PARTS=$(ls "$CLIPDIR"/$PATTERN 2>/dev/null | sort)
if [ -z "$PARTS" ]; then
  echo "NO_CLIPS_FOUND in $CLIPDIR matching $PATTERN"
  exit 2
fi

TOTAL_BYTES=$(cat $PARTS | wc -c)
echo "LOCAL_BYTES $TOTAL_BYTES (expect $EXPECT_BYTES)"
if [ "$TOTAL_BYTES" -ne "$EXPECT_BYTES" ]; then
  echo "LOCAL_BYTES_MISMATCH — the banked clips are not intact, stop here"
  exit 2
fi

RUNDIR="$CLIPDIR/run"
MANIFEST="$RUNDIR/uploaded.$SESS.$TAG.manifest"
# A DRY_RUN must neither read nor write the manifest. Writing it poisons the
# next real run into skipping chunks that were never sent (the DRY_RUN guard
# tests run against the REAL clip dir, so this is not hypothetical); reading
# it would make a dry run describe the leftovers rather than the work.
if [ -z "${DRY_RUN:-}" ]; then
  mkdir -p "$RUNDIR"
  touch "$MANIFEST"
fi

manifest_has() {
  [ -n "${DRY_RUN:-}" ] && return 1
  grep -Fxq "$1" "$MANIFEST"
}

manifest_add() {
  [ -n "${DRY_RUN:-}" ] && return 0
  echo "$1" >> "$MANIFEST"
}

# ---- plan the chunks ----
# One line per chunk: "<local_part> <index> <bytes> <remote_path>".
PLAN=""
NCHUNKS=0
for p in $PARTS; do
  psize=$(stat -c %s "$p")
  base=$(basename "$p")
  n=$(( (psize + CHUNK_BYTES - 1) / CHUNK_BYTES ))
  k=0
  while [ "$k" -lt "$n" ]; do
    off=$(( k * CHUNK_BYTES ))
    csize=$(( psize - off ))
    [ "$csize" -gt "$CHUNK_BYTES" ] && csize=$CHUNK_BYTES
    PLAN="$PLAN$p $k $csize /content/$(printf '%s.%03d' "$base" "$k")
"
    NCHUNKS=$(( NCHUNKS + 1 ))
    k=$(( k + 1 ))
  done
done

# Bytes still to send, for an honest projection on a resumed run.
REMAINING_BYTES=0
while read -r lp idx csize remote; do
  [ -z "${remote:-}" ] && continue
  manifest_has "$remote" && continue
  REMAINING_BYTES=$(( REMAINING_BYTES + csize ))
done <<< "$PLAN"

echo "UPLOAD_PLAN parts=$(echo "$PARTS" | wc -l) chunks=$NCHUNKS chunk_bytes=$CHUNK_BYTES remaining_bytes=$REMAINING_BYTES"

# DRY_RUN-only test seams. FAKE_CHUNK0_SECONDS substitutes a measured upload
# time for the guard; FAKE_FAIL_ON names one part (or chunk) that should
# report failure mid-upload. Both live entirely inside the DRY_RUN branch
# below so neither can affect a real run: an operator who has one exported
# from a prior test invocation and then runs this for real must get the real
# $COLAB call, not a silently-substituted result.
upload_one() {
  local local_path="$1" remote_path="$2"
  if [ -n "${DRY_RUN:-}" ]; then
    if [ -n "${FAKE_FAIL_ON:-}" ] && \
       case "$(basename "$remote_path")" in "$FAKE_FAIL_ON"*) true;; *) false;; esac; then
      echo "  DRY_RUN would upload $(basename "$local_path") -> $remote_path (FAKE_FAIL_ON)"
      return 1
    fi
    echo "  DRY_RUN would upload $(basename "$local_path") -> $remote_path"
    return 0
  fi
  "$COLAB" upload -s "$SESS" "$local_path" "$remote_path"
}

# An SSL EOF is exactly the kind of failure that clears on a second attempt,
# so a chunk is not declared dead until RETRIES attempts have failed.
upload_chunk() {
  local part="$1" idx="$2" remote="$3"
  local attempt=1 rc=0 tmp=""
  while [ "$attempt" -le "$RETRIES" ]; do
    if [ -n "${DRY_RUN:-}" ]; then
      upload_one "$part" "$remote" && return 0
      rc=1
    else
      tmp=$(mktemp)
      dd if="$part" bs="$CHUNK_BYTES" skip="$idx" count=1 of="$tmp" status=none 2>/dev/null
      upload_one "$tmp" "$remote"
      rc=$?
      rm -f "$tmp"
      [ "$rc" -eq 0 ] && return 0
    fi
    echo "  UPLOAD_RETRY $remote attempt=$attempt/$RETRIES"
    attempt=$(( attempt + 1 ))
    [ "$attempt" -le "$RETRIES" ] && [ "$RETRY_SLEEP" -gt 0 ] && sleep "$RETRY_SLEEP"
  done
  return 1
}

# ---- send the chunks, guarding on the first one actually sent ----
GUARD_DONE=0
SENT=0
SKIPPED=0
while read -r lp idx csize remote; do
  [ -z "${remote:-}" ] && continue
  if manifest_has "$remote"; then
    SKIPPED=$(( SKIPPED + 1 ))
    continue
  fi

  START=$(date +%s)
  upload_chunk "$lp" "$idx" "$remote" || {
    echo "UPLOAD_FAILED $(basename "$remote")"
    exit 2
  }
  manifest_add "$remote"
  SENT=$(( SENT + 1 ))
  echo "  uploaded $(basename "$remote") $csize"

  if [ "$GUARD_DONE" -eq 0 ]; then
    if [ -n "${DRY_RUN:-}" ] && [ -n "${FAKE_CHUNK0_SECONDS:-}" ]; then
      ELAPSED="$FAKE_CHUNK0_SECONDS"
    else
      ELAPSED=$(( $(date +%s) - START ))
    fi
    [ "$ELAPSED" -lt 1 ] && ELAPSED=1
    PROJECTED=$(( ELAPSED * REMAINING_BYTES / csize ))
    echo "UPLOAD_GUARD chunk0=${ELAPSED}s projected_total=${PROJECTED}s limit=${MAX_TOTAL_SECONDS}s"
    if [ "$PROJECTED" -gt "$MAX_TOTAL_SECONDS" ]; then
      echo "UPLOAD_GUARD_ABORT projected ${PROJECTED}s > ${MAX_TOTAL_SECONDS}s"
      echo "  Stop the session. Do NOT allocate more GPU time."
      echo "  Report the measured rate; the Drive-mount fallback is a separate"
      echo "  decision (spec §3), not something to improvise mid-run."
      exit 3
    fi
    GUARD_DONE=1
  fi
done <<< "$PLAN"

# ---- sentinel LAST: this is what unblocks the pipeline's restore stage ----
# Always re-sent, even when every chunk was resumed from the manifest, because
# it is the trigger rather than a payload.
SENTINEL=$(mktemp)
echo "ok" > "$SENTINEL"
upload_one "$SENTINEL" "$SENTINEL_REMOTE" || {
  echo "SENTINEL_UPLOAD_FAILED — pipeline will time out waiting"
  rm -f "$SENTINEL"
  exit 2
}
rm -f "$SENTINEL"
if [ -n "${DRY_RUN:-}" ]; then
  echo "UPLOAD_COMPLETE (DRY RUN) parts=$(echo "$PARTS" | wc -l) chunks=$NCHUNKS sent=$SENT skipped=$SKIPPED bytes=$TOTAL_BYTES"
else
  echo "UPLOAD_COMPLETE parts=$(echo "$PARTS" | wc -l) chunks=$NCHUNKS sent=$SENT skipped=$SKIPPED bytes=$TOTAL_BYTES"
fi
