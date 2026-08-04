# WS19: improving "hey six seven" wake-word recall

**Date:** 2026-07-29
**Status:** Implemented — retrained at `n_samples=20000` as `ww67j` on
2026-08-04. 10 fires from 17 logged utterances (baseline 4/10), which does
**not** clear §4.1's ≥16/20 bar, but the empty middle band closed
(0.203–0.547 now populated, previously nothing between 0.172 and 0.554).
§4.2's middle row: real improvement on one axis, and threshold tuning becomes
live for the first time. See §8 of
`docs/superpowers/plans/ws18-model-training-findings.md` — including a recorded
caveat that the spoken-utterance denominator was not independently counted.
**Relates to:** WS12 (wake word), WS18 (`docs/superpowers/plans/ws18-model-training-findings.md`)
**Depends on:** PR #3 (`ws18-training-pipeline`) — this builds `colab_full_pipeline_v6.py`
on top of v5, which is not yet on `main`

## Goal

Raise real-world recall of "hey six seven" on the Pixel 7a. The committed model
misses roughly 6 of every 10 utterances; the robot has to be told its name twice.

The wake phrase itself is fixed. This workstream changes how the classifier is
trained, not what it listens for.

---

## 1. Where things stand

`assets/wake_word/hey_67.onnx` is the `ww67d` model — `n_samples=8000`, test
recall 0.297, FP/hour 0.354. It loads and runs correctly on device; the WS18
loading risks (opset 18, `LayerNormalization`, the external-data sidecar) are all
closed. The remaining problem is purely model quality.

On-device confidence logging over one session of 10 attempts:

| Outcome | Confidence range |
|---|---|
| Fired (4) | 0.55 – 0.83 |
| Missed (6) | 0.02 – 0.17 |

**Nothing scored between 0.172 and 0.554.** That empty middle band is why
threshold tuning is not the fix: no attempt landed anywhere that lowering
`_detectionThreshold` from 0.5 would reach. A model that generalises degrades
gradually through the middle. This one is confident or blind, which is the
signature of a model that memorised a narrow set of pronunciations.

### 1.1 What ww67g contributed

`ww67g` was the first run at openWakeWord's documented minimum
(`n_samples=20000`, `steps=20000`; every prior model used 5,000–8,000). It died
the same way `ww67f` did — `Session appears to be lost (404/401)`, a dead Jupyter
kernel behind a runtime the VM listing still reported as alive — 61% of the way
through augmentation (`Computing features 759/1250`). No features were staged and
no model was produced.

It succeeded at one thing, and that thing is what makes this workstream cheap:
**the v5 clip-staging rescue fired correctly and banked the entire generation
stage.**

```
CLIPS_READY 8
TOTAL_BYTES 1539662762 (expect 1539662762)
CLIPS_COMPLETE_AND_VALID
```

1.54 GB across 8 parts, integrity-verified, still present and still streaming
cleanly (`hey_six_seven/positive_train/*.wav`). That is a complete 20,000-sample
generation — the ~50-minute long pole, and the stage that put four previous runs
past the reclaim window — sitting on the local machine.

The staging code had been written after `ww67f` but never exercised. It has now
paid for itself once.

### 1.2 The thing nobody has checked

Every conclusion about this model has been drawn from its outputs. Nobody has
inspected its inputs. If piper rendered the phrase as "hey sixty-seven", or with
almost no speaker variety, then 5,000 → 8,000 → 20,000 samples is twenty thousand
copies of the same mistake — and that explains the bimodal confidence signature at
least as well as "undertrained" does.

The clips are now local, so this check costs no GPU quota. It runs first.

---

## 2. Stage A — clip audit (local, gates everything else)

One streaming pass over `cat clips.part.* | tar xzf -`. No full extraction; no
2 GB of scratch space.

**Machine-checkable.** Member list → file counts per split (expect ~20,000
`positive_train`, ~2,500 `positive_test`). Then a `wave`-module scan over ~400
randomly sampled clips reporting sample rate, duration distribution, and the count
of silent or clipped files. WSL has Python 3.12.3 with no numpy, so the audit uses
only the standard library and installs nothing. A tightly clustered duration
histogram is itself a red flag — real speaker variety spreads it.

