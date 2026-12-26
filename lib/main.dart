import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';

import 'app.dart';
import 'dev/animation_timings_recorder.dart';
import 'data/repositories/app_preferences_repository.dart';
import 'data/repositories/media_library_repository.dart';
import 'data/repositories/media_library_repository_impl.dart';
import 'data/repositories/session_repository.dart';
import 'data/services/desktop_integration_service.dart';
import 'data/services/desktop_integration_service_impl.dart';
import 'data/services/diagnostic_log.dart';
import 'data/services/engine_path_resolver.dart';
import 'data/services/engine_update_service.dart';
import 'data/services/gpu_info_service.dart';
import 'data/services/media_probe_service.dart';
import 'data/services/media_probe_service_impl.dart';
import 'data/services/library_playback_tracker.dart';
import 'data/services/open_request_coordinator.dart';
import 'data/services/playback_service.dart';
import 'data/services/process_runner.dart';
import 'data/services/thumbnail_service.dart';
import 'data/services/update_service.dart';
import 'domain/models/graphics_settings.dart';
import 'domain/models/hardware_profile.dart';
import 'domain/models/open_request.dart';
import 'domain/updates/app_version.dart';
import 'domain/updates/bundled_engine.dart';
import 'domain/updates/engine_selection.dart';
import 'domain/updates/semantic_version.dart';
import 'ui/core/app_theme.dart';
import 'ui/core/components/app_dialog.dart';
import 'ui/core/tokens/motion.dart';
import 'ui/player/player_controller.dart';
import 'ui/player/views/open_preference_dialog.dart';
import 'utils/cli_arguments.dart';

part 'desktop_lifecycle.dart';

const WindowOptions _windowOptions = WindowOptions(
  size: Size(1240, 780),
  minimumSize: Size(720, 480),
  center: true,
  title: 'Mpvson',
  titleBarStyle: TitleBarStyle.normal,
);

const String _supportedMediaKitVersion = '1.2.6';

Future<EngineBootSelection?> _tryBundledEngineAfterBootFailure(
  EngineUpdateService engineUpdates, {
  required String? bundledEnginePath,
  required List<String> arguments,
}) async {
  if (!await EnginePathResolver.engineExists(bundledEnginePath)) return null;
  final bundled = EngineBootSelection(
    libraryPath: bundledEnginePath,
    version: bundledEngineVersion,
    isBundled: true,
    isPending: false,
  );
  return _initializeMediaKitWithFallbacks(
    engineUpdates,
    bundled,
    bundledEnginePath: bundledEnginePath,
    arguments: arguments,
  );
}

Future<EngineBootSelection> _initializeMediaKitWithFallbacks(
  EngineUpdateService engineUpdates,
  EngineBootSelection initial, {
  required String? bundledEnginePath,
  required List<String> arguments,
}) async {
  try {
    if (Platform.isWindows) {
      const channel = MethodChannel('mpvson/engine');
      final loadedPath = await channel.invokeMethod<String>('libraryPath');
      if (loadedPath != null &&
          loadedPath.isNotEmpty &&
          loadedPath != initial.libraryPath) {
        // A hot restart keeps the native engine module loaded for the whole
        // process and it cannot switch libraries. Keep the engine that is
        // already loaded and leave the staged package queued for the next
        // full launch instead of failing startup.
        await engineUpdates.abandonPendingBootAttempt();
        MediaKit.ensureInitialized(libmpv: loadedPath);
        final loadedVersion =
            bundledEnginePath != null && p.equals(loadedPath, bundledEnginePath)
            ? bundledEngineVersion
            : p.basename(p.dirname(loadedPath));
        return EngineBootSelection(
          libraryPath: loadedPath,
          version: loadedVersion,
          isBundled:
              bundledEnginePath != null &&
              p.equals(loadedPath, bundledEnginePath),
          isPending: false,
        );
      }
      await channel.invokeMethod<void>('configure', initial.libraryPath);
    }
    MediaKit.ensureInitialized(libmpv: initial.libraryPath);
    return initial;
  } on Object {
    if (engineUpdates.selfManaged && !initial.isBundled) {
      await _recoverEngineProcess(
        engineUpdates,
        initial,
        bundledEnginePath: bundledEnginePath,
        arguments: arguments,
      );
    }
    rethrow;
  }
}

