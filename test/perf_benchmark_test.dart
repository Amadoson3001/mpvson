import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/data/repositories/database/library_database.dart';
import 'package:mpvson/data/services/pure_dart_media_parser.dart';
import 'package:mpvson/domain/models/library_models.dart';
import 'package:mpvson/domain/models/media_entry.dart';
import 'package:mpvson/domain/models/media_kind.dart';
import 'package:mpvson/domain/models/media_metadata.dart';
import 'package:mpvson/domain/models/media_query.dart';
import 'package:mpvson/ui/core/app_theme.dart';
import 'package:mpvson/ui/player/playback_position_smoother.dart';
import 'package:mpvson/ui/player/player_state.dart';
import 'package:path/path.dart' as p;

void main() {
  test('performance baseline benchmark', () async {
    final results = <String, String>{};

    // 1. Path canonicalization
    final swPath = Stopwatch()..start();
    var sink = 0;
    for (var i = 0; i < 50000; i++) {
      final k = MediaEntry.canonicalSource(
        'C:\\Users\\Media\\Music\\Artist_${i % 100}\\Album_${i % 20}\\Track_$i.mp3',
      );
      sink += k.length;
    }
    swPath.stop();
    results['path_canonical_50k'] = '${swPath.elapsedMilliseconds}ms (sink=$sink)';

    // 2. SQLite LibraryDatabase (5000 rows)
    final db = await LibraryDatabase.open(inMemory: true);
    try {
      const root = r'C:\BenchMedia';
      await db.insertFolder(
        LibraryFolderRecord(path: root, addedAt: DateTime.utc(2026, 1, 1)),
      );
      final paths = List<String>.generate(
        5000,
        (i) => '$root\\Artist_${i % 80}\\Album_${i % 25}\\Track_${i.toString().padLeft(5, '0')}.mp3',
      );
      final swInsert = Stopwatch()..start();
      for (var offset = 0; offset < paths.length; offset += 500) {
        await db.batchUpsertDiscoveredFiles(
          paths.sublist(offset, offset + 500),
        );
      }
      swInsert.stop();
      results['db_insert_5000'] = '${swInsert.elapsedMilliseconds}ms';

      // Populate metadata on 2000 rows
      final initialBatch = <MediaEnrichmentData>[];
      for (var i = 0; i < 2000; i++) {
        initialBatch.add(
          MediaEnrichmentData(
            canonicalSource: paths[i],
            kind: MediaKind.audio,
            metadata: MediaMetadata(
              title: 'Song Title $i',
              artist: 'Artist ${i % 80}',
              album: 'Album ${i % 25}',
              duration: Duration(seconds: 180 + (i % 120)),
              trackNumber: (i % 12) + 1,
              year: 2000 + (i % 25),
            ),
            fileSize: 4000000 + i,
            modifiedAt: DateTime.utc(2026, 1, 1),
          ),
        );
      }
      final swMeta1 = Stopwatch()..start();
      await db.batchUpdateMetadata(initialBatch);
      swMeta1.stop();
      results['db_meta_update_2000'] = '${swMeta1.elapsedMilliseconds}ms';

      // Non-text metadata update (same title/artist/album, different duration/fileSize)
      final nonTextBatch = <MediaEnrichmentData>[];
      for (var i = 0; i < 2000; i++) {
        nonTextBatch.add(
          MediaEnrichmentData(
            canonicalSource: paths[i],
            kind: MediaKind.audio,
            metadata: MediaMetadata(
              title: 'Song Title $i',
              artist: 'Artist ${i % 80}',
              album: 'Album ${i % 25}',
              duration: Duration(seconds: 181 + (i % 120)),
              trackNumber: (i % 12) + 1,
              year: 2000 + (i % 25),
            ),
            fileSize: 4000001 + i,
            modifiedAt: DateTime.utc(2026, 1, 2),
          ),
        );
      }
      final swMeta2 = Stopwatch()..start();
      await db.batchUpdateMetadata(nonTextBatch);
      swMeta2.stop();
      results['db_nontext_meta_2000'] = '${swMeta2.elapsedMilliseconds}ms';

      // Sorted paginated queries (60 queries across sort orders)
      final swQuery = Stopwatch()..start();
      for (var r = 0; r < 15; r++) {
        for (final sort in const [
          MediaSortField.title,
          MediaSortField.addedAt,
          MediaSortField.artist,
          MediaSortField.album,
        ]) {
          final page = await db.queryMedia(
            kind: MediaKind.audio,
            sortBy: sort.name,
            limit: 50,
            offset: 0,
          );
          sink += page.length;
        }
      }
      swQuery.stop();
      results['db_sorted_queries_60'] = '${swQuery.elapsedMilliseconds}ms';

      // Refresh folder count (20x)
      final swCount = Stopwatch()..start();
      for (var i = 0; i < 20; i++) {
        await db.refreshFolderFileCount(root);
        sink++;
      }
      swCount.stop();
      results['db_refresh_folder_20'] = '${swCount.elapsedMilliseconds}ms';

      // Check EXPLAIN QUERY PLAN for title sort
      final plan = await db.selectRaw(
        "EXPLAIN QUERY PLAN SELECT * FROM media WHERE is_in_library = 1 AND kind = 'audio' ORDER BY media.title COLLATE NOCASE ASC LIMIT 50 OFFSET 0",
      );
      results['db_plan_title_sort'] = plan.map((r) => r['detail']).join(' | ');

      // N+1 lookup vs batched (1000 files)
      final swNPlus1 = Stopwatch()..start();
      for (var i = 0; i < 1000; i++) {
        final rec = await db.getMediaByCanonicalSource(paths[i]);
        if (rec != null) sink++;
      }
      swNPlus1.stop();
      results['db_nplus1_lookup_1000'] = '${swNPlus1.elapsedMilliseconds}ms';
    } finally {
      await db.close();
    }

    // 3. PlaybackPositionSmoother wakeups under 15Hz ticks
    final smoother = PlaybackPositionSmoother();
    var fgWakeups = 0;
    var bgWakeups = 0;
    void fgListener() => fgWakeups++;
    smoother.position.addListener(fgListener);
    for (var i = 0; i < 30; i++) {
      smoother.update(
        reported: Duration(milliseconds: i * 66),
        duration: const Duration(minutes: 5),
        rate: 1.0,
        advancing: true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    smoother.position.removeListener(fgListener);

    smoother.setLowPower(true);
    void bgListener() => bgWakeups++;
    smoother.position.addListener(bgListener);
    for (var i = 30; i < 60; i++) {
      smoother.update(
        reported: Duration(milliseconds: i * 66),
        duration: const Duration(minutes: 5),
        rate: 1.0,
        advancing: true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    smoother.dispose();
    results['smoother_wakeups'] = 'fg=$fgWakeups, bg=$bgWakeups';

    // 4. QueueSnapshot search (30 queries over 5000 items)
    final now = DateTime.utc(2026, 1, 1);
    final entries = List<MediaEntry>.generate(
      5000,
      (i) => MediaEntry(
        id: 'id_$i',
        path: 'C:\\Media\\Artist_${i % 100}\\Song_Number_$i.mp3',
        title: 'Song Number $i by Artist ${i % 100}',
        lastPlayed: now,
      ),
    );
    final qSnap = QueueSnapshot(
      entries: entries,
      currentIndex: 0,
      revision: 1,
    );
    final swSearch = Stopwatch()..start();
    for (var i = 0; i < 30; i++) {
      final matches = qSnap.filterIndexed('artist_${i % 10} song');
      sink += matches.length;
    }
    swSearch.stop();
    results['queue_search_30x5000'] = '${swSearch.elapsedMilliseconds}ms';

    // 5. AppTheme.darkTheme rebuilds & identity
    final swTheme = Stopwatch()..start();
    ThemeData? prevTheme;
    var themeIdentityMatches = 0;
    for (var i = 0; i < 200; i++) {
      final t = AppTheme.darkTheme(accent: const Color(0xFF4F8CFF));
      if (identical(prevTheme, t)) themeIdentityMatches++;
      prevTheme = t;
    }
    swTheme.stop();
    results['app_theme_200'] =
        '${swTheme.elapsedMilliseconds}ms (identical=$themeIdentityMatches/199)';

    // 6. PureDartMediaParser on synthetic MP3 (ID3v2 + MPEG1 Layer 3 128kbps 44.1kHz + Xing 1000 frames)
    final tmpDir = await Directory.systemTemp.createTemp('mpvson_bench_');
    try {
      final mp3File = File(p.join(tmpDir.path, 'sample.mp3'));
      final mp3Bytes = Uint8List(10 + 417);
      mp3Bytes.setAll(0, [0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
      mp3Bytes[10] = 0xFF;
      mp3Bytes[11] = 0xFB;
      mp3Bytes[12] = 0x90;
      mp3Bytes[13] = 0x00;
      mp3Bytes.setAll(46, [0x58, 0x69, 0x6E, 0x67]); // 'Xing'
      mp3Bytes.setAll(50, [0x00, 0x00, 0x00, 0x01]); // flags: frames present
      mp3Bytes.setAll(54, [0x00, 0x00, 0x03, 0xE8]); // 1000 frames
      await mp3File.writeAsBytes(mp3Bytes);

      final parser = PureDartMediaParser();
      final mp3Parsed = await parser.parse(mp3File.path);
      results['pure_dart_mp3'] =
          'duration=${mp3Parsed?.duration.inMilliseconds}ms, codec=${mp3Parsed?.audioInfo?.codec}, sr=${mp3Parsed?.audioInfo?.sampleRate}';
    } finally {
      await tmpDir.delete(recursive: true);
    }

    // ignore: avoid_print
    print('=== PERFORMANCE BENCHMARK ===');
    for (final e in results.entries) {
      // ignore: avoid_print
      print('${e.key}: ${e.value}');
    }
    expect(sink, greaterThan(0));
  });
}
