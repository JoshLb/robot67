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
