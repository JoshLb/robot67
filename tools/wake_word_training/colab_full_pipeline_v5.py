# @title One-shot end-to-end wake-word training pipeline v2 (detached)
#
# v2 changes over colab_full_pipeline.py, all from the 2026-07-27 run:
#   FIX 8  - pip install onnxscript. torch 2.9's torch.onnx.export imports it;
#            without it training completes, then throws away the result at the
#            very last line (no checkpoint is written, so the weights are lost).
#   FIX 9  - EMBED THE WEIGHTS. torch 2.9 exports the graph and writes weights
#            to a sidecar 'hey_six_seven.onnx.data'. Downloading only the .onnx
#            yields a ~13KB graph that fails on-device with
#            "file_size: No such file or directory [...onnx.data]".
#            Re-save self-contained and download THAT file.
#   PARAMS - n_samples 5000 -> 12000, steps 10000 -> 12000, to lift recall
#            (the 5000-sample model scored recall 0.335 / accuracy 0.668).
#
# Launch with:
#   colab exec -s <session> --timeout 200 -f colab_full_pipeline_v2.py
# then poll /content/logs/pipeline.log for the PIPELINE_* markers.
import os
import subprocess

os.makedirs("/content/logs", exist_ok=True)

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
with open("/content/torchaudio_compat_shim.py", "w") as f:
    f.write(SHIM)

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
with open("/content/audio_prep.py", "w") as f:
    f.write(AUDIO_PREP)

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
with open("/content/write_config.py", "w") as f:
    f.write(CONFIG)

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
with open("/content/embed_weights.py", "w") as f:
    f.write(EMBED)