Future<Never> _recoverEngineProcess(
  EngineUpdateService engineUpdates,
  EngineBootSelection failed, {
  required String? bundledEnginePath,
  required List<String> arguments,
}) async {
  var recoveryCount = 0;
  for (final argument in arguments) {
    if (argument.startsWith('--engine-recovery=')) {
      recoveryCount = int.tryParse(argument.split('=').last) ?? 0;
    }
  }
  if (recoveryCount >= 3) {
    throw StateError('The playback engine recovery limit was reached.');
  }
  await engineUpdates.rejectBootSelection(
    failed,
    bundledEnginePath: bundledEnginePath,
  );
  engineUpdates.dispose();
  try {
    await windowManager.ensureInitialized();
    await windowManager.hide();
  } on Object {
    // A library failure may happen before the desktop window is ready.
  }
  // MediaKit and its native initializers retain process-wide bindings. A fresh
  // process ensures every player and rendering call uses the fallback module.
  await ProcessRunner.standard.start(
    Platform.resolvedExecutable,
    [
      ...arguments.where((value) => !value.startsWith('--engine-recovery=')),
      '--engine-recovery=${recoveryCount + 1}',
    ],
    workingDirectory: File(Platform.resolvedExecutable).parent.path,
    mode: ProcessStartMode.detached,
  );
  exit(0);
}

