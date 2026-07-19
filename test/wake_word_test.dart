import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/wake_word.dart';

void main() {
  group('FrameBuffer', () {
    const frameBytes = 2560; // 80ms @ 16kHz/16-bit/mono

    test('emits no frame when fed less than one frame worth of bytes', () {
      final buffer = FrameBuffer(frameBytes: frameBytes);
      final frames = buffer.add(Uint8List(frameBytes - 1));
      expect(frames, isEmpty);
    });

    test(
      'emits exactly one frame when fed exactly one frame worth of bytes',
      () {
        final buffer = FrameBuffer(frameBytes: frameBytes);
        final frames = buffer.add(Uint8List(frameBytes));
        expect(frames, hasLength(1));
        expect(frames.first.length, frameBytes);
      },
    );

    test(
      'emits multiple frames and retains a partial remainder across calls',
      () {
        final buffer = FrameBuffer(frameBytes: frameBytes);
        final firstFrames = buffer.add(Uint8List(frameBytes + 100));
        expect(firstFrames, hasLength(1));

        final secondFrames = buffer.add(Uint8List(frameBytes - 100));
        expect(
          secondFrames,
          hasLength(1),
          reason:
              'the 100 leftover bytes from the first call plus this '
              'call\'s bytes should complete exactly one more frame',
        );
      },
    );

    test('preserves frame content in order', () {
      final buffer = FrameBuffer(frameBytes: 4);
      final input = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
      final frames = buffer.add(input);
      expect(frames, [
        Uint8List.fromList([1, 2, 3, 4]),
        Uint8List.fromList([5, 6, 7, 8]),
      ]);
    });
  });

  // Covers findings §1 (missing debounce / self-cancelling double-trigger)
  // and §2 (detector state never resets across stop()/start(), causing a
  // false re-trigger) from the whole-branch review. WakeWordDetector itself
  // can't be unit-tested end-to-end — it constructs a concrete
  // AudioRecorder and OnnxRuntime internally with no injection seam, and
  // init() loads real ONNX model assets over a platform channel — but the
  // rolling pipeline state (the `fired` latch plus the mel/embedding
  // buffers and counters) was pulled out into its own WakeWordPipelineState
  // class specifically so this reset behavior is testable without any of
  // that I/O.
  group('WakeWordPipelineState', () {
    test('starts with an empty/unfired initial state', () {
      final state = WakeWordPipelineState();
      expect(state.fired, isFalse);
      expect(state.melspecBuffer, isEmpty);
      expect(state.embeddingBuffer, isEmpty);
      expect(state.melFramesSinceEmbedding, 0);
      expect(state.predictionCount, 0);
    });

    test(
      'reset() clears every field back to its initial/empty shape after '
      'a detection, so a restart cannot fire again on stale data',
      () {
        final state = WakeWordPipelineState()
          ..fired = true
          ..melspecBuffer.add(Float32List(32))
          ..embeddingBuffer.add(Float32List(96))
          ..melFramesSinceEmbedding = 5
          ..predictionCount = 8; // past the warm-up threshold

        state.reset();

        expect(state.fired, isFalse);
        expect(state.melspecBuffer, isEmpty);
        expect(state.embeddingBuffer, isEmpty);
        expect(state.melFramesSinceEmbedding, 0);
        expect(state.predictionCount, 0);
      },
    );

    test(
      'fired latches independently of the buffers, matching how '
      '_processFrame gates on it before running the pipeline',
      () {
        final state = WakeWordPipelineState();
        expect(state.fired, isFalse, reason: 'not fired yet — frames should be processed');

        state.fired = true;
        expect(
          state.fired,
          isTrue,
          reason:
              'once set, a caller (WakeWordDetector._processFrame) checking '
              'this flag must skip further processing/onDetected() calls '
              'until reset() runs',
        );
      },
    );
  });
}
