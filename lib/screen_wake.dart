import 'package:flutter/widgets.dart' show Orientation;

/// Whether the screen should be held awake right now.
///
/// "Docked" means landscape. That is not a new convention: `main.dart`'s
/// `build()` already gives landscape the full-screen face under the comment
/// "Landscape (docked)", and `main()` locks orientation to portraitUp,
/// landscapeLeft and landscapeRight.
///
/// This matters more than keeping the face lit. The wake-word detector runs
/// only while the app is `AppLifecycleState.resumed` (see
/// `shouldWakeWordListen`), so a screen timeout also stops 6-7 answering to
/// its name — keeping a docked robot awake is what keeps it listening.
///
/// Kept as a pure function so the dock rule is unit-testable without a
/// platform channel, the same seam pattern as `shouldWakeWordListen` and
/// `WakeWordPipelineState`.
bool shouldKeepScreenAwake({required Orientation orientation}) {
  return orientation == Orientation.landscape;
}
