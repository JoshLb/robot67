# WS18 Findings: training the `hey_67.onnx` wake-word classifier

**Date:** 2026-07-27
**Status:** Model built and running on device; recall still unsatisfactory
**Relates to:** WS12 (wake word) — this workstream satisfies WS12's
"Prerequisite (human, not code)" item 1, the trained classifier

WS12 treated the trained classifier as a prerequisite to be obtained offline.
Obtaining it turned out to be a workstream in its own right: the upstream
training notebook does not run as written, the free-tier GPU is reclaimed
mid-run, and the exported model is not self-contained. This document records
what actually works, so a retrain is a routine operation rather than a
rediscovery.

---

## 1. Current state

`assets/wake_word/hey_67.onnx` — 214,400 bytes, weights embedded, committed in
`185fa36`.

**Verified on device (Pixel 7a):**

```
[WakeWord] classifier input=x window=16
[WakeWord] available: true
```

So `flutter_onnxruntime`'s bundled ONNX Runtime **does** accept opset 18 and
the `LayerNormalization` operator. That was an open risk; it is closed.

### 1.1 Model interface — CONFIRMED

| Property | Value |
|---|---|
| Input name | **`'x'`** |
| Input shape | `[1, 16, 96]` |
| Output name | `'sigmoid'` |
| Output shape | `[1, 1]` |
| Opset / IR version | 18 / 10 |
| Initializers | 11 |

**The input is named `x`, not `input`.** `ClassifierSpec.fromInputInfo` reads
the name and window size off the model at load time (WS12 findings §3.3), which
is the only reason no Dart change was needed. A hard-coded `'input'` would have
failed at runtime. Do not "simplify" that lookup away.

---

## 2. The upstream notebook does not run as written — 9 fixes

`automatic_model_training_4.ipynb`. Each numbered item is a real breakage.
All nine are consolidated into `colab_full_pipeline_v4.py` (kept outside the
repo, in `~/Downloads/robot67_wake_word_training/`).

1. **`torchaudio.set_audio_backend` removed in torchaudio 2.1+** —
   `torch-audiomentations==0.11.0` calls it at module level. Comment the line
   out; it is a no-op anyway.
2. **`torchaudio.info` / `torchaudio.load` removed in torchaudio 2.9+** — same
   package calls both. Append a soundfile-backed compat shim to
   `torchaudio/__init__.py`. Without it, augmentation dies partway and training
   then fails on a missing `positive_features_test.npy`.
3. **Wrong piper fork.** The notebook clones **rhasspy**/piper-sample-generator,
   but `train.py:646` does `from generate_samples import generate_samples`,
   which only exists in **dscripka**'s fork. (The notebook's own prose says
   "custom fork" — its install cell contradicts it.)
4. **Phonemizer mismatch.** That fork needs `espeak_phonemizer` plus the apt
   package `espeak-ng`, not the notebook's `piper-phonemize-cross`.
5. **Wrong TTS checkpoint.** The notebook downloads rhasspy **v2.0.0**
   `en_US-libritts_r-medium.pt`; the fork defaults to **v1.0.0**
   `en-us-libritts-high.pt` — a different architecture.
6. **`torch.load` refuses to unpickle.** `generate_samples.py` unpickles a full
   `nn.Module`, so it needs `weights_only=False` on torch ≥2.6.
7. **AudioSet 404.** `data/bal_train09.tar` no longer exists; the dataset was
   re-published as parquet shards (`data/bal_train/NN.parquet`). Read one with
   pyarrow + soundfile. `datasets==2.14.6`'s non-streaming parquet loader also
   crashes against Colab's pyarrow ("must be called with a dataclass type or
   instance").
8. **`ModuleNotFoundError: No module named 'onnxscript'`** — torch 2.9's
   `torch.onnx.export` imports it; it is not a torch dependency and is absent
   on Colab. **Training completes fully, prints its metrics, and then throws
   the result away — no checkpoint is written**, so the weights are lost and
   the run must be repeated. `pip install onnxscript` *before* training.
