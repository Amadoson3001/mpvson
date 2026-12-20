import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:mpvson/data/services/playback_service.dart';
import 'package:mpvson/domain/models/playback_settings.dart';

/// Standalone Windows benchmark. Run with tool/benchmark_video.ps1.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final dir = File(Platform.resolvedExecutable).parent;
  final log = File('${dir.path}/frames.jsonl');
  void record(Object data) =>
      log.writeAsStringSync('${jsonEncode(data)}\n', mode: FileMode.append);
  try {
    final dll = '${dir.path}/libmpv-2.dll';
    await const MethodChannel(
      'mpvson/engine',
    ).invokeMethod<void>('configure', dll);
    MediaKit.ensureInitialized(libmpv: dll);
    final service = MediaKitPlaybackService();
    final vc = service.videoController;
    runApp(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Video(controller: vc, controls: null),
      ),
    );
    final platform = await vc.platform.future.timeout(
      const Duration(seconds: 10),
    );
    await service.prepare();
    final settings = await service.applyPlaybackSettings(
      PlaybackSettings.defaults,
    );
    if (!settings.succeeded) {
      throw StateError('Settings: ${settings.failedProperties}');
    }
    final player = service.player;
    final native = player.platform as NativePlayer;
    await native.setProperty('mute', 'yes');
    final extraFrames = Platform.environment['MPVSON_BENCH_EXTRA_FRAMES'];
    if (extraFrames != null) {
      await native.setProperty('hwdec-extra-frames', extraFrames);
    }
    final decoder = Platform.environment['MPVSON_BENCH_DECODER'];
    if (decoder != null) await native.setProperty('hwdec', decoder);
    final seconds = int.parse(
      Platform.environment['MPVSON_BENCH_SECONDS'] ?? '90',
    );
    final path = Platform.environment['MPVSON_BENCH_FILE']!;
    final clock = Stopwatch()..start();
    final eof = player.stream.completed.firstWhere((v) => v);
    await service.open(path);
    Future<void> sample() async {
      final stats = await platform.getNativeStats();
      record({
        'ms': clock.elapsedMilliseconds,
        'position': player.state.position.inMilliseconds,
        'width': platform.rect.value?.width,
        'height': platform.rect.value?.height,
        'rss': ProcessInfo.currentRss,
        for (final prop in [
          'hwdec-current',
          'hwdec-extra-frames',
          'frame-drop-count',
          'decoder-frame-drop-count',
          'avsync',
          'video-format',
          'container-fps',
        ])
          prop: await native.getProperty(prop),
        ...stats,
      });
    }

    for (final t in [
      500,
      1000,
      2000,
      4000,
      for (var i = 10; i < seconds - 1; i += 10) i * 1000,
      (seconds - 1) * 1000,
    ]) {
      if (await Future.any([
        eof,
        Future.delayed(
          Duration(milliseconds: t - clock.elapsedMilliseconds),
          () => false,
        ),
      ])) {
        break;
      }
      await sample();
    }
    await eof.timeout(const Duration(seconds: 10));
    await sample();
    await service.dispose().timeout(const Duration(seconds: 6));
    exit(0);
  } catch (e, s) {
    record({'error': '$e $s'});
    exit(1);
  }
}