**Human-checkable.** 30 of those clips copied to a folder openable in Explorer.
Claude cannot hear audio; this half is the user's. Two questions:

1. Does it say "hey six seven" — not "hey sixty-seven"?
2. Is there genuine variety in voice, speed and prosody, or one voice repeated?

**Gate:**

- **Clips good** → Stage B proceeds. "Undertrained" stands as the diagnosis.
- **Clips wrong or monotonous** → stop. No GPU session is spent. The fix becomes a
  recipe change — `target_phrase` pronunciation variants, plus hard negatives such
  as "six seven" and "hey" — and that is a different workstream with its own
  generation run. A bad audit result is a successful outcome for Stage A.

---

## 3. Stage B — training run, resuming from banked clips

`colab_full_pipeline_v6.py` is v5 with the generation stage replaced by a restore
stage. Everything else — the nine notebook fixes, audio prep, augmentation,
training, the weight-embedding fix — is untouched, because all of it worked in
`ww67g`.

```
setup (~5 min)   ─┐   nine fixes, model downloads
audio prep (~5)   │   audioset + fma backgrounds (augmentation needs these)
                  ├─  upload of the 8 clip parts runs CONCURRENTLY here
restore (~1)     ─┘   cat /content/clips.part.* | tar -C /content/my_custom_model -xzf -
augment (~20)         → FEATURES_READY, watcher stages the .npy files
train (~15)           → EMBED_OK, watcher pulls the embedded .onnx
```

≈45 minutes, against `ww67g`'s ~59 minutes to reach the same point in
augmentation. The upload is largely free because it overlaps the ~10 minutes of
setup and audio prep. This puts the run under the ~60-minute mark where reclaim
has been biting.

**Upload guard.** Measure part 00's throughput before committing to the other
seven. If the implied total for all eight exceeds ~20 minutes, **abort the run
before allocating further GPU time** and report the measured rate. The Drive-mount
alternative is the likely fallback, but it is deliberately not designed here — it
changes the pipeline's auth model and deserves its own decision rather than being
improvised mid-run. Aborting early costs one setup stage; discovering the problem
at minute 35 costs the session.

**Config: exactly one variable changes, and it is already set.** The banked clips
*are* the `ww67g` generation, so the config must remain byte-identical to
`ww67g`'s — same phrase, `n_samples=20000`, `steps=20000`, same backgrounds. That
is the point rather than a limitation: this run is a clean read on the question
WS18 §7 left open ("does `n_samples=20,000` fix recall?"), uncontaminated by a
second simultaneous change.

**One observability addition.** Capture metrics for *every* checkpoint, not just
the one `_select_best_model(max_fp_per_hour=0.5, min_recall=0.20)` returns. The
`ww67b` pair scored 0.390 and 0.335 recall at identical settings, so selection is
noise-dominated and the landscape it chooses from is currently invisible. This
changes nothing about what trains or what ships — it stops a single lucky number
being read as a result.

**What each failure costs now** — the payoff from the staging work:

| Dies during | Cost |
|---|---|
| setup / prep / upload | the upload — the one genuine regression vs. regenerating |
| augmentation | upload + ~20 min (this was `ww67g`; ~25 min instead of ~60) |
| training | ~10 min — features are staged, and re-uploading 116 MB is cheap |
| export | nothing — the embed check catches it locally |

**Operational rules, each one paid for by a lost run:**

1. `colab sessions` first; treat a `[?]` entry as stale, not recoverable (`ww67f`).
2. If `colab new --gpu T4` returns `Service Unavailable`, probe with
   `colab new -s test` and no `--gpu`. A CPU session allocating means GPU quota,
   not an outage — wait out the cooldown instead of retrying. Stop the probe
   session immediately (WS18 §4.3).
