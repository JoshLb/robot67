# WS19 Wake-Word Recall Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Retrain the `hey_67` wake-word classifier at `n_samples=20000` by resuming from the clips `ww67g` already generated, and verify on-device recall against a pre-committed bar.

**Architecture:** `colab_full_pipeline_v6.py` is `v5.py` with exactly two changes — the ~50-minute generation stage is replaced by a ~1-minute restore from 1.54 GB of locally banked clip parts, and `train.py` is patched to dump metrics for *every* candidate checkpoint rather than only the selected one. Everything else (nine notebook fixes, audio prep, augmentation, training, weight embedding) is byte-identical to v5, because all of it ran clean in `ww67g`. The clip parts upload concurrently with setup/audio-prep, so the run lands at ~45 minutes — under the ~60-minute mark where free-tier reclaim starts biting.

**Tech Stack:** Python 3.12 (stdlib-only for local tests), bash, Colab CLI (`~/.local/bin/colab`, WSL-only), openWakeWord (dscripka fork), PyTorch 2.9 → ONNX, Flutter/Dart on-device.

## Global Constraints

- **Spec:** `docs/superpowers/specs/2026-07-29-ws19-wake-word-recall-design.md`. Every requirement below is traceable to it.
- **Config must stay byte-identical to `ww67g`:** `target_phrase = ["hey six seven"]`, `n_samples = 20000`, `n_samples_val = 2500`, `steps = 20000`, `background_paths = ["./audioset_16k", "./fma"]`. The banked clips *are* the `ww67g` generation; changing config makes the run uninterpretable. This is the point, not a limitation.
- **Exactly one variable changes across this whole workstream, and it is already set.** Do not "improve" hyperparameters mid-run.
- **Banked clips live at `C:\Users\joshu\ww67-clips\`** (WSL: `/mnt/c/Users/joshu/ww67-clips`). 8 parts, `clips.part.00`–`clips.part.07`, **total exactly 1,539,662,762 bytes**. Verified 2026-07-31. Do not delete until Stage C passes.
- **Session name:** `ww67h`. Never reuse `ww67g` or earlier.
- **Local tests are stdlib-only** — WSL has Python 3.12.3 with no numpy and no pytest. Use `python3 -m unittest`.
- **Detection constants stay untouched:** `_detectionThreshold = 0.5`, `_confidenceLogFloor = 0.02`. Threshold tuning is out of scope (spec §5) and only re-enters under the middle row of spec §4.2.
- **Out of scope:** any audio capture or retention; changing the wake phrase; on-device pipeline changes; battery/thermal measurement.
- **Operational rules, each paid for by a lost run** (spec §3):
  1. `colab sessions` first, every time. A `[?]` entry is stale, not recoverable.
  2. If `colab new --gpu T4` returns `Service Unavailable`, probe with `colab new -s test` (no `--gpu`). A CPU session allocating means GPU quota, not an outage — wait out the cooldown, do not retry in a loop. Stop the probe session immediately.
  3. Start the watcher detached *before* training begins.
  4. Do not let the host machine sleep. There is no programmatic defence — leave it alone.
  5. Do not stop the VM until the model has loaded on the actual Pixel. `onnx.load()` on the VM proves nothing.
  6. Check `adb devices` before the run finishes.

## File Structure

| File | Responsibility |
|---|---|
| `tools/wake_word_training/colab_full_pipeline_v6.py` | **Create.** The whole VM-side pipeline as importable constants + a `main()` under a `__main__` guard. Self-contained because `colab exec -f` ships exactly one file. |
| `tools/wake_word_training/upload_clips.sh` | **Create.** Uploads the 8 parts with the spec's throughput guard; writes the `/content/.clips_uploaded` sentinel last. |
| `tools/wake_word_training/watch_and_download.sh` | **Modify.** Parameterise the hardcoded `SESS=ww67g` and the dead scratchpad path; drop clip staging (we already have clips); add pipeline-log staging. |
| `tools/wake_word_training/tests/test_pipeline_v6.py` | **Create.** stdlib `unittest` over the pipeline's text — config invariants, stage ordering, and a real execution test of the metrics patch against a fixture. |
| `docs/superpowers/plans/ws18-model-training-findings.md` | **Modify.** Record the result under spec §4.2's decision table. |

**Why v6 gets a `__main__` guard when v5 did not:** v5 writes files and launches a subprocess at module import, so it cannot be imported by a test. v6 moves all side effects into `main()`. `colab exec -f` still runs it as `__main__`, so VM behaviour is unchanged — this exists purely to make Tasks 1–3 testable.

---

### Task 1: v6 skeleton — importable constants, config invariants locked

**Files:**
- Create: `tools/wake_word_training/colab_full_pipeline_v6.py`
- Create: `tools/wake_word_training/tests/test_pipeline_v6.py`

**Interfaces:**
- Produces: module-level constants `SHIM`, `AUDIO_PREP`, `CONFIG`, `EMBED`, `METRICS_PATCH`, `PIPELINE` (all `str`); `FILES: dict[str, str]` mapping VM path → source; `main() -> None`.
- Consumes: nothing.

- [x] **Step 1: Write the failing test**

Create `tools/wake_word_training/tests/test_pipeline_v6.py`:

```python
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import colab_full_pipeline_v6 as v6


class TestImportIsSideEffectFree(unittest.TestCase):
    def test_module_imports_without_touching_content(self):
        # If import wrote to /content or launched a subprocess, we would not
        # get here on a dev machine. Guard the invariant explicitly.
        self.assertFalse(os.path.exists("/content/pipeline.sh"))

    def test_exposes_file_map(self):
        self.assertIn("/content/pipeline.sh", v6.FILES)
        self.assertIn("/content/write_config.py", v6.FILES)
        self.assertIn("/content/embed_weights.py", v6.FILES)
        self.assertIn("/content/patch_metrics.py", v6.FILES)
        self.assertIn("/content/audio_prep.py", v6.FILES)
        self.assertIn("/content/torchaudio_compat_shim.py", v6.FILES)


class TestConfigInvariants(unittest.TestCase):
    """The banked clips ARE the ww67g generation. Config must not drift."""

    def test_ww67g_config_is_byte_identical(self):
        self.assertIn('c["target_phrase"] = ["hey six seven"]', v6.CONFIG)
        self.assertIn('c["n_samples"] = 20000', v6.CONFIG)
        self.assertIn('c["n_samples_val"] = 2500', v6.CONFIG)
        self.assertIn('c["steps"] = 20000', v6.CONFIG)
        self.assertIn('c["background_paths"] = ["./audioset_16k", "./fma"]',
                      v6.CONFIG)
        self.assertIn('c["model_name"] = "hey_six_seven"', v6.CONFIG)

    def test_uses_dscripka_piper_fork(self):
        # FIX 3: train.py imports generate_samples, which only exists in the
        # dscripka fork. rhasspy's package layout does not have it at root.
        self.assertIn("piper-sample-generator-dscripka", v6.CONFIG)


if __name__ == "__main__":
    unittest.main()
```

- [x] **Step 2: Run test to verify it fails**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest discover -s tests -v
```

Expected: FAIL with `ModuleNotFoundError: No module named 'colab_full_pipeline_v6'`.

- [x] **Step 3: Write minimal implementation**

