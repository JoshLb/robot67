import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:record/record.dart';

/// Accumulates raw PCM bytes and emits fixed-size frames as soon as enough
/// bytes have arrived, retaining any partial remainder across calls.
class FrameBuffer {
  FrameBuffer({required this.frameBytes});

  final int frameBytes;
  final BytesBuilder _pending = BytesBuilder();

  List<Uint8List> add(Uint8List chunk) {
    _pending.add(chunk);
    final frames = <Uint8List>[];
    var bytes = _pending.toBytes();
    while (bytes.length >= frameBytes) {
      frames.add(Uint8List.fromList(bytes.sublist(0, frameBytes)));
      bytes = bytes.sublist(frameBytes);
    }
    _pending
      ..clear()
      ..add(bytes);
    return frames;
  }
}

const int _sampleRate = 16000;
const int _frameBytes = 2560; // 80ms @ 16kHz/16-bit/mono
const double _detectionThreshold = 0.5; // starting point — tune on-device

// openWakeWord pipeline constants — confirmed against
// ws12-api-findings.md §3.1-§3.4 (openWakeWord reference source).
const int _melBins = 32; // fixed by the melspectrogram model
const int _melspecBufferMaxLen = 970; // ~10s of mel frame history
const int _embeddingWindowSize = 76; // sliding window fed to embedding model
const int _embeddingStepSize = 8; // window advance, in mel frames
const int _embeddingDim = 96; // fixed by the embedding model
const int _featureBufferMaxLen = 120; // ~10s of embedding history
// Findings §3.3: the classifier's embedding-window size is NOT a fixed
// openWakeWord constant — it should be read from the classifier model's own
// declared input shape at load time. ws12-api-findings.md does not confirm
// a flutter_onnxruntime API for reading input shape metadata, so this uses
// 16, the documented common value for existing pretrained classifier
// models (§3.3), as a fallback pending verification against the actual
// bundled hey_67.onnx.
const int _classifierWindowSize = 16;
// NOT CONFIRMED by ws12-api-findings.md: the classifier model's declared
// input tensor name. The findings doc confirms 'input' for
// melspectrogram.onnx (§3.1) and 'input_1' for embedding_model.onnx (§3.2)
// — two different names for the two confirmed models — so no safe naming
// convention can be inferred for a third, unconfirmed model. 'input' is
// used here as a placeholder pending verification once the actual bundled
// hey_67.onnx is available (see brief Prerequisite); _processFrame wraps
// the classifier call in try/catch so a wrong name fails safe (no
// detection) rather than crashing the audio pipeline.
const String _classifierInputName = 'input';
// Findings §3.4: the first 5 classifier predictions after init are a
// documented warm-up/debounce period and should be forced to 0.0.
const int _predictionWarmupCount = 5;

/// Rolling state for the streaming feature pipeline (findings §3.2-§3.3),
/// plus the "already fired this session" latch (findings §1-§2). Kept as
/// its own small class — rather than loose fields on [WakeWordDetector] —
/// so [reset] is one coherent operation ("go back to a clean listening
/// session") and so it can be unit-tested without touching the concrete
/// `AudioRecorder`/`OrtSession` I/O the rest of the detector depends on.
@visibleForTesting
class WakeWordPipelineState {
  final List<Float32List> melspecBuffer = <Float32List>[];
  final List<Float32List> embeddingBuffer = <Float32List>[];
  int melFramesSinceEmbedding = 0;
  int predictionCount = 0;

  // Set the instant a detection fires; suppresses further `onDetected()`
  // calls from frames already in flight in `_processingChain` until the
  // next `reset()` re-arms the detector (findings §1/§2 — without this, a
  // second queued frame can fire again after the caller has already
  // transitioned state on the first detection, racing its own reaction).
  bool fired = false;

  /// Clears all rolling state back to its initial/empty shape, re-arming
  /// the warm-up period and detection latch for a fresh listening session.
  /// Must be called on every `start()` — otherwise a prior detection's
  /// trailing audio (still sitting in the mel/embedding buffers) and
  /// warm-up count can cause an immediate false re-trigger the moment
  /// listening resumes, with no one speaking (finding §2).
  void reset() {
    fired = false;
    melspecBuffer.clear();
    embeddingBuffer.clear();
    melFramesSinceEmbedding = 0;
    predictionCount = 0;
  }
}

class WakeWordDetector {
  WakeWordDetector({required this.onDetected});

  final VoidCallback onDetected;

  final AudioRecorder _recorder = AudioRecorder();
  final FrameBuffer _frameBuffer = FrameBuffer(frameBytes: _frameBytes);
  final OnnxRuntime _ort = OnnxRuntime();
  StreamSubscription<Uint8List>? _subscription;
  bool _running = false;
  bool _ready = false;

  // ONNX session handles — populated in init(). Types per
  // ws12-api-findings.md Task 1 Step 2 (`OrtSession`).
  OrtSession? _melspectrogramSession;
  OrtSession? _embeddingSession;
  OrtSession? _classifierSession;

