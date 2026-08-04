"""WS19 rescue: train only, from the locally banked augmented features.

ww67i was reclaimed by the free tier at 84% of training (16,842/20,000 steps).
watch_and_download.sh's rescue 2 had already staged all four augmented feature
sets locally -- 264MB that cost ~40 minutes of generation and augmentation to
produce. This script is the other half of that insurance, which was never
written: v6 only knows how to run the whole pipeline, so retrying with it
would redo the 40 minutes and meet the same reclaim line again.

v7 is v6 with everything upstream of the features deleted -- no generation, no
1.54GB clip restore, no augmentation, no audio prep -- leaving setup, the
feature restore, training, and the weight embedding. That is ~15 minutes of VM
time instead of ~75, which is the first configuration today that sits
comfortably inside the ~60 minute reclaim line.

SHIM, CONFIG, METRICS_PATCH and EMBED are byte-identical to v6 and are checked
as such by tests/test_train_only_v7.py. Nothing about the model changes: the
features being reused ARE the ww67g/ww67i augmentation, so any config drift
would make the result uninterpretable against the 4/10 ww67b baseline.

Upload the features alongside this with:
  CLIPDIR=/mnt/c/Users/joshu/ww67-clips/run/features PATTERN='*.npy' \
  TAG=features SENTINEL_REMOTE=/content/.features_uploaded \
  EXPECT_BYTES=276480512 SESS=<sess> ./upload_clips.sh
"""
import os
import subprocess

# ---------------------------------------------------------------- shim source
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

