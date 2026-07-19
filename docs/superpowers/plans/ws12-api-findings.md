# WS12 API Findings: `record`, `flutter_onnxruntime`, `openWakeWord`

Verified against live documentation/source on 2026-07-19. Sources are cited inline;
anything not confirmable is called out explicitly rather than guessed.

---

## 1. `record` package

**Source:** https://pub.dev/packages/record (v7.1.1, published ~20 days before 2026-07-19),
API reference https://pub.dev/documentation/record/latest/, specifically the
`AudioRecorder`, `RecordConfig`, and `AudioEncoder` pages.

### 1.1 Method to start a raw PCM stream — CONFIRMED (with correction)

The brief's guess is correct in shape but the return type needs a small correction:

```dart
Future<Stream<Uint8List>> startStream(RecordConfig config)
```

- Class: `AudioRecorder` (not a static/top-level function).
- It is `Future<Stream<Uint8List>>` — you must `await` the call to get the `Stream<Uint8List>`,
  it does not return the stream synchronously.

Usage pattern from the package's own example:
```dart
final record = AudioRecorder();
if (await record.hasPermission()) {
  final stream = await record.startStream(const RecordConfig(encoder: AudioEncoder.pcm16bits));
  stream.listen((data) { /* data is raw PCM bytes, Uint8List */ });
}
```

### 1.2 `RecordConfig` fields for 16 kHz / 16-bit / mono PCM — CONFIRMED

Full constructor parameter list (from `RecordConfig` API page):

| Field | Type | Default | Notes |
|---|---|---|---|
| `encoder` | `AudioEncoder` | `AudioEncoder.aacLc` | **Set to `AudioEncoder.pcm16bits`** — "Linear PCM 16 bit per sample" |
| `bitRate` | `int` | `128000` | irrelevant for raw PCM |
| `sampleRate` | `int` | `44100` | **Set to `16000`** |
| `numChannels` | `int` | `2` | **Set to `1`** for mono |
| `device` | `InputDevice?` | `null` | optional input device selection |
| `autoGain` | `bool` | `false` | |
| `echoCancel` | `bool` | `false` | |
| `noiseSuppress` | `bool` | `false` | |
| `androidConfig` | `AndroidRecordConfig` | `const AndroidRecordConfig()` | |
| `iosConfig` | `IosRecordConfig` | `const IosRecordConfig()` | |
| `audioInterruption` | `AudioInterruptionMode` | `AudioInterruptionMode.pause` | |
| `streamBufferSize` | `int?` | `null` | platform-dependent chunk size hint for the stream callback |

So the config for openWakeWord's required format is:

```dart
const RecordConfig(
  encoder: AudioEncoder.pcm16bits,
  sampleRate: 16000,
  numChannels: 1,
)
```

`AudioEncoder.pcm16bits` was confirmed as an actual enum value (distinct from `AudioEncoder.wav`,
which is "pcm16bit with headers" — i.e. `wav` wraps the same bit depth in a WAV container/header,
while `pcm16bits` is truly headerless raw PCM, which is what we want for a byte stream to feed
into inference).

### 1.3 Stopping/disposing — CONFIRMED

From `AudioRecorder` API page:

- `Future<String?> stop()` — "Stops recording session and release internal recorder resource." Returns the file path if recording to file (irrelevant for streaming use, will be `null`/unused here).
- `Future<void> cancel()` — "Stops and discards/deletes the file/blob."
- `Future<void> dispose()` — "Disposes the recorder." Always call this when done with the `AudioRecorder` instance (e.g. in a widget's `dispose()`).

For a stream-based recorder that isn't writing to a file, `stop()` is the correct call to end
the stream (it stops the underlying platform recorder and closes the Dart `Stream`), followed by
`dispose()` to release the recorder object itself. `cancel()` is documented in file/blob terms and
is not needed for the pure-streaming case.

### 1.4 Permission handling — CONFIRMED

`AudioRecorder` exposes:

```dart
Future<bool> hasPermission({bool request = true})
```
"Checks and optionally requests for audio record permission."

Key finding: **`hasPermission()` requests the permission itself by default** (`request: true` is
the default parameter value) — it is not merely a check. Calling `await record.hasPermission()`
will trigger the native OS permission dialog if not yet granted, and return whether it ended up
granted.

The package's own usage example calls `hasPermission()` before `startStream()`/`start()`; it does
**not** state that `startStream()`/`start()` will silently self-request permission if you skip
that call — the documented pattern is explicit `hasPermission()` first.

Native manifest/plist entries are still required regardless of who triggers the runtime prompt:
- Android: `RECORD_AUDIO` permission in `AndroidManifest.xml`.
- iOS/macOS: `NSMicrophoneUsageDescription` in `Info.plist`.

**Regarding double-prompting with `speech_to_text`:** since `hasPermission()`'s default behavior
is "request if not already granted, otherwise just report granted," calling it after
`speech_to_text` has already obtained `RECORD_AUDIO` will **not** show a second OS dialog — it
will simply return `true` immediately. It is still correct/necessary to call
`record.hasPermission()` before `startStream()` (cheap, no-op if already granted); there is no
need for a *separate* permission-request mechanism beyond that call.

---

## 2. `flutter_onnxruntime` package

**Source:** https://pub.dev/packages/flutter_onnxruntime (v1.8.2, published ~6 days before
2026-07-19; ONNX Runtime native version 1.23.0), API reference
https://pub.dev/documentation/flutter_onnxruntime/latest/, specifically `OnnxRuntime`,
`OrtSession`, `OrtValue` pages, and GitHub repo https://github.com/masicai/flutter_onnxruntime.