Future<void> _applyGpuLaunchPreference(GraphicsSettings settings) async {
  if (!Platform.isWindows) return;
  var onAcPower = true;
  if (settings.preferredGpu == GpuPreferenceMode.automatic) {
    try {
      onAcPower =
          await const MethodChannel('mpvson/power')
              .invokeMethod<bool>('isOnAcPower') ??
          true;
    } on Object {
      onAcPower = true;
    }
  }
  final resolved = settings.resolvePreferredGpu(onAcPower: onAcPower);
  final level = resolved.registryLevel;
  if (level == null) return;
  final gpu = GpuInfoService();
  try {
    if (level == 0) {
      await gpu.clearPreference();
    } else {
      await gpu.setPreference(level);
    }
  } on Object {
    // The current compositor already uses the preference from launch.
  }
}

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  // Attached unconditionally: the recorder decides for itself, and profile runs
  // are exactly where the README tells you to capture frame pacing.
  AnimationTimingsRecorder.attachIfEnabled();
  final initialProfile = HardwareProfile.initial(
    cpuCount: Platform.numberOfProcessors,
  );
  PaintingBinding.instance.imageCache.maximumSizeBytes =
      initialProfile.recommendedImageCacheBytes;
  PaintingBinding.instance.imageCache.maximumSize =
      initialProfile.recommendedImageCacheCount;

  final versionFuture = () async {
    if (AppVersion.hasOverride) {
      return AppVersion.current;
    }
    try {
      final version = (await PackageInfo.fromPlatform()).version.trim();
      if (version.isNotEmpty) {
        SemanticVersion.parse(version);
        return version;
      }
    } on Object {
      // Fall back to the synchronized build-time version constant.
    }
    return AppVersion.current;
  }();

  final windowInitFuture = () async {
    try {
      await windowManager.ensureInitialized();
      await windowManager.waitUntilReadyToShow(_windowOptions);
    } on Object catch (error) {
      return error;
    }
    return null;
  }();

  final currentVersion = await versionFuture;

  final bundledEnginePath = EnginePathResolver.resolveBundledEnginePath();
  final engineUpdates = EngineUpdateService(
    appVersion: currentVersion,
    currentVersion: bundledEngineVersion,
    supportedMediaKitVersion: _supportedMediaKitVersion,
  );
  EngineBootSelection? engineSelection;

  Object? startupError;
  try {
    engineSelection = await engineUpdates.selectEngineForBoot(
      bundledEnginePath: bundledEnginePath,
    );
    engineSelection = await _initializeMediaKitWithFallbacks(
      engineUpdates,
      engineSelection,
      bundledEnginePath: bundledEnginePath,
      arguments: arguments,
    );
  } on Object catch (error) {
    startupError = error;
    try {
      engineSelection = await _tryBundledEngineAfterBootFailure(
        engineUpdates,
        bundledEnginePath: bundledEnginePath,
        arguments: arguments,
      );
      if (engineSelection != null) {
        startupError = null;
      }
    } on Object catch (fallbackError) {
      startupError ??= fallbackError;
    }
  }

  final windowError = await windowInitFuture;
  startupError ??= windowError;

  if (startupError != null) {
    engineUpdates.dispose();
    runApp(_StartupFailureApp(error: startupError.toString()));
    await _showFallbackWindow();
    return;
  }

  PlayerController? controller;
  PlaybackService? playback;
  final updates = UpdateService(currentVersion: currentVersion);
  Object? controllerError;
  final diagnostics = FileDiagnosticLog();
  final benchmarking =
      Platform.environment['MPVSON_BENCH_LOG']?.trim().isNotEmpty ?? false;
  try {
    playback = PlaybackService(diagnostics: diagnostics);
    controller = PlayerController(
      playback: playback,
      thumbnails: MediaKitThumbnailService(diagnostics: diagnostics),
      sessions: benchmarking
          ? BenchmarkSessionRepository()
          : SessionRepository(),
      diagnostics: diagnostics,
    );
    controllerError = null;
  } on Object catch (error) {
    controllerError = error;
    if (controller != null) {
      try {
        await controller
            .close(discard: true)
            .timeout(const Duration(seconds: 3));
      } on Object {
        // Preserve the original engine/controller failure.
      }
    } else {
      try {
        await playback?.dispose().timeout(const Duration(seconds: 3));
      } on Object {
        // Preserve the original engine/controller failure.
      }
    }
    controller = null;
    playback = null;

    final failedSelection = engineSelection;
    if (failedSelection == null ||
        !engineUpdates.selfManaged ||
        failedSelection.isBundled) {
      // The bundled fallback failed. Show the startup error below.
    } else {
      await _recoverEngineProcess(
        engineUpdates,
        failedSelection,
        bundledEnginePath: bundledEnginePath,
        arguments: arguments,
      );
    }
  }

  if (controllerError != null || controller == null) {
    updates.dispose();
    engineUpdates.dispose();
    runApp(_StartupFailureApp(error: controllerError.toString()));
    await _showFallbackWindow();
    return;
  }

  final readyController = controller;
  final readyPlayback = playback!;
  final readyUpdates = updates;
  final selectedEngine = engineSelection;

  try {
    final appPreferences = AppPreferencesRepository();
    await appPreferences.load();
    final graphicsSettings = appPreferences.graphicsSettings;
    readyController.applyGraphicsSettings(graphicsSettings);
    readyController.applyStreamingPreferences(
      ytDlpPath: appPreferences.preferences.ytDlpPath,
      preferredQuality: appPreferences.preferences.preferredStreamQuality,
    );
    void syncGraphicsPreferences() {
      readyController.applyGraphicsSettings(appPreferences.graphicsSettings);
      readyController.applyStreamingPreferences(
        ytDlpPath: appPreferences.preferences.ytDlpPath,
        preferredQuality: appPreferences.preferences.preferredStreamQuality,
      );
    }

    appPreferences.addListener(syncGraphicsPreferences);
    await _applyGpuLaunchPreference(graphicsSettings);

    final mediaProbeService = MediaProbeServiceImpl();
    // The library is optional: a path-provider failure degrades to an in-memory
    // library instead of blocking playback startup.
    String? libraryDatabasePath;
    try {
      if (!benchmarking) {
        final supportDir = await getApplicationSupportDirectory();
        libraryDatabasePath = p.join(supportDir.path, 'media_library.db');
      }
    } on Object catch (error) {
      diagnostics.record('startup.library_path', error: error);
    }
    final libraryRepository = MediaLibraryRepositoryImpl(
      databasePath: libraryDatabasePath,
      inMemory: libraryDatabasePath == null,
      probeService: mediaProbeService,
    );
    final libraryPlaybackTracker = LibraryPlaybackTracker(
      controller: readyController,
      repository: libraryRepository,
    );
    unawaited(
      _initializeBackgroundService('media library', () async {
        await libraryRepository.initialize();
      }),
    );

    final navigatorKey = GlobalKey<NavigatorState>();

    Future<void>? initialization;
    Future<void> waitUntilReady() {
      final active = initialization;
      if (active != null) return active;
      late final Future<void> attempt;
      attempt =
          (() async {
            await readyController.initialize();
            await WidgetsBinding.instance.endOfFrame;
          })().catchError((Object error, StackTrace stack) {
            if (identical(initialization, attempt)) initialization = null;
            Error.throwWithStackTrace(error, stack);
          });
      initialization = attempt;
      return attempt;
    }

    final openCoordinator = OpenRequestCoordinator(
      ready: waitUntilReady,
      preferences: appPreferences,
      isPlaybackActive: () =>
          readyController.isPlaying ||
          readyController.hasMedia ||
          readyController.current != null,
      executePlaybackCommand:
          ({required List<String> paths, required bool playNow}) async {
            await readyController.openPaths(paths, append: !playNow);
          },
      showPreferenceDialog: () async {
        final context = navigatorKey.currentState?.context;
        if (context == null || !context.mounted) return null;
        return OpenPreferenceDialog.show(context);
      },
    );

    final desktopIntegration = DesktopIntegrationServiceImpl(
      controller: readyController,
      openRequestCoordinator: openCoordinator,
      preferences: appPreferences,
      mediaProbeService: mediaProbeService,
      libraryRepository: libraryRepository,
    );
    if (graphicsSettings.preferredGpu == GpuPreferenceMode.automatic) {
      unawaited(
        desktopIntegration.isOnAcPower().then((onAcPower) {
          diagnostics.record(
            'gpu.preference',
            message: graphicsSettings
                .resolvePreferredGpu(onAcPower: onAcPower)
                .name,
          );
        }),
      );
    }
    unawaited(
      _initializeBackgroundService('desktop integration', () async {
        await desktopIntegration.initialize();
      }),
    );

    final lifecycle = _DesktopLifecycle(
      controller: readyController,
      updates: readyUpdates,
      engineUpdates: engineUpdates,
      navigatorKey: navigatorKey,
      appPreferences: appPreferences,
      onBeforePreferencesDispose: () =>
          appPreferences.removeListener(syncGraphicsPreferences),
      libraryRepository: libraryRepository,
      libraryPlaybackTracker: libraryPlaybackTracker,
      mediaProbeService: mediaProbeService,
      desktopIntegration: desktopIntegration,
    );
    windowManager.addListener(lifecycle);
    try {
      await windowManager.setPreventClose(true);
    } on Object catch (error) {
      // Close interception owns the guarded shutdown; without it, surface the
      // failure instead of running with an unguarded window.
      await lifecycle._releaseServices(discard: true);
      runApp(_StartupFailureApp(error: error.toString()));
      await _showFallbackWindow();
      return;
    }

    // Mount the real UI frame instantly
    runApp(
      MpvsonApp(
        navigatorKey: navigatorKey,
        openCoordinator: openCoordinator,
        controller: readyController,
        updates: readyUpdates,
        engineUpdates: engineUpdates,
        desktopWindow: true,
        appPreferences: appPreferences,
        libraryRepository: libraryRepository,
        desktopIntegration: desktopIntegration,
      ),
    );
    try {
      await windowManager.show();
      await windowManager.focus();
    } on Object catch (error) {
      diagnostics.record('startup.window_show', error: error);
    }

    // The adapter probe creates a D3D11 device; keep it off the startup path
    // and refine motion, image cache, and uncustomized quality presets once
    // GPU/RAM capabilities are known.
    unawaited(() async {
      final profile = await GpuInfoService().resolveHardwareProfileAndRecord(
        diagnostics,
      );
      AppMotion.updateHardwareProfile(profile);
      readyController.updateHardwareProfile(profile);
      PaintingBinding.instance.imageCache.maximumSizeBytes =
          profile.recommendedImageCacheBytes;
      PaintingBinding.instance.imageCache.maximumSize =
          profile.recommendedImageCacheCount;
      await readyController.applyRecommendedQualityIfDefault(
        profile.recommendedQualityPreset,
      );
    }());

    // Engine staging confirmation, native event observation, and update initialization
    // run concurrently without delaying the initial UI frame.
    if (selectedEngine?.isPending ?? false) {
      try {
        final platform = readyPlayback.player.platform;
        if (platform is NativePlayer) {
          // Construction alone does not prove the staged engine works: native
          // creation and initialization run asynchronously. Confirm only after
          // they succeed, within a bounded wait; a failed or stalled engine
          // stays unconfirmed so the next launch can recover it.
          await platform.future?.timeout(const Duration(seconds: 15));
        }
        await engineUpdates.confirmPendingBoot();
      } on Object catch (error) {
        stderr.writeln('Could not commit the staged playback engine: $error');
      }
    }
    unawaited(engineUpdates.initialize());
    unawaited(
      Future<void>.delayed(const Duration(seconds: 3), () async {
        await readyUpdates.loadLastApplyError();
        await readyUpdates.check(silent: true);
      }),
    );
    final playbackReady = readyPlayback.prepare();
    unawaited(playbackReady);

    unawaited(
      waitUntilReady()
          .then((_) async {
            if (!readyUpdates.awaitingBundleStartup) return;
            await playbackReady;
            final platform = readyPlayback.player.platform;
            if (platform is NativePlayer) await platform.future;
            await readyUpdates.confirmBundleStartup();
          })
          .catchError((Object error, StackTrace stack) {
            stderr.writeln('Could not restore the playback session: $error');
          }),
    );

    final parsedCli = parseCliArguments(arguments);
    _attachBenchHookIfEnabled(readyPlayback);
    if (parsedCli.sources.isNotEmpty) {
      final origin = OpenOrigin.startupArgs;
      final intent = parsedCli.enqueue ? OpenIntent.enqueue : OpenIntent.normal;
      unawaited(
        openCoordinator.handleOpenRequest(
          OpenRequest(
            id: DateTime.now().microsecondsSinceEpoch.toString(),
            sources: parsedCli.sources,
            intent: intent,
            origin: origin,
          ),
        ),
      );
    }
  } catch (error, stack) {
    diagnosticDebug('app.startup', error: '$error\n$stack');
    readyUpdates.dispose();
    engineUpdates.dispose();
    readyController.dispose();
    runApp(_StartupFailureApp(error: error.toString()));
    await _showFallbackWindow();
    return;
  }
}

