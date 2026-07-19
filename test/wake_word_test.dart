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
}
