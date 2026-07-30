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

# ---------------------------------------------------------------- shim source
# FIX 2: torchaudio >=2.9 removed info()/load()/save(); torch_audiomentations
# 0.11.0 (pinned by the notebook) calls them. Back them with soundfile.
SHIM = r'''
# --- OWW_COMPAT_SHIM --------------------------------------------------------
def _oww_compat_info(uri, *args, **kwargs):
    from types import SimpleNamespace as _NS
    import soundfile as _sf
    _i = _sf.info(str(uri))
    return _NS(num_frames=_i.frames, sample_rate=_i.samplerate,
               num_channels=_i.channels, bits_per_sample=16,
               encoding=str(_i.subtype))


def _oww_compat_load(uri, frame_offset=0, num_frames=-1, normalize=True,
                     channels_first=True, format=None, buffer_size=4096):
    import soundfile as _sf
    import torch as _torch
    _frames = -1 if num_frames in (-1, None) else int(num_frames)
    _data, _sr = _sf.read(str(uri), start=int(frame_offset), frames=_frames,
                          dtype="float32", always_2d=True)
    _t = _torch.from_numpy(_data)          # (time, channel)
    if channels_first:
        _t = _t.transpose(0, 1).contiguous()
    return _t, _sr


if "info" not in globals():
    info = _oww_compat_info
if "load" not in globals():
    load = _oww_compat_load
# --- end OWW_COMPAT_SHIM ----------------------------------------------------
'''

# ------------------------------------------------------------- audio prep src
AUDIO_PREP = r'''
import io, os
from pathlib import Path

import datasets, numpy as np, pyarrow.parquet as pq
import scipy.io.wavfile, scipy.signal, soundfile as sf
from tqdm import tqdm

os.chdir("/content")

# MIT room impulse responses
out = "./mit_rirs"; os.makedirs(out, exist_ok=True)
if len(os.listdir(out)) < 200:
    rir = datasets.load_dataset("davidscripka/MIT_environmental_impulse_responses",
                                split="train", streaming=True)
    for row in tqdm(rir):
        name = row["audio"]["path"].split("/")[-1]
        scipy.io.wavfile.write(os.path.join(out, name), 16000,
                               (row["audio"]["array"] * 32767).astype(np.int16))
print("mit_rirs:", len(os.listdir(out)), flush=True)

# FIX 7: AudioSet's bal_train09.tar is a 404 - the dataset is parquet shards
# now. datasets==2.14.6's non-streaming parquet loader also crashes on Colab's
# pyarrow, so read the shard with pyarrow and decode with soundfile.
out = "./audioset_16k"; os.makedirs(out, exist_ok=True)
if len(os.listdir(out)) < 400:
    os.makedirs("/content/audioset", exist_ok=True)
    shard = "/content/audioset/00.parquet"
    if not os.path.exists(shard) or os.path.getsize(shard) < 1_000_000:
        os.system('wget -q -c -O %s "https://huggingface.co/datasets/agkphysics/'
                  'AudioSet/resolve/main/data/bal_train/00.parquet"' % shard)
    written = len(os.listdir(out))
    for batch in pq.ParquetFile(shard).iter_batches(batch_size=32, columns=["audio"]):
        for v in batch.column("audio").to_pylist():
            try:
                data, sr = sf.read(io.BytesIO(v["bytes"]), dtype="float32")
            except Exception:
                continue
            if data.ndim > 1:
                data = data.mean(axis=1)
            if sr != 16000:
                data = scipy.signal.resample(data, int(len(data) * 16000 / sr))
            if len(data) < 1600:
                continue
            base = os.path.splitext(os.path.basename(str(v.get("path") or f"c{written}")))[0]
            scipy.io.wavfile.write(os.path.join(out, base + ".wav"), 16000,
                                   (data * 32767).astype(np.int16))
            written += 1
print("audioset_16k:", len(os.listdir(out)), flush=True)

# Free Music Archive (music negatives)
out = "./fma"; os.makedirs(out, exist_ok=True)
target = 1 * 3600 // 30
if len(os.listdir(out)) < target:
    fma = datasets.load_dataset("rudraml/fma", name="small", split="train", streaming=True)
    fma = iter(fma.cast_column("audio", datasets.Audio(sampling_rate=16000)))
    for _ in tqdm(range(target)):
        row = next(fma)
        name = row["audio"]["path"].split("/")[-1].replace(".mp3", ".wav")
        scipy.io.wavfile.write(os.path.join(out, name), 16000,
                               (row["audio"]["array"] * 32767).astype(np.int16))
print("fma:", len(os.listdir(out)), flush=True)
print("AUDIO_PREP_DONE", flush=True)
'''