### 2.1 Loading a model from a Flutter asset — CONFIRMED

Entry point class is `OnnxRuntime`:

```dart
final ort = OnnxRuntime();
final session = await ort.createSessionFromAsset(String assetKey, {OrtSessionOptions? options});
// returns Future<OrtSession>
```

Example from the package docs:
```dart
final session = await ort.createSessionFromAsset('assets/models/addition_model.onnx');
```

(The asset must be registered under `flutter.assets` in `pubspec.yaml` as usual.)

A sibling method exists for non-asset (filesystem) paths:
```dart
Future<OrtSession> createSession(String modelPath, {OrtSessionOptions? options})
```
— not needed for our case since models ship as Flutter assets, but noted in case bundled models
need to be copied to a temp path first for any reason.

### 2.2 Running inference / tensor construction — CONFIRMED

**Building an input tensor from a `List<double>`/`Float32List`:**

```dart
static Future<OrtValue> OrtValue.fromList(dynamic data, List<int> shape)
```

Example (from docs):
```dart
final inputs = {
  'A': await OrtValue.fromList([1, 1, 1], [3]),
  'B': await OrtValue.fromList([2, 2, 2], [3]),
};
```

`data` is a Dart list (a `List<double>` or `Float32List` for float32 tensors); `shape` is the
tensor's dimensions as `List<int>`. The input map's keys must match the ONNX model's declared
input tensor names.

**Running inference:**

```dart
Future<Map<String, OrtValue>> OrtSession.run(
  Map<String, OrtValue> inputs, {
  OrtRunOptions? options,
})
```

Example: `final outputs = await session.run(inputs);`

**Reading the output back:**

```dart
Future<List> OrtValue.asList()          // nested/shaped list
Future<List> OrtValue.asFlattenedList() // flat 1D list
```

Example: `print(await outputs['C']!.asList());`

There is also `Future<OrtValue> OrtValue.to(OrtDataType targetType)` for converting a tensor's
element type after creation, if a dtype mismatch needs correcting.

### 2.3 Three concurrent sessions in one isolate — **NOT EXPLICITLY DOCUMENTED**

I could not find explicit confirmation in the pub.dev docs, API reference, or GitHub README that
loading three separate `OrtSession` instances (melspectrogram, embedding, classifier) and running
them sequentially in the same isolate is supported without conflict. The package's own examples
(a simple two-input addition model, and a separate image-classification example repo) each
demonstrate only a single session at a time — no multi-model example was found.

What is structurally true from the API shape, but is inference rather than a documented guarantee:
`OnnxRuntime.createSessionFromAsset()` returns an independent `OrtSession` object each call, and
each `OrtSession` exposes its own `run()` — there is nothing in the documented API that implies a
single shared/global session slot, which is the pattern that would make concurrent sessions
unsafe. Native ONNX Runtime itself (the underlying C++ library this plugin wraps) supports
multiple independent `InferenceSession`s in one process as a matter of course.

**Recommendation for Task 2:** treat this as an assumption to validate empirically (load all
three models and run a smoke-test inference chain early), not as a verified fact. If it breaks,
the fallback is to confirm session lifecycle/threading notes directly in the GitHub issue tracker
at https://github.com/masicai/flutter_onnxruntime/issues before assuming a workaround is needed.

---

## 3. openWakeWord model I/O shapes

**Source:** https://github.com/dscripka/openWakeWord — README.md (architecture section, "Model
Architecture") plus the actual Python reference implementation, `openwakeword/utils.py`
(`AudioFeatures` class) and `openwakeword/model.py` (`Model.predict`), fetched directly from
`raw.githubusercontent.com/dscripka/openWakeWord/main/`. The README states the high-level
pipeline description but does **not** itself publish exact tensor shapes/constants — those are
only in the source code, which is authoritative here (it's the reference implementation the ONNX
models were built for/against).

### 3.1 `melspectrogram.onnx` input shape — CONFIRMED