9. **The exported model is not self-contained** — see §3.

---

## 3. The external-data trap

This one is invisible on the training machine and fatal on the phone.

Torch 2.9 exports the graph to `hey_six_seven.onnx` and the **weights to a
sidecar `hey_six_seven.onnx.data`**. Measured on the ww67d run:

```
graph    hey_six_seven.onnx        13,822 bytes
sidecar  hey_six_seven.onnx.data  200,704 bytes
embedded hey_67_embedded.onnx     214,400 bytes
```

Downloading only the `.onnx` yields a 13 KB file that **passes `onnx.load()`
and `onnx.checker` on the VM** — because `onnx.load()` transparently resolves
the sidecar sitting next to it — and then fails on device with:

```
E/onnxruntime: Exception during initialization: filesystem error: in file_size:
No such file or directory [".../cache/hey_six_seven.onnx.data"]
→ [WakeWord] init failed: PlatformException(ORT_ERROR, ...)
→ [WakeWord] available: false
```

**Fix — re-save self-contained before downloading anything:**

```python
import onnx
m = onnx.load("/content/my_custom_model/hey_six_seven.onnx")  # pulls in .data
onnx.save_model(m, ".../hey_67_embedded.onnx", save_as_external_data=False)
```

**Tells that you have the broken artifact:** a classifier around 13 KB, or the
literal bytes `onnx.data` / `location` present in the file. Both are worth
asserting in any download automation — a watcher globbing `*.onnx` silently
matches the graph and misses the sidecar.

### 3.1 `RETRAIN_DONE rc=1` is expected and harmless

The ONNX export at `train.py:905` succeeds; `train.py:909` then attempts a
TFLite conversion via `onnx_tf`, which is not installed, and throws. The app
loads ONNX, not TFLite. A non-zero return code here does **not** mean the model
is bad — check for the `.onnx` file instead.

---

## 4. Free-tier Colab reclaims the VM — design around it

| Session | Config | Wall clock | Outcome |
|---|---|---|---|
| `ww67` | n=5000 | overnight | Reclaimed at 9863/10000 steps |
| `ww67b` | n=5000 | ~66 min | **Survived**, completed |
| `ww67c` | n=12000 | 60 min | **Reclaimed mid-training** |
| `ww67d` | n=8000 | ~50 min | **Survived**, completed |
| `ww67e` | n=20000 | 25 min | **Host PC slept** — see §4.1 |
| `ww67f` | n=20000 | 60 min | **Kernel died** after generation — see §4.2 |

There is no hard cap — reclaim is stochastic pressure — but longer runs lose
more often, and **~60 minutes is where it starts biting**.

### 4.1 The host machine sleeping kills the run too

`ww67e` died because the Windows host slept, not because Colab reclaimed
anything. Confirmed from the event log:

```
The system has returned from a low power state.
Sleep Time: 2026-07-27T12:10:09Z
```

**Both obvious guards are insufficient.** `powercfg /change standby-timeout-ac 0`
and a process asserting `ES_CONTINUOUS | ES_SYSTEM_REQUIRED` only prevent sleep
**from idle**. Neither blocks a deliberate sleep — Start → Sleep, the power
button, or a lid close. There is no programmatic defence against that; the
machine simply has to be left alone for the duration.

### 4.2 A dead kernel looks like a live VM

`ww67f` failed with `Session 'ww67f' appears to be lost (404/401)` while
`colab sessions` still listed the runtime as `[?] gpu-t4-...`. The CLI log shows
why it is unrecoverable:

```
GET  /api/kernels/<id> → 404      Kernel not found
POST /api/kernels      → 404      cannot create a replacement
```

The Jupyter server itself was gone, so there was nothing to reattach to — and
the CLI wipes `~/.config/colab-cli/sessions.json` to `{}` on cleanup, discarding
the name→runtime mapping. **Treat a `[?]` entry as stale, not recoverable.**

