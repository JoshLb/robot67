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
    real Colab session. Used to prove FAKE_CHUNK0_SECONDS has zero effect
    outside DRY_RUN: instant success means the guard's real wall-clock
    ELAPSED is ~0-1s no matter what FAKE_CHUNK0_SECONDS claims."""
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
                   FAKE_CHUNK0_SECONDS="300",   # 300s for 200MB of 1.54GB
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
                   FAKE_CHUNK0_SECONDS="10",   # 10s per 25MiB chunk -> ~587s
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
                   FAKE_CHUNK0_SECONDS="300",
                   CLIPDIR=d,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        # 300s for the first 26214400-byte chunk, projected across
        # FIXTURE_TOTAL_BYTES: 300 * 1539662762 // 26214400 == 17620s.
        self.assertIn(
            "UPLOAD_GUARD chunk0=300s projected_total=17620s limit=1200s",
            r.stdout)
        self.assertIn("UPLOAD_GUARD_ABORT", r.stdout)
        self.assertEqual(r.returncode, 3)

    def test_hermetic_guard_proceeds_when_projection_is_within_limit(self):
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_CHUNK0_SECONDS="10",
                   CLIPDIR=d,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        # 10 * 1539662762 // 26214400 == 587s.
        self.assertIn(
            "UPLOAD_GUARD chunk0=10s projected_total=587s limit=1200s",
            r.stdout)
        self.assertIn("UPLOAD_COMPLETE (DRY RUN)", r.stdout)
        self.assertEqual(r.returncode, 0)

    def test_mid_loop_failure_yields_no_sentinel(self):
        # The catastrophic case the old (structurally inert) test claimed to
        # cover: a part fails partway through and the sentinel must never be
        # written. Exercised for real by making one specific part fail.
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_CHUNK0_SECONDS="10",
                   FAKE_FAIL_ON="clips.part.03",
                   CLIPDIR=d,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        # FAKE_FAIL_ON matches by prefix, so naming the part kills its first
        # chunk -- the same "dies partway through" case as before chunking.
        self.assertIn("UPLOAD_FAILED clips.part.03.000", r.stdout)
        self.assertEqual(r.returncode, 2)
        self.assertNotIn(".clips_uploaded", r.stdout)

    def test_sentinel_uploaded_last_by_execution_order(self):
        # Execution order, not source order: the sentinel's own upload call
        # must be the LAST "would upload" line to appear, after every chunk,
        # regardless of how the script's source text is arranged.
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        env = dict(os.environ,
                   DRY_RUN="1",
                   FAKE_CHUNK0_SECONDS="10",
                   CLIPDIR=d,
                   MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0)
        upload_lines = [line for line in r.stdout.splitlines()
                        if "would upload" in line]
        self.assertEqual(len(upload_lines), 60)  # 59 chunks + sentinel
        self.assertIn(".clips_uploaded", upload_lines[-1])
        for line in upload_lines[:-1]:
            self.assertNotIn(".clips_uploaded", line)

    def test_fake_part0_seconds_is_gated_behind_dry_run(self):
        # An operator who exported FAKE_CHUNK0_SECONDS once (e.g. copy-pasting
        # a test invocation) and then runs the real uploader in the same
        # shell must NOT get a silently-substituted guard measurement -- that
        # is the guard failing open on the one real measurement it exists to
        # make. A stub $COLAB that succeeds instantly lets a non-DRY_RUN run
        # complete without real network access; FAKE_CHUNK0_SECONDS is set to
        # 9999s, which would blow MAX_TOTAL_SECONDS if it leaked through. If
        # the gate holds, the real (near-instant) wall-clock time is used
        # instead, the guard sees a tiny projection, and the run completes
        # normally -- proving the fake value had no effect outside DRY_RUN.
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        colab = make_stub_colab()
        self.addCleanup(os.remove, colab)
        env = dict(os.environ,
                   FAKE_CHUNK0_SECONDS="9999",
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


def make_clipdir(sizes):
    """make_sparse_clipdir() with caller-chosen part sizes, for chunking tests
    that care about ordering rather than the real corpus arithmetic."""
    d = tempfile.mkdtemp()
    for i, size in enumerate(sizes):
        subprocess.run(["truncate", "-s", str(size),
                        os.path.join(d, "clips.part.%02d" % i)], check=True)
    return d


def make_limiting_stub_colab(limit_bytes, log_path, fail_on=None, fail_times=0,
                             counter_path=None):
    """A fake $COLAB that reproduces the observed Colab proxy behaviour: a
    request body over `limit_bytes` dies, anything at or under it succeeds.

    This is the seam the real 2026-08-04 failure needed and did not have --
    upload_clips.sh had only ever run under DRY_RUN, where no body is ever
    actually sized, so a 200MiB PUT that the proxy always rejected still
    looked green in CI.

    Successful uploads are appended to `log_path` as "REMOTE SIZE"; every
    attempt (including failures) is appended to `log_path`.attempts, so a
    test can distinguish "uploaded once" from "retried three times".
    `fail_on`/`fail_times` make one named remote fail transiently.
    """
    fd, path = tempfile.mkstemp()
    os.close(fd)
    with open(path, "w") as f:
        f.write("""#!/bin/bash