# ------------------------------------------------------------------ pipeline
PIPELINE = r"""
set -uxo pipefail
cd /content
PY=/usr/bin/python3
T=openwakeword/openwakeword/train.py

# Big feature files first, in the background - they are the long pole and need
# no python deps.
BASE=https://huggingface.co/datasets/davidscripka/openwakeword_features/resolve/main
( wget -q -c -O openwakeword_features_ACAV100M_2000_hrs_16bit.npy \
    $BASE/openwakeword_features_ACAV100M_2000_hrs_16bit.npy &&
  wget -q -c -O validation_set_features.npy $BASE/validation_set_features.npy &&
  echo NPY_DONE > /content/.npy_done ) > /content/logs/npy.log 2>&1 &

# FIX 3: dscripka's fork, not rhasspy's.
[ -d piper-sample-generator-dscripka ] || \
  git clone --depth 1 https://github.com/dscripka/piper-sample-generator piper-sample-generator-dscripka
# FIX 5: the fork defaults to v1.0.0's en-us-libritts-high.pt, NOT v2.0.0's
# en_US-libritts_r-medium.pt that the notebook downloads.
mkdir -p piper-sample-generator-dscripka/models
[ -s piper-sample-generator-dscripka/models/en-us-libritts-high.pt ] || \
  wget -q -O piper-sample-generator-dscripka/models/en-us-libritts-high.pt \
    'https://github.com/rhasspy/piper-sample-generator/releases/download/v1.0.0/en-us-libritts-high.pt'

[ -d openwakeword ] || git clone --depth 1 https://github.com/dscripka/openwakeword
pip install -q -e ./openwakeword
pip install -q webrtcvad mutagen==1.47.0 torchinfo==1.8.0 torchmetrics==1.2.0 \
  speechbrain==0.5.14 audiomentations==0.33.0 torch-audiomentations==0.11.0 \
  acoustics==0.2.6 pronouncing==0.2.0 datasets==2.14.6 deep-phonemizer==0.0.19
# FIX 4: the fork needs espeak_phonemizer + native espeak-ng, not the
# notebook's piper-phonemize-cross.
apt-get -qq update && apt-get -qq install -y espeak-ng libespeak-ng1
pip install -q espeak_phonemizer
# FIX 8: torch 2.9's torch.onnx.export imports onnxscript, which is NOT a torch
# dependency and is absent on Colab. Without it, training runs to completion and
# then dies on the export line with no checkpoint written - the weights are lost
# and the whole run has to be repeated. Install it BEFORE training.
pip install -q onnx onnxscript
# numba/librosa need numpy<2.1. LAST. No kernel restart needed because every
# stage below is its own subprocess.
pip install -q "numpy==2.0.2"

mkdir -p ./openwakeword/openwakeword/resources/models
for m in embedding_model.onnx melspectrogram.onnx; do
  [ -s ./openwakeword/openwakeword/resources/models/$m ] || \
    wget -q -O ./openwakeword/openwakeword/resources/models/$m \
      https://github.com/dscripka/openWakeWord/releases/download/v0.5.1/$m
done

TA=/usr/local/lib/python3.12/dist-packages/torchaudio/__init__.py
IO=/usr/local/lib/python3.12/dist-packages/torch_audiomentations/utils/io.py
# FIX 1: set_audio_backend removed in torchaudio 2.1+ (module-level, no-op).
sed -i 's|^torchaudio.set_audio_backend|# removed in torchaudio 2.1+: torchaudio.set_audio_backend|' $IO
# FIX 2: install the info()/load() shim.
grep -q OWW_COMPAT_SHIM $TA || cat /content/torchaudio_compat_shim.py >> $TA
# FIX 6: generate_samples.py unpickles a full nn.Module; torch>=2.6 defaults
# weights_only=True and refuses.
sed -i 's/^    model = torch\.load(model_path)$/    model = torch.load(model_path, weights_only=False)/' \
  /content/piper-sample-generator-dscripka/generate_samples.py

$PY -c "import torchaudio; print('torchaudio', torchaudio.__version__, 'info:', hasattr(torchaudio,'info'), 'load:', hasattr(torchaudio,'load'))"
$PY -c "import onnxscript; print('onnxscript', onnxscript.__version__)"
echo "PIPELINE_SETUP_DONE"

$PY /content/audio_prep.py
$PY /content/write_config.py

$PY $T --training_config my_model.yaml --generate_clips
echo "PIPELINE_GENERATE_DONE rc=$?"

# ---------------------------------------------------------------------------
# v5 CLIP STAGING - the fix for the ww67f loss.
#
# Generation is the long pole (~50 min at n_samples=20000) and until now it was
# the ONLY stage with no checkpoint after it. ww67f completed generation cleanly
# and then died 13 min into augmentation, throwing all 50 minutes away because
# the first staged artifact (the features) comes after augmentation.
#
# Tar the clips here and let the watcher pull them down. Split into 200MB parts
# so a slow ~1GB transfer degrades into "retry one part" rather than
# "start the hour again". A future run that uploads these skips generation
# entirely: ~35 min instead of ~85, comfortably inside the reclaim window.
# ---------------------------------------------------------------------------
rm -f /content/clips.part.*
tar -C /content/my_custom_model -czf - hey_six_seven \
  | split -b 200M -d - /content/clips.part.
ls -la /content/clips.part.*
echo "CLIPS_READY $(ls /content/clips.part.* 2>/dev/null | wc -l)"

$PY $T --training_config my_model.yaml --augment_clips
echo "PIPELINE_AUGMENT_DONE rc=$?"

# v3 INSURANCE: the augmented features are the expensive artifact (~40 min of
# generation+augmentation) and they exist ~15 min before the model does. A
# free-tier reclaim during training used to cost the entire run; with these
# staged locally it costs only a re-upload and a ~10 min retrain.
ls -la /content/my_custom_model/hey_six_seven/*.npy
echo "FEATURES_READY"

while [ ! -f /content/.npy_done ]; do echo "waiting for npy..."; sleep 20; done
ls -la /content/*.npy

# NOTE: rc=1 here is EXPECTED and harmless. The ONNX export at train.py:905
# succeeds; train.py:909 then attempts a TFLite conversion via onnx_tf (not
# installed) and throws. The app uses ONNX, not TFLite.
$PY $T --training_config my_model.yaml --train_model
echo "PIPELINE_TRAIN_DONE rc=$?"

ls -la /content/my_custom_model/

# FIX 9: fold the weight sidecar into the model before anything downloads it.
$PY /content/embed_weights.py
echo "PIPELINE_EMBED_DONE rc=$?"

echo "PIPELINE_ALL_DONE"
"""

with open("/content/pipeline.sh", "w") as f:
    f.write(PIPELINE)

subprocess.run(
    [
        "bash",
        "-c",
        "setsid nohup bash /content/pipeline.sh > /content/logs/pipeline.log 2>&1 < /dev/null & echo launched pid=$!",
    ],
    check=True,
)
print("full pipeline v2 launched -> /content/logs/pipeline.log")