Future<void> _showFallbackWindow() async {
  try {
    await windowManager.show();
    await windowManager.focus();
  } on Object {
    // If the window plugin itself failed, Flutter's fallback still remains
    // available to the platform runner rather than masking the startup error.
  }
}

/// Optional env-gated benchmark telemetry hook for full-app 4K profiling.
///
/// Complete no-op unless `MPVSON_BENCH_LOG` is set in the process environment.
void _attachBenchHookIfEnabled(PlaybackService playback) {
  final logPath = Platform.environment['MPVSON_BENCH_LOG']?.trim();
  if (logPath == null || logPath.isEmpty) return;

  final mute = Platform.environment['MPVSON_BENCH_MUTE']?.trim();
  final muteEnabled = mute == '1' || mute?.toLowerCase() == 'true';
  final exitOnEofRaw = Platform.environment['MPVSON_BENCH_EXIT_ON_EOF']?.trim();
  final exitOnEof =
      exitOnEofRaw == '1' || exitOnEofRaw?.toLowerCase() == 'true';

  final logFile = File(logPath);
  final clock = Stopwatch()..start();
  var sampling = false;
  var exiting = false;

  void writeRecord(Map<String, Object?> data) {
    try {
      logFile.parent.createSync(recursive: true);
      logFile.writeAsStringSync('${jsonEncode(data)}\n', mode: FileMode.append);
    } on Object {
      // Never crash the app if benchmark log write fails.
    }
  }

  final player = playback.player;
  final native = player.platform;
  if (muteEnabled && native is NativePlayer) {
    unawaited(() async {
      try {
        await player.handle;
        await native.setProperty('mute', 'yes', waitForInitialization: false);
      } on Object {
        // Best effort.
      }
    }());
  }

  Future<void> sample({bool isEof = false}) async {
    if (sampling) return;
    sampling = true;
    try {
      final record = <String, Object?>{
        'ms': clock.elapsedMilliseconds,
        'eof': isEof,
        'position': player.state.position.inMilliseconds,
        'rss': ProcessInfo.currentRss,
      };
      if (native is NativePlayer) {
        for (final prop in const <String>[
          'hwdec-current',
          'hwdec-extra-frames',
          'frame-drop-count',
          'decoder-frame-drop-count',
          'estimated-vf-fps',
          'avsync',
          'video-format',
          'container-fps',
        ]) {
          try {
            record[prop] = await native
                .getProperty(prop, waitForInitialization: false)
                .timeout(const Duration(seconds: 1));
          } on Object {
            record[prop] = null;
          }
        }
      }
      try {
        final vc = playback.videoController;
        final platform = await vc.platform.future.timeout(
          const Duration(milliseconds: 500),
        );
        record['width'] = platform.rect.value?.width;
        record['height'] = platform.rect.value?.height;
        final stats = await platform.getNativeStats().timeout(
          const Duration(seconds: 1),
        );
        record.addAll(stats);
      } on Object {
        // Video controller may not be attached yet.
      }
      writeRecord(record);
    } finally {
      sampling = false;
    }
  }

  final timer = Timer.periodic(const Duration(seconds: 5), (_) {
    if (!exiting) unawaited(sample());
  });

  if (exitOnEof) {
    late final StreamSubscription<bool> sub;
    sub = player.stream.completed.listen((completed) {
      if (!completed || exiting) return;
      exiting = true;
      timer.cancel();
      unawaited(() async {
        await sub.cancel();
        await sample(isEof: true);
        try {
          await playback.dispose().timeout(const Duration(seconds: 5));
        } on Object {
          // Best-effort clean teardown before exit.
        }
        exit(0);
      }());
    });
  }
}

Future<void> _initializeBackgroundService(
  String serviceName,
  Future<void> Function() initialize,
) async {
  try {
    await initialize();
  } on Object catch (error, stackTrace) {
    stderr.writeln('Could not initialize $serviceName: $error');
    stderr.writeln(stackTrace);
  }
}

class _StartupFailureApp extends StatelessWidget {
  const _StartupFailureApp({required this.error});

  final String error;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Mpvson',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark,
      home: Scaffold(
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    'Mpvson could not start',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'A required startup component could not be initialized. Check that the bundled libmpv runtime is present and compatible.',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 16),
                  SelectableText(error),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