# invoked as: colab upload -s SESS LOCAL REMOTE
LOCAL="$4"; REMOTE="$5"
SIZE=$(stat -c %%s "$LOCAL")
echo "$REMOTE $SIZE" >> "%(log)s.attempts"
if [ -n "%(fail_on)s" ] && [ "$REMOTE" = "%(fail_on)s" ]; then
  n=$(cat "%(counter)s" 2>/dev/null || echo 0)
  n=$((n+1)); echo "$n" > "%(counter)s"
  if [ "$n" -le %(fail_times)d ]; then
    echo "[colab] Upload failed: transient" >&2
    exit 1
  fi
fi
if [ "$SIZE" -gt %(limit)d ]; then
  echo "[colab] Upload failed: SSLEOFError(8, 'EOF occurred in violation of protocol')" >&2
  exit 1
fi
echo "$REMOTE $SIZE" >> "%(log)s"
exit 0
""" % {"log": log_path, "limit": limit_bytes, "fail_on": fail_on or "",
        "fail_times": fail_times, "counter": counter_path or "/dev/null"})
    os.chmod(path, 0o755)
    return path


def read_log(path):
    if not os.path.exists(path):
        return []
    out = []
    with open(path) as f:
        lines = f.read().splitlines()
    for line in lines:
        if not line.strip():
            continue
        remote, size = line.rsplit(" ", 1)
        out.append((remote, int(size)))
    return out


class TestUploaderChunking(unittest.TestCase):
    """The 2026-08-04 regression: a single 200MiB body is rejected by the
    Colab proxy with an SSL EOF, twice, reproducibly. 25MiB survives."""

    def _tmp(self, name):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        return os.path.join(d, name)

    def test_full_run_succeeds_when_proxy_rejects_oversized_bodies(self):
        # THE regression test. With a proxy that kills anything over 25MiB --
        # exactly what killed ww67h -- a real (non-DRY_RUN) run must still
        # complete. Against the pre-fix script this fails on clips.part.00.
        d = make_sparse_clipdir()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        log = self._tmp("uploads.log")
        colab = make_limiting_stub_colab(26214400, log)
        self.addCleanup(os.remove, colab)
        env = dict(os.environ, CLIPDIR=d, COLAB=colab, SESS="testsess",
                   MAX_TOTAL_SECONDS="1200")
        env.pop("DRY_RUN", None)
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertIn("UPLOAD_COMPLETE", r.stdout)
        self.assertEqual(r.returncode, 0)
        uploaded = read_log(log)
        # 7 parts x 8 chunks + 3 for the remainder part + 1 sentinel.
        self.assertEqual(len(uploaded), 60)
        self.assertTrue(all(size <= 26214400 for _, size in uploaded))

    def test_uploaded_chunks_concatenate_to_the_original_byte_stream(self):
        # The VM side does `cat /content/clips.part.* | tar -xzf -` and never
        # counts files, so the ONLY contract that matters is: the chunk names
        # must glob-match clips.part.* and, in lexical order, reproduce the
        # original stream byte for byte.
        d = make_clipdir([1000, 1000, 500])
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        log = self._tmp("uploads.log")
        colab = make_limiting_stub_colab(400, log)
        self.addCleanup(os.remove, colab)
        env = dict(os.environ, CLIPDIR=d, COLAB=colab, SESS="testsess",
                   CHUNK_BYTES="400", EXPECT_BYTES="2500",
                   MAX_TOTAL_SECONDS="1200")
        env.pop("DRY_RUN", None)
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        chunks = [(n, s) for n, s in read_log(log)
                  if not n.endswith(".clips_uploaded")]
        names = [os.path.basename(n) for n, _ in chunks]
        for n in names:
            self.assertTrue(n.startswith("clips.part."), n)
        # Lexical order must equal upload order, and the bytes must total.
        self.assertEqual(names, sorted(names))
        self.assertEqual(sum(s for _, s in chunks), 2500)

    def test_already_uploaded_chunks_are_skipped_on_rerun(self):
        # Resume. The first run dies partway; the second must not re-push the
        # chunks that already landed -- on the real corpus that is the
        # difference between a 20-minute retry and a fresh 20 minutes.
        d = make_clipdir([1000, 1000, 500])
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        log1, log2 = self._tmp("u1.log"), self._tmp("u2.log")
        counter = self._tmp("counter")
        base = dict(os.environ, CLIPDIR=d, SESS="testsess",
                    CHUNK_BYTES="400", EXPECT_BYTES="2500",
                    MAX_TOTAL_SECONDS="1200", RETRIES="1")
        base.pop("DRY_RUN", None)

        bad = make_limiting_stub_colab(400, log1, fail_on="/content/clips.part.01.001",
                                       fail_times=99, counter_path=counter)
        self.addCleanup(os.remove, bad)
        r1 = subprocess.run(["bash", UPLOADER], env=dict(base, COLAB=bad),
                            capture_output=True, text=True)
        self.assertNotEqual(r1.returncode, 0)
        first = [n for n, _ in read_log(log1)]
        self.assertIn("/content/clips.part.00.000", first)

        good = make_limiting_stub_colab(400, log2)
        self.addCleanup(os.remove, good)
        r2 = subprocess.run(["bash", UPLOADER], env=dict(base, COLAB=good),
                            capture_output=True, text=True)
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        second = [n for n, _ in read_log(log2)]
        # Everything that succeeded in run 1 is skipped in run 2...
        for name in first:
            self.assertNotIn(name, second)
        # ...but the chunk that failed does get uploaded, and the sentinel
        # is always re-sent because it is what unblocks the pipeline.
        self.assertIn("/content/clips.part.01.001", second)
        self.assertIn("/content/.clips_uploaded", second)

    def test_transient_chunk_failure_is_retried(self):
        # The observed failure mode was an SSL EOF, which is exactly the kind
        # of thing that succeeds on a second attempt. Fail twice, then pass.
        d = make_clipdir([1000])
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        log = self._tmp("uploads.log")
        counter = self._tmp("counter")
        colab = make_limiting_stub_colab(400, log,
                                         fail_on="/content/clips.part.00.001",
                                         fail_times=2, counter_path=counter)
        self.addCleanup(os.remove, colab)
        env = dict(os.environ, CLIPDIR=d, COLAB=colab, SESS="testsess",
                   CHUNK_BYTES="400", EXPECT_BYTES="1000",
                   MAX_TOTAL_SECONDS="1200", RETRIES="3", RETRY_SLEEP="0")
        env.pop("DRY_RUN", None)
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        attempts = [n for n, _ in read_log(log + ".attempts")
                    if n == "/content/clips.part.00.001"]
        self.assertEqual(len(attempts), 3)   # two failures, then success
        self.assertIn("/content/clips.part.00.001", [n for n, _ in read_log(log)])

    def test_pattern_override_uploads_the_matching_files(self):
        # Generalised for the ww67i rescue: the banked augmented features are
        # four .npy files with no shared prefix, and the largest is 122MB --
        # over the proxy limit -- so they need the same chunking the clips do.
        # A glob pattern is the knob that fits both.
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        for name, size in [("positive_features_train.npy", 1000),
                           ("negative_features_test.npy", 500)]:
            subprocess.run(["truncate", "-s", str(size),
                            os.path.join(d, name)], check=True)
        log = self._tmp("uploads.log")
        colab = make_limiting_stub_colab(400, log)
        self.addCleanup(os.remove, colab)
        env = dict(os.environ, CLIPDIR=d, COLAB=colab, SESS="testsess",
                   PATTERN="*.npy", TAG="features",
                   SENTINEL_REMOTE="/content/.features_uploaded",
                   CHUNK_BYTES="400", EXPECT_BYTES="1500",
                   MAX_TOTAL_SECONDS="1200")
        env.pop("DRY_RUN", None)
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        names = [n for n, _ in read_log(log)]
        self.assertIn("/content/positive_features_train.npy.000", names)
        self.assertIn("/content/negative_features_test.npy.001", names)
        self.assertIn("/content/.features_uploaded", names)
        # The sentinel is still last, and the bytes still total.
        self.assertEqual(names[-1], "/content/.features_uploaded")
        chunks = [(n, s) for n, s in read_log(log)
                  if not n.endswith(".features_uploaded")]
        self.assertEqual(sum(s for _, s in chunks), 1500)

    def test_manifest_is_isolated_per_tag(self):
        # A features run and a clips run share a session name, so their resume
        # manifests must not collide -- otherwise one would "resume" over the
        # other's chunk list and skip real work.
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        subprocess.run(["truncate", "-s", "800",
                        os.path.join(d, "a.npy")], check=True)
        log = self._tmp("uploads.log")
        colab = make_limiting_stub_colab(400, log)
        self.addCleanup(os.remove, colab)
        env = dict(os.environ, CLIPDIR=d, COLAB=colab, SESS="testsess",
                   PATTERN="*.npy", TAG="features",
                   SENTINEL_REMOTE="/content/.features_uploaded",
                   CHUNK_BYTES="400", EXPECT_BYTES="800",
                   MAX_TOTAL_SECONDS="1200")
        env.pop("DRY_RUN", None)
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(os.path.exists(
            os.path.join(d, "run", "uploaded.testsess.features.manifest")))
        self.assertFalse(os.path.exists(
            os.path.join(d, "run", "uploaded.testsess.clips.manifest")))

    def test_dry_run_never_writes_the_manifest(self):
        # A dry run must not record real state. It did on 2026-08-04: the
        # DRY_RUN guard tests run against REAL_CLIPDIR, so they wrote all 59
        # chunks into the real manifest. The next REAL run then resumed from
        # a manifest describing uploads that never happened, skipped every
        # chunk, and sent only the sentinel -- handing the pipeline a corpus
        # that was not there. Caught by the suite; never reached a session.
        d = make_clipdir([1000, 1000])
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        env = dict(os.environ, DRY_RUN="1", FAKE_CHUNK0_SECONDS="1",
                   CLIPDIR=d, SESS="testsess", CHUNK_BYTES="400",
                   EXPECT_BYTES="2000", MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        manifest = os.path.join(d, "run", "uploaded.testsess.manifest")
        if os.path.exists(manifest):
            with open(manifest) as f:
                self.assertEqual(f.read().strip(), "")

    def test_dry_run_ignores_an_existing_manifest(self):
        # The corollary: a dry run reports the true full plan rather than
        # whatever a previous real run happened to leave behind, so it stays
        # a description of the work rather than of the leftovers.
        d = make_clipdir([1000, 1000])
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        os.makedirs(os.path.join(d, "run"), exist_ok=True)
        with open(os.path.join(d, "run", "uploaded.testsess.manifest"), "w") as f:
            f.write("/content/clips.part.00.000\n/content/clips.part.00.001\n")
        env = dict(os.environ, DRY_RUN="1", FAKE_CHUNK0_SECONDS="1",
                   CLIPDIR=d, SESS="testsess", CHUNK_BYTES="400",
                   EXPECT_BYTES="2000", MAX_TOTAL_SECONDS="1200")
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        lines = [l for l in r.stdout.splitlines() if "would upload" in l]
        self.assertEqual(len(lines), 7)   # 6 chunks + sentinel, none skipped
        self.assertIn("skipped=0", r.stdout)

    def test_persistent_chunk_failure_still_yields_no_sentinel(self):
        # The invariant the old suite protected and that must survive the
        # rewrite: no sentinel unless every chunk landed, or the pipeline
        # restores a truncated corpus.
        d = make_clipdir([1000, 1000])
        self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        log = self._tmp("uploads.log")
        counter = self._tmp("counter")
        colab = make_limiting_stub_colab(400, log,
                                         fail_on="/content/clips.part.01.000",
                                         fail_times=99, counter_path=counter)
        self.addCleanup(os.remove, colab)
        env = dict(os.environ, CLIPDIR=d, COLAB=colab, SESS="testsess",
                   CHUNK_BYTES="400", EXPECT_BYTES="2000",
                   MAX_TOTAL_SECONDS="1200", RETRIES="2", RETRY_SLEEP="0")
        env.pop("DRY_RUN", None)
        r = subprocess.run(["bash", UPLOADER], env=env,
                           capture_output=True, text=True)
        self.assertIn("UPLOAD_FAILED", r.stdout)
        self.assertEqual(r.returncode, 2)
        self.assertNotIn("/content/.clips_uploaded", [n for n, _ in read_log(log)])
        self.assertNotIn("UPLOAD_COMPLETE", r.stdout)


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


# ---------------------------------------------------------------------------
# Behavioral watcher tests: drive watch_and_download.sh for real against a
# stub $COLAB, rather than asserting on its source text. A stub lets a single
# poll exercise the actual bash control flow (grep matches on $OUT, exit
# codes, what gets logged) without a live Colab session.
# ---------------------------------------------------------------------------

PROBE = os.path.join(HERE, "check_onnx.py")


def make_watcher_stub_colab(probe_output, model_bytes=None):
    """A fake $COLAB for watch_and_download.sh.

    Distinct from TestUploader's make_stub_colab() above: that one is a
    do-nothing binary for upload_clips.sh, this one has to answer both `exec`
    and `download` for the watcher. Same name in one module would shadow.

    `exec ...` prints probe_output (what a real poll of check_onnx.py would
    have produced). `download -s SESS remote local` writes `local`:
    - if `remote` names the embedded model and model_bytes is given, those
      bytes (so the model-verification assertions have real content to run
      against);
    - otherwise a small placeholder, standing in for metrics.json/pipeline.log.

    model_bytes goes to a side file the stub copies, not inlined into the
    script — 60 KB of arbitrary bytes has no safe shell-literal spelling.
    """
    fd, path = tempfile.mkstemp()
    os.close(fd)
    lines = ["#!/bin/bash", 'if [ "$1" = "exec" ]; then', "  cat <<'PROBE_EOF'",
              probe_output, "PROBE_EOF", "elif [ \"$1\" = \"download\" ]; then",
              '  dest="${@: -1}"', '  remote="${@: -2:1}"']
    if model_bytes is not None:
        fd, model_src = tempfile.mkstemp()
        with os.fdopen(fd, "wb") as f:
            f.write(model_bytes)
        lines += [
            '  case "$remote" in',
            "    */hey_67_embedded.onnx)",
            '      cp "%s" "$dest"' % model_src,
            "      ;;",
            "    *)",
            '      echo stub > "$dest"',
            "      ;;",
            "  esac",
        ]
    else:
        lines += ['  echo stub > "$dest"']
    lines += ["fi"]
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")
    os.chmod(path, 0o755)
    return path


def run_watcher(probe_output, model_bytes=None, extra_env=None, timeout=15):
    scratch = tempfile.mkdtemp()
    dest_dir = tempfile.mkdtemp()
    colab = make_watcher_stub_colab(probe_output, model_bytes=model_bytes)
    dest = os.path.join(dest_dir, "hey_67.onnx")
    env = dict(os.environ, COLAB=colab, SESS="wwtest", SCRATCH=scratch,
               DEST=dest)
    if extra_env:
        env.update(extra_env)
    r = subprocess.run(["bash", WATCHER], env=env, capture_output=True,
                        text=True, timeout=timeout)
    log_path = os.path.join(scratch, "dl67_out.log")
    log = open(log_path).read() if os.path.exists(log_path) else ""
    return r, scratch, dest, log


class TestWatcherHardAborts(unittest.TestCase):
    """Task-3 finding: main() launches pipeline.sh via `setsid nohup … &` and
    never waits, so its exit codes are invisible. These log markers are the
    only failure channel; the watcher must detect them and exit fast rather
    than polling out the full 140-poll timeout on a dead run."""

    def test_clips_upload_timeout_aborts_promptly(self):
        r, _, dest, log = run_watcher("CLIPS_UPLOAD_TIMEOUT after 30 min")
        self.assertEqual(r.returncode, 9)
        self.assertIn("CLIPS_UPLOAD_TIMEOUT", log)
        self.assertFalse(os.path.exists(dest))

    def test_clips_bytes_mismatch_aborts_promptly(self):
        r, _, dest, log = run_watcher(
            "CLIPS_BYTES_MISMATCH got=100 want=1539662762")
        self.assertEqual(r.returncode, 10)
        self.assertIn("CLIPS_BYTES_MISMATCH", log)
        self.assertFalse(os.path.exists(dest))

    def test_clips_bytes_unreadable_aborts_promptly(self):
        r, _, dest, log = run_watcher("CLIPS_BYTES_UNREADABLE got=[]")
        self.assertEqual(r.returncode, 10)
        self.assertIn("CLIPS_BYTES_UNREADABLE", log)
        self.assertFalse(os.path.exists(dest))

    def test_restore_too_few_positives_aborts_promptly(self):
        r, _, dest, log = run_watcher("RESTORE_TOO_FEW_POSITIVES 500")
        self.assertEqual(r.returncode, 11)
        self.assertIn("RESTORE_TOO_FEW_POSITIVES", log)
        self.assertFalse(os.path.exists(dest))

    def test_clips_unpack_failed_aborts_promptly(self):
        r, _, dest, log = run_watcher("CLIPS_UNPACK_FAILED rc=2")
        self.assertEqual(r.returncode, 12)
        self.assertIn("CLIPS_UNPACK_FAILED", log)
        self.assertFalse(os.path.exists(dest))

    def test_each_abort_gets_a_distinct_logged_marker(self):
        # Guards against a lazy implementation that greps one abort marker
        # and reuses its exit code/log line for all of them.
        seen = {}
        for marker, code in [
            ("CLIPS_UPLOAD_TIMEOUT after 30 min", 9),
            ("CLIPS_BYTES_MISMATCH got=1 want=2", 10),
            ("RESTORE_TOO_FEW_POSITIVES 1", 11),
            ("CLIPS_UNPACK_FAILED rc=1", 12),
        ]:
            r, _, _, log = run_watcher(marker)
            seen[marker] = (r.returncode, log)
            self.assertEqual(r.returncode, code)
        # Every marker string must appear only in its own run's log, not
        # bleed into the others (proves distinct fixtures, not a shared fluke).
        for marker, (_, log) in seen.items():
            other_markers = [m for m in seen if m != marker]
            for other in other_markers:
                self.assertNotIn(other.split()[0], log)

    def test_session_lost_still_takes_priority_and_still_works(self):
        # Regression guard: the new abort-detection loop is inserted right
        # after this existing check. Make sure it still fires.
        r, _, dest, log = run_watcher("session ww67x not found")
        self.assertEqual(r.returncode, 8)
        self.assertIn("DL67_SESSION_LOST", log)
        self.assertFalse(os.path.exists(dest))


class TestWatcherRescue2b(unittest.TestCase):
    def test_stages_metrics_and_pipeline_log_when_training_done(self):
        model = b"A" * 60000  # >= 50000, no "onnx.data" substring
        out = "PIPELINE_TRAIN_DONE rc=1\nEMBEDDED_READY 60000"
        r, scratch, dest, log = run_watcher(out, model_bytes=model)
        self.assertEqual(r.returncode, 0)
        self.assertTrue(os.path.exists(dest))
        self.assertIn("staged metrics+log", log)
        self.assertTrue(
            os.path.exists(os.path.join(scratch, "all_checkpoint_metrics.json")))
        self.assertTrue(os.path.exists(os.path.join(scratch, "pipeline.log")))

    def test_does_not_stage_metrics_before_training_done(self):
        # No PIPELINE_TRAIN_DONE yet -> no metrics/log download attempt.
        # Force a fast exit via the (unrelated) session-lost path so the test
        # doesn't sit through the 45s poll interval.
        out = "FEATURES_READY\nsession wwtest not found"
        r, scratch, dest, log = run_watcher(out)
        self.assertEqual(r.returncode, 8)
        self.assertNotIn("staged metrics+log", log)
        self.assertFalse(
            os.path.exists(os.path.join(scratch, "all_checkpoint_metrics.json")))


class TestWatcherProbePath(unittest.TestCase):
    def test_probe_is_the_committed_copy_not_a_scratch_path(self):
        # The old scratch dir (dd162a7a-…) is dead; the probe watcher runs
        # against Colab must be the copy checked into this directory, not a
        # path under any $SCRATCH.
        self.assertTrue(os.path.exists(PROBE))

        capture_dir = tempfile.mkdtemp()
        capture = os.path.join(capture_dir, "args")
        fd, colab = tempfile.mkstemp()
        os.close(fd)
        with open(colab, "w") as f:
            f.write(
                "#!/bin/bash\n"
                'if [ "$1" = "exec" ]; then\n'
                '  echo "$@" > "%s"\n'
                '  echo "session wwtest not found"\n'
                "fi\n" % capture.replace("\\", "/")
            )
        os.chmod(colab, 0o755)
        scratch = tempfile.mkdtemp()
        dest = os.path.join(tempfile.mkdtemp(), "hey_67.onnx")
        env = dict(os.environ, COLAB=colab, SESS="wwtest", SCRATCH=scratch,
                   DEST=dest)
        subprocess.run(["bash", WATCHER], env=env, capture_output=True,
                       text=True, timeout=15)
        args = open(capture).read()
        self.assertIn("check_onnx.py", args)
        self.assertNotIn("dd162a7a", args)
        self.assertNotIn(scratch, args)


class TestProbeAbortMarkers(unittest.TestCase):
    """The watcher only ever sees what check_onnx.py's own grep -aE pattern
    lets through from /content/logs/pipeline.log. Extend the *pattern*, not
    just the watcher, or these abort markers never reach $OUT in the first
    place and the watcher's detection code is dead."""

    def setUp(self):
        with open(PROBE) as f:
            self.probe_src = f.read()

    def _extract_grep_pattern(self):
        """Pull the pattern out of the *evaluated* bash command, not the raw
        source text. check_onnx.py spells the command as adjacent string
        literals, so a regex over the source captures the `'\\n  '` seam
        between them as if it were part of an alternation branch — which made
        this test fail on a probe that is actually correct. Walk the AST and
        let Python do the concatenation it does at import time."""
        import ast
        import re

        tree = ast.parse(self.probe_src)
        commands = [node.value for node in ast.walk(tree)
                    if isinstance(node, ast.Constant)
                    and isinstance(node.value, str)
                    and "grep -aE" in node.value]
        self.assertEqual(len(commands), 1,
                         "expected exactly one grep -aE command in the probe")
        m = re.search(r'grep -aE "([^"]+)"', commands[0])
        self.assertIsNotNone(m, "could not find the probe's grep -aE pattern")
        return m.group(1)

    def test_pattern_matches_all_hard_abort_markers(self):
        pattern = self._extract_grep_pattern()
        markers = [
            "CLIPS_UPLOAD_TIMEOUT after 30 min",
            "CLIPS_BYTES_MISMATCH got=1 want=2",
            "CLIPS_BYTES_UNREADABLE got=[]",
            "RESTORE_TOO_FEW_POSITIVES 500",
            "CLIPS_UNPACK_FAILED rc=2",
        ]
        fixture = tempfile.NamedTemporaryFile("w", suffix=".log", delete=False)
        fixture.write("\n".join(markers) + "\n")
        fixture.close()
        r = subprocess.run(["grep", "-aE", pattern, fixture.name],
                           capture_output=True, text=True)
        for marker in markers:
            self.assertIn(marker, r.stdout,
                          "probe pattern does not match %r" % marker)

    def test_pattern_still_matches_pre_existing_markers(self):
        # Extending the pattern must not accidentally narrow it.
        pattern = self._extract_grep_pattern()
        markers = ["PIPELINE_TRAIN_DONE rc=1", "EMBED_OK", "EMBEDDED_SIZE 60000",
                   "FEATURES_READY"]
        fixture = tempfile.NamedTemporaryFile("w", suffix=".log", delete=False)
        fixture.write("\n".join(markers) + "\n")
        fixture.close()
        r = subprocess.run(["grep", "-aE", pattern, fixture.name],
                           capture_output=True, text=True)
        for marker in markers:
            self.assertIn(marker, r.stdout,
                          "probe pattern regressed on pre-existing marker %r"
                          % marker)


if __name__ == "__main__":
    unittest.main()
