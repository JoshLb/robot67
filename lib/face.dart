import 'dart:math';
import 'package:flutter/material.dart';

// ── Public app state (replaces private _State in main.dart) ──────────────────

enum AppState { idle, listening, processing, speaking }

// ── Face visual states ────────────────────────────────────────────────────────

enum FaceVisualState { sleep, idle, listening, thinking, talking }

// ── Sleep timeout constant ────────────────────────────────────────────────────

const Duration kSleepAfter = Duration(minutes: 5);

// ── Internal colours ──────────────────────────────────────────────────────────

const Color _kInk   = Color(0xFF372B27);
const Color _kCoral = Color(0xFFFF8B6B);
const Color _kBlush = Color(0xFFFF9E88);

// ── Mock amplitude (mirrors the WS3 HTML design) ─────────────────────────────

double _mockLevel(double t) {
  final word = max(0.0, sin(t * 1.2 * pi * 2));
  final syl  = 0.5 + 0.5 * sin(t * 9 * pi * 2 + sin(t * 3));
  return min(1.0, max(0.0, word * (0.35 + 0.65 * syl)));
}

// ── FacePainter ───────────────────────────────────────────────────────────────

class FacePainter extends CustomPainter {
  const FacePainter({
    required this.visualState,
    required this.breatheVal,
    required this.glanceVal,
    required this.pingVal,
    required this.swayVal,
    required this.bobVal,
    required this.nodVal,
    required this.mouthVal,
    required this.blinking,
  });

  final FaceVisualState visualState;
  final double breatheVal; // 0..1 from breathe controller
  final double glanceVal;  // 0..1 from glance controller (7.5 s repeat)
  final double pingVal;    // 0..1 from ping controller (2.1 s repeat)
  final double swayVal;    // 0..1 from sway controller (1.3 s reverse-repeat)
  final double bobVal;     // 0..1 from bob controller (1.5 s repeat)
  final double nodVal;     // 0..1 from nod controller (0.7 s reverse-repeat)
  final double mouthVal;   // 0..1 from mouth controller (1 s repeat) → mockLevel input
  final bool   blinking;   // true for 90 ms during each blink