3. Start the watcher detached *before* training begins.
4. Do not let the host machine sleep. `powercfg` and `ES_SYSTEM_REQUIRED` only
   block sleep from idle, not a deliberate one; there is no programmatic defence
   (`ww67e`, WS18 §4.1).
5. Do not stop the VM until the model has loaded on the actual Pixel.
   `onnx.load()` succeeding on the VM proves nothing (WS18 §3).
6. Check `adb devices` before the run finishes.

---

## 4. Stage C — verification

Three checks, in order. Only the last one counts.

**Artifact check (local).** Size ≥ 50 KB, expected ~214 KB; no `onnx.data` or
`location` bytes anywhere in the file; `onnx.checker` passes. A ~13 KB classifier
means the external-data regression is back. `watch_and_download.sh` already
asserts all three before the file is allowed near `assets/`.

**Load check (device).** `flutter run`, expecting
`[WakeWord] classifier input=x window=16` and `[WakeWord] available: true`.

**Hand test.** 20 utterances of "hey six seven" at the unchanged
`_detectionThreshold = 0.5` and `_confidenceLogFloor = 0.02`, reading the
confidence log. This is the same method that produced the 4/10 baseline, so the
comparison is honest.

### 4.1 The bar, committed before any result exists

- **Primary — ≥16/20 fire.** Baseline is 4/10.
- **Secondary — the empty middle fills in.** Today misses score 0.02–0.17 and
  fires score 0.55–0.83, with nothing between 0.172 and 0.554. If misses start
  landing in 0.2–0.5, the model learned a gradient. If the gap persists, the model
  has the same pathology no matter how often it happens to fire. This matters more
  than the count.
- **Guard — no false fires** during the session.

### 4.2 Decision rules, also pre-committed

| Result | Meaning and action |
|---|---|
| ≥16/20 **and** gap closes | Both signals. Commit the model, update the WS18 findings doc. WS18 §7's open question is answered. |
| ≥12/20 but not both signals — either 12–15/20, or ≥16/20 with the gap still open | Real improvement on one axis. Commit it either way, and record *which* signal moved. If the gap closed, threshold tuning becomes live for the first time: it was a dead end *because* the middle band was empty, and a populated middle is what makes lowering `_detectionThreshold` meaningful. If the count rose but the gap persists, the model is still confident-or-blind and got luckier rather than better — do not tune the threshold, and treat the next retrain as still unsolved. |
| <12/20 | Volume is not the answer. 20,000 was the documented minimum and it did not land, so the next move is the recipe (phrase variants, hard negatives) or real voices — not more samples. This is a finding, not a failed run. |

### 4.3 The adult-voice caveat

Every on-device number ever recorded for this model came from an adult voice. The
actual users are E (7) and Moo (10), and WS17 §D notes that wake-word models are
weakest on children's voices. A 16/20 adult pass could sit on top of a much worse
number for the two people who matter.

If E or Moo are available, run a second 10-utterance pass with one of them and
record the score separately. It does not gate the commit. But a sharp divergence
between adult and child scores reframes the problem from "undertrained model" to
"wrong training distribution" — better learned now than after a third retrain.

---

## 5. Out of scope

**Any audio capture or retention.** WS17 placed this out of scope deliberately.
The child-voice pass in §4.3 is a live listening test with nothing recorded. If
real recorded positives later become the plan, that decision gets reopened
explicitly on its own terms rather than arriving as a side effect of this
workstream.

**Changing the wake phrase.** Fixed for this workstream.

**On-device pipeline changes**, including threshold tuning. §1 establishes why
they cannot fix the current model. Threshold tuning re-enters scope only under the
middle row of §4.2, after a model whose confidence distribution has a middle.

**Battery and thermal cost of continuous three-model inference.** Flagged
unmeasured since WS12; still unmeasured, and still not this workstream.

---

## 6. Open questions carried forward

- Does `n_samples=20,000` fix recall? This workstream exists to answer it.
- Are the kids' voices a distinct failure mode? §4.3 takes the first measurement.
- Would real recorded positives help, and at what privacy cost? Deferred; see §5.