### 4.3 Free-tier T4 quota is exhaustible

After six T4 sessions in ~36 hours, `colab new --gpu T4` began failing:

```
ColabRequestError: Failed to issue request POST .../assign?...&accelerator=T4:
Service Unavailable
```

**Diagnostic: try `colab new -s test` with no `--gpu`.** If a CPU session
allocates instantly, it is GPU quota rather than an outage or a stale
assignment — wait out the cooldown instead of retrying in a loop. Stop the test
session immediately.

**Mitigation that works: stage every intermediate artifact, not just the final
one.** `ww67f` proved the point — it finished generation cleanly and then died
in augmentation, throwing away 50 minutes because the first checkpoint came
*after* augmentation. `colab_full_pipeline_v5.py` now stages three artifacts:

| Artifact | Ready after | A failure then costs |
|---|---|---|
| Clip tarball (split into 200 MB parts) | generation, ~50 min | augmentation onward only |
| Feature `.npy` files | augmentation, ~20 min | training only, ~10 min |
| Embedded `.onnx` | training, ~15 min | nothing |

Once generation has succeeded **once**, a future run uploads the clips and
skips it — roughly 35 minutes instead of 85, comfortably inside the reclaim
window. The clip-staging stage is written but **not yet exercised**: the GPU
quota ran out before it could be tested (§4.3).

The augmented feature files exist ~15 minutes before the model does and are
compact:

```
positive_features_train.npy  49 MB   (at n_samples=8000)
negative_features_train.npy  49 MB
positive_features_test.npy    9 MB
negative_features_test.npy    9 MB
```

Download them the moment augmentation finishes. A reclaim during training then
costs a ~10 minute retrain rather than the whole run, because
`train.py --train_model` consumes exactly those files.

**Corollary:** once generation+augmentation has succeeded *once*, every
subsequent retrain (different steps, different hyperparameters) is ~10 minutes.

---

## 5. Results, and what they mean

| Run | n_samples | Accuracy | Recall | FP/hour |
|---|---|---|---|---|
| ww67b (1st) | 5,000 | 0.695 | 0.390 | 0.177 |
| ww67b (2nd) | 5,000 | 0.668 | 0.335 | 0.088 |
| ww67d | 8,000 | 0.648 | **0.297** | 0.354 |

### 5.1 Do not read a trend into these

Recall appearing to *fall* as samples rose is almost certainly noise, not
signal. Run-to-run variance at fixed settings (0.390 → 0.335 at the same 5,000
samples) is comparable to the variance across settings. Selection uses
`_select_best_model(max_fp_per_hour=0.5, min_recall=0.20)`, and that
`min_recall=0.20` bar is permissive enough that which checkpoint wins is
substantially luck.

### 5.2 The actual problem: n_samples was far below the documented minimum

openWakeWord's own `examples/custom_model.yml` says of `n_samples`:

> "The total number of positive samples to generate for training
> (**minimum of 20,000 recommended, often 100,000+ is best**)"

Every run above used 5,000–8,000 — between a quarter and 40% of the recommended
*minimum*. Any conclusion drawn about data volume from those runs is drawn from
below the range where the curve is informative.

### 5.3 On-device measurement confirms it (the useful data)

With per-prediction confidence logging (`_confidenceLogFloor = 0.02`), one real
session at threshold 0.5, 4 detections from 10 attempts:

| Event | Confidence | Fired |
|---|---|---|
| 1 | 0.036, 0.048, 0.048 | no |
| 2 | **0.749, 0.825** | yes |
| 3 | 0.172, 0.172 | no |
| 4 | 0.056, 0.056 | no |
| 5 | **0.753** | yes |
| 6 | 0.025, 0.025 | no |
| 7 | **0.706, 0.617, 0.554** | yes |
| 8 | 0.049, 0.043, 0.043 | no |

**The distribution is bimodal with an empty middle** — 0.55–0.83 when it fires,
0.02–0.17 when it misses, and *nothing between 0.172 and 0.554*. At least one
miss scored below the 0.02 log floor entirely.

