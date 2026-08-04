#!/bin/bash
# Download-on-sight v5 — retargeted for ww67h.
#
# Rescue 1 (clip staging) is retired: the WS19 pipeline (colab_full_pipeline_v6.py)
# restores clips from the local ww67-clips bank via upload_clips.sh instead of
# generating them, so the VM never produces clips.part.* files to rescue.
#
# Remaining rescues, each added after a real loss:
#   2.  FEATURES  - ww67c was reclaimed mid-training. Features are all that
#                   train.py --train_model needs, so staging them makes a
#                   training failure a ~10 min retry.
#   2b. METRICS+LOG - METRICS_PATCH (per-checkpoint metrics) can decline to
#                   patch train.py and still exit 0 — it is observability
#                   only and must never block a run. pipeline.log is the
#                   unconditional fallback for the checkpoint landscape
#                   either way, so both are staged the moment training ends.
#   3.  MODEL     - ww67b shipped a 13KB graph whose weights lived in a
#                   sidecar. Only the EMBEDDED model is accepted, and it is
#                   verified before it is allowed near the repo.
#
# Hard aborts (task-5 finding): main() in colab_full_pipeline_v6.py launches
# pipeline.sh via `setsid nohup … &` and never waits, so pipeline.sh's own
# exit codes are invisible to everything. CLIPS_UPLOAD_TIMEOUT,
# CLIPS_BYTES_MISMATCH, CLIPS_BYTES_UNREADABLE, RESTORE_TOO_FEW_POSITIVES and
# CLIPS_UNPACK_FAILED are fast, deliberate aborts baked into the VM-side
# script for exactly this reason — recognize them and stop polling
# immediately, rather than spending the rest of the 140-poll timeout on a VM
# that already gave up.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COLAB="${COLAB:-$HOME/.local/bin/colab}"
SESS="${SESS:-ww67h}"
SCRATCH="${SCRATCH:-/mnt/c/Users/joshu/ww67-clips/run}"
PROBE="$SCRIPT_DIR/check_onnx.py"
FEATDIR="$SCRATCH/features"
STAGE="$SCRATCH/hey_67_staged.onnx"
METRICS="$SCRATCH/all_checkpoint_metrics.json"
PIPELOG="$SCRATCH/pipeline.log"
DEST="${DEST:-/mnt/c/Users/joshu/projects/robot67/assets/wake_word/hey_67.onnx}"
LOG="$SCRATCH/dl67_out.log"

mkdir -p "$FEATDIR"
echo "=== dl67 v5 started $(date -u) session=$SESS ===" > "$LOG"
FEATURES_DONE=0

for i in $(seq 1 140); do
  OUT=$("$COLAB" exec -s "$SESS" --timeout 150 -f "$PROBE" 2>&1)
  echo "--- poll $i $(date -u) ---" >> "$LOG"
  echo "$OUT" >> "$LOG"

  if echo "$OUT" | grep -q "not found\|appears to be lost"; then
    echo "DL67_SESSION_LOST at poll $i $(date -u)" >> "$LOG"
    echo "  features_staged=$FEATURES_DONE" >> "$LOG"
    exit 8
  fi

  # ---- hard aborts: pipeline.sh's own exit code never reaches us (see
  # header comment above) — these log markers are the only failure channel.
  for pair in "CLIPS_UPLOAD_TIMEOUT:9" "CLIPS_BYTES_MISMATCH:10" \
              "CLIPS_BYTES_UNREADABLE:10" "RESTORE_TOO_FEW_POSITIVES:11" \
              "CLIPS_UNPACK_FAILED:12"; do
    marker="${pair%%:*}"
    code="${pair##*:}"
    if echo "$OUT" | grep -q "$marker"; then
      echo "DL67_ABORT_ON_VM marker=$marker at poll $i $(date -u)" >> "$LOG"
      exit "$code"
    fi
  done

  # ---- rescue 2: augmented features ----
  if [ "$FEATURES_DONE" -eq 0 ] && echo "$OUT" | grep -q "FEATURES_READY"; then
    echo "STAGING FEATURES at poll $i $(date -u)" >> "$LOG"
    OK=1
    for f in positive_features_train negative_features_train \
             positive_features_test negative_features_test; do
      [ -s "$FEATDIR/$f.npy" ] && continue
      "$COLAB" download -s "$SESS" \
        "/content/my_custom_model/hey_six_seven/$f.npy" \
        "$FEATDIR/$f.npy" >> "$LOG" 2>&1
      if [ -s "$FEATDIR/$f.npy" ]; then
        echo "  staged $f.npy $(stat -c %s "$FEATDIR/$f.npy")" >> "$LOG"
      else
        echo "  FAILED $f.npy" >> "$LOG"
        OK=0
      fi
    done
    if [ "$OK" -eq 1 ]; then
      FEATURES_DONE=1
      echo "FEATURES_STAGED_OK" >> "$LOG"
    fi
  fi

  # ---- rescue 2b: per-checkpoint metrics + the raw training log ----
  # If METRICS_PATCH declined to patch train.py, the log is the only record of
  # the checkpoint landscape. Pull both; they are tiny.
  if echo "$OUT" | grep -q "PIPELINE_TRAIN_DONE"; then
    "$COLAB" download -s "$SESS" \
      /content/my_custom_model/all_checkpoint_metrics.json "$METRICS" \
      >> "$LOG" 2>&1
    "$COLAB" download -s "$SESS" /content/logs/pipeline.log "$PIPELOG" \
      >> "$LOG" 2>&1
    echo "  staged metrics+log" >> "$LOG"
  fi

  # ---- rescue 3: the finished, self-contained model ----
  if echo "$OUT" | grep -q "EMBED_FAILED"; then
    echo "DL67_EMBED_FAILED_ON_VM" >> "$LOG"
    exit 4
  fi

  if echo "$OUT" | grep -q "EMBEDDED_READY"; then
    echo "DOWNLOADING MODEL at poll $i $(date -u)" >> "$LOG"
    rm -f "$STAGE"
    "$COLAB" download -s "$SESS" \
      /content/my_custom_model/hey_67_embedded.onnx "$STAGE" >> "$LOG" 2>&1
    if [ ! -f "$STAGE" ]; then
      echo "DL67_DOWNLOAD_FAILED" >> "$LOG"
      exit 3
    fi

    SIZE=$(stat -c %s "$STAGE")
    echo "staged bytes=$SIZE" >> "$LOG"
    if grep -qa "onnx.data" "$STAGE"; then
      echo "DL67_STILL_EXTERNAL" >> "$LOG"
      exit 5
    fi
    if [ "$SIZE" -lt 50000 ]; then
      echo "DL67_TOO_SMALL bytes=$SIZE" >> "$LOG"
      exit 6
    fi

    cp "$STAGE" "$DEST"
    echo "DL67_SUCCESS bytes=$(stat -c %s "$DEST") -> $DEST" >> "$LOG"
    exit 0
  fi
  sleep 45
done

echo "DL67_TIMEOUT" >> "$LOG"
exit 1
