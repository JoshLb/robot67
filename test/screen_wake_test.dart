import 'package:flutter/widgets.dart' show Orientation;
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/screen_wake.dart';

void main() {
  // 6-7's dock holds the phone in landscape — main.dart's build() already
  // treats landscape as "docked" and gives it the full-screen face. Keeping
  // that rule in one pure function means the dock definition is testable
  // without a platform channel, the same reason shouldWakeWordListen exists.
  group('shouldKeepScreenAwake', () {
    test('keeps the screen awake in landscape, because that is docked', () {
      expect(shouldKeepScreenAwake(orientation: Orientation.landscape), isTrue);
    });

    test('lets the screen time out normally in portrait', () {
      expect(
        shouldKeepScreenAwake(orientation: Orientation.portrait),
        isFalse,
        reason:
            'handheld portrait use must keep normal Android timeout '
            'behaviour — only a dock earns a wakelock',
      );
    });
  });
}