  final WakeWordPipelineState _pipeline = WakeWordPipelineState();

  // Serializes frame processing so overlapping async ONNX inference calls
  // (from consecutive audio chunks) never run concurrently against the
  // same session — findings §2.3 flags concurrent-session behavior as
  // unconfirmed, so this avoids the question for a single session entirely.
  Future<void> _processingChain = Future<void>.value();

  Future<bool> init() async {
    try {
      _melspectrogramSession = await _loadModel(
        'assets/wake_word/melspectrogram.onnx',
      );
      _embeddingSession = await _loadModel(
        'assets/wake_word/embedding_model.onnx',
      );
      _classifierSession = await _loadModel('assets/wake_word/hey_67.onnx');
      _ready = true;
      return true;
    } catch (e) {
      debugPrint('[WakeWord] init failed: $e');
      _ready = false;
      return false;
    }
  }

  Future<OrtSession> _loadModel(String assetPath) {
    // Verified against ws12-api-findings.md §2.1: `OnnxRuntime` is the
    // package's entry point, and `createSessionFromAsset` loads a model
    // bundled as a Flutter asset (declared under `flutter.assets`).
    return _ort.createSessionFromAsset(assetPath);
  }

  void start() {
    if (!_ready || _running) return;
    _running = true;
    // Re-arm for a fresh listening session — see WakeWordPipelineState.reset.
    _pipeline.reset();
    _startStream();
  }

