import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/data/repositories/session_repository.dart';
import 'package:mpvson/domain/models/playback_session.dart';
import 'package:mpvson/domain/models/session_progress.dart';

void main() {
  test('benchmarks do not require or persist a desktop profile', () async {
    final sessions = BenchmarkSessionRepository();
    await sessions.init();
    await sessions.save(const PlaybackSession());
    await sessions.saveScrubbed(const PlaybackSession());
    await sessions.saveProgress(const SessionProgress(entryId: 'test'));
    await sessions.scrubNetworkUrls();
    await sessions.flush();
    expect(await sessions.load(), isNull);
    expect(await sessions.loadProgress(), isNull);
  });
}