Create `tools/wake_word_training/colab_full_pipeline_v6.py`. Copy `SHIM`, `AUDIO_PREP`, `CONFIG`, and `EMBED` **verbatim** from `colab_full_pipeline_v5.py` (lines 26–55, 60–123, 128–156, 165–209 respectively) — they are unchanged. Then wrap the module in this structure:

```python
# @title One-shot wake-word training pipeline v6 (restore-from-banked-clips)
#
# v6 changes over colab_full_pipeline_v5.py — exactly two:
#   RESTORE  - the ~50 min generation stage is gone. The clips it produced were
#              banked by v5's staging rescue during ww67g (1,539,662,762 bytes,
#              integrity-verified) and are uploaded instead. ~45 min end to end
#              against ww67g's ~59 min just to reach augmentation.
#   METRICS  - dump metrics for EVERY candidate checkpoint, not only the one
#              _select_best_model returns. ww67b scored 0.390 and 0.335 recall
#              at identical settings, so selection is noise-dominated and the
#              landscape it picks from is currently invisible. Observability
#              only: it changes nothing about what trains or what ships.
#
# Config is deliberately byte-identical to ww67g's. The banked clips ARE that
# generation, so this is a clean read on WS18 §7's open question — "does
# n_samples=20,000 fix recall?" — uncontaminated by a second change.
#
# Launch with:
#   colab exec -s ww67h --timeout 200 -f colab_full_pipeline_v6.py
# then poll /content/logs/pipeline.log for the PIPELINE_* markers.
import os
import subprocess

SHIM = r'''
...verbatim from v5 lines 26-55...
'''

AUDIO_PREP = r'''
...verbatim from v5 lines 60-123...
'''

CONFIG = r'''
...verbatim from v5 lines 128-156...
'''

METRICS_PATCH = r'''
print("METRICS_PATCH_SKIPPED applied=0")
'''

EMBED = r'''
...verbatim from v5 lines 165-209...
'''

PIPELINE = r"""
echo PIPELINE_ALL_DONE
"""

FILES = {
    "/content/torchaudio_compat_shim.py": SHIM,
    "/content/audio_prep.py": AUDIO_PREP,
    "/content/write_config.py": CONFIG,
    "/content/patch_metrics.py": METRICS_PATCH,
    "/content/embed_weights.py": EMBED,
    "/content/pipeline.sh": PIPELINE,
}


def main():
    os.makedirs("/content/logs", exist_ok=True)
    for path, source in FILES.items():
        with open(path, "w") as f:
            f.write(source)
    subprocess.run(
        [
            "bash",
            "-c",
            "setsid nohup bash /content/pipeline.sh > /content/logs/pipeline.log "
            "2>&1 < /dev/null & echo launched pid=$!",
        ],
        check=True,
    )
    print("full pipeline v6 launched -> /content/logs/pipeline.log")


if __name__ == "__main__":
    main()
```

`METRICS_PATCH` and `PIPELINE` are stubs here; Tasks 2 and 3 fill them in.

- [x] **Step 4: Run test to verify it passes**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest discover -s tests -v
```

Expected: PASS, 4 tests.

- [x] **Step 5: Commit**

```bash
git add tools/wake_word_training/colab_full_pipeline_v6.py tools/wake_word_training/tests/test_pipeline_v6.py
git commit -m "feat(ws19): v6 pipeline skeleton, importable and config-locked

Config assertions pin the run to ww67g's exact settings — the banked clips
are that generation, so any drift makes the result uninterpretable."
```

---

### Task 2: All-checkpoint metrics patch

**Files:**
- Modify: `tools/wake_word_training/colab_full_pipeline_v6.py` (the `METRICS_PATCH` constant)
- Modify: `tools/wake_word_training/tests/test_pipeline_v6.py` (append)

**Interfaces:**
- Consumes: `v6.METRICS_PATCH` (`str`) from Task 1.
- Produces: on the VM, `/content/my_custom_model/all_checkpoint_metrics.json` and stdout markers `METRICS_PATCH_OK` / `METRICS_PATCH_SKIPPED` / `METRICS_PATCH_REVERTED` / `METRICS_PATCH_ALREADY_APPLIED`, plus `ALL_CHECKPOINT_METRICS candidates=N` and one `CHECKPOINT {json}` line per candidate.

**Design note — why this degrades instead of failing.** `_select_best_model` is a method on `class Model(nn.Module)` in `openwakeword/train.py`, and the upstream clone is `--depth 1` off `main`, so its exact text is not pinned. The patch therefore anchors on the `def` line, verifies exactly one insertion, and **byte-restores the original and exits 0** if anything is off. This is observability; it must never be able to cost a run.

- [x] **Step 1: Write the failing test**

Append to `tools/wake_word_training/tests/test_pipeline_v6.py`:

```python
import json
import tempfile
import textwrap


FIXTURE_SINGLE_LINE = textwrap.dedent('''\
    import numpy as np


    class Model:
        def __init__(self):
            self.best_model_scores = [{"val_recall": 0.31, "val_fp_per_hr": 0.2}]
            self.history = {"val_recall": [0.1, 0.31]}

        def _select_best_model(self, fp_data, val_set_hrs=11.3):
            """Pick a checkpoint."""
            return self.best_model_scores[0]
    ''')

FIXTURE_MULTI_LINE = textwrap.dedent('''\
    class Model:
        def __init__(self):
            self.best_model_scores = []
            self.history = {}

        def _select_best_model(self, false_positive_validate_data,
                               val_set_hrs=11.3,
                               max_fp_per_hour=0.5,
                               min_recall=0.20):
            return None
    ''')

FIXTURE_NO_METHOD = textwrap.dedent('''\
    class Model:
        def train_model(self):
            return 1
    ''')

# Module-level (not class-nested) def with a 4-space-indented body. DUMP is
# always inserted at 8 spaces; here that leaves the following "return" at 4
# spaces, which does not match any enclosing indentation level, so
# py_compile raises IndentationError and the revert path must fire.
FIXTURE_MODULE_LEVEL_BAD_INDENT = textwrap.dedent('''\
    def _select_best_model(self, x):
        return x
    ''')


def run_patch(train_src, out_json):
    """Execute METRICS_PATCH against a fixture, returning (stdout, file text)."""
    import contextlib
    import io

    tmp = tempfile.NamedTemporaryFile("w", suffix=".py", delete=False)
    tmp.write(train_src)
    tmp.close()

    src = v6.METRICS_PATCH
    src = src.replace("/content/openwakeword/openwakeword/train.py", tmp.name)
    src = src.replace("/content/my_custom_model/all_checkpoint_metrics.json",
                      out_json)
    src = src.replace('"/content/my_custom_model"',
                      '"%s"' % os.path.dirname(out_json))

    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        try:
            exec(compile(src, "metrics_patch", "exec"), {"__name__": "__main__"})
        except SystemExit:
            pass
    return buf.getvalue(), open(tmp.name).read(), tmp.name