  // Viewbox dimensions — all geometry below uses these coordinates.
  static const double _vw = 400;
  static const double _vh = 340;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / _vw, size.height / _vh);

    // Face-group transform (breathe / sway / nod / tilt) around the face centre.
    canvas.save();
    canvas.translate(200, 165);
    _applyGroupTransform(canvas);
    canvas.translate(-200, -165);

    _drawPingRing(canvas);
    _drawCheeks(canvas);
    _drawBridge(canvas);
    _drawEyes(canvas);
    _drawThoughts(canvas);
    _drawMouth(canvas);

    canvas.restore(); // group
    canvas.restore(); // viewbox scale
  }

  void _applyGroupTransform(Canvas canvas) {
    switch (visualState) {
      case FaceVisualState.idle:
        final s = 1.0 + breatheVal * 0.012;
        canvas.scale(s, s);
      case FaceVisualState.sleep:
        final s = 1.0 + breatheVal * 0.02;
        canvas.scale(s, s);
        canvas.translate(0, breatheVal * 3);
      case FaceVisualState.listening:
        canvas.rotate(-5 * pi / 180);
      case FaceVisualState.thinking:
        canvas.rotate((3 - 6 * swayVal) * pi / 180);
      case FaceVisualState.talking:
        canvas.translate(0, -3 * nodVal);
    }
  }

  void _drawPingRing(Canvas canvas) {
    if (visualState != FaceVisualState.listening) return;
    final scale   = 0.72 + pingVal * 0.43;
    final opacity = (0.5 * (1 - pingVal) * 255).round();
    canvas.save();
    canvas.translate(200, 165);
    canvas.scale(scale, scale);
    canvas.drawCircle(
      Offset.zero, 150,
      Paint()
        ..color = _kCoral.withAlpha(opacity)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4,
    );
    canvas.restore();
  }

  void _drawCheeks(Canvas canvas) {
    final opacity = switch (visualState) {
      FaceVisualState.sleep     => 0.18,
      FaceVisualState.idle      => 0.35,
      FaceVisualState.listening => 0.60,
      FaceVisualState.thinking  => 0.20,
      FaceVisualState.talking   => 0.50,
    };
    final p = Paint()..color = _kBlush.withAlpha((opacity * 255).round());
    canvas.drawOval(Rect.fromCenter(center: const Offset(96,  205), width: 60, height: 40), p);
    canvas.drawOval(Rect.fromCenter(center: const Offset(304, 205), width: 60, height: 40), p);
  }

  void _drawBridge(Canvas canvas) {
    final alpha = visualState == FaceVisualState.sleep ? 115 : 230; // 0.45 : 0.9
    canvas.drawLine(
      const Offset(150, 150), const Offset(250, 150),
      Paint()
        ..color = _kInk.withAlpha(alpha)
        ..strokeWidth = 9
        ..strokeCap = StrokeCap.round,
    );
  }

  void _drawEyes(Canvas canvas) {
    _drawEye(canvas, cx: 145);
    _drawEye(canvas, cx: 255);
  }

  void _drawEye(Canvas canvas, {required double cx}) {
    const cy = 150.0, rx = 30.0, ry = 34.0;
    double sx = 1, sy = 1, tx = 0, ty = 0;

    if (blinking) {
      sy = 0.12;
    } else {
      switch (visualState) {
        case FaceVisualState.idle:
          // Glance left during the 64–82% window of the 7.5 s cycle.
          final t = glanceVal;
          if (t >= 0.64 && t <= 0.82) {
            final p = (t - 0.64) / 0.18;
            tx = -5 * sin(p * pi);
          }
        case FaceVisualState.sleep:
          sy = 0.14; ty = 7;
        case FaceVisualState.listening:
          sx = sy = 1.12;
        case FaceVisualState.thinking:
          tx = 9; ty = -14; sx = sy = 0.92;
        case FaceVisualState.talking:
          break;
      }
    }

    canvas.save();
    canvas.translate(cx + tx, cy + ty);
    canvas.scale(sx, sy);
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: rx * 2, height: ry * 2),
      Paint()..color = _kInk,
    );
    canvas.restore();
  }

  void _drawThoughts(Canvas canvas) {
    if (visualState != FaceVisualState.thinking) return;
    const dots = [
      (cx: 285.0, cy: 92.0, r: 6.0,  phase: 0.000),
      (cx: 305.0, cy: 80.0, r: 7.5,  phase: 0.133),
      (cx: 327.0, cy: 66.0, r: 9.0,  phase: 0.267),
    ];
    for (final d in dots) {
      // cos-based: opacity 0.15→0.9, translateY 2→-2, per keyframe spec.
      final cosT    = cos(((bobVal + d.phase) % 1.0) * 2 * pi);
      final opacity = (0.525 - 0.375 * cosT) * 255;
      final ty      = 2 * cosT;
      canvas.drawCircle(
        Offset(d.cx, d.cy + ty), d.r,
        Paint()..color = _kCoral.withAlpha(opacity.round()),
      );
    }
  }

  void _drawMouth(Canvas canvas) {
    const cx = 200.0, cy = 228.0, rx = 34.0, ry = 17.0;
    switch (visualState) {
      case FaceVisualState.idle || FaceVisualState.listening:
        canvas.drawPath(
          Path()
            ..moveTo(168, 222)
            ..quadraticBezierTo(200, 247, 232, 222),
          Paint()
            ..color = _kInk
            ..style = PaintingStyle.stroke
            ..strokeWidth = 9
            ..strokeCap = StrokeCap.round,
        );
      case FaceVisualState.sleep:
        _drawMouthEllipse(canvas, cx, cy, rx, ry, sx: 0.68, sy: 0.28);
      case FaceVisualState.thinking:
        _drawMouthEllipse(canvas, cx, cy, rx, ry, sx: 0.85, sy: 0.55);
      case FaceVisualState.talking:
        final lv = _mockLevel(mouthVal);
        _drawMouthEllipse(canvas, cx, cy, rx, ry,
          sx: 1.0 - lv * 0.12,
          sy: 0.22 + lv * 1.15,
        );
    }
  }

  void _drawMouthEllipse(
    Canvas canvas, double cx, double cy, double rx, double ry, {
    double sx = 1, double sy = 1,
  }) {
    canvas.save();
    canvas.translate(cx, cy);
    canvas.scale(sx, sy);
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: rx * 2, height: ry * 2),
      Paint()..color = _kInk,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(FacePainter o) =>
      o.visualState != visualState ||
      o.breatheVal  != breatheVal  ||
      o.glanceVal   != glanceVal   ||
      o.pingVal     != pingVal     ||
      o.swayVal     != swayVal     ||
      o.bobVal      != bobVal      ||
      o.nodVal      != nodVal      ||
      o.mouthVal    != mouthVal    ||
      o.blinking    != blinking;
}