  Future<void> _startStream() async {
    try {
      // Verified against ws12-api-findings.md §1.4: `hasPermission()` both
      // checks and (by default, `request: true`) requests the OS microphone
      // permission; the package's own documented usage pattern calls this
      // before `startStream()`. It's a cheap no-op if permission was already
      // granted (e.g. by another package), so it's safe to call every start.
      final granted = await _recorder.hasPermission();
      if (!_running) {
        // stop() landed while permission was pending. Nothing was created
        // yet, so just bail out without touching state stop() already set.
        return;
      }
      if (!granted) {
        debugPrint('[WakeWord] microphone permission not granted');
        _running = false;
        return;
      }

      // Verified against ws12-api-findings.md §1.1 and §1.2: `startStream`
      // returns a `Future<Stream<Uint8List>>` (must be awaited), and
      // `RecordConfig` takes `encoder`/`sampleRate`/`numChannels` for headless
      // 16kHz/16-bit/mono raw PCM (AudioEncoder.pcm16bits is the headerless
      // variant, distinct from AudioEncoder.wav which adds a WAV header).
      final stream = await _recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: _sampleRate,
          numChannels: 1,
        ),
      );
      if (!_running) {
        // stop() landed while startStream() was pending. The recorder is
        // now actively streaming even though the caller believes we're
        // stopped — tear it down instead of installing a live subscription
        // that would keep the mic hot (finding §3).
        await _recorder.stop();
        return;
      }
      _subscription = stream.listen(_onAudioChunk);
    } catch (e) {
      // Fail safe: if permission-checking or stream-starting throws, don't
      // leave the detector wedged in a "started but never streaming" state
      // with `_running` stuck `true` (which `start()` already set before
      // this async call began) — reset it so a later `start()` can retry.
      debugPrint('[WakeWord] failed to start audio stream: $e');
      _running = false;
    }
  }

  void _onAudioChunk(Uint8List chunk) {
    for (final frame in _frameBuffer.add(chunk)) {
      // Chain onto `_processingChain` rather than awaiting directly, so
      // frames are processed strictly in arrival order without blocking
      // the stream's synchronous listener callback.
      _processingChain = _processingChain.then((_) => _processFrame(frame));
    }
  }

  Future<void> _processFrame(Uint8List frame) async {
    // Already fired for this listening session — frames still queued in
    // `_processingChain` from before the caller reacted to the first
    // detection must not trigger a second `onDetected()` call (finding §1).
    // Only `start()` (via `_pipeline.reset()`) re-arms this.
    if (_pipeline.fired) return;
    final melSession = _melspectrogramSession;
    final embSession = _embeddingSession;
    final clsSession = _classifierSession;
    if (melSession == null || embSession == null || clsSession == null) {
      return;
    }
    try {
      final double confidence = await _runPipeline(
        frame,
        melSession,
        embSession,
        clsSession,
      );
      if (_pipeline.fired) return;
      if (confidence >= _detectionThreshold) {
        _pipeline.fired = true;
        onDetected();
      }
    } catch (e) {
      debugPrint('[WakeWord] inference failed: $e');
    }
  }

  /// Runs the three-stage openWakeWord pipeline on a single 80ms audio
  /// frame, updating the rolling melspectrogram/embedding buffers and
  /// returning the latest classifier confidence (or 0.0 if not enough
  /// history has accumulated yet to run the classifier).
  ///
  /// Tensor shapes, names, and post-processing verified against
  /// ws12-api-findings.md §2.2 (flutter_onnxruntime tensor API) and §3.1-§3.4
  /// (openWakeWord reference implementation), except the classifier input
  /// tensor name and window size — see `_classifierInputName` and
  /// `_classifierWindowSize` doc comments above.
  Future<double> _runPipeline(
    Uint8List frame,
    OrtSession melSession,
    OrtSession embSession,
    OrtSession clsSession,
  ) async {
    // Stage 1: melspectrogram. Findings §3.1 — input tensor name 'input',
    // shape (1, n_samples), dtype float32, raw int16 PCM magnitudes cast to
    // float32 (NOT normalized to [-1, 1]).
    final int16Samples = frame.buffer.asInt16List(
      frame.offsetInBytes,
      frame.lengthInBytes ~/ 2,
    );
    final floatSamples = Float32List.fromList(
      int16Samples.map((s) => s.toDouble()).toList(),
    );
    final melInput = await OrtValue.fromList(floatSamples, [
      1,
      floatSamples.length,
    ]);
    final melOutputs = await melSession.run({'input': melInput});
    final melRaw = await melOutputs.values.first.asFlattenedList();
    // Findings §3.1: required post-processing transform, spec/10 + 2.
    final processed = melRaw
        .map((v) => (v as num).toDouble() / 10 + 2)
        .toList();

    // Findings §3.2: output is (frames, 32) — split back into 32-bin
    // frames and append to the rolling melspectrogram buffer.
    final newFrameCount = processed.length ~/ _melBins;
    for (var i = 0; i < newFrameCount; i++) {
      _pipeline.melspecBuffer.add(
        Float32List.fromList(
          processed.sublist(i * _melBins, (i + 1) * _melBins),
        ),
      );
    }
    while (_pipeline.melspecBuffer.length > _melspecBufferMaxLen) {
      _pipeline.melspecBuffer.removeAt(0);
    }
    _pipeline.melFramesSinceEmbedding += newFrameCount;

    // Stage 2: embedding. Findings §3.2 — sliding window of 76 mel frames,
    // reshaped (batch, 76, 32, 1), advancing every 8 new mel frames.
    // Input tensor name 'input_1'.
    while (_pipeline.melFramesSinceEmbedding >= _embeddingStepSize &&
        _pipeline.melspecBuffer.length >= _embeddingWindowSize) {
      final window = _pipeline.melspecBuffer.sublist(
        _pipeline.melspecBuffer.length - _embeddingWindowSize,
      );
      final windowFlat = Float32List(_embeddingWindowSize * _melBins);
      for (var i = 0; i < _embeddingWindowSize; i++) {
        windowFlat.setRange(i * _melBins, (i + 1) * _melBins, window[i]);
      }
      final embInput = await OrtValue.fromList(windowFlat, [
        1,
        _embeddingWindowSize,
        _melBins,
        1,
      ]);
      final embOutputs = await embSession.run({'input_1': embInput});
      final embRaw = await embOutputs.values.first.asFlattenedList();
      _pipeline.embeddingBuffer.add(
        Float32List.fromList(embRaw.map((v) => (v as num).toDouble()).toList()),
      );
      while (_pipeline.embeddingBuffer.length > _featureBufferMaxLen) {
        _pipeline.embeddingBuffer.removeAt(0);
      }
      _pipeline.melFramesSinceEmbedding -= _embeddingStepSize;
    }

    // Stage 3: classifier. Findings §3.3-§3.4 — window of the most recent
    // `_classifierWindowSize` embedding frames, shape
    // (1, _classifierWindowSize, 96); sigmoid confidence read from
    // prediction[0][0][0]. First `_predictionWarmupCount` predictions are
    // forced to 0.0 (documented warm-up/debounce period).
    if (_pipeline.embeddingBuffer.length < _classifierWindowSize) {
      return 0.0;
    }
    final window = _pipeline.embeddingBuffer.sublist(
      _pipeline.embeddingBuffer.length - _classifierWindowSize,
    );
    final windowFlat = Float32List(_classifierWindowSize * _embeddingDim);
    for (var i = 0; i < _classifierWindowSize; i++) {
      windowFlat.setRange(
        i * _embeddingDim,
        (i + 1) * _embeddingDim,
        window[i],
      );
    }
    final clsInput = await OrtValue.fromList(windowFlat, [
      1,
      _classifierWindowSize,
      _embeddingDim,
    ]);
    final clsOutputs = await clsSession.run({_classifierInputName: clsInput});
    final clsRaw = await clsOutputs.values.first.asFlattenedList();
    _pipeline.predictionCount++;
    if (_pipeline.predictionCount <= _predictionWarmupCount) {
      return 0.0;
    }
    return (clsRaw.first as num).toDouble();
  }

  void stop() {
    if (!_running) return;
    _running = false;
    _subscription?.cancel();
    _subscription = null;
    _recorder.stop();
  }

  void dispose() {
    stop();
    _recorder.dispose();
  }
}
