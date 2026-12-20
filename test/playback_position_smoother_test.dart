import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/ui/player/playback_position_smoother.dart';

void main() {
  for (final background in [false, true]) {
    testWidgets('timeline coalesces engine reports (background=$background)', (
      tester,
    ) async {
      final smoother = PlaybackPositionSmoother()..setLowPower(background);
      addTearDown(smoother.dispose);
      var updates = 0;
      smoother.position.addListener(() => updates++);
      void report(int ms, {bool playing = true, bool immediate = false}) =>
          smoother.update(
            reported: Duration(milliseconds: ms),
            duration: const Duration(minutes: 2),
            rate: 1,
            advancing: playing,
            immediate: immediate,
          );
      for (var i = 0; i < 150; i++) {
        report(i * 1000 ~/ 15);
        await tester.pump(const Duration(microseconds: 66667));
      }
      expect(updates, background ? 10 : 50);
      report(10100, immediate: true);
      expect(smoother.position.value.inMilliseconds, 10100);
      report(10200, playing: false);
      expect(smoother.position.value.inMilliseconds, 10200);
      smoother.setSuspended(true);
      report(12000);
      expect(smoother.position.value.inMilliseconds, 10200);
      smoother.setSuspended(false);
      expect(smoother.position.value.inMilliseconds, 12000);
      report(5000);
      expect(smoother.position.value.inMilliseconds, 5000);
      smoother.dispose();
    });
  }
}