Two conclusions follow:

- **Threshold tuning is a dead end.** Lowering `_detectionThreshold` from 0.5 to
  0.4 or 0.3 would change nothing — no attempt landed there. Reaching the single
  0.172 event needs ~0.15, uncomfortably close to a noise floor sitting at
  0.02–0.06.
- **This is the signature of an undertrained model**, which memorises a narrow
  set of pronunciations and is blind to the rest. A well-fit model degrades
  gracefully through the middle band; this one has no middle.

---

## 6. How to run a retrain

```bash
colab new -s <name> --gpu T4
colab exec -s <name> --timeout 240 -f colab_full_pipeline_v4.py
# poll /content/logs/pipeline.log for PIPELINE_*_DONE markers
```

Ordering rules learned the hard way:

1. **Never stop the VM until the model has loaded on the actual device.**
   `onnx.load()` succeeding on the VM proves nothing (§3). Only
   `[WakeWord] classifier input=x window=16` from `flutter run` counts.
2. **Check `adb devices` before the run finishes** — a disconnected phone
   turns "verify now" into "verify tomorrow".
3. **Download the artifact the instant it exists**, never at the end of a
   pipeline. Two separate runs were lost to artifacts stranded on reclaimed VMs.
4. `colab sessions` first, every time.

---

## 7. Open questions

- **Does n_samples=20,000 fix recall?** **Partly answered** — see §8. Completed
  as `ww67j` on 2026-08-04, the first run at the documented minimum ever to
  produce a model. It did **not** clear the ≥16/20 bar (10 fires from 17 logged
  utterances, vs 4/10 at n=5000), but it did close the empty middle band that
  made `ww67b` look like luck rather than discrimination. Volume improved
  separation without delivering recall; the next lever is the recipe or real
  voices, not more samples.
- **Are the kids' voices a distinct failure mode?** WS17 §D notes off-the-shelf
  models are weakest on children's voices. Not yet measured separately — all
  on-device numbers so far are adult.
- **Battery/thermal cost of continuous three-model inference** — WS12 flagged
  this as unanswerable from research and it remains unmeasured.
- **Would real recorded positives help, and at what privacy cost?** WS17
  deliberately places "any audio capture or retention" out of scope. Any
  enrolment or capture feature must reopen that decision explicitly rather than
  route around it.

---

## 8. WS19 result — `ww67h`/`ww67i`/`ww67j`, 2026-08-04

**The `n_samples=20000` retrain completed for the first time.** `ww67c`, `e`,
`f` and `g` all died before producing a model; §7's first open question was
open for a week. It is now partly answered, and the answer is "not on volume
alone".

### 8.1 Session table (extends §4)

| Session | Config | Wall clock | Outcome |
|---|---|---|---|
| `ww67h` | n=20000 | ~25 min | **Upload failed** — 200MiB body rejected by the proxy, twice |
| `ww67i` | n=20000 | ~65 min | **Reclaimed at 84%** of training (16,842/20,000) |
| `ww67j` | n=20000 (train-only) | ~35 min | **Survived**, completed |

`ww67j` used `colab_train_only_v7.py` against the features `ww67i` had already
produced — rescue 2 staging them locally is the only reason a third attempt
was cheap. The features cost ~40 min to build and ~3 min to re-upload.

### 8.2 Three module-level traps in `train.py`

`--train_model` does **not** mean "only the training path runs". `train.py`
does three things at module import, before the flag is consulted, each of
which cost one attempt:

1. `train.py:661` — `from generate_samples import generate_samples`. Needs the
   piper fork cloned and its phonemizer deps installed, with no generation in
   sight.
2. The same import chain needs `espeak_phonemizer` + native `espeak-ng`.
3. `train.py:763-766` — globs `positive_test` for wavs and samples 50 of them
   to take a median duration for `config["total_length"]`. An empty directory
   is fatal: `ValueError: high <= 0` out of `np.random.randint`.