# --------------------------------------------------------------- config src
CONFIG = r'''
import yaml
with open("/content/openwakeword/examples/custom_model.yml") as f:
    c = yaml.load(f.read(), yaml.Loader)

c["target_phrase"] = ["hey six seven"]
c["model_name"] = "hey_six_seven"
# v4: hit the documented MINIMUM. openWakeWord's own custom_model.yml says of
# n_samples: "minimum of 20,000 recommended, often 100,000+ is best". Every run
# so far (5000, 8000) was far under that, which is the likely cause of the
# bimodal on-device behaviour: confident 0.55-0.83 on memorised variants, blind
# 0.02-0.17 on everything else, with nothing in between. Real-world recall 4/10.
c["n_samples"] = 20000
c["n_samples_val"] = 2500
c["steps"] = 20000
c["background_paths"] = ["./audioset_16k", "./fma"]
c["rir_paths"] = ["./mit_rirs"]
c["false_positive_validation_data_path"] = "validation_set_features.npy"
c["feature_data_files"] = {"ACAV100M_sample":
                           "openwakeword_features_ACAV100M_2000_hrs_16bit.npy"}
c["output_dir"] = "/content/my_custom_model"
# FIX 3: train.py needs dscripka's fork layout (generate_samples.py at root),
# not rhasspy's package layout that the notebook clones.
c["piper_sample_generator_path"] = "/content/piper-sample-generator-dscripka"

with open("/content/my_model.yaml", "w") as f:
    yaml.dump(c, f)
print("config written: n_samples=%s steps=%s" % (c["n_samples"], c["steps"]))
'''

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

# ------------------------------------------------------- FIX 9: embed weights
# torch 2.9 writes the weights to a sidecar .onnx.data. onnx.load() resolves it
# transparently *on this machine*, which is exactly why the problem is invisible
# here and fatal on the phone. Re-save with save_as_external_data=False and
# assert the result carries no external-data reference before we trust it.
EMBED = r'''
import os, sys
import onnx

SRC = "/content/my_custom_model/hey_six_seven.onnx"
DST = "/content/my_custom_model/hey_67_embedded.onnx"

print("src exists:", os.path.exists(SRC), "size:", os.path.getsize(SRC))
sidecar = SRC + ".data"
print("sidecar exists:", os.path.exists(sidecar),
      os.path.getsize(sidecar) if os.path.exists(sidecar) else "")

# load_external_data defaults True, so this pulls the sidecar into the proto.
m = onnx.load(SRC)
onnx.save_model(m, DST, save_as_external_data=False)

size = os.path.getsize(DST)
print("EMBEDDED_SIZE", size)

# Verify: no initializer may still point at an external file, and the result
# must be meaningfully larger than the bare graph.
raw = open(DST, "rb").read()
if b".onnx.data" in raw or b"external_data" in raw:
    print("EMBED_FAILED still references external data")
    sys.exit(1)

reloaded = onnx.load(DST)
onnx.checker.check_model(reloaded)
n_init = len(reloaded.graph.initializer)
print("initializers:", n_init)
if n_init == 0 or size < 50_000:
    print("EMBED_FAILED suspiciously small/empty: size=%d inits=%d" % (size, n_init))
    sys.exit(1)

for i in reloaded.graph.input:
    dims = [(d.dim_value if d.HasField("dim_value") else d.dim_param)
            for d in i.type.tensor_type.shape.dim]
    print("INPUT", repr(i.name), dims)
for o in reloaded.graph.output:
    dims = [(d.dim_value if d.HasField("dim_value") else d.dim_param)
            for d in o.type.tensor_type.shape.dim]
    print("OUTPUT", repr(o.name), dims)

print("EMBED_OK")
'''

# PIPELINE: stub in this task. Tasks 2/3 fill it in with the restore-from-
# banked-clips shell pipeline (see module docstring, RESTORE above).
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
