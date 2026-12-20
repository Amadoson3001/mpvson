import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:mpvson/data/services/native_media_events.dart';
import 'package:mpvson/data/services/playback_service.dart';
import 'package:mpvson/data/services/stream_manifest_service.dart';
import 'package:mpvson/data/services/streaming_coordinator.dart';
import 'package:mpvson/domain/models/stream_rendition.dart';

class _Manifest extends StreamManifestService {
  @override
  Future<StreamManifestInfo> discover(
    String source, {
    dynamic client,
    Duration? timeout,
  }) async => StreamManifestInfo(
    masterUrl: source,
    format: StreamFormat.hls,
    variants: [
      for (final height in [144, 240, 360, 480, 720, 1080, 1440, 2160])
        StreamRendition(
          id: '$height',
          label: '${height}p',
          height: height,
          bitrate: height * 3000,
        ),
    ],
  );
}

void main() {
  test('steady HLS playback position reports', () async {
    final coordinator = StreamingCoordinator(manifestService: _Manifest());
    addTearDown(coordinator.dispose);
    await coordinator.prepareStream('https://example.com/master.m3u8');
    coordinator.handleNativeLifecycleEvent(
      const NativeMediaEvent.loaded(),
      attemptId: coordinator.currentAttemptId,
    );
    coordinator.updateDemuxerStats(
      width: 1920,
      height: 1080,
      bufferedDuration: const Duration(seconds: 5),
    );
    final initial = coordinator.state;
    expect(initial.activeRendition?.height, 1080);
    expect(initial.isAutoQuality, isTrue);
    final samples = <int>[];
    for (var pass = 0; pass < 8; pass++) {
      final watch = Stopwatch()..start();
      for (var i = 0; i < 10000; i++) {
        final position = Duration(milliseconds: i * 67);
        coordinator.onPlaybackPosition(position);
      }
      watch.stop();
      if (pass > 0) samples.add(watch.elapsedMicroseconds);
      expect(coordinator.state, initial);
    }
    samples.sort();
    debugPrint('10k HLS position reports median: ${samples[3]} us');
  });

  final dll = File('build/windows/x64/runner/Release/libmpv-2.dll');
  test('bundled H264 clip decodes with advancing position and EOF', () async {
    MediaKit.ensureInitialized(libmpv: dll.absolute.path);
    final player = Player(configuration: const PlayerConfiguration(vo: 'null'));
    addTearDown(player.dispose);
    final native = player.platform! as NativePlayer;
    await native.setProperty('ao', 'null');
    await native.setProperty('vid', 'auto');
    final positions = <Duration>[];
    final subscription = player.stream.position.listen(positions.add);
    addTearDown(subscription.cancel);
    await player.open(
      Media(File('packaging/linux/smoke-sample.mp4').absolute.path),
    );
    await player.stream.position
        .firstWhere((v) => v.inMilliseconds > 300)
        .timeout(const Duration(seconds: 8));
    expect(await native.getProperty('video-format'), 'h264');
    expect(await native.getProperty('width'), '320');
    await player.stream.completed
        .firstWhere((v) => v)
        .timeout(const Duration(seconds: 8));
    expect(positions.any((v) => v.inMilliseconds >= 1500), isTrue);
  }, skip: !Platform.isWindows || !dll.existsSync());
  test('throughput observers follow network playback only', () async {
    MediaKit.ensureInitialized(libmpv: dll.absolute.path);
    final player = Player();
    addTearDown(player.dispose);
    final events = MediaKitNativeMediaEvents(player);
    addTearDown(events.dispose);
    final native = player.platform! as NativePlayer;
    expect(await events.start(), isTrue);
    for (final enabled in [false, true, true, false]) {
      await events.setThroughputEnabled(enabled);
      for (final name in NativePropertyNames.throughput) {
        expect(native.observed.containsKey(name), enabled);
      }
      expect(native.observed.containsKey('time-pos'), isFalse);
      expect(native.observed.containsKey('path'), isTrue);
    }
  }, skip: !Platform.isWindows || !dll.existsSync());

  test('cold video waits for a real surface and respects pause', () async {
    MediaKit.ensureInitialized(libmpv: dll.absolute.path);
    final file = File('packaging/linux/smoke-sample.mp4').absolute;
    final player = Player(configuration: const PlayerConfiguration(vo: 'null'));
    final output = _NoopVideoController(player);
    output.rect.value = const Rect.fromLTWH(0, 0, 1, 1);
    final service = MediaKitPlaybackService(
      player: player,
      videoController: output,
    );
    addTearDown(service.dispose);
    final native = player.platform! as NativePlayer;
    await native.setProperty('ao', 'null');
    await native.setProperty('vid', 'auto');
    final loaded = player.stream.duration.firstWhere((d) => d > Duration.zero);
    final opening = service.open(file.path);
    await loaded.timeout(const Duration(seconds: 5));
    expect(player.state.playing, isFalse);
    await service.pause();
    output.rect.value = const Rect.fromLTWH(0, 0, 320, 240);
    await opening;
    expect(player.state.playing, isFalse);
    await service.play();
    expect(player.state.playing, isTrue);
  }, skip: !Platform.isWindows || !dll.existsSync());
}

class _NoopVideoController implements VideoController {
  _NoopVideoController(this.player);

  @override
  final Player player;

  @override
  final Completer<PlatformVideoController> platform =
      Completer<PlatformVideoController>();

  @override
  final ValueNotifier<PlatformVideoController?> notifier =
      ValueNotifier<PlatformVideoController?>(null);

  @override
  final ValueNotifier<int?> id = ValueNotifier<int?>(null);

  @override
  final ValueNotifier<Rect?> rect = ValueNotifier<Rect?>(null);

  @override
  Future<void> setSize({int? width, int? height}) async {}

  @override
  Future<void> setRenderVisibility(bool visible) async {}

  @override
  Future<void> get waitUntilFirstFrameRendered async {}
}
