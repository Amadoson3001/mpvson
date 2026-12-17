import 'dart:ui';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/domain/models/media_entry.dart';
import 'package:mpvson/ui/core/app_theme.dart';
import 'package:mpvson/ui/player/playback_position_smoother.dart';
import 'package:mpvson/ui/player/player_state.dart';

void main() {
  test('background display coalesces reports and publishes transitions', () {
    fakeAsync((time) {
      final smoother = PlaybackPositionSmoother()..setLowPower(true);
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
        time.elapse(const Duration(microseconds: 66667));
      }
      expect(updates, 10);
      report(10100, immediate: true);
      expect(smoother.position.value.inMilliseconds, 10100);
      report(10200, playing: false);
      expect(smoother.position.value.inMilliseconds, 10200);
      expect(time.periodicTimerCount, 0);
      smoother.setSuspended(true);
      report(12000);
      expect(time.periodicTimerCount, 0);
      expect(smoother.position.value.inMilliseconds, 10200);
      smoother.setSuspended(false);
      expect(smoother.position.value.inMilliseconds, 12000);
      smoother.dispose();
      expect(time.periodicTimerCount, 0);
    });
  });

  test('queue narrowing preserves original indices and snapshot contents', () {
    final entries = List.generate(
      10500,
      (i) => MediaEntry(
        id: '$i',
        path: 'C:/Artist_${i % 13}/Track_$i.mp3',
        title: 'Song ${i % 17}',
        lastPlayed: DateTime.utc(2026),
      ),
    );
    final queue = QueueSnapshot(entries: entries);
    for (final term in [
      'song',
      'Song 1',
      'song 16',
      '  ARTIST_1 ',
      'artist_12/',
      'nope',
      'nope!',
      'song c:',
      ...List.generate(20, (i) => 'track_$i'),
      'Song 1',
    ]) {
      final key = term.trim().toLowerCase();
      expect(
        queue.filterIndexed(term),
        entries.indexed.where(
          (row) =>
              row.$2.title.toLowerCase().contains(key) ||
              row.$2.path.toLowerCase().contains(key),
        ),
      );
    }
    final old = queue.filterIndexed('track_10499');
    final updated = queue.withUpdatedEntry(
      10499,
      entries.last.copyWith(position: const Duration(seconds: 3)),
      currentIndex: 0,
      currentId: '0',
    );
    expect(
      updated.filterIndexed('track_10499').single.$2.position.inSeconds,
      3,
    );
    expect(old.single.$2.position, Duration.zero);
    final renamed = updated.withUpdatedEntry(
      10499,
      entries.last.copyWith(path: 'new.mp3', title: 'New'),
      currentIndex: 0,
      currentId: '0',
    );
    expect(renamed.filterIndexed('track_10499'), isEmpty);
    expect(renamed.filterIndexed('new').single.$1, 10499);
  });

  test('theme reuse respects brightness, OLED and accent', () {
    final dark = AppTheme.darkTheme();
    expect(AppTheme.darkTheme(), same(dark));
    expect(AppTheme.darkTheme(oledBlack: true), isNot(same(dark)));
    expect(AppTheme.lightTheme(), isNot(same(dark)));
    expect(
      AppTheme.darkTheme(accent: const Color(0xFFE91E63)),
      isNot(same(dark)),
    );
  });
}