class TestMetricsPatch(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.out = os.path.join(self.dir, "all_checkpoint_metrics.json")

    def test_patches_single_line_signature(self):
        out, patched, _ = run_patch(FIXTURE_SINGLE_LINE, self.out)
        self.assertIn("METRICS_PATCH_OK", out)
        self.assertIn("WS19_ALL_CHECKPOINT_METRICS", patched)

    def test_patched_module_still_compiles_and_dumps(self):
        _, patched, path = run_patch(FIXTURE_SINGLE_LINE, self.out)
        ns = {}
        exec(compile(patched, path, "exec"), ns)
        ns["Model"]()._select_best_model(None)
        with open(self.out) as f:
            data = json.load(f)
        self.assertEqual(data["best_model_scores"][0]["val_recall"], 0.31)
        self.assertEqual(data["history"]["val_recall"], [0.1, 0.31])

    def test_handles_multi_line_signature(self):
        out, patched, path = run_patch(FIXTURE_MULTI_LINE, self.out)
        self.assertIn("METRICS_PATCH_OK", out)
        # The insert must land AFTER the closing "):" of the signature,
        # otherwise the file will not compile.
        compile(patched, path, "exec")

    def test_skips_cleanly_when_method_absent(self):
        out, patched, _ = run_patch(FIXTURE_NO_METHOD, self.out)
        self.assertIn("METRICS_PATCH_SKIPPED", out)
        self.assertEqual(patched, FIXTURE_NO_METHOD)

    def test_second_application_is_a_noop(self):
        tmp = tempfile.NamedTemporaryFile("w", suffix=".py", delete=False)
        tmp.write(FIXTURE_SINGLE_LINE)
        tmp.close()

        def apply():
            import contextlib
            import io
            src = v6.METRICS_PATCH.replace(
                "/content/openwakeword/openwakeword/train.py", tmp.name)
            src = src.replace(
                "/content/my_custom_model/all_checkpoint_metrics.json", self.out)
            src = src.replace('"/content/my_custom_model"', '"%s"' % self.dir)
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                try:
                    exec(compile(src, "p", "exec"), {"__name__": "__main__"})
                except SystemExit:
                    pass
            return buf.getvalue()

        apply()
        first = open(tmp.name).read()
        out = apply()
        self.assertIn("METRICS_PATCH_ALREADY_APPLIED", out)
        self.assertEqual(open(tmp.name).read(), first)

    def test_missing_train_file_exits_cleanly(self):
        import contextlib
        import io

        missing = os.path.join(self.dir, "does_not_exist.py")
        src = v6.METRICS_PATCH.replace(
            "/content/openwakeword/openwakeword/train.py", missing)
        src = src.replace(
            "/content/my_custom_model/all_checkpoint_metrics.json", self.out)
        src = src.replace('"/content/my_custom_model"', '"%s"' % self.dir)

        buf = io.StringIO()
        raised = None
        with contextlib.redirect_stdout(buf):
            try:
                exec(compile(src, "metrics_patch", "exec"), {"__name__": "__main__"})
            except SystemExit:
                pass
            except Exception as e:  # pragma: no cover - failure path under test
                raised = e

        self.assertIsNone(
            raised, "METRICS_PATCH raised instead of exiting 0: %r" % (raised,))
        self.assertIn("METRICS_PATCH_SKIPPED", buf.getvalue())

    def test_compile_failure_reverts_file_byte_for_byte(self):
        out, patched, _ = run_patch(FIXTURE_MODULE_LEVEL_BAD_INDENT, self.out)
        self.assertIn("METRICS_PATCH_REVERTED", out)
        self.assertEqual(patched, FIXTURE_MODULE_LEVEL_BAD_INDENT)
```

- [x] **Step 2: Run test to verify it fails**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest tests.test_pipeline_v6.TestMetricsPatch -v
```

Expected: FAIL — the stub prints `METRICS_PATCH_SKIPPED` unconditionally, so `test_patches_single_line_signature` fails on the missing `METRICS_PATCH_OK`.

- [x] **Step 3: Write minimal implementation**

Replace the `METRICS_PATCH` stub in `colab_full_pipeline_v6.py` with:

```python
# --------------------------------------------------- all-checkpoint metrics
# _select_best_model(max_fp_per_hour=0.5, min_recall=0.20) returns ONE
# checkpoint, and that bar is permissive enough that which one wins is
# substantially luck — ww67b produced 0.390 and 0.335 recall at identical
# settings. Dump the whole candidate set so a single lucky number cannot be
# read as a result.
#
# The upstream clone is --depth 1 off main, so train.py's exact text is not
# pinned. Anchor on the def line, require exactly one insertion, and restore
# the original byte-for-byte on any doubt. This is observability; it must
# never be able to cost a run.
METRICS_PATCH = r'''
import os
import py_compile
import shutil

TRAIN = "/content/openwakeword/openwakeword/train.py"
BACKUP = TRAIN + ".ws19.bak"
MARKER = "# WS19_ALL_CHECKPOINT_METRICS"
OUTJSON = "/content/my_custom_model/all_checkpoint_metrics.json"

DUMP = "\n".join([
    "        " + MARKER,
    "        try:",
    "            import json as _j, os as _os",
    '            _os.makedirs("/content/my_custom_model", exist_ok=True)',
    '            _rows = [dict(_r) for _r in getattr(self, "best_model_scores", [])]',
    '            _hist = dict(getattr(self, "history", {}))',
    "            _hist = {_k: list(_v) for _k, _v in _hist.items()}",
    '            with open("' + OUTJSON + '", "w") as _f:',
    '                _j.dump({"best_model_scores": _rows, "history": _hist},',
    "                        _f, default=str)",
    '            print("ALL_CHECKPOINT_METRICS candidates=%d" % len(_rows), flush=True)',
    "            for _r in _rows:",
    '                print("CHECKPOINT " + _j.dumps(_r, default=str), flush=True)',
    "        except Exception as _e:",
    '            print("ALL_CHECKPOINT_METRICS_FAILED %r" % (_e,), flush=True)',
])

try:
    with open(TRAIN) as _f:
        src = _f.read()
except Exception as _e:
    print("METRICS_PATCH_SKIPPED cannot_read_train %r (observability only, run continues)"
          % (_e,))
    raise SystemExit(0)

if MARKER in src:
    print("METRICS_PATCH_ALREADY_APPLIED")
    raise SystemExit(0)

lines = src.split("\n")
out = []
i = 0
applied = 0
while i < len(lines):
    out.append(lines[i])
    if lines[i].lstrip().startswith("def _select_best_model(self"):
        # The signature may wrap over several lines; walk to its closing "):"
        # so the insert lands in the body, not inside the parameter list.
        while i < len(lines) - 1 and not lines[i].rstrip().endswith("):"):
            i += 1
            out.append(lines[i])
        out.append(DUMP)
        applied += 1
    i += 1

if applied != 1:
    print("METRICS_PATCH_SKIPPED applied=%d (observability only, run continues)"
          % applied)
    raise SystemExit(0)

try:
    shutil.copyfile(TRAIN, BACKUP)
    with open(TRAIN, "w") as _f:
        _f.write("\n".join(out))
    py_compile.compile(TRAIN, doraise=True)
except Exception as _e:
    if os.path.exists(BACKUP):
        try:
            shutil.copyfile(BACKUP, TRAIN)
        except Exception:
            pass
    print("METRICS_PATCH_REVERTED %r" % (_e,))
    raise SystemExit(0)

print("METRICS_PATCH_OK")
'''
```

- [x] **Step 4: Run test to verify it passes**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest discover -s tests -v
```

Expected: PASS, 9 tests.

- [x] **Step 5: Commit**

```bash
git add tools/wake_word_training/colab_full_pipeline_v6.py tools/wake_word_training/tests/test_pipeline_v6.py
git commit -m "feat(ws19): dump metrics for every candidate checkpoint

Selection is noise-dominated (ww67b: 0.390 vs 0.335 at identical settings)
and the landscape it chooses from is invisible. Patch degrades to a no-op
and restores train.py byte-for-byte if the anchor does not match exactly."
```

---

### Task 3: Pipeline body — restore replaces generation

**Files:**
- Modify: `tools/wake_word_training/colab_full_pipeline_v6.py` (the `PIPELINE` constant)
- Modify: `tools/wake_word_training/tests/test_pipeline_v6.py` (append)

**Interfaces:**
- Consumes: `v6.PIPELINE` (`str`) from Task 1; the `/content/.clips_uploaded` sentinel written by Task 4.
- Produces: log markers consumed by Task 5's watcher — `PIPELINE_SETUP_DONE`, `AUDIO_PREP_DONE`, `CLIPS_RESTORED`, `PIPELINE_AUGMENT_DONE`, `FEATURES_READY`, `PIPELINE_TRAIN_DONE`, `EMBED_OK`, `PIPELINE_ALL_DONE`.

- [x] **Step 1: Write the failing test**

Append to `tools/wake_word_training/tests/test_pipeline_v6.py`:

```python
CLIP_BYTES = 1539662762


class TestPipelineRestoreStage(unittest.TestCase):
    def test_generation_stage_is_gone(self):
        # The whole point of v6: do not regenerate what ww67g already made.
        self.assertNotIn("--generate_clips", v6.PIPELINE)

    def test_does_not_restage_clips(self):
        # v5 tarred+split the clips after generation. We already hold them.
        self.assertNotIn("split -b 200M", v6.PIPELINE)

    def test_restores_from_uploaded_parts(self):
        self.assertIn(
            "cat /content/clips.part.* | tar -C /content/my_custom_model -xzf -",
            v6.PIPELINE)

    def test_waits_for_upload_sentinel_before_restoring(self):
        # Upload runs concurrently with setup/prep, so the pipeline must block
        # on the sentinel rather than race the uploader. Assert on the actual
        # test that gates the wait loop, not merely the sentinel path's first
        # textual occurrence (which is the explanatory comment above it).
        wait = v6.PIPELINE.index("[ -f /content/.clips_uploaded ]")
        restore = v6.PIPELINE.index("cat /content/clips.part.*")
        self.assertLess(wait, restore)

    def test_byte_total_mismatch_aborts_before_unpack(self):
        # A truncated upload must fail loudly here, not silently train on
        # half the corpus. Assert the comparison itself exists, precedes the
        # unpack, and that a mismatch exits non-zero -- not merely that the
        # byte count appears somewhere in the script.
        guard = v6.PIPELINE.index('[ "$TOTAL" -ne 1539662762 ]')
        self.assertLess(guard,
                        v6.PIPELINE.index("tar -C /content/my_custom_model -xzf -"))
        self.assertIn("exit 10", v6.PIPELINE)

    def test_unpack_failure_is_not_discarded(self):
        # tar's exit status is the only content-integrity check on the VM
        # (the byte-total check only verifies length). It must be captured
        # into a variable and checked, not printed via a bare $? and dropped
        # -- otherwise a mid-archive extraction failure still reaches
        # CLIPS_RESTORED and augments a truncated corpus.
        capture = v6.PIPELINE.index("UNPACK_RC=$?")
        restore_line = v6.PIPELINE.index('echo "RESTORE_UNPACK rc=$UNPACK_RC"')
        guard = v6.PIPELINE.index('[ "$UNPACK_RC" -ne 0 ]')
        restored = v6.PIPELINE.index("CLIPS_RESTORED")
        self.assertLess(capture, restore_line)
        self.assertLess(restore_line, guard)
        self.assertLess(guard, restored)
        self.assertIn("exit 12", v6.PIPELINE)

    def test_stage_ordering(self):
        order = ["PIPELINE_SETUP_DONE", "audio_prep.py", "write_config.py",
                 "patch_metrics.py", "CLIPS_RESTORED", "--augment_clips",
                 "FEATURES_READY", "--train_model", "embed_weights.py"]
        positions = [v6.PIPELINE.index(marker) for marker in order]
        self.assertEqual(positions, sorted(positions))

    def test_metrics_patch_runs_after_editable_install(self):
        # pip install -e must land first or the patch edits a file that is
        # then shadowed by the installed copy.
        self.assertLess(v6.PIPELINE.index("pip install -q -e ./openwakeword"),
                        v6.PIPELINE.index("patch_metrics.py"))

    def test_retains_v5_fixes(self):
        for fix in ["onnxscript", "OWW_COMPAT_SHIM", "weights_only=False",
                    "espeak-ng", "numpy==2.0.2",
                    "piper-sample-generator-dscripka"]:
            self.assertIn(fix, v6.PIPELINE, "lost v5 fix: %s" % fix)
```

- [x] **Step 2: Run test to verify it fails**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest tests.test_pipeline_v6.TestPipelineRestoreStage -v
```

Expected: FAIL — the stub `PIPELINE` is `echo PIPELINE_ALL_DONE`, so `test_restores_from_uploaded_parts` fails on the missing restore command.

- [x] **Step 3: Write minimal implementation**

Replace the `PIPELINE` stub. Take `v5.py` lines 214–329 verbatim, then make exactly these edits:

1. **Delete** the generation line and its marker (v5 lines 281–282):
   ```bash
   $PY $T --training_config my_model.yaml --generate_clips
   echo "PIPELINE_GENERATE_DONE rc=$?"
   ```
2. **Delete** the v5 clip-staging block (v5 lines 284–301, `rm -f /content/clips.part.*` through `echo "CLIPS_READY ..."`).
3. **Insert** the metrics patch call immediately after `$PY /content/write_config.py`:
   ```bash
   # Observability only — see METRICS_PATCH. Exits 0 even when it declines to
   # patch, so it can never cost a run.
   $PY /content/patch_metrics.py
   ```
4. **Insert** the wait-and-restore block where generation used to be:

```bash
# ---------------------------------------------------------------------------
# v6 RESTORE - generation is gone.
#
# ww67g generated these clips and then died 61% into augmentation. v5's
# staging rescue banked them: 1,539,662,762 bytes across 8 parts,
# integrity-verified. Uploading them costs ~1 min of pipeline time against
# ~50 min to regenerate, and the upload itself overlaps setup + audio prep.
#
# The uploader writes /content/.clips_uploaded LAST, so waiting on that
# sentinel is what makes the concurrency safe.
# ---------------------------------------------------------------------------
echo "WAITING_FOR_CLIPS"
for i in $(seq 1 120); do
  [ -f /content/.clips_uploaded ] && break
  sleep 15
done
if [ ! -f /content/.clips_uploaded ]; then
  echo "CLIPS_UPLOAD_TIMEOUT after 30 min"
  exit 9
fi

TOTAL=$(cat /content/clips.part.* | wc -c)
echo "RESTORE_INPUT_BYTES $TOTAL (expect 1539662762)"
case "$TOTAL" in ''|*[!0-9]*) echo "CLIPS_BYTES_UNREADABLE got=[$TOTAL]"; exit 10;; esac
if [ "$TOTAL" -ne 1539662762 ]; then
  echo "CLIPS_BYTES_MISMATCH got=$TOTAL want=1539662762"
  exit 10
fi

mkdir -p /content/my_custom_model
cat /content/clips.part.* | tar -C /content/my_custom_model -xzf -
UNPACK_RC=$?
echo "RESTORE_UNPACK rc=$UNPACK_RC"
if [ "$UNPACK_RC" -ne 0 ]; then
  echo "CLIPS_UNPACK_FAILED rc=$UNPACK_RC"
  exit 12
fi

for d in positive_train positive_test negative_train negative_test; do
  n=$(ls /content/my_custom_model/hey_six_seven/$d 2>/dev/null | wc -l)
  echo "SPLIT $d $n"
done
NPOS=$(ls /content/my_custom_model/hey_six_seven/positive_train 2>/dev/null | wc -l)
if [ "$NPOS" -lt 19000 ]; then
  echo "RESTORE_TOO_FEW_POSITIVES $NPOS"
  exit 11
fi
echo "CLIPS_RESTORED"
```

Everything else — the background `.npy` fetch, the nine fixes, `--augment_clips`, `FEATURES_READY`, `--train_model`, `embed_weights.py`, `PIPELINE_ALL_DONE` — stays exactly as v5 had it.

- [x] **Step 4: Run test to verify it passes**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest discover -s tests -v
```

Expected: PASS, 17 tests.

- [x] **Step 5: Verify the generated shell script is syntactically valid**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -c "import colab_full_pipeline_v6 as v6; open('/tmp/p.sh','w').write(v6.PIPELINE)"
bash -n /tmp/p.sh && echo SHELL_SYNTAX_OK
```

Expected: `SHELL_SYNTAX_OK`.

- [x] **Step 6: Commit**

```bash
git add tools/wake_word_training/colab_full_pipeline_v6.py tools/wake_word_training/tests/test_pipeline_v6.py
git commit -m "feat(ws19): restore banked clips instead of regenerating

Replaces the ~50 min generation stage with a ~1 min restore from the 8
parts ww67g banked. Asserts the exact 1,539,662,762 byte total and a
>=19000 positive_train count before augmentation touches anything."
```

---

### Task 4: Clip uploader with the throughput guard

**Files:**
- Create: `tools/wake_word_training/upload_clips.sh`
- Modify: `tools/wake_word_training/tests/test_pipeline_v6.py` (append)

**Interfaces:**
- Consumes: env `SESS` (default `ww67h`), `CLIPDIR` (default `/mnt/c/Users/joshu/ww67-clips`), `MAX_TOTAL_SECONDS` (default `1200`), `DRY_RUN` (default empty).
- Produces: `/content/clips.part.00`–`07` and `/content/.clips_uploaded` on the VM; exit 3 on guard abort.

**Why the guard exists (spec §3):** measure part 00's real throughput before committing to the other seven. If the projected total exceeds ~20 minutes, abort *before* allocating further GPU time. Aborting early costs one setup stage; discovering it at minute 35 costs the session. The Drive-mount fallback is deliberately **not** implemented here — it changes the pipeline's auth model and deserves its own decision rather than being improvised mid-run.

- [x] **Step 1: Write the failing test**

Append to `tools/wake_word_training/tests/test_pipeline_v6.py`:

```python
import shutil
import subprocess

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
UPLOADER = os.path.join(HERE, "upload_clips.sh")

# The one machine this has been verified against; tests that need the real
# 1.5GB corpus skip (not fail) elsewhere. See make_sparse_clipdir() below for
# the hermetic equivalent every other checkout actually runs.
REAL_CLIPDIR = "/mnt/c/Users/joshu/ww67-clips"

# Mirrors the real banked clips' sizes exactly (parts 00-06 at 200MiB,
# part 07 at the remainder) so the guard's byte-total check and the
# projection arithmetic exercise the real numbers without the real bytes.
PART_SIZES = [209715200] * 7 + [71656362]
FIXTURE_TOTAL_BYTES = sum(PART_SIZES)  # 1539662762 == EXPECT_BYTES in the script


def make_sparse_clipdir():
    """Build a temp dir of 8 sparse clips.part.NN files summing to exactly
    EXPECT_BYTES. `truncate -s` creates them as holes, not real allocated
    bytes, so this costs no meaningful disk regardless of the 1.5GB logical
    size, while `cat | wc -c` and `stat -c %s` still see the real sizes."""
    d = tempfile.mkdtemp()
    for i, size in enumerate(PART_SIZES):
        path = os.path.join(d, "clips.part.%02d" % i)
        subprocess.run(["truncate", "-s", str(size), path], check=True)
    return d


def make_stub_colab():
    """A fake $COLAB binary that succeeds instantly for any invocation, so a
    non-DRY_RUN run can complete end to end without real network access or a
    real Colab session. Used to prove FAKE_PART0_SECONDS has zero effect
    outside DRY_RUN: instant success means the guard's real wall-clock
    ELAPSED is ~0-1s no matter what FAKE_PART0_SECONDS claims."""
    fd, path = tempfile.mkstemp()
    os.close(fd)
    with open(path, "w") as f:
        f.write("#!/bin/bash\nexit 0\n")
    os.chmod(path, 0o755)
    return path


class TestUploader(unittest.TestCase):
    def test_script_exists_and_is_valid_bash(self):
        self.assertTrue(os.path.exists(UPLOADER))
        subprocess.run(["bash", "-n", UPLOADER], check=True)

    @unittest.skipUnless(os.path.isdir(REAL_CLIPDIR),
                          "real banked clips not present on this machine")
    def test_dry_run_aborts_when_projection_exceeds_limit(self):
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_PART0_SECONDS="300",   # 300s for 200MB of 1.54GB
                   CLIPDIR=REAL_CLIPDIR,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertIn("UPLOAD_GUARD_ABORT", r.stdout)
        self.assertEqual(r.returncode, 3)

    @unittest.skipUnless(os.path.isdir(REAL_CLIPDIR),
                          "real banked clips not present on this machine")
    def test_dry_run_proceeds_when_projection_is_within_limit(self):
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_PART0_SECONDS="60",
                   CLIPDIR=REAL_CLIPDIR,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertIn("UPLOAD_COMPLETE (DRY RUN)", r.stdout)
        self.assertEqual(r.returncode, 0)

    def test_hermetic_guard_aborts_when_projection_exceeds_limit(self):
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_PART0_SECONDS="300",
                   CLIPDIR=d,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        # 300s for the first 209715200-byte part, projected across
        # FIXTURE_TOTAL_BYTES: 300 * 1539662762 // 209715200 == 2202s.
        self.assertIn(
            "UPLOAD_GUARD part0=300s projected_total=2202s limit=1200s",
            r.stdout)
        self.assertIn("UPLOAD_GUARD_ABORT", r.stdout)
        self.assertEqual(r.returncode, 3)

    def test_hermetic_guard_proceeds_when_projection_is_within_limit(self):
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_PART0_SECONDS="60",
                   CLIPDIR=d,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        # 60 * 1539662762 // 209715200 == 440s.
        self.assertIn(
            "UPLOAD_GUARD part0=60s projected_total=440s limit=1200s",
            r.stdout)
        self.assertIn("UPLOAD_COMPLETE (DRY RUN)", r.stdout)
        self.assertEqual(r.returncode, 0)

    def test_mid_loop_failure_yields_no_sentinel(self):
        # A part fails partway through: the sentinel must never be written.
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_PART0_SECONDS="60",
                   FAKE_FAIL_ON="clips.part.03",
                   CLIPDIR=d,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertIn("UPLOAD_FAILED clips.part.03", r.stdout)
        self.assertEqual(r.returncode, 2)
        self.assertNotIn(".clips_uploaded", r.stdout)

    def test_sentinel_uploaded_last_by_execution_order(self):
        # Execution order, not source order: the sentinel's own upload call
        # must be the LAST "would upload" line to appear, after all eight
        # parts, regardless of how the script's source text is arranged.
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_PART0_SECONDS="60",
                   CLIPDIR=d,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0)
        upload_lines = [line for line in r.stdout.splitlines()
                        if "would upload" in line]
        self.assertEqual(len(upload_lines), 9)  # 8 parts + sentinel
        self.assertIn(".clips_uploaded", upload_lines[-1])
        for line in upload_lines[:-1]:
            self.assertNotIn(".clips_uploaded", line)

    def test_fake_part0_seconds_is_gated_behind_dry_run(self):
        # An operator who exported FAKE_PART0_SECONDS once (e.g. copy-pasting
        # a test invocation) and then runs the real uploader in the same
        # shell must NOT get a silently-substituted guard measurement -- that
        # is the guard failing open on the one real measurement it exists to
        # make. A stub $COLAB that succeeds instantly lets a non-DRY_RUN run
        # complete without real network access; FAKE_PART0_SECONDS is set to
        # 9999s, which would blow MAX_TOTAL_SECONDS if it leaked through. If
        # the gate holds, the real (near-instant) wall-clock time is used
        # instead, the guard sees a tiny projection, and the run completes
        # normally -- proving the fake value had no effect outside DRY_RUN.
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        colab = make_stub_colab()
        self.addCleanup(os.remove, colab)
        env = dict(os.environ,
                   FAKE_PART0_SECONDS="9999",
                   CLIPDIR=d,
                   MAX_TOTAL_SECONDS="1200",
                   COLAB=colab)
        env.pop("DRY_RUN", None)
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertNotIn("UPLOAD_GUARD_ABORT", r.stdout)
        self.assertIn("UPLOAD_COMPLETE", r.stdout)
        self.assertNotIn("(DRY RUN)", r.stdout)
        self.assertEqual(r.returncode, 0)
```

`test_sentinel_is_written_last` does not appear above because an earlier
version of it (comparing the first source-text occurrence of `clips.part.`
against `.clips_uploaded`) was found in code review to be structurally
incapable of failing — the header comment's own mention of the sentinel path
anchors before any real code, so even hoisting the sentinel write to the top
of the script left the test green. It's replaced by
`test_mid_loop_failure_yields_no_sentinel` and
`test_sentinel_uploaded_last_by_execution_order` above, both of which execute
the script and assert on observed behavior rather than source-text order —
verified against a deliberately-broken (sentinel hoisted before the parts
loop) copy of the script to confirm they actually catch it.

- [x] **Step 2: Run test to verify it fails**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest tests.test_pipeline_v6.TestUploader -v
```

Expected: FAIL with `AssertionError: False is not true` on the missing `upload_clips.sh`.

- [x] **Step 3: Write minimal implementation**

Create `tools/wake_word_training/upload_clips.sh`:

```bash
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
```

- [x] **Step 4: Run test to verify it passes**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
chmod +x upload_clips.sh
python3 -m unittest discover -s tests -v
```

Expected: PASS, 28 tests (20 pre-existing + 8 in `TestUploader`).

- [x] **Step 5: Commit**

```bash
git add tools/wake_word_training/upload_clips.sh tools/wake_word_training/tests/test_pipeline_v6.py
git commit -m "feat(ws19): clip uploader with throughput guard

Times part 00 and aborts before further GPU spend if all eight project past
20 min. Sentinel is written last so the pipeline's restore stage cannot race
a partial upload."
```

---

### Task 5: Watcher for `ww67h`

**Files:**
- Modify: `tools/wake_word_training/watch_and_download.sh:15-25` (the config block) and the clip-staging section at `:41-61`
- Modify: `tools/wake_word_training/tests/test_pipeline_v6.py` (append)

**Interfaces:**
- Consumes: env `SESS` (default `ww67h`), `SCRATCH` (default this session's scratchpad), `DEST`.
- Produces: staged `features/*.npy`, `hey_67_staged.onnx`, `pipeline.log`, and on success copies the verified model to `assets/wake_word/hey_67.onnx`.

**Changes:** the current file hardcodes `SESS=ww67g` and a scratchpad path belonging to a dead session (`dd162a7a-…`). Clip staging (rescue 1) is dropped — we already hold the clips and v6 no longer produces parts. The pipeline log is staged instead, because it is the unconditional fallback for per-checkpoint metrics if `METRICS_PATCH_SKIPPED` fires.

- [x] **Step 1: Write the failing test**

Append to `tools/wake_word_training/tests/test_pipeline_v6.py`:

```python
WATCHER = os.path.join(HERE, "watch_and_download.sh")


class TestWatcher(unittest.TestCase):
    def setUp(self):
        self.src = open(WATCHER).read()

    def test_valid_bash(self):
        subprocess.run(["bash", "-n", WATCHER], check=True)

    def test_no_dead_session_or_path_hardcoded(self):
        self.assertNotIn("SESS=ww67g", self.src)
        self.assertNotIn("dd162a7a", self.src)

    def test_session_and_scratch_are_overridable(self):
        self.assertIn('SESS="${SESS:-ww67h}"', self.src)
        self.assertIn("SCRATCH=\"${SCRATCH:-", self.src)

    def test_stages_pipeline_log(self):
        # Unconditional fallback for checkpoint metrics if the patch declines.
        self.assertIn("pipeline.log", self.src)

    def test_keeps_all_three_model_assertions(self):
        # WS18 §3: a 13KB graph with a sidecar passes onnx.load on the VM and
        # dies on the phone. Never relax these.
        self.assertIn("onnx.data", self.src)
        self.assertIn("50000", self.src)
        self.assertIn("EMBED_FAILED", self.src)
```

- [x] **Step 2: Run test to verify it fails**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest tests.test_pipeline_v6.TestWatcher -v
```

Expected: FAIL — `test_no_dead_session_or_path_hardcoded` finds `SESS=ww67g`.

- [x] **Step 3: Write minimal implementation**

In `watch_and_download.sh`, replace the config block (lines 15–25) with:

```bash
COLAB="${COLAB:-$HOME/.local/bin/colab}"
SESS="${SESS:-ww67h}"
SCRATCH="${SCRATCH:-/mnt/c/Users/joshu/ww67-clips/run}"
FEATDIR="$SCRATCH/features"
STAGE="$SCRATCH/hey_67_staged.onnx"
METRICS="$SCRATCH/all_checkpoint_metrics.json"
PIPELOG="$SCRATCH/pipeline.log"
DEST="${DEST:-/mnt/c/Users/joshu/projects/robot67/assets/wake_word/hey_67.onnx}"
LOG="$SCRATCH/dl67_out.log"

mkdir -p "$FEATDIR"
```

Delete the `CLIPS_DONE=0` initialiser and the entire "rescue 1: generated clips" block (lines 41–61) — v6 produces no clip parts.

Add a new rescue, immediately before the "rescue 3" model block:

```bash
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
```

Update the header comment: rescue 1 is retired because WS19 restores clips rather than generating them.

- [x] **Step 4: Run test to verify it passes**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest discover -s tests -v
```

Expected: PASS, 26 tests.

- [x] **Step 5: Commit**

```bash
git add tools/wake_word_training/watch_and_download.sh tools/wake_word_training/tests/test_pipeline_v6.py
git commit -m "chore(ws19): point watcher at ww67h, stage metrics and log

Retires clip staging (v6 restores rather than generates) and pulls the
pipeline log as the unconditional fallback for checkpoint metrics."
```

---

## ⏸ HANDOVER — execution stops here (2026-08-02)

**Tasks 1–5 are complete, tested, and merged as tooling. Tasks 6–9 have never
run. No `ww67h` session has ever been allocated.**

### What is actually shipping right now

`assets/wake_word/hey_67.onnx` (214,400 bytes, commit `185fa36`) is the
**`ww67b`** model — `n_samples=5000`, the 4/10 hand test, empty middle band.
It is untouched by this branch. **Nothing in Tasks 1–5 changes the model**;
they only make a retrain cheap enough to survive. No run at `n_samples=20000`
has ever completed training — see §4 of `ws18-model-training-findings.md` for
how `ww67c`/`e`/`f`/`g` each died.

So WS18 §7's open question — *does 20,000 samples fix recall?* — is still open.
This branch bought the ability to answer it in ~45 minutes instead of ~110.

### Pre-flight, verified green 2026-08-02

| Check | Result |
|---|---|
| `python3 -m unittest discover -s tests` | 45/45 pass |
| `colab sessions` | no active sessions |
| `cat /mnt/c/Users/joshu/ww67-clips/clips.part.* \| wc -c` | `1539662762` ✓ |
| `adb devices` | Pixel `3A021JEHN05369` present |

Re-run all four before resuming — the clip bank especially. Everything below
assumes that byte total is still exact.

### To resume

Start at **Task 6, Step 2** (`colab new -s ww67h --gpu T4`) and run straight
through Task 9. Nothing needs to be re-done, and nothing needs to be re-decided
— the bar in §4.1 and the decision table in Task 7 Step 5 were both committed
before any result existed, which is the only reason they are worth anything.

Two things that are easy to get wrong on a cold start:

- **The upload must be launched in parallel with the pipeline (Step 4), not
  after it.** That overlap is the entire ~45 min budget. Run serially and you
  are back above the ~60 min reclaim line that killed `ww67f`.
- **Do not stop the VM when the pipeline finishes.** Global Constraint 5: it
  stays alive until the model has loaded on the actual Pixel. `onnx.load()` on
  the VM passed for `ww67b`, and that model was a 13 KB graph that died on the
  phone.

### Do not delete the banked clips

`C:\Users\joshu\ww67-clips\` — 1.54 GB, 8 parts, `ww67g`'s generation output.
They are what makes the resumed run cheap. Task 9 governs deletion, and even
then they are kept if the `<12/20` row applies.

### Deferred beyond the plan as written

`upload_clips.sh` deliberately does **not** implement the Drive-mount fallback.
If `UPLOAD_GUARD_ABORT` fires, stop the session and report the measured rate —
changing the auth model mid-run is its own decision (spec §3), not an
improvisation.

---

### Task 6: Execute the run

**Files:** none — this is the operational task. Nothing is committed here.

**Interfaces:**
- Consumes: everything from Tasks 1–5.
- Produces: `assets/wake_word/hey_67.onnx` (staged, uncommitted until Task 7 passes) and `all_checkpoint_metrics.json`.

**This task ends with a running VM that must not be stopped.** Global Constraint 5: the VM stays alive until the model has loaded on the actual Pixel.

- [ ] **Step 1: Pre-flight**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
python3 -m unittest discover -s tests -v          # all green
~/.local/bin/colab sessions                        # expect none, or only stale [?]
ls -la /mnt/c/Users/joshu/ww67-clips/              # 8 parts
cat /mnt/c/Users/joshu/ww67-clips/clips.part.* | wc -c   # 1539662762
adb devices                                        # Pixel present (rule 6)
```

Do not proceed if the byte count differs or `adb devices` is empty.

- [ ] **Step 2: Allocate the session**

```bash
~/.local/bin/colab new -s ww67h --gpu T4
```

If this returns `Service Unavailable`, apply Global Constraint 2: probe with `~/.local/bin/colab new -s test` (no `--gpu`). If the CPU session allocates, it is GPU quota — stop the probe (`colab stop -s test`), wait out the cooldown, and stop this task. Do not retry in a loop.

- [ ] **Step 3: Launch the pipeline**

```bash
~/.local/bin/colab exec -s ww67h --timeout 200 \
  -f /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training/colab_full_pipeline_v6.py
```

Expected: `full pipeline v6 launched -> /content/logs/pipeline.log`.

- [ ] **Step 4: Start the upload immediately, in parallel**

This must overlap setup + audio prep — that overlap is what makes the run ~45 min.

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
SESS=ww67h ./upload_clips.sh 2>&1 | tee /mnt/c/Users/joshu/ww67-clips/run/upload.log
```

Expected: `UPLOAD_GUARD part0=…s projected_total=…s limit=1200s`, then seven `uploaded clips.part.NN` lines, then `UPLOAD_COMPLETE parts=8 bytes=1539662762`.

**If `UPLOAD_GUARD_ABORT` appears:** stop here. `colab stop -s ww67h`. Report the measured rate. Do not improvise the Drive-mount fallback.

- [ ] **Step 5: Start the watcher detached, before training begins (rule 3)**

```bash
cd /mnt/c/Users/joshu/projects/robot67/tools/wake_word_training
mkdir -p /mnt/c/Users/joshu/ww67-clips/run
SESS=ww67h setsid nohup ./watch_and_download.sh \
  > /mnt/c/Users/joshu/ww67-clips/run/watcher.out 2>&1 &
echo "watcher pid=$!"
```

- [ ] **Step 6: Monitor to completion**

Poll for the marker sequence. Expected timeline from launch:

| Marker | ~Elapsed |
|---|---|
| `PIPELINE_SETUP_DONE` | 5 min |
| `AUDIO_PREP_DONE` | 10 min |
| `METRICS_PATCH_OK` (or `_SKIPPED`) | 10 min |
| `CLIPS_RESTORED` | 11 min |
| `PIPELINE_AUGMENT_DONE` + `FEATURES_READY` | 31 min |
| `PIPELINE_TRAIN_DONE` | 46 min |
| `EMBED_OK` → `DL67_SUCCESS` | 47 min |

`PIPELINE_TRAIN_DONE rc=1` is **expected and harmless** — the ONNX export succeeds, then a TFLite conversion via uninstalled `onnx_tf` throws. The app uses ONNX.

Do not let the host sleep for the duration (rule 4).

- [ ] **Step 7: Confirm the staged artifact**

```bash
ls -la /mnt/c/Users/joshu/ww67-clips/run/
grep -E "DL67_SUCCESS|DL67_" /mnt/c/Users/joshu/ww67-clips/run/dl67_out.log | tail -5
python3 -c "import json;d=json.load(open('/mnt/c/Users/joshu/ww67-clips/run/all_checkpoint_metrics.json'));print('candidates',len(d['best_model_scores']));[print(r) for r in d['best_model_scores']]"
```

Expected: `DL67_SUCCESS bytes=…` with bytes ≥ 50,000 (~214 KB), and a candidate list with more than one row.

**Leave the VM running.**

---

### Task 7: Stage C verification, commit, and record the finding

**Files:**
- Modify: `assets/wake_word/hey_67.onnx` (replaced by the watcher in Task 6)
- Modify: `docs/superpowers/plans/ws18-model-training-findings.md`
- Modify: `docs/superpowers/specs/2026-07-29-ws19-wake-word-recall-design.md:4` (status line)

**Interfaces:**
- Consumes: the staged model from Task 6.
- Produces: a committed model + the recorded result. Nothing here is optional — the bar was pre-committed before any result existed, precisely so it cannot be renegotiated now.

- [ ] **Step 1: Artifact check (local)**

```bash
cd /mnt/c/Users/joshu/projects/robot67
stat -c %s assets/wake_word/hey_67.onnx        # >= 50000, expect ~214000
grep -c onnx.data assets/wake_word/hey_67.onnx || echo "NO_EXTERNAL_DATA_OK"
```

A ~13 KB classifier means the external-data regression is back — stop and re-embed.

- [ ] **Step 2: Load check (device)**

```powershell
flutter run --dart-define-from-file=dart_defines.env
```

Expected in the log:
```
[WakeWord] classifier input=x window=16
[WakeWord] available: true
```

**Only now may the VM be stopped:** `~/.local/bin/colab stop -s ww67h`.

- [ ] **Step 3: Hand test — 20 utterances**

Say "hey six seven" 20 times at unchanged `_detectionThreshold = 0.5` and `_confidenceLogFloor = 0.02`. Record every confidence value from the log. This is the same method that produced the 4/10 baseline, so the comparison is honest.

Record two numbers:
- **Fire count / 20** (baseline: 4/10)
- **Whether the empty middle fills in** — today misses score 0.02–0.17, fires 0.55–0.83, nothing between 0.172 and 0.554. Do any misses now land in 0.2–0.5?

Guard: note any false fire during the session.

- [ ] **Step 4: Child-voice pass (does not gate the commit)**

If E or Moo are available, run a second 10-utterance pass with one of them and record the score separately. A live listening test with nothing recorded — audio capture stays out of scope. A sharp adult/child divergence reframes the problem from "undertrained" to "wrong training distribution".

- [ ] **Step 5: Apply the pre-committed decision rule**

| Result | Action |
|---|---|
| **≥16/20 and the gap closes** | Both signals. Commit the model. WS18 §7's open question is answered. |
| **≥12/20 but not both** — either 12–15/20, or ≥16/20 with the gap still open | Real improvement on one axis. **Commit either way**, and record *which* signal moved. If the gap closed, threshold tuning becomes live for the first time — it was a dead end *because* the middle was empty. If the count rose but the gap persists, the model got luckier rather than better: do not tune the threshold, treat the next retrain as still unsolved. |
| **<12/20** | Volume is not the answer. 20,000 was the documented minimum and it did not land. Next move is the recipe (phrase variants, hard negatives) or real voices — not more samples. **This is a finding, not a failed run.** Do not commit the model; record the result. |

- [ ] **Step 6: Record the result in the findings doc**

Append a `## 8. WS19 result` section to `docs/superpowers/plans/ws18-model-training-findings.md` containing: the `ww67h` row added to the §4 session table; the full candidate-checkpoint list from `all_checkpoint_metrics.json` (this is the first time that landscape has ever been visible); the 20-utterance hand-test table with confidences; the child-voice number if collected; and which row of the decision table applied. Update §7's first open question from "Running as `ww67e`" to the actual answer.

Set the spec's status line (`:4`) to `Status: Implemented — <result>`.

- [ ] **Step 7: Commit**

```bash
git add assets/wake_word/hey_67.onnx docs/superpowers/plans/ws18-model-training-findings.md docs/superpowers/specs/2026-07-29-ws19-wake-word-recall-design.md
git commit -m "feat(ws19): retrain hey_67 at n_samples=20000 from banked clips

Hand test: N/20 (baseline 4/10). Middle band: <closed|still empty>.
Records the full candidate-checkpoint landscape for the first time."
```

If the `<12/20` row applied, commit only the docs — not the model — with `docs(ws19): 20,000 samples does not fix recall`.

- [ ] **Step 8: Open the PR**

```bash
cd /mnt/c/Users/joshu/projects/robot67   # main repo dir, not a worktree
git push -u origin ws19-wake-word-recall
gh pr create --head ws19-wake-word-recall --base main \
  --title "WS19: retrain hey_67 wake-word classifier from banked clips" \
  --body-file docs/superpowers/plans/.ws19-prbody.md
```

`gh` lives only in WSL. Use `--body-file`, not a heredoc.

- [ ] **Step 9: Delete the banked clips only after the PR is open**

They are 1.54 GB and were the whole reason this run was cheap. Keep them until the result is recorded and merged; if the `<12/20` row applied, **keep them regardless** — the recipe-change workstream will want the same corpus for comparison.

---

## Self-Review

**Spec coverage:**

| Spec section | Task |
|---|---|
| §2 Stage A — clip audit | Complete before this plan. Gate passed 2026-07-31 (clips say "hey six seven", voices vary). |
| §3 v6 = v5 with restore replacing generation | Tasks 1, 3 |
| §3 Upload guard, ~20 min limit, abort before more GPU | Task 4 |
| §3 Config byte-identical to ww67g | Task 1 (`TestConfigInvariants`) |
| §3 One observability addition — all checkpoints | Task 2 |
| §3 Operational rules 1–6 | Global Constraints; enforced in Task 6 steps 1, 2, 5, 6 and Task 7 step 2 |
| §4 Artifact / load / hand-test checks | Task 7 steps 1–3 |
| §4.1 The bar (≥16/20, middle fills, no false fires) | Task 7 step 3 |
| §4.2 Decision rules | Task 7 step 5 |
| §4.3 Adult-voice caveat, child pass | Task 7 step 4 |
| §5 Out of scope | Global Constraints |
| §6 Open questions | Task 7 step 6 |

**Placeholder scan:** no TBDs. The one deliberate blank is the `N/20` in Task 7's commit message, which is a measurement that cannot exist until the test is run.

**Type consistency:** `SESS`/`SCRATCH`/`CLIPDIR`/`DEST` are spelled identically across Tasks 4, 5, 6. The `/content/.clips_uploaded` sentinel is written in Task 4 and waited on in Task 3. Marker strings asserted in Task 3's `test_stage_ordering` match those emitted by the Task 3 implementation and consumed by Task 5's watcher.

**One risk carried knowingly:** `_select_best_model` may not be called at all in the pinned upstream clone — a WebFetch of `train.py` suggested it is defined but never invoked, though that read came from a truncated fetch and is not trustworthy. Task 2's patch is built to degrade to a no-op in exactly that case, and Task 5 stages the raw pipeline log as the unconditional fallback. Neither outcome costs a run.
