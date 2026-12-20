import 'dart:ui';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/domain/models/media_entry.dart';
import 'package:mpvson/ui/core/app_theme.dart';
import 'package:mpvson/ui/player/playback_position_smoother.dart';
import 'package:mpvson/ui/player/player_state.dart';

void main() {
  test('desktop playback and queue workloads', () {
    fakeAsync((time) {
      final smoother = PlaybackPositionSmoother()..setLowPower(true);
      var notifications = 0;
      smoother.position.addListener(() => notifications++);
      for (var i = 0; i < 900; i++) {
        smoother.update(
          reported: Duration(microseconds: i * 1000000 ~/ 15),
          duration: const Duration(minutes: 5),
          rate: 1,
          advancing: true,
        );
        time.elapse(const Duration(microseconds: 66667));
      }
      debugPrint('Background notifications in 60s: $notifications');
      expect(smoother.position.value.inSeconds, inInclusiveRange(59, 60));
      smoother.dispose();
    });

    final entries = List.generate(
      5000,
      (i) => MediaEntry(
        id: '$i',
        path: 'C:/Media/Artist_${i % 100}/Song_Number_$i.mp3',
        title: 'Song Number $i by Artist ${i % 100}',
        lastPlayed: DateTime.utc(2026),
      ),
    );
    const query = 'number 4987';
    final queue = QueueSnapshot(entries: entries);
    var hits = 0;
    measure('Typing 20 track searches', () {
      hits = 0;
      for (var i = 0; i < 20; i++) {
        final term = 'number ${4987 - i}';
        for (var n = 1; n <= term.length; n++) {
          hits += queue.filterIndexed(term.substring(0, n)).length;
        }
      }
    });
    expect(hits, greaterThan(0));
    expect(queue.filterIndexed(query).single.$1, 4987);
    final mixedEntries = List.generate(
      40000,
      (i) => MediaEntry(
        id: '$i',
        path: 'C:/Media/$i.mp3',
        title: i.isEven || i % 3 == 0 ? 'Live concert $i' : 'Studio $i',
        lastPlayed: DateTime.utc(2026),
      ),
    );
    final mixed = QueueSnapshot(entries: mixedEntries);
    measure('Open and search a fresh 40k queue', () {
      final fresh = QueueSnapshot(entries: mixedEntries);
      hits += fresh.filterIndexed('live').length;
      hits += fresh.filterIndexed('live concert 37').length;
    });
    measure('Refining and backspacing a 40k queue search', () {
      for (final term in [
        'live',
        'live c',
        'live co',
        'live con',
        'live co',
        'live c',
        'live',
      ]) {
        final rows = mixed.filterIndexed(term);
        hits += rows.length;
      }
    });
    expect(mixed.filterIndexed('live').length, 26667);
    var theme = AppTheme.darkTheme(accent: const Color(0xFF4F8CFF));
    measure('200 repeated dark theme requests', () {
      for (var i = 0; i < 200; i++) {
        theme = AppTheme.darkTheme(accent: const Color(0xFF4F8CFF));
      }
    });
    expect(theme.brightness, Brightness.dark);
  });
}

void measure(String label, VoidCallback action) {
  action();
  final samples = List.generate(7, (_) {
    final timer = Stopwatch()..start();
    action();
    return timer.elapsedMicroseconds;
  })..sort();
  debugPrint('$label median: ${samples[3]} us');
}