- Model is invoked as `melspec_model.run(None, {'input': x})` — **input tensor name is `'input'`**.
- `x` shape is `(1, n_samples)`, dtype `float32` (raw int16 PCM samples cast to float32, values
  NOT normalized to [-1,1] — they're used as raw int16-range magnitudes).
- The framework's standard streaming chunk size is **1280 samples** (80 ms @ 16 kHz), per both the
  README ("Models process a stream of audio data in 80 ms frames") and code
  (`openwakeword/utils.py` `_streaming_features`: `if self.accumulated_samples + x.shape[0] >= 1280`).
  The model itself is not hard-coded to exactly 1280 — `_get_melspectrogram` accepts variable-length
  input — but 1280 samples/80 ms is the framework's canonical frame size and what the buffering
  logic is built around.
- Output requires a post-processing transform before being used downstream:
  `spec = melspec_transform(spec)` where the default transform is `lambda x: x/10 + 2`
  (this exists to numerically match Google's original TF implementation — must be replicated in
  Dart if reimplementing the pipeline manually rather than trusting the ONNX graph to include it).

### 3.2 `melspectrogram.onnx` output shape / `embedding_model.onnx` input shape — CONFIRMED

- Melspectrogram output: shape `(frames, 32)` after squeeze — **32 mel bins is fixed**
  (`mel_bins = 32  # fixed by melspectrogram model`, comment in `utils.py`).
  For a single 1280-sample (80 ms) chunk, this yields 5 new frames (per
  `n_frames = ceil(x.shape[1]/160 - 3)` used in batch mode, i.e. 1280/160 - 3 = 5).
- These frames accumulate in a rolling `melspectrogram_buffer` (shape `(n_frames_total, 32)`,
  capped at `melspectrogram_max_len = 970` frames / ~10s).
- Embedding model input: a **sliding window of 76 melspectrogram frames**, reshaped to
  `(batch, 76, 32, 1)` — i.e. `window_size = 76` frames of 32 mel bins each, with a trailing
  channel dim of 1. Windows advance with `step_size = 8` frames (this stride matters for how often
  new embeddings become available, not for the tensor shape itself).
- Embedding model is invoked as `embedding_model.run(None, {'input_1': x})[0].squeeze()` —
  **input tensor name is `'input_1'`**.

### 3.3 `embedding_model.onnx` output shape / classifier input & window — CONFIRMED (with one nuance)

- Embedding model output: **96-dimensional vector per window**
  (`embedding_dim = 96  # fixed by embedding model`, comment in `utils.py`).
- These 96-dim embeddings accumulate in a `feature_buffer`, capped at
  `feature_buffer_max_len = 120` frames (~10 seconds of embedding history).
- **Classifier window size is NOT a fixed openWakeWord-framework constant — it is read dynamically
  from each classifier ONNX model's own declared input shape at runtime**, in `model.py`:
  ```python
  self.model_inputs[mdl_name] = self.models[mdl_name].get_inputs()[0].shape[1]
  ```
  and then features are pulled with `self.preprocessor.get_features(self.model_inputs[mdl])` —
  i.e. "however many embedding frames this specific classifier model declares as its input shape."
  In practice, published pretrained classifier models (e.g. `alexa`, `hey_jarvis`, `hey_mycroft`)
  use a **window of 16 embedding frames** (this matches `get_features`'s default parameter
  `n_feature_frames: int = 16`, which is used as a fallback/default elsewhere in the codebase),
  but this is a per-model property, not a hard constant — **the correct approach for a Dart
  implementation is to read the classifier ONNX model's actual input shape at load time (ONNX
  Runtime exposes input shape metadata) rather than hard-coding `16`.**

### 3.4 Classifier output format — CONFIRMED

Single-class (typical wake-word) models: sigmoid confidence score, read from the output tensor as
`prediction[0][0][0]` — i.e. output tensor shape `(1, 1, 1)`, a single scalar per invocation,
value in `[0, 1]` where higher = more confident a wake word was detected. Confirmed by
`model.py`:
```python
if self.model_outputs[mdl] == 1:
    predictions[mdl] = prediction[0][0][0]
```
Multi-class models (rare, e.g. models covering several wake phrases in one classifier) instead
have `model_outputs[mdl] != 1` and index per-class: `prediction[0][0][int(int_label)]` — not
relevant for a single "Hey 67" wake word but noted in case a downloaded model turns out to be
multi-class. The README corroborates the general framing: "return a score between 0 and 1 for
each frame indicating the confidence that a wake word/phrase has been detected."

Two additional behaviors from `model.py` worth carrying into Task 2's design:
- The first 5 prediction frames after model init/reset are forced to `0.0`
  (`if len(self.prediction_buffer[cls]) < 5: predictions[cls] = 0.0`) — a warm-up/debounce period.
- If fewer than 1280 samples have accumulated since the last inference, the classifier is not
  re-run; the previous frame's score is returned unchanged (or `0` if there is no previous score
  yet).

---

## Summary of anything NOT fully confirmed

- **flutter_onnxruntime multi-session behavior (§2.3):** no explicit documentation found stating
  three concurrent `OrtSession`s in one isolate are supported/safe. API shape suggests it should
  work; recommend an early smoke test in Task 2 rather than trusting this blind.
- **Classifier embedding window size (§3.3):** not a fixed constant — must be read from the
  specific classifier model's own ONNX input shape at runtime (16 is the common value for
  existing pretrained models, but should not be hard-coded without verifying against whatever
  classifier `.onnx` file is actually bundled for "Hey 67").

Everything else above (record streaming API, RecordConfig fields, permission handling,
flutter_onnxruntime session/tensor API, openWakeWord tensor shapes and I/O tensor names) is
confirmed directly from current published documentation and/or the reference source code.
