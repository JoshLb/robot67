"""WS19 rescue: train-only pipeline.

ww67i was reclaimed at 84% of training (16,842/20,000 steps). The watcher's
rescue 2 staged all four augmented feature sets locally first, which is the
artifact worth ~40 minutes of generation + augmentation. v6 has no way to
consume them -- it only knows how to run the whole pipeline -- so a retry
would redo that 40 minutes and very likely hit the same reclaim line.

v7 is v6 with everything before the features removed: no generation, no clip
restore, no augmentation, no audio prep. It uploads the banked features,
waits for the two upstream .npy files, trains, and embeds the weights.
"""
import os
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import colab_full_pipeline_v6 as v6
import colab_train_only_v7 as v7


# positive/negative _features_train are 122880128 each, _test 15360128 each.
FEATURE_BYTES = 122880128 * 2 + 15360128 * 2


class TestImportIsSideEffectFree(unittest.TestCase):
    def test_module_imports_without_touching_content(self):
        self.assertFalse(os.path.exists("/content/train_only.sh"))

    def test_exposes_file_map(self):
        self.assertIn("/content/pipeline.sh", v7.FILES)
        self.assertIn("/content/write_config.py", v7.FILES)
        self.assertIn("/content/embed_weights.py", v7.FILES)
        self.assertIn("/content/torchaudio_compat_shim.py", v7.FILES)


class TestInheritsV6Verbatim(unittest.TestCase):
    """The whole point of the rescue is that nothing about the model changes.
    Anything v7 redefines is a chance to silently diverge from the run whose
    features we are reusing, so the shared pieces are asserted byte-identical
    rather than merely equivalent."""

    def test_config_is_byte_identical_to_v6(self):
        self.assertEqual(v7.CONFIG, v6.CONFIG)

    def test_weight_embedding_is_byte_identical_to_v6(self):
        # FIX 9. ww67b shipped a 13KB graph whose weights lived in a sidecar.
        self.assertEqual(v7.EMBED, v6.EMBED)

    def test_torchaudio_shim_is_byte_identical_to_v6(self):
        # FIX 1/FIX 2.
        self.assertEqual(v7.SHIM, v6.SHIM)

    def test_metrics_patch_is_byte_identical_to_v6(self):
        self.assertEqual(v7.METRICS_PATCH, v6.METRICS_PATCH)