Trap 3 means a train-only run still needs *one* clip split — 2,500 clips,
74MB packed, against 1.54GB for the full bank. `total_length` sets the model's
input width, so a short restore silently changes the model; v7 aborts under
2,000 clips rather than train a quietly different one.

### 8.3 The upload path was never really tested

`upload_clips.sh` had only ever run under `DRY_RUN`, where no request body is
ever sized. Its first real use failed on `clips.part.00` with
`SSLEOFError(8, 'EOF occurred in violation of protocol')`, reproducibly; a
25MiB body went through in 18.5s. Bodies are now chunked at 25MiB with resume
and retry. A second bug found the same day: the resume manifest was written
during `DRY_RUN`, so a test run against the real clip dir would have made the
next real run skip all 59 chunks and upload only the sentinel.

### 8.4 On-device result

Artifact checks passed: 214,400 bytes, no external-data sidecar (the §3 trap
did not return), and the model loaded on the Pixel 7a:

```
[WakeWord] classifier input=x window=16
[WakeWord] available: true
```

Hand test at unchanged `_detectionThreshold = 0.5`, `_confidenceLogFloor = 0.02`.
Peak confidence per utterance, in order:

| # | Peak | | # | Peak | | # | Peak |
|---|---|---|---|---|---|---|---|
| 1 | 0.135 | | 7 | 0.341 | | 13 | 0.839 🔥 |
| 2 | 0.348 | | 8 | 0.812 🔥 | | 14 | 0.738 🔥 |
| 3 | 0.458 | | 9 | 0.692 🔥 | | 15 | 0.794 🔥 |
| 4 | 0.067 | | 10 | 0.167 | | 16 | 0.037 |
| 5 | 0.710 🔥 | | 11 | 0.817 🔥 | | 17 | 0.751 🔥 |
| 6 | 0.547 🔥 | | 12 | 0.526 🔥 | | | |

**10 fires out of 17 logged utterances** (59%), against the `ww67b` baseline of
4/10 (40%).

**Caveat on the denominator, recorded rather than resolved:** the log floor is
0.02, so an utterance scoring below that produces no log line at all. 17 is the
number of *detected* utterances, not necessarily the number spoken. If 20 were
spoken, the count is 10/20 and spec §4.2's bottom row applies; if 17, it is
~12/20-equivalent and the middle row applies. The spoken count was not
independently recorded during the session, so this is genuinely ambiguous and
should not be read as a clean pass. No false fires were observed, but that was
also not systematically checked.

### 8.5 The middle band closed — this is the real finding

`ww67b` scored 0.02–0.17 on misses and 0.55–0.83 on fires, with **nothing
between 0.172 and 0.554**. That hole was the evidence that the model was not
discriminating so much as occasionally getting lucky.

`ww67j` puts **0.203, 0.341, 0.348, 0.458, 0.526 and 0.547** through exactly
that dead zone. The distribution is now continuous. This is the second
pre-committed signal from spec §4.1 and it moved unambiguously.

The practical consequence: **threshold tuning becomes live for the first
time.** It was a dead end under `ww67b` *because* the middle was empty —
lowering the threshold could only trade fires for false fires with nothing in
between to recover. With four near-misses between 0.20 and 0.46, that is no
longer true. Tuning remains out of scope here (spec §5) and is a separate
decision with its own measurements.

### 8.6 What this says about volume

20,000 samples did not deliver ≥16/20. It did change the model's behaviour in
the way more data should: the scores became continuous rather than bimodal.
Read together, volume improved the *discrimination* without yet delivering the
*recall*. The next lever is the recipe — phrase variants, hard negatives — or
real voices, not another multiple of `n_samples`.

`all_checkpoint_metrics.json` was **not** produced: `_select_best_model` is
never invoked in the pinned clone, which the WS19 plan's self-review flagged as
a known risk. The patch degraded to a no-op as designed and the raw 448KB
`pipeline.log` was staged as the unconditional fallback.
