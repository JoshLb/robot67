# Wake-word model training

Produces `assets/wake_word/hey_67.onnx` — the third stage of the openWakeWord
pipeline in `lib/wake_word.dart`. The other two stages are pretrained and
downloaded by the pipeline; only this classifier is specific to "hey six seven".

**Read `docs/superpowers/plans/ws18-model-training-findings.md` first.** It
explains the nine breakages in the upstream notebook, the external-data trap,
and the free-tier reclaim behaviour. This directory is just the code.

## Files

| File | What it is |
|---|---|
| `colab_full_pipeline_v5.py` | The whole pipeline as one detached job |
| `watch_and_download.sh` | Polls the VM and pulls artifacts the moment each exists |
| `check_onnx.py` | The probe `watch_and_download.sh` runs on the VM each poll |

## Running it

The `colab` CLI **cannot run on Windows** (`colab_cli/console.py` imports
`termios` unconditionally). Run it from WSL.

```bash
colab new -s ww67x --gpu T4
colab exec -s ww67x --timeout 240 -f colab_full_pipeline_v5.py
# edit SESS= in watch_and_download.sh to match, then:
setsid nohup bash watch_and_download.sh > /dev/null 2>&1 &
```

Progress markers land in `/content/logs/pipeline.log`:
`PIPELINE_SETUP_DONE` → `AUDIO_PREP_DONE` → `PIPELINE_GENERATE_DONE` →
`CLIPS_READY` → `PIPELINE_AUGMENT_DONE` → `FEATURES_READY` →
`PIPELINE_TRAIN_DONE` → `EMBED_OK` → `PIPELINE_ALL_DONE`.

## Why the staging exists

Four separate runs were lost, each to a different single point of failure. The
watcher now pulls three artifacts as soon as each appears, so a failure costs
only the stage in progress:

| Artifact | Ready after | Saves |
|---|---|---|
| Clip tarball parts | generation (~50 min) | the whole generation stage |
| Feature `.npy` files | augmentation (~20 min) | generation + augmentation |
| Embedded `.onnx` | training (~15 min) | everything |

**Never wait for the pipeline to "finish" before downloading.** Two runs died
holding a completed artifact that was never pulled off the VM.

## Two traps that look like success

**The exported model is not self-contained.** Torch 2.9 writes weights to a
sidecar `hey_six_seven.onnx.data`. The bare graph is ~13 KB and passes
`onnx.load()` and `onnx.checker` *on the VM*, because they transparently
resolve the sidecar sitting next to it — then fails on device with
`file_size: No such file or directory`. The pipeline re-saves with
`save_as_external_data=False` and asserts no external reference remains.
A ~13 KB classifier means this regressed.

**`PIPELINE_TRAIN_DONE rc=1` is expected.** The ONNX export at `train.py:905`
succeeds; line 909 then attempts a TFLite conversion via `onnx_tf`, which isn't
installed, and throws. The app uses ONNX. Check for the file, not the exit code.

## Current model, and what needs doing

The committed model has real-world recall around 4/10. On-device confidence
logging shows a bimodal split — 0.55–0.83 when it fires, 0.02–0.17 when it
misses, nothing in between — which is an undertrained model rather than a
mis-set threshold, so lowering `_detectionThreshold` will not help.

`n_samples` is set to 20,000 here, matching openWakeWord's documented minimum.
Every model trained so far used 5,000–8,000. **A run at 20,000 has not yet
completed** — the attempt was lost to a dead kernel, and the free-tier T4 quota
was exhausted before it could be repeated.

If `colab new --gpu T4` returns `Service Unavailable`, try `colab new -s test`
with no `--gpu`. If a CPU session allocates, it is GPU quota, not an outage —
wait for the cooldown rather than retrying. Stop the test session immediately.