class TestTrainOnlyPipeline(unittest.TestCase):
    # The literal flag also appears in prose above, so ordering assertions
    # anchor on the actual invocation rather than the first mention.
    TRAIN_CMD = "$T --training_config my_model.yaml --train_model"

    def setUp(self):
        self.src = v7.PIPELINE
        self.train_at = self.src.index(self.TRAIN_CMD)

    def test_pipeline_is_valid_bash(self):
        # A syntax error here is not caught until the VM runs it, by which
        # point it has cost a session -- and sessions are quota-limited.
        f = tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False)
        f.write(self.src)
        f.close()
        self.addCleanup(os.remove, f.name)
        subprocess.run(["bash", "-n", f.name], check=True)

    def test_generation_and_augmentation_are_gone(self):
        self.assertNotIn("--augment_clips", self.src)
        self.assertNotIn("--generate_clips", self.src)

    def test_does_not_restore_or_wait_for_clips(self):
        # The clips are 1.54GB and irrelevant now: the features are downstream
        # of them. Re-uploading them would cost 20 minutes for nothing.
        self.assertNotIn("clips.part", self.src)
        self.assertNotIn(".clips_uploaded", self.src)

    def test_clones_the_piper_fork_train_py_imports_unconditionally(self):
        # ww67j died here. train.py:661 does `from generate_samples import
        # generate_samples` at MODULE level, so the import runs even under
        # --train_model with no generation in sight. "Not reachable from
        # training" was true of execution and false of imports.
        self.assertIn("piper-sample-generator", self.src)
        self.assertLess(self.src.index("piper-sample-generator"),
                        self.train_at)

    def test_keeps_fix_6_weights_only_for_generate_samples(self):
        # generate_samples.py unpickles a full nn.Module; torch>=2.6 defaults
        # weights_only=True and refuses. It is imported, so it must parse.
        self.assertIn("weights_only=False", self.src)

    def test_does_not_run_audio_prep(self):
        # audioset/fma/mit_rirs exist to feed augmentation, which is done.
        self.assertNotIn("audio_prep.py", self.src)

    def test_waits_for_the_features_sentinel_before_training(self):
        self.assertIn(".features_uploaded", self.src)
        wait = self.src.index(".features_uploaded")
        train = self.train_at
        self.assertLess(wait, train)

    def test_restores_each_feature_file_from_its_chunks(self):
        for f in ["positive_features_train", "negative_features_train",
                  "positive_features_test", "negative_features_test"]:
            self.assertIn(f, self.src)

    def test_restores_positive_test_clips_before_training(self):
        # ww67j's second attempt died at train.py:766 with
        # `ValueError: high <= 0` out of np.random.randint, because
        # train.py:763 globs positive_test for wavs and 766 samples 50 of them
        # to take a median duration for config["total_length"]. That runs at
        # module level, before --train_model is consulted, so an empty
        # directory is fatal. Only this one split is needed: the augmentation
        # that consumes the other three is gated behind --augment_clips.
        self.assertIn("postest.tgz", self.src)
        self.assertLess(self.src.index("postest.tgz"), self.train_at)

    def test_waits_for_the_postest_sentinel_before_unpacking(self):
        self.assertIn(".postest_uploaded", self.src)
        self.assertLess(self.src.index(".postest_uploaded"),
                        self.src.index("POSTEST_RESTORED"))

    def test_aborts_when_positive_test_is_short(self):
        # A truncated clip restore would silently change total_length, which
        # changes the model's input width. Better to stop.
        self.assertIn("POSTEST_TOO_FEW", self.src)

    def test_verifies_feature_byte_total_and_aborts_on_mismatch(self):
        # The same integrity gate the clip restore has, for the same reason:
        # a truncated upload trains a quietly wrong model.
        self.assertIn(str(FEATURE_BYTES), self.src)
        self.assertIn("FEATURES_BYTES_MISMATCH", self.src)

    def test_still_waits_for_the_upstream_npy_files(self):
        # train.py needs validation_set_features.npy and the 17GB ACAV100M
        # feature file regardless of where our own features came from.
        self.assertIn(".npy_done", self.src)
        wait = self.src.index(".npy_done")
        train = self.train_at
        self.assertLess(wait, train)

    def test_retains_fix_8_onnxscript_before_training(self):
        # Without onnxscript, training runs to completion and then dies on the
        # export line with no checkpoint written. The weights are simply lost.
        self.assertIn("onnxscript", self.src)
        self.assertLess(self.src.index("onnxscript"),
                        self.train_at)

    def test_embeds_weights_after_training(self):
        self.assertLess(self.train_at,
                        self.src.index("embed_weights.py"))

    def test_stage_ordering(self):
        order = ["PIPELINE_SETUP_DONE", "FEATURES_RESTORED",
                 "PIPELINE_TRAIN_DONE", "PIPELINE_EMBED_DONE"]
        idx = [self.src.index(m) for m in order]
        self.assertEqual(idx, sorted(idx))

    def test_emits_the_marker_rescue_2b_polls_for(self):
        # watch_and_download.sh stages metrics + the raw log on seeing this
        # exact string; a rename here silently disables the rescue.
        self.assertIn("PIPELINE_TRAIN_DONE", self.src)

    def test_writes_the_embedded_model_where_rescue_3_looks(self):
        # EMBEDDED_READY is emitted by check_onnx.py, not by the pipeline --
        # the probe reports it once this exact path exists, and the watcher
        # downloads from it. The pipeline's job is to produce the file.
        self.assertIn("hey_67_embedded.onnx", v7.EMBED)


if __name__ == "__main__":
    unittest.main()
