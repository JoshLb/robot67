#!/bin/bash
# Download-on-sight v4 — three staged rescues.
#
# Each was added after a real loss:
#   1. CLIPS    - ww67f completed ~50 min of generation, then died 13 min into
#                 augmentation. Generation had no checkpoint after it, so all of
#                 it was thrown away. Pull the clip tarball parts as soon as
#                 generation finishes; a later run can then skip generation.
#   2. FEATURES - ww67c was reclaimed mid-training. Features are all that
#                 train.py --train_model needs, so staging them makes a
#                 training failure a ~10 min retry.
#   3. MODEL    - ww67b shipped a 13KB graph whose weights lived in a sidecar.
#                 Only the EMBEDDED model is accepted, and it is verified before
#                 it is allowed near the repo.
COLAB="$HOME/.local/bin/colab"
SESS=ww67g
SCRATCH="/mnt/c/Users/joshu/AppData/Local/Temp/claude/C--Users-joshu-projects-robot67/dd162a7a-4a65-43de-9366-2bb0bd1f40c8/scratchpad"
CLIPDIR="$SCRATCH/clips"
FEATDIR="$SCRATCH/features"
STAGE="$SCRATCH/hey_67_staged.onnx"
DEST="/mnt/c/Users/joshu/projects/robot67/assets/wake_word/hey_67.onnx"
LOG="$SCRATCH/dl67_out.log"

mkdir -p "$CLIPDIR" "$FEATDIR"
echo "=== dl67 v4 started $(date -u) session=$SESS ===" > "$LOG"
CLIPS_DONE=0
FEATURES_DONE=0

for i in $(seq 1 140); do
  OUT=$("$COLAB" exec -s "$SESS" --timeout 150 -f "$SCRATCH/check_onnx.py" 2>&1)
  echo "--- poll $i $(date -u) ---" >> "$LOG"
  echo "$OUT" >> "$LOG"

  if echo "$OUT" | grep -q "not found\|appears to be lost"; then
    echo "DL67_SESSION_LOST at poll $i $(date -u)" >> "$LOG"
    echo "  clips_staged=$CLIPS_DONE features_staged=$FEATURES_DONE" >> "$LOG"
    exit 8
  fi

  # ---- rescue 1: generated clips, the moment generation finishes ----
  if [ "$CLIPS_DONE" -eq 0 ] && echo "$OUT" | grep -q "CLIPPART"; then
    echo "STAGING CLIPS at poll $i $(date -u)" >> "$LOG"
    OK=1
    for part in $(echo "$OUT" | grep "CLIPPART" | awk '{print $2}'); do
      if [ -s "$CLIPDIR/$part" ]; then
        echo "  already have $part" >> "$LOG"
        continue
      fi
      "$COLAB" download -s "$SESS" "/content/$part" "$CLIPDIR/$part" >> "$LOG" 2>&1
      if [ -s "$CLIPDIR/$part" ]; then
        echo "  staged $part $(stat -c %s "$CLIPDIR/$part")" >> "$LOG"
      else
        echo "  FAILED $part (retry next poll)" >> "$LOG"
        OK=0
      fi
    done
    if [ "$OK" -eq 1 ]; then
      CLIPS_DONE=1
      echo "CLIPS_STAGED_OK $(du -sh "$CLIPDIR" | cut -f1)" >> "$LOG"
    fi
  fi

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