# ------------------------------------------------------------------ pipeline
PIPELINE = r"""
set -uxo pipefail
cd /content
PY=/usr/bin/python3
T=openwakeword/openwakeword/train.py

# Big feature files first, in the background - they are the long pole and need
# no python deps. train.py needs these regardless of where our own augmented
# features came from: the ACAV100M file backs feature_data_files and
# validation_set_features.npy backs false_positive_validation_data_path.
BASE=https://huggingface.co/datasets/davidscripka/openwakeword_features/resolve/main
( wget -q -c -O openwakeword_features_ACAV100M_2000_hrs_16bit.npy \
    $BASE/openwakeword_features_ACAV100M_2000_hrs_16bit.npy &&
  wget -q -c -O validation_set_features.npy $BASE/validation_set_features.npy &&
  echo NPY_DONE > /content/.npy_done ) > /content/logs/npy.log 2>&1 &

# audioset/fma/mit_rirs and the audio prep stage exist to produce and augment
# clips; that work is done and banked, and nothing in --train_model executes
# it. The piper fork is a different story and cost ww67j: train.py:661 does
# `from generate_samples import generate_samples` at MODULE level, so the
# import runs even with no generation in sight. "Not reachable from training"
# was true of execution and false of imports. The clone and its phonemizer
# deps must be present for train.py to parse at all; only the 700MB voice
# checkpoint is genuinely generation-time and stays skipped.
# FIX 3: dscripka's fork, not rhasspy's.
[ -d piper-sample-generator-dscripka ] || \
  git clone --depth 1 https://github.com/dscripka/piper-sample-generator piper-sample-generator-dscripka
[ -d openwakeword ] || git clone --depth 1 https://github.com/dscripka/openwakeword
pip install -q -e ./openwakeword
pip install -q webrtcvad mutagen==1.47.0 torchinfo==1.8.0 torchmetrics==1.2.0 \
  speechbrain==0.5.14 audiomentations==0.33.0 torch-audiomentations==0.11.0 \
  acoustics==0.2.6 pronouncing==0.2.0 datasets==2.14.6 deep-phonemizer==0.0.19
# FIX 8: torch 2.9's torch.onnx.export imports onnxscript, which is NOT a torch
# dependency and is absent on Colab. Without it, training runs to completion and
# then dies on the export line with no checkpoint written - the weights are lost
# and the whole run has to be repeated. Install it BEFORE training.
pip install -q onnx onnxscript
# FIX 4: the fork needs espeak_phonemizer + native espeak-ng. generate_samples
# imports it at module level, so this is import-time, not generation-time.
apt-get -qq update && apt-get -qq install -y espeak-ng libespeak-ng1
pip install -q espeak_phonemizer
# numba/librosa need numpy<2.1. LAST.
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
# weights_only=True and refuses. It is imported, so it must at least parse.
sed -i 's/^    model = torch\.load(model_path)$/    model = torch.load(model_path, weights_only=False)/' \
  /content/piper-sample-generator-dscripka/generate_samples.py

# The config still names these paths (it must stay byte-identical to ww67g's).
# They fed augmentation, which is done, but a missing path is a needless way
# to lose a quota-limited run, so they exist and are empty.
mkdir -p /content/audioset_16k /content/fma /content/mit_rirs
mkdir -p /content/my_custom_model/hey_six_seven

$PY -c "import torchaudio; print('torchaudio', torchaudio.__version__, 'info:', hasattr(torchaudio,'info'), 'load:', hasattr(torchaudio,'load'))"
$PY -c "import onnxscript; print('onnxscript', onnxscript.__version__)"
echo "PIPELINE_SETUP_DONE"

$PY /content/write_config.py

# Observability only - see METRICS_PATCH. Exits 0 even when it declines to
# patch, so it can never cost a run. This is the first run where the
# per-checkpoint landscape has ever been recorded.
$PY /content/patch_metrics.py

# ---------------------------------------------------------------------------
# RESTORE the banked augmented features.
#
# upload_clips.sh sends each .npy in 25MiB chunks named <file>.npy.KKK,
# because a 122MB body is rejected by the Colab proxy with an SSL EOF (the
# failure that cost ww67h). The uploader writes /content/.features_uploaded
# LAST, so waiting on that sentinel is what makes the concurrency safe.
# ---------------------------------------------------------------------------
echo "WAITING_FOR_FEATURES"
for i in $(seq 1 120); do
  [ -f /content/.features_uploaded ] && break
  sleep 15
done
if [ ! -f /content/.features_uploaded ]; then
  echo "FEATURES_UPLOAD_TIMEOUT after 30 min"
  exit 9
fi

D=/content/my_custom_model/hey_six_seven
for f in positive_features_train negative_features_train \
         positive_features_test negative_features_test; do
  cat /content/$f.npy.* > $D/$f.npy
  RC=$?
  if [ "$RC" -ne 0 ]; then
    echo "FEATURES_UNPACK_FAILED $f rc=$RC"
    exit 12
  fi
  echo "RESTORED $f $(stat -c %s $D/$f.npy)"
done

TOTAL=$(cat $D/positive_features_train.npy $D/negative_features_train.npy \
            $D/positive_features_test.npy $D/negative_features_test.npy | wc -c)
echo "FEATURES_INPUT_BYTES $TOTAL (expect 276480512)"
case "$TOTAL" in ''|*[!0-9]*) echo "FEATURES_BYTES_UNREADABLE got=[$TOTAL]"; exit 10;; esac
if [ "$TOTAL" -ne 276480512 ]; then
  echo "FEATURES_BYTES_MISMATCH got=$TOTAL want=276480512"
  exit 10
fi
echo "FEATURES_RESTORED"

# ---------------------------------------------------------------------------
# RESTORE the positive_test clips.
#
# train.py:763 globs positive_test for wavs and 766 samples 50 of them to take
# a median duration for config["total_length"]. That runs at MODULE level,
# before --train_model is consulted, so an empty directory is fatal:
# `ValueError: high <= 0` out of np.random.randint. It killed ww67j's second
# attempt. Only this one split is needed -- the augmentation that consumes the
# other three splits is gated behind the augmentation flag, never passed here.
# 2500 clips, 74MB packed, against 1.54GB for the full bank.
# ---------------------------------------------------------------------------
echo "WAITING_FOR_POSTEST"
for i in $(seq 1 120); do
  [ -f /content/.postest_uploaded ] && break
  sleep 15
done
if [ ! -f /content/.postest_uploaded ]; then
  echo "POSTEST_UPLOAD_TIMEOUT after 30 min"
  exit 13
fi

cat /content/postest.tgz.* | tar -C /content/my_custom_model -xzf -
RC=$?
if [ "$RC" -ne 0 ]; then
  echo "POSTEST_UNPACK_FAILED rc=$RC"
  exit 13
fi
NPOS=$(ls $D/positive_test 2>/dev/null | wc -l)
echo "POSTEST_CLIPS $NPOS"
# A short restore would silently change the median duration, and with it
# total_length -- which is the model's input width.
if [ "$NPOS" -lt 2000 ]; then
  echo "POSTEST_TOO_FEW $NPOS"
  exit 13
fi
echo "POSTEST_RESTORED"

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


FILES = {
    "/content/torchaudio_compat_shim.py": SHIM,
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
    print("train-only pipeline v7 launched -> /content/logs/pipeline.log")


if __name__ == "__main__":
    main()
