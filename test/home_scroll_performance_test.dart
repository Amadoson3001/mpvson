import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/data/repositories/media_library_repository.dart';
import 'package:mpvson/data/repositories/session_repository.dart';
import 'package:mpvson/data/services/playback_service.dart';
import 'package:mpvson/domain/models/library_models.dart';
import 'package:mpvson/domain/models/media_entry.dart';
import 'package:mpvson/ui/core/app_theme.dart';
import 'package:mpvson/ui/library/views/home_view.dart';
import 'package:mpvson/ui/player/player_controller.dart';

class _FakePlaybackService extends Fake implements PlaybackService {
  @override
  PlaybackSnapshot state = const PlaybackSnapshot();

  @override
  Stream<PlaybackSnapshot> get states => const Stream<PlaybackSnapshot>.empty();

  @override
  Future<void> dispose() async {}
}

class _FakeLibraryRepository extends Fake implements MediaLibraryRepository {
  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}

  @override
  Future<void> dispose() async {}

  @override
  LibraryScanStatus get scanStatus => const LibraryScanStatus();

  @override
  List<LibraryFolderRecord> get folders => const <LibraryFolderRecord>[];

  @override
  bool get isReady => true;

  @override
  String? get initializationError => null;

  @override
  Future<List<MediaItemRecord>> queryMedia({
    MediaKind? kind,
    String? searchQuery,
    String? artist,
    String? album,
    bool? onlyFavorites,
    int? limit,
    int? offset,
    String? sortBy,
    bool ascending = true,
  }) async => const <MediaItemRecord>[];

  @override
  Future<String?> resolveArtwork(String path) async => null;
}

List<MediaEntry> _buildRecentEntries(int count) {
  final base = DateTime.utc(2026, 12, 20, 12);
  return List<MediaEntry>.generate(
    count,
    (i) => MediaEntry(
      id: 'recent-$i',
      path: 'C:/Videos/Sample_${i.toString().padLeft(2, '0')}.mp4',
      title: '4K Documentary Clip ${i + 1}',
      lastPlayed: base.subtract(Duration(minutes: i * 7)),
      duration: Duration(minutes: 12 + (i % 45), seconds: (i * 13) % 60),
      position: Duration(minutes: (i % 10) + 1),
    ),
    growable: false,
  );
}

void main() {
  const frame144Hz = Duration(microseconds: 6944);

  Future<({PlayerController player, _FakeLibraryRepository repo})> mountHome(
    WidgetTester tester, {
    bool disableAnimations = false,
  }) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final player = PlayerController(
      playback: _FakePlaybackService(),
      sessions: SessionRepository(),
    );
    addTearDown(player.dispose);

    final repo = _FakeLibraryRepository();
    addTearDown(repo.dispose);

    final recent = _buildRecentEntries(48);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        builder: (context, child) {
          final mq = MediaQuery.of(context);
          return MediaQuery(
            data: mq.copyWith(disableAnimations: disableAnimations),
            child: child!,
          );
        },
        home: Scaffold(
          body: HomeView(
            recent: recent,
            repository: repo,
            controller: player,
            onOpenFiles: () {},
            onOpenUrl: () {},
            onOpenRecent: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (player: player, repo: repo);
  }

  testWidgets('Home recently played grid scrolls smoothly at 144Hz with wheel', (
    tester,
  ) async {
    await mountHome(tester);

    final scrollableFinder = find.byType(Scrollable).first;
    final scrollableState = tester.state<ScrollableState>(scrollableFinder);
    final position = scrollableState.position;
    expect(position.maxScrollExtent, greaterThan(400));
    expect(position.pixels, 0.0);

    final center = tester.getCenter(scrollableFinder);

    // 1. Single mouse-wheel notch sampled at 144Hz (6.944ms per frame).
    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        position: center,
        scrollDelta: const Offset(0, 120),
        kind: PointerDeviceKind.mouse,
      ),
    );

    var prevOffset = position.pixels;
    var activeMotionFrames = 0;

    for (var i = 0; i < 24; i++) {
      await tester.pump(frame144Hz);
      final curr = position.pixels;
      if ((curr - prevOffset).abs() > 0.05) {
        activeMotionFrames++;
      }
      prevOffset = curr;
    }

    // Must interpolate across many 144Hz frames rather than jumping in 1 step.
    expect(activeMotionFrames, greaterThanOrEqualTo(12));
    expect(position.pixels, greaterThan(90.0));
    expect(position.pixels, lessThanOrEqualTo(120.5));

    // 2. Sustained mouse-wheel scroll burst (8 notches, 1 notch every 3 frames).
    final burstFrameUs = <int>[];
    final startOffset = position.pixels;
    for (var step = 0; step < 36; step++) {
      if (step < 24 && step % 3 == 0) {
        tester.binding.handlePointerEvent(
          PointerScrollEvent(
            position: center,
            scrollDelta: const Offset(0, 120),
            kind: PointerDeviceKind.mouse,
          ),
        );
      }
      final sw = Stopwatch()..start();
      await tester.pump(frame144Hz);
      sw.stop();
      burstFrameUs.add(sw.elapsedMicroseconds);
    }

    expect(position.pixels, greaterThan(startOffset + 500));

    // 3. Instant direction reversal: scrolling up reverses immediately.
    final beforeReverse = position.pixels;
    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        position: center,
        scrollDelta: const Offset(0, -120),
        kind: PointerDeviceKind.mouse,
      ),
    );
    await tester.pump(frame144Hz);
    await tester.pump(frame144Hz);
    expect(position.pixels, lessThan(beforeReverse));

    await tester.pumpAndSettle();

    burstFrameUs.sort();
    final p50Us = burstFrameUs[burstFrameUs.length ~/ 2];
    final p95Us = burstFrameUs[(burstFrameUs.length * 0.95).floor()];
    final maxUs = burstFrameUs.last;

    debugPrint(
      'Home scroll metrics: singleNotchMotionFrames=$activeMotionFrames/24, '
      'endOffset=${position.pixels.toStringAsFixed(1)}, '
      'burstFrameUs(p50=$p50Us, p95=$p95Us, max=$maxUs)',
    );
  });

  testWidgets('Precision micro-deltas and reduced motion pass through 1:1', (
    tester,
  ) async {
    await mountHome(tester);

    final scrollableFinder = find.byType(Scrollable).first;
    final position = tester.state<ScrollableState>(scrollableFinder).position;
    final center = tester.getCenter(scrollableFinder);

    // Small trackpad-style micro-delta (< 12px) should apply immediately 1:1.
    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        position: center,
        scrollDelta: const Offset(0, 6),
        kind: PointerDeviceKind.mouse,
      ),
    );
    await tester.pump();
    expect(position.pixels, closeTo(6.0, 0.5));
  });

  testWidgets('Reduced motion disables wheel interpolation', (tester) async {
    await mountHome(tester, disableAnimations: true);

    final scrollableFinder = find.byType(Scrollable).first;
    final position = tester.state<ScrollableState>(scrollableFinder).position;
    final center = tester.getCenter(scrollableFinder);

    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        position: center,
        scrollDelta: const Offset(0, 120),
        kind: PointerDeviceKind.mouse,
      ),
    );
    await tester.pump();
    expect(position.pixels, closeTo(120.0, 0.5));
  });
}
