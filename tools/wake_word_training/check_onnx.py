import subprocess

print(
    subprocess.run(
        [
            "bash",
            "-c",
            'echo "--- markers ---"; '
            'grep -aE "PIPELINE_[A-Z]+_DONE|AUDIO_PREP_DONE|CLIPS_READY|FEATURES_READY|EMBED_OK|EMBED_FAILED|EMBEDDED_SIZE|'
            'CLIPS_UPLOAD_TIMEOUT|CLIPS_BYTES_MISMATCH|CLIPS_BYTES_UNREADABLE|RESTORE_TOO_FEW_POSITIVES|CLIPS_UNPACK_FAILED|'
            'Traceback" '
            '  /content/logs/pipeline.log 2>/dev/null | tail -12; '
            'echo "--- clip parts ---"; '
            '  for p in /content/clips.part.*; do '
            '    [ -f "$p" ] && echo "CLIPPART $(basename $p) $(stat -c %s $p)"; done; '
            'echo "--- features ---"; '
            '  ls /content/my_custom_model/hey_six_seven/*.npy 2>/dev/null | wc -l | '
            '  xargs -I{} echo "FEATURE_FILES {}"; '
            'echo "--- embedded model ---"; '
            '  [ -f /content/my_custom_model/hey_67_embedded.onnx ] && '
            '  echo "EMBEDDED_READY $(stat -c %s /content/my_custom_model/hey_67_embedded.onnx)"; '
            'echo "--- progress ---"; '
            '  tail -1 /content/logs/pipeline.log 2>/dev/null | tr "\\r" "\\n" | tail -1',
        ],
        capture_output=True,
        text=True,
    ).stdout
)
