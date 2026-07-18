import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/face.dart';

void main() {
  group('FacePainter', () {
    FacePainter _painter(FaceVisualState state) => FacePainter(
          visualState: state,
          breatheVal: 0.5,
          glanceVal: 0.7,
          pingVal: 0.3,
          swayVal: 0.5,
          bobVal: 0.4,
          nodVal: 0.5,
          mouthVal: 0.5,
          blinking: false,
        );

    FacePainter _painterBlinking(FaceVisualState state) => FacePainter(
          visualState: state,
          breatheVal: 0.5,
          glanceVal: 0.0,
          pingVal: 0.0,
          swayVal: 0.5,
          bobVal: 0.0,
          nodVal: 0.5,
          mouthVal: 0.5,
          blinking: true,
        );

    test('renders all 5 states without error', () {
      for (final state in FaceVisualState.values) {
        final recorder = PictureRecorder();
        final canvas = Canvas(recorder);
        _painter(state).paint(canvas, const Size(300, 240));
      }
    });

    test('renders blinking in all awake states without error', () {
      for (final state in [
        FaceVisualState.idle,
        FaceVisualState.listening,
        FaceVisualState.thinking,
        FaceVisualState.talking,
      ]) {
        final recorder = PictureRecorder();
        final canvas = Canvas(recorder);
        _painterBlinking(state).paint(canvas, const Size(300, 240));
      }
    });

    test('shouldRepaint returns true when visualState changes', () {
      final a = _painter(FaceVisualState.idle);
      final b = _painter(FaceVisualState.listening);
      expect(a.shouldRepaint(b), isTrue);
    });

    test('shouldRepaint returns false when nothing changes', () {
      final a = _painter(FaceVisualState.idle);
      final b = _painter(FaceVisualState.idle);
      expect(a.shouldRepaint(b), isFalse);
    });
  });

  group('FaceWidget', () {
    testWidgets('renders a CustomPaint in every AppState', (tester) async {
      for (final state in AppState.values) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 300,
                height: 240,
                child: FaceWidget(appState: state, onTap: () {}),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(CustomPaint), findsWidgets,
            reason: 'CustomPaint missing for state $state');
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('calls onTap when tapped', (tester) async {
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 300,
              height: 240,
              child: FaceWidget(
                appState: AppState.idle,
                onTap: () => tapped = true,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(FaceWidget));
      await tester.pump();
      expect(tapped, isTrue);
    });
  });
}
