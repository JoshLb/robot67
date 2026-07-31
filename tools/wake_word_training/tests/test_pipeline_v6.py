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


import json
import tempfile
import textwrap


FIXTURE_SINGLE_LINE = textwrap.dedent('''\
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


import subprocess

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
UPLOADER = os.path.join(HERE, "upload_clips.sh")


class TestUploader(unittest.TestCase):
    def test_script_exists_and_is_valid_bash(self):
        self.assertTrue(os.path.exists(UPLOADER))
        subprocess.run(["bash", "-n", UPLOADER], check=True)

    def test_dry_run_aborts_when_projection_exceeds_limit(self):
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_PART0_SECONDS="300",   # 300s for 200MB of 1.54GB
                   CLIPDIR="/mnt/c/Users/joshu/ww67-clips",
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertIn("UPLOAD_GUARD_ABORT", r.stdout)
        self.assertEqual(r.returncode, 3)

    def test_dry_run_proceeds_when_projection_is_within_limit(self):
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_PART0_SECONDS="60",
                   CLIPDIR="/mnt/c/Users/joshu/ww67-clips",
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertIn("UPLOAD_COMPLETE", r.stdout)
        self.assertEqual(r.returncode, 0)

    def test_sentinel_is_written_last(self):
        src = open(UPLOADER).read()
        self.assertLess(src.index("clips.part."), src.index(".clips_uploaded"))


if __name__ == "__main__":
    unittest.main()
