import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../domain/models/graphics_settings.dart';
import '../../domain/models/media_catalog.dart';
import '../../domain/models/media_entry.dart';
import '../../domain/models/media_kind.dart';
import '../../domain/models/media_source.dart';
import '../../domain/models/playback_chapter.dart';
import '../../domain/models/playback_settings.dart';
import '../../domain/models/stream_playback_state.dart';
import '../../domain/models/stream_rendition.dart';
import '../../domain/models/video_output_policy.dart';
import 'diagnostic_log.dart';
import 'engine_path_resolver.dart';
import 'native_media_events.dart';
import 'playback_source_identity.dart';
import 'snapshot_emitter.dart';
import 'streaming_coordinator.dart';

/// The playback state a native engine event describes, before identity stamping.
///
/// Kept pure so the transition rules are verified without a native engine. The
/// duration belongs to the engine's own property rather than to one load: it
/// survives a `started` event because media_kit reports a changed duration on
/// its stream, while clearing it here stranded a source at zero when the engine
/// re-reported the same path without a new duration notification.
PlaybackSnapshot applyNativeEvent(
  PlaybackSnapshot state,
  NativeMediaEvent event,
) {
  switch (event.kind) {
    case NativeMediaEventKind.started:
      return state.copyWith(
        isBuffering: true,
        completed: false,
        position: Duration.zero,
        chapters: const <PlaybackChapter>[],
      );
    case NativeMediaEventKind.loaded:
      return state.copyWith(isBuffering: false);
    case NativeMediaEventKind.ended:
      if (event.endReason == NativeEndReason.redirect) {
        return state;
      }
      final isError =
          event.endReason == NativeEndReason.error || (event.errorCode != 0);
      final isStop =
          event.endReason == NativeEndReason.stop ||
          event.endReason == NativeEndReason.quit;
      final isEof =
          event.endReason == NativeEndReason.eof ||
          (!isError &&
              !isStop &&
              event.endReason == null &&
              state.position > Duration.zero);
      return state.copyWith(
        completed: isEof,
        isPlaying: false,
        isBuffering: false,
      );
    case NativeMediaEventKind.seekableChanged:
      return state.copyWith(seekable: event.seekable);
    case NativeMediaEventKind.chaptersChanged:
      return state.copyWith(chapters: event.chapters);
    case NativeMediaEventKind.demuxerStatsChanged:
      return state;
  }
}

/// Immutable snapshot emitted whenever libmpv reports new playback state.
class PlaybackSnapshot {
  const PlaybackSnapshot({
    this.isPlaying = false,
    this.isBuffering = false,
    this.completed = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.seekable = true,
    this.volume = 100,
    this.rate = 1,
    this.shuffle = false,
    this.videoTracks = const <VideoTrack>[],
    this.audioTracks = const <AudioTrack>[],
    this.subtitleTracks = const <SubtitleTrack>[],
    this.currentAudioTrack = const AudioTrack('auto', null, null),
    this.currentSubtitleTrack = const SubtitleTrack('auto', null, null),
    this.chapters = const <PlaybackChapter>[],
    this.error,
    this.sourceStart = 0,
    this.nativeSource,
    this.sourceLoaded = false,
    this.streamPlaybackState = const StreamPlaybackState(),
  });

  final bool isPlaying;
  final bool isBuffering;
  final bool completed;
  final Duration position;
  final Duration duration;
  final bool seekable;
  bool get isSeekable => seekable && duration > Duration.zero;
  final double volume;
  final double rate;
  final bool shuffle;
  final List<VideoTrack> videoTracks;
  final List<AudioTrack> audioTracks;
  final List<SubtitleTrack> subtitleTracks;
  final AudioTrack currentAudioTrack;
  final SubtitleTrack currentSubtitleTrack;

  /// Chapter markers reported for the attached source, ordered by start time.
  final List<PlaybackChapter> chapters;
  final String? error;

  /// Load attempt this snapshot belongs to.
  ///
  /// Snapshots stamped with a boundary below the attempt the view model is
  /// waiting for describe an earlier source and must be ignored.
  final int sourceStart;

  /// Canonical identity of the source the native engine has attached, when the
  /// platform reports it.
  final String? nativeSource;

  /// Whether the native engine confirmed the attached source is open.
  ///
  /// Position and duration are only meaningful while this is true; they may
  /// still describe the previous source during a load.
  final bool sourceLoaded;

  /// Observable streaming state for network media sources.
  final StreamPlaybackState streamPlaybackState;

  PlaybackSnapshot copyWith({
    bool? isPlaying,
    bool? isBuffering,
    bool? completed,
    Duration? position,
    Duration? duration,
    bool? seekable,
    double? volume,
    double? rate,
    bool? shuffle,
    List<VideoTrack>? videoTracks,
    List<AudioTrack>? audioTracks,
    List<SubtitleTrack>? subtitleTracks,
    AudioTrack? currentAudioTrack,
    SubtitleTrack? currentSubtitleTrack,
    List<PlaybackChapter>? chapters,
    String? error,
    bool clearError = false,
    int? sourceStart,
    String? nativeSource,
    bool clearNativeSource = false,
    bool? sourceLoaded,
    StreamPlaybackState? streamPlaybackState,
  }) {
    return PlaybackSnapshot(
      isPlaying: isPlaying ?? this.isPlaying,
      isBuffering: isBuffering ?? this.isBuffering,
      completed: completed ?? this.completed,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      seekable: seekable ?? this.seekable,
      volume: volume ?? this.volume,
      rate: rate ?? this.rate,
      shuffle: shuffle ?? this.shuffle,
      videoTracks: videoTracks ?? this.videoTracks,
      audioTracks: audioTracks ?? this.audioTracks,
      subtitleTracks: subtitleTracks ?? this.subtitleTracks,
      currentAudioTrack: currentAudioTrack ?? this.currentAudioTrack,
      currentSubtitleTrack: currentSubtitleTrack ?? this.currentSubtitleTrack,
      chapters: chapters ?? this.chapters,
      error: clearError ? null : error ?? this.error,
      sourceStart: sourceStart ?? this.sourceStart,
      nativeSource: clearNativeSource
          ? null
          : nativeSource ?? this.nativeSource,
      sourceLoaded: sourceLoaded ?? this.sourceLoaded,
      streamPlaybackState: streamPlaybackState ?? this.streamPlaybackState,
    );
  }
}

/// Media playback boundary used by the view model.
///
/// The default factory creates a media_kit/libmpv-backed implementation. Tests
/// can implement this interface to drive the controller without loading the
/// native engine.
abstract interface class PlaybackService {
  factory PlaybackService({
    Player? player,
    VideoController? videoController,
    NativeMediaEvents? nativeEvents,
    DiagnosticSink? diagnostics,
  }) = MediaKitPlaybackService;

  Player get player;
  VideoController get videoController;
  PlaybackSnapshot get state;
  Stream<PlaybackSnapshot> get states;
  String get engineVersion;
  VideoOutputPolicy get videoOutputPolicy;

  /// Applies video output sizing and visibility policy.
  void applyVideoOutputPolicy(VideoOutputPolicy policy);

  /// One-time bootstrap work: caches engine metadata and starts native event
  /// observation. Playback readiness must not depend on this completing.
  Future<void> prepare();

  Future<void> open(String path, {bool play = true});
  StreamingCoordinator get streamingCoordinator;
  Future<void> selectQuality(StreamRendition rendition);
  Future<void> stop();
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<void> setVolume(double value);
  Future<void> setRate(double value);
  Future<void> setShuffle(bool value);
  Future<void> setRepeatMode(String value);
  Future<void> setAudioTrack(AudioTrack track);
  Future<void> setSubtitleTrack(SubtitleTrack track);
  Future<void> loadSubtitle(String path);
  Future<void> dispose();
}

/// Optional runtime tuning supported by native mpv playback.
///
/// Kept separate from [PlaybackService] so test and alternate playback
/// implementations do not have to expose engine-specific controls.
abstract interface class PlaybackSettingsCapability {
  Future<PlaybackSettingsApplyResult> applyPlaybackSettings(
    PlaybackSettings settings,
  );
}

/// Runtime graphics controls that require native playback support.
abstract interface class GraphicsSettingsCapability {
  void applyGraphicsSettings(GraphicsSettings settings);
}

/// Best-effort release of video-output device memory.
abstract interface class VideoMemoryCapability {
  Future<void> trimVideoMemory();
}

/// Optional frame-stepping capability supported by native mpv playback.
abstract interface class FrameStepCapability {
  Future<void> frameStep({required bool forward});
}

/// Optional GLSL upscaling shader management supported by native mpv playback.
abstract interface class UpscalingShadersCapability {
  Future<bool> applyUpscalingShaders(List<String> shaderPaths);
  ({int? sourceWidth, int? sourceHeight, int? targetWidth, int? targetHeight})
  get upscalingDimensions;
  Stream<void> get upscalingDimensionsChanged;
  Future<int?> readFrameDropCount();
}

/// Reports which requested mpv properties matched after the write completed.
class PlaybackSettingsApplyResult {
  const PlaybackSettingsApplyResult({
    this.supported = true,
    this.appliedProperties = const <String>[],
    this.failedProperties = const <String>[],
    this.superseded = false,
    this.reason,
  });

  final bool supported;
  final List<String> appliedProperties;
  final List<String> failedProperties;
  final bool superseded;
  final String? reason;

  bool get succeeded => !superseded && supported && failedProperties.isEmpty;
}

/// Production implementation backed by media_kit and its bundled libmpv.
class MediaKitPlaybackService
    implements
        PlaybackService,
        PlaybackSettingsCapability,
        GraphicsSettingsCapability,
        VideoMemoryCapability,
        FrameStepCapability,
        UpscalingShadersCapability {
  MediaKitPlaybackService({
    Player? player,
    VideoController? videoController,
    NativeMediaEvents? nativeEvents,
    DiagnosticSink? diagnostics,
  }) : _player =
           player ??
           Player(
             configuration: const PlayerConfiguration(
               title: 'Mpvson',
               libass: true,
               bufferSize: 32 * 1024 * 1024,
             ),
           ),
       _nativeEvents = nativeEvents,
       _ownsNativeEvents = nativeEvents == null {
    // Assigned here rather than in the initializer list so the public parameter
    // name stays `diagnostics`; named parameters cannot be private.
    _diagnostics = diagnostics;
    _videoController = videoController;
    _propertyWriter = _writeNativeProperty;
    _propertyReader = _readNativeProperty;
    _hasRuntimePropertyBridge = _player.platform is NativePlayer;
    _streamingCoordinator = StreamingCoordinator(diagnostics: diagnostics);
    _streamingCoordinator
        .onReconnectRequired = (int attemptId, Duration resumePos) async {
      if (_disposed || !_streamingCoordinator.ownsAttempt(attemptId)) {
        return;
      }
      final originalUrl = _streamingCoordinator.state.originalUrl;
      if (originalUrl.isEmpty) {
        return;
      }

      final state = _streamingCoordinator.state;
      String targetUrl = state.streamUrl;
      Map<String, String>? headers = _activeStreamHeaders;
      String? audioUrl = state.audioUrl;
      if (_streamingCoordinator.activeResolvedPage?.isExpiring == true) {
        final refreshed = await _streamingCoordinator.refreshExpiringStream();
        if (_disposed || !_streamingCoordinator.ownsAttempt(attemptId)) return;
        if (refreshed == null) {
          _streamingCoordinator.failAccessRefresh(attemptId);
          return;
        }
        targetUrl = refreshed.streamUrl;
        headers = refreshed.httpHeaders;
        audioUrl = refreshed.audioUrl;
        final selected = state.selectedRendition;
        if (selected != null &&
            !selected.isAuto &&
            _streamingCoordinator.activeFormat != StreamFormat.hls &&
            _streamingCoordinator.activeFormat != StreamFormat.dash) {
          final matching = refreshed.renditions.where(
            (r) => r.id == selected.id,
          );
          if (matching.isNotEmpty && matching.first.url != null) {
            targetUrl = matching.first.url!;
            audioUrl = matching.first.isMuxed
                ? null
                : (matching.first.audioUrl ?? audioUrl);
            headers = matching.first.httpHeaders ?? headers;
          }
        }
        _activeStreamHeaders = headers;
      }

      final platform = _player.platform;
      if (platform is NativePlayer) {
        final boundary = _identity.attached.boundary > 0
            ? _identity.attached.boundary
            : _identity.boundaryCounter;
        await _setExternalAudioFile(platform, audioUrl);
        if (_disposed ||
            !_streamingCoordinator.ownsAttempt(attemptId) ||
            _identity.boundaryCounter != boundary) {
          return;
        }
        await _applyBufferingPolicy(
          isNetwork: true,
          isLive: _streamingCoordinator.state.isLive,
          force: true,
          shouldContinue: () =>
              !_disposed &&
              _streamingCoordinator.ownsAttempt(attemptId) &&
              _identity.boundaryCounter == boundary,
        );
        if (_disposed ||
            !_streamingCoordinator.ownsAttempt(attemptId) ||
            _identity.boundaryCounter != boundary) {
          return;
        }
        _lastHttpErrorStatus = null;
        _identity.registerResolvedSource(boundary, targetUrl);
        _streamingCoordinator.recordStreamInput(
          targetUrl,
          audioUrl,
          httpHeaders: headers,
        );
        await _player.open(
          Media(
            targetUrl,
            httpHeaders: headers,
            start: state.isLive ? null : resumePos,
          ),
          play: _desiredPlaying,
        );
      }
    };
    _streamingCoordinator.onAutoQualitySwitch = (StreamRendition target) async {
      await _applyRenditionSwitch(target);
    };
    _streamingCoordinator.onRestorePreviousStream = _restorePreviousStream;
    _subscriptions.add(
      _streamingCoordinator.streamState.listen((streamState) {
        if (streamState.stage == StreamStage.failed &&
            streamState.error != null &&
            streamState.error!.isNotEmpty) {
          _emit(
            _stampedFailure(streamState.error!).copyWith(
              streamPlaybackState: streamState,
              isPlaying: false,
              isBuffering: false,
            ),
          );
        } else if (streamState != _state.streamPlaybackState) {
          _emit(_state.copyWith(streamPlaybackState: streamState));
        }
      }),
    );
    _state = _snapshotFrom(
      _player.state,
    ).copyWith(sourceStart: 0, clearNativeSource: true);
    _subscriptions.addAll(<StreamSubscription<Object?>>[
      _listen<bool>(
        _player.stream.playing,
        (state, value) => state.copyWith(
          isPlaying: value,
          isBuffering: value && !_player.state.buffering
              ? false
              : state.isBuffering,
        ),
      ),
      _listen<bool>(
        _player.stream.buffering,
        (state, value) => state.copyWith(isBuffering: value),
      ),
      _listen<bool>(_player.stream.completed, (state, value) {
        final isRealCompleted =
            value && state.sourceLoaded && state.error == null;
        return state.copyWith(completed: isRealCompleted);
      }),
      _listen<Duration>(_player.stream.position, (_, value) {
        final attached = _identity.attached;
        if (attached.loaded &&
            attached.boundary == _activeEngineBoundary &&
            attached.boundary == _identity.boundaryCounter &&
            _streamingCoordinator.ownsAttempt(_activeEngineAttemptId)) {
          _streamingCoordinator.onPlaybackPosition(value);
        }
        // Adaptation can synchronously publish a newer stream state.
        return _state.copyWith(position: value);
      }),
      _listen<Duration>(
        _player.stream.duration,
        (state, value) => state.copyWith(duration: value),
      ),
      _listen<double>(
        _player.stream.volume,
        (state, value) => state.copyWith(volume: value),
      ),
      _listen<double>(
        _player.stream.rate,
        (state, value) => state.copyWith(rate: value),
      ),
      _listen<bool>(
        _player.stream.shuffle,
        (state, value) => state.copyWith(shuffle: value),
      ),
      _listen<Tracks>(
        _player.stream.tracks,
        (state, value) => state.copyWith(
          videoTracks: List<VideoTrack>.unmodifiable(value.video),
          audioTracks: List<AudioTrack>.unmodifiable(value.audio),
          subtitleTracks: List<SubtitleTrack>.unmodifiable(value.subtitle),
        ),
      ),
      _listen<Track>(
        _player.stream.track,
        (state, value) => state.copyWith(
          currentAudioTrack: value.audio,
          currentSubtitleTrack: value.subtitle,
        ),
      ),
      _player.stream.videoParams.listen((_) {
        // Color, gamma and decoder metadata also change videoParams. Keep the
        // texture when its dimensions are unchanged, including when adjusting
        // picture controls during playback.
        _scheduleResize();
      }),
      _player.stream.width.listen((_) {
        _scheduleResize();
      }),
      _player.stream.height.listen((_) {
        _scheduleResize();
      }),
      _player.stream.error.listen(
        (message) => _emit(_stampedFailure(message)),
        onError: (Object error) => _emit(_stampedFailure(error.toString())),
      ),
      _player.stream.log.listen((log) {
        final match = _httpErrorStatusPattern.firstMatch(log.text);
        if (match != null) {
          final status = int.tryParse(match.group(1)!);
          if (status != null) {
            _lastHttpErrorStatus = status;
          }
        }
      }),
    ]);
  }

  static final RegExp _httpErrorStatusPattern = RegExp(
    r'\bHTTP error (\d{3})\b',
    caseSensitive: false,
  );

  final Player _player;
  final NativeMediaEvents? _nativeEvents;
  NativeMediaEvents? _observedNativeEvents;
  final bool _ownsNativeEvents;
  DiagnosticSink? _diagnostics;
  VideoController? _videoController;
  late final StreamingCoordinator _streamingCoordinator;

  int _activeEngineAttemptId = 0;
  int _activeEngineBoundary = 0;
  int _qualityRequest = 0;
  bool _desiredPlaying = true;
  Map<String, String>? _activeStreamHeaders;
  final Map<int, int> _playlistEntryToBoundary = <int, int>{};
  final Map<int, int> _playlistEntryToAttemptId = <int, int>{};
  int? _lastHttpErrorStatus;
  String? _selectedVideoTrackId;
  bool _hasExternalAudioFile = false;

  Future<void> _setExternalAudioFile(
    NativePlayer platform,
    String? audioUrl,
  ) async {
    final trimmed = audioUrl?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      await platform.setPropertyList('audio-files', <String>[
        trimmed,
      ], waitForInitialization: false);
      _hasExternalAudioFile = true;
    } else if (_hasExternalAudioFile) {
      await platform.setPropertyList(
        'audio-files',
        const <String>[],
        waitForInitialization: false,
      );
      _hasExternalAudioFile = false;
    }
  }

  @override
  StreamingCoordinator get streamingCoordinator => _streamingCoordinator;

  /// Reopens the input captured before a failed quality switch.
  Future<void> _restorePreviousStream(StreamInputSnapshot snapshot) async {
    final platform = _player.platform;
    if (platform is! NativePlayer || _disposed) return;

    final attemptId = _streamingCoordinator.currentAttemptId;
    final request = ++_qualityRequest;
    bool isCurrent() =>
        !_disposed &&
        request == _qualityRequest &&
        _streamingCoordinator.ownsAttempt(attemptId);
    if (!isCurrent()) return;

    final current = _streamingCoordinator.state;
    final urlChanged =
        snapshot.streamUrl.isNotEmpty &&
        (current.streamUrl != snapshot.streamUrl ||
            current.audioUrl != snapshot.audioUrl);
    if (urlChanged) {
      await _setExternalAudioFile(platform, snapshot.audioUrl);
      if (!isCurrent()) return;
      final boundary = _identity.attached.boundary > 0
          ? _identity.attached.boundary
          : _identity.boundaryCounter;
      _lastHttpErrorStatus = null;
      _identity.registerResolvedSource(boundary, snapshot.streamUrl);
      _activeStreamHeaders = snapshot.httpHeaders;
      _streamingCoordinator.recordStreamInput(
        snapshot.streamUrl,
        snapshot.audioUrl,
        httpHeaders: snapshot.httpHeaders,
      );
      final resume = _streamingCoordinator.state.isLive
          ? null
          : (snapshot.position > Duration.zero ? snapshot.position : null);
      await _player.open(
        Media(
          snapshot.streamUrl,
          httpHeaders: snapshot.httpHeaders,
          start: resume,
        ),
        play: _desiredPlaying,
      );
      if (!isCurrent()) return;
    }

    final format = _streamingCoordinator.activeFormat;
    if (format != StreamFormat.hls && format != StreamFormat.dash) return;
    final rendition = snapshot.isAutoQuality
        ? StreamRendition.auto
        : (snapshot.selectedRendition ?? StreamRendition.auto);
    await _applyRenditionSwitch(rendition);
  }

  @override
  Future<void> selectQuality(StreamRendition rendition) async {
    _streamingCoordinator.selectRendition(rendition);
    try {
      await _applyRenditionSwitch(rendition);
    } on Object {
      _streamingCoordinator.failQualitySwitch(rendition);
      rethrow;
    }
  }

  Future<void> _applyRenditionSwitch(StreamRendition rendition) async {
    final platform = _player.platform;
    if (platform is! NativePlayer) return;

    final attemptId = _streamingCoordinator.currentAttemptId;
    final request = ++_qualityRequest;
    bool isCurrent() =>
        !_disposed &&
        request == _qualityRequest &&
        _streamingCoordinator.ownsAttempt(attemptId);
    if (!isCurrent()) return;
    final format = _streamingCoordinator.activeFormat;
    if (format == StreamFormat.hls) {
      if (rendition.isAuto) {
        _selectedVideoTrackId = null;
        await platform.setProperty('hls-bitrate', 'max');
        if (!isCurrent()) return;
        await platform.setProperty('edition', 'auto');
        if (!isCurrent()) return;
        await platform.setProperty('vid', 'auto');
        return;
      }
      if (rendition.bitrate != null && rendition.bitrate! > 0) {
        await platform.setProperty('hls-bitrate', '${rendition.bitrate}');
      }
      if (!isCurrent()) return;
      final editionIdx = await _resolveHlsEditionIndex(platform, rendition);
      if (!isCurrent()) return;
      if (editionIdx != null) {
        await platform.setProperty('edition', '$editionIdx');
        if (!isCurrent()) return;
        final actual = await platform
            .getProperty('edition')
            .timeout(const Duration(seconds: 1));
        if (isCurrent() && actual.trim() == '$editionIdx') {
          _streamingCoordinator.confirmQualitySwitch(rendition);
          return;
        }
      }
      final trackId = await _resolveVideoTrackId(platform, rendition);
      if (!isCurrent()) return;
      if (trackId != null) {
        _selectedVideoTrackId = trackId;
        await platform.setProperty('vid', trackId);
        if (!isCurrent()) return;
        final actual = await platform
            .getProperty('vid')
            .timeout(const Duration(seconds: 1));
        if (isCurrent() && actual.trim() == trackId) {
          _streamingCoordinator.confirmQualitySwitch(rendition);
          return;
        }
      }
      if (rendition.url != null &&
          (rendition.isMuxed || rendition.audioUrl != null)) {
        final pos = _state.position;
        final play = _state.isPlaying;
        await _setExternalAudioFile(
          platform,
          rendition.isMuxed ? null : rendition.audioUrl,
        );
        if (!isCurrent()) return;
        final boundary = _identity.attached.boundary > 0
            ? _identity.attached.boundary
            : _identity.boundaryCounter;
        _lastHttpErrorStatus = null;
        _identity.registerResolvedSource(boundary, rendition.url!);
        final headers =
            rendition.httpHeaders ??
            _streamingCoordinator.activeResolvedPage?.httpHeaders;
        _activeStreamHeaders = headers;
        _streamingCoordinator.recordStreamInput(
          rendition.url!,
          rendition.isMuxed ? null : rendition.audioUrl,
          httpHeaders: headers,
        );
        await _player.open(
          Media(
            rendition.url!,
            httpHeaders: headers,
            start: pos > Duration.zero ? pos : null,
          ),
          play: play,
        );
        return;
      }
      if (isCurrent()) {
        _streamingCoordinator.failQualitySwitch(rendition);
      }
    } else if (format == StreamFormat.dash) {
      if (rendition.isAuto) {
        _selectedVideoTrackId = null;
        await platform.setProperty('vid', 'auto');
      } else {
        final trackId = await _resolveVideoTrackId(platform, rendition);
        if (!isCurrent()) return;
        if (trackId != null) {
          _selectedVideoTrackId = trackId;
          await platform.setProperty('vid', trackId);
          if (!isCurrent()) return;
          final actual = await platform
              .getProperty('vid')
              .timeout(const Duration(seconds: 1));
          if (isCurrent() && actual.trim() == trackId) {
            _streamingCoordinator.confirmQualitySwitch(rendition);
            return;
          }
        }
        if (isCurrent()) {
          _streamingCoordinator.failQualitySwitch(rendition);
        }
      }
    } else {
      if (rendition.isAuto) return;
      // Direct progressive or yt-dlp formats: switch engine input while keeping logical queue source.
      if (rendition.url != null) {
        final pos = _state.position;
        final play = _state.isPlaying;
        final audioUrl = rendition.isMuxed ? null : rendition.audioUrl;
        await _setExternalAudioFile(platform, audioUrl);
        if (!isCurrent()) return;
        final boundary = _identity.attached.boundary > 0
            ? _identity.attached.boundary
            : _identity.boundaryCounter;
        _lastHttpErrorStatus = null;
        _identity.registerResolvedSource(boundary, rendition.url!);
        final headers =
            rendition.httpHeaders ??
            _streamingCoordinator.activeResolvedPage?.httpHeaders;
        _activeStreamHeaders = headers;
        _streamingCoordinator.recordStreamInput(
          rendition.url!,
          audioUrl,
          httpHeaders: headers,
        );
        await _player.open(
          Media(
            rendition.url!,
            httpHeaders: headers,
            start: pos > Duration.zero ? pos : null,
          ),
          play: play,
        );
      } else if (isCurrent()) {
        _streamingCoordinator.failQualitySwitch(rendition);
      }
    }
  }

  Future<int?> _resolveHlsEditionIndex(
    NativePlayer platform,
    StreamRendition rendition,
  ) async {
    try {
      final raw = await platform
          .getProperty('edition-list')
          .timeout(const Duration(seconds: 1));
      final decoded = jsonDecode(raw);
      if (decoded is List && decoded.isNotEmpty) {
        int? closestBitrateEdition;
        int? smallestBitrateDiff;
        for (var i = 0; i < decoded.length; i++) {
          final entry = decoded[i];
          if (entry is! Map) continue;
          final rawId = entry['id'];
          final editionId = rawId is int
              ? rawId
              : int.tryParse(rawId?.toString() ?? '') ?? i;
          final title = entry['title']?.toString().toLowerCase() ?? '';
          if (title.isNotEmpty) {
            if (rendition.height != null &&
                title.contains('${rendition.height}p')) {
              return editionId;
            }
            if (rendition.width != null &&
                rendition.height != null &&
                title.contains('${rendition.width}x${rendition.height}')) {
              return editionId;
            }
            if (title == rendition.label.toLowerCase() ||
                title == rendition.id.toLowerCase()) {
              return editionId;
            }
          }
          final rawBitrate =
              (entry['bitrate'] ??
                      entry['hls-bitrate'] ??
                      entry['demux-bitrate'])
                  as num?;
          if (rawBitrate != null && rendition.bitrate != null) {
            final diff = (rawBitrate.toInt() - rendition.bitrate!).abs();
            if (smallestBitrateDiff == null || diff < smallestBitrateDiff) {
              smallestBitrateDiff = diff;
              closestBitrateEdition = editionId;
            }
          }
        }
        if (closestBitrateEdition != null) {
          return closestBitrateEdition;
        }
        final directIdx = int.tryParse(rendition.id);
        if (directIdx != null && directIdx >= 0 && directIdx < decoded.length) {
          return directIdx;
        }
        return null;
      }
    } on Object {
      // Fallback to numeric ID parsing if edition-list cannot be queried.
    }
    return int.tryParse(rendition.id);
  }

  Future<String?> _resolveVideoTrackId(
    NativePlayer platform,
    StreamRendition rendition,
  ) async {
    try {
      final raw = await platform
          .getProperty('track-list')
          .timeout(const Duration(seconds: 1));
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final videoTracks = <Map<dynamic, dynamic>>[];
        for (final item in decoded) {
          if (item is Map && item['type']?.toString() == 'video') {
            videoTracks.add(item);
          }
        }
        if (videoTracks.isNotEmpty) {
          for (final track in videoTracks) {
            final trackId = track['id']?.toString();
            if (trackId == null) continue;
            if (trackId == rendition.id ||
                track['demux-id']?.toString() == rendition.id) {
              return trackId;
            }
          }
          for (final track in videoTracks) {
            final trackId = track['id']?.toString();
            if (trackId == null) continue;
            final h = (track['demux-h'] as num?)?.toInt();
            final w = (track['demux-w'] as num?)?.toInt();
            if (rendition.height != null && h == rendition.height) {
              if (rendition.width == null || w == rendition.width) {
                return trackId;
              }
            }
          }
          if (rendition.bitrate != null) {
            String? closestTrackId;
            int? smallestDiff;
            for (final track in videoTracks) {
              final trackId = track['id']?.toString();
              final br = (track['demux-bitrate'] as num?)?.toInt();
              if (trackId == null || br == null) continue;
              final diff = (br - rendition.bitrate!).abs();
              if (smallestDiff == null || diff < smallestDiff) {
                smallestDiff = diff;
                closestTrackId = trackId;
              }
            }
            if (closestTrackId != null) return closestTrackId;
          }
        }
      }
    } on Object {
      // Fallback to numeric representation ID parsing if track-list fails.
    }
    return int.tryParse(rendition.id)?.toString();
  }

  /// Runtime mpv property bridge.
  ///
  /// Production resolves writes and reads against the native engine handle;
  /// engines without mpv properties (and tests without libmpv) route through
  /// the same seam so the suspension and hwdec confirmation logic behaves
  /// identically everywhere.
  late final Future<void> Function(String property, String value)
  _propertyWriter;
  late final Future<String?> Function(String property) _propertyReader;

  /// Whether property writes can reach an engine at all. Engines without mpv
  /// properties skip the runtime confirmation paths instead of reporting
  /// mismatches against writes that were never delivered.
  late final bool _hasRuntimePropertyBridge;

  bool _preferHardwareDecoding = true;
  VideoMemoryMode _videoMemoryMode = VideoMemoryMode.zeroCopy;
  bool _limitDemuxerCache = GraphicsSettings.defaults.limitDemuxerCache;
  final StreamController<PlaybackSnapshot> _stateController =
      StreamController<PlaybackSnapshot>.broadcast(sync: true);
  final StreamController<void> _upscalingDimensionsController =
      StreamController<void>.broadcast();
  List<String>? _appliedUpscalingShaders;
  late final SnapshotEmitter<PlaybackSnapshot> _emitter =
      SnapshotEmitter<PlaybackSnapshot>(_stateController);
  final List<StreamSubscription<Object?>> _subscriptions =
      <StreamSubscription<Object?>>[];
  _PendingPlaybackSettings? _pendingPlaybackSettings;
  _PendingPlaybackSettings? _activePlaybackSettings;
  Future<void>? _playbackSettingsDrain;
  final Map<String, String> _confirmedPlaybackProperties = <String, String>{};
  PlaybackSettings _appliedPlaybackSettings = PlaybackSettings.defaults;
  bool? _appliedBufferingPolicyNetwork;
  bool? _appliedBufferingPolicyLive;
  bool? _appliedBufferingPolicyLowSpec;
  bool? _appliedBufferingPolicyLimitCache;
  final PlaybackSourceIdentity _identity = PlaybackSourceIdentity();
  StreamSubscription<NativeMediaEvent>? _nativeSubscription;
  Future<void>? _prepareFuture;
  late PlaybackSnapshot _state;
  bool _disposed = false;
  bool _observationStarted = false;
  String _engineVersion = 'libmpv (version unavailable through media_kit)';
  bool _engineVersionLoaded = false;
  VideoOutputPolicy _videoOutputPolicy = const VideoOutputPolicy();
  Timer? _resizeDebounceTimer;
  Timer? _hiddenVideoSuspendTimer;
  Timer? _traceTimer;
  bool _traceInFlight = false;
  int _traceLastBoundary = -1;
  int _traceLastOutputDrops = 0;
  int _traceLastDecoderDrops = 0;
  final Stopwatch _traceClock = Stopwatch()..start();
  static final bool _traceEnabled = () {
    final flag = Platform.environment['MPVSON_TRACE']?.trim().toLowerCase();
    return flag == '1' || flag == 'true';
  }();
  static final bool _traceAutoplay = () {
    final flag = Platform.environment['MPVSON_TRACE_AUTOPLAY']
        ?.trim()
        .toLowerCase();
    return flag == '1' || flag == 'true';
  }();
  bool _videoTrackSuspended = false;
  int? _lastAppliedWidth;
  int? _lastAppliedHeight;
  bool? _lastAppliedVisibility;
  bool _pendingForceResize = false;
  bool _deferredResizePending = false;

  static const Duration _hiddenVideoSuspendDelay = Duration(seconds: 4);
  static const MethodChannel _videoChannel = MethodChannel(
    'com.alexmercerind/media_kit_video',
  );

  String _resolveHwdec(bool preferHardwareDecoding) {
    final benchOverride = Platform.environment['MPVSON_BENCH_DECODER']?.trim();
    if (benchOverride != null && benchOverride.isNotEmpty) {
      return benchOverride;
    }
    if (preferHardwareDecoding &&
        Platform.isWindows &&
        Platform.environment['MPVSON_FLUTTER_ADAPTER_VENDOR_ID'] == '4318') {
      // On NVIDIA compositors, NVDEC copy-back avoids cross-adapter Intel iGPU
      // decode (~418 MiB Intel shared RAM, ~29% Intel 3D) and NVIDIA's heavy
      // D3D11VA staging-texture CPU readback; fall back to d3d11va-copy for
      // codecs not supported by NVDEC.
      return 'nvdec-copy,d3d11va-copy';
    }
    return resolveHwdec(
      preferHardwareDecoding: preferHardwareDecoding,
      mode: _videoMemoryMode,
      isWindows: Platform.isWindows,
    );
  }

  @override
  void applyGraphicsSettings(GraphicsSettings settings) {
    final normalized = settings.normalized();
    final modeChanged = _videoMemoryMode != normalized.videoMemoryMode;
    final limitChanged = _limitDemuxerCache != normalized.limitDemuxerCache;
    _videoMemoryMode = normalized.videoMemoryMode;
    _limitDemuxerCache = normalized.limitDemuxerCache;

    if (modeChanged) {
      _confirmedPlaybackProperties.remove('hwdec');
      // The decoder mode is an engine-level property, so it is pushed even
      // while no video output exists; a later video open inherits it.
      if (_hasRuntimePropertyBridge) unawaited(_pushRuntimeHwdec());
    }
    final isNetwork = _appliedBufferingPolicyNetwork;
    if (limitChanged && isNetwork != null) {
      unawaited(
        _applyBufferingPolicy(
          isNetwork: isNetwork,
          isLive: _appliedBufferingPolicyLive ?? false,
          force: true,
        ),
      );
    }
  }

  Future<void> _writeNativeProperty(String property, String value) async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    await _player.handle;
    await native.setProperty(property, value, waitForInitialization: false);
  }

  Future<String?> _readNativeProperty(String property) async {
    final native = _player.platform;
    if (native is! NativePlayer) return null;
    await _player.handle;
    return native.getProperty(property, waitForInitialization: false);
  }

  Future<void> _pushRuntimeHwdec() async {
    if (!_hasRuntimePropertyBridge) return;
    final value = _resolveHwdec(_preferHardwareDecoding);
    try {
      await _propertyWriter('hwdec', value).timeout(const Duration(seconds: 2));
      final actual = await _propertyReader(
        'hwdec',
      ).timeout(const Duration(seconds: 2));
      if (actual != null && _propertyMatches(actual, value)) {
        _confirmedPlaybackProperties['hwdec'] = value;
      } else {
        _confirmedPlaybackProperties.remove('hwdec');
        // The engine kept or fell back to a decoder other than the requested
        // one; without this record a silent software fallback is invisible.
        _diagnostics?.record(
          'playback.hwdec',
          message: 'engine reports ${actual ?? 'nothing'} instead of $value',
        );
      }
    } on Object catch (error) {
      _confirmedPlaybackProperties.remove('hwdec');
      _diagnostics?.record(
        'playback.hwdec',
        message: 'runtime write failed',
        error: error,
      );
    }
  }

  @override
  Player get player => _player;

  @override
  VideoController get videoController {
    final existing = _videoController;
    if (existing != null) return existing;
    // Audio-only sessions never allocate a video output. The controller is
    // created when a video is opened or a Video widget first renders.
    final controller = VideoController(
      _player,
      configuration: VideoControllerConfiguration(
        hwdec: _resolveHwdec(_preferHardwareDecoding),
      ),
    );
    _videoController = controller;
    _applyStoredVideoPolicy(controller);
    // A failed native attachment (platform channel error, missing decoder,
    // disposed engine) must not be cached: drop the broken controller so the
    // next video open or rendered frame recreates it.
    unawaited(
      controller.platform.future.then<void>(
        (_) {},
        onError: (Object _) {
          if (identical(_videoController, controller)) {
            _videoController = null;
            _lastAppliedWidth = null;
            _lastAppliedHeight = null;
          }
        },
      ),
    );
    return controller;
  }

  void _applyStoredVideoPolicy(VideoController controller) {
    final visible = _videoOutputPolicy.visible;
    _pushRenderVisibility(controller, visible);
    _syncVideoDecoding(visible);
    _lastAppliedWidth = null;
    _lastAppliedHeight = null;
    _scheduleResize(force: true);
  }

  void _pushRenderVisibility(VideoController controller, bool visible) {
    _lastAppliedVisibility = visible;
    unawaited(() async {
      try {
        await controller.setRenderVisibility(visible);
      } catch (_) {
        // Clear cached visibility so the next policy application retries.
        if (identical(_videoController, controller) &&
            _lastAppliedVisibility == visible) {
          _lastAppliedVisibility = null;
        }
      }
    }());
  }

  @override
  PlaybackSnapshot get state => _state;

  @override
  Stream<PlaybackSnapshot> get states => _stateController.stream;

  @override
  String get engineVersion => _engineVersion;

  @override
  VideoOutputPolicy get videoOutputPolicy => _videoOutputPolicy;

  @override
  void applyVideoOutputPolicy(VideoOutputPolicy policy) {
    if (_disposed) return;
    final visibilityChanged = _lastAppliedVisibility != policy.visible;
    final wasDeferred = _videoOutputPolicy.deferResize;
    _videoOutputPolicy = policy;
    if (!policy.visible) _cancelSurfaceWait();
    final controller = _videoController;
    if (visibilityChanged && controller != null) {
      _pushRenderVisibility(controller, policy.visible);
    }
    _syncVideoDecoding(policy.visible);
    if (policy.deferResize) {
      _resizeDebounceTimer?.cancel();
      _resizeDebounceTimer = null;
      _deferredResizePending = true;
      return;
    }
    if (wasDeferred && _deferredResizePending) {
      _deferredResizePending = false;
      _scheduleResize();
      return;
    }
    _scheduleResize();
  }

  @override
  Future<void> trimVideoMemory() async {
    try {
      await _videoChannel.invokeMethod<void>('VideoOutputManager.TrimMemory');
    } on MissingPluginException {
      // The channel is Windows-only; the working-set trim still applies.
    } on PlatformException {
      // Best-effort: never block minimize or restore.
    }
  }

  /// Stops decoding the video track while its output is hidden.
  ///
  /// The texture keeps its last frame and the track list is unchanged, so
  /// restoring the track only resumes rendering; no layout or texture swap
  /// happens. A grace period avoids churn during quick library/minimize hops.
  void _syncVideoDecoding(bool visible) {
    if (_disposed) return;
    if (visible) {
      _hiddenVideoSuspendTimer?.cancel();
      _hiddenVideoSuspendTimer = null;
      if (_videoTrackSuspended) {
        _videoTrackSuspended = false;
        unawaited(_setVideoTrackEnabled(true));
      }
      return;
    }
    if (_videoTrackSuspended || _hiddenVideoSuspendTimer != null) return;
    _hiddenVideoSuspendTimer = Timer(_hiddenVideoSuspendDelay, () {
      _hiddenVideoSuspendTimer = null;
      if (_disposed || _videoOutputPolicy.visible) return;
      _videoTrackSuspended = true;
      unawaited(_setVideoTrackEnabled(false));
    });
  }

  /// Reconciles the hidden-video suspension with a freshly loaded source.
  ///
  /// A file load resets mpv's file-local `vid` selection, so a suspension that
  /// described the previous source no longer holds and the next track would
  /// keep decoding behind a hidden output. The suspension is re-applied
  /// immediately for the new source; the visibility grace period only exists
  /// to keep quick hide/show hops from churning the track selection.
  void _reconcileVideoSuspensionAfterLoad() {
    if (_disposed || _videoOutputPolicy.visible) return;
    if (!_videoTrackSuspended) return;
    _hiddenVideoSuspendTimer?.cancel();
    _hiddenVideoSuspendTimer = null;
    // The new file reset the engine's track selection, so the suspension
    // applies to it again from this point on.
    _videoTrackSuspended = true;
    unawaited(_setVideoTrackEnabled(false, note: 're-applied for new source'));
  }

  Future<void> _setVideoTrackEnabled(bool enabled, {String? note}) async {
    // The suspension decision is recorded at the point it is made; engines
    // without mpv properties report the intent without a native write.
    _diagnostics?.record(
      'playback.video_track',
      message: note == null
          ? (enabled ? 'resumed' : 'suspended')
          : '${enabled ? 'resumed' : 'suspended'} ($note)',
    );
    try {
      await _propertyWriter(
        'vid',
        enabled ? (_selectedVideoTrackId ?? 'auto') : 'no',
      );
    } on Object catch (error) {
      _diagnostics?.record('playback.video_track', error: error);
    }
  }

  void _scheduleResize({bool force = false}) {
    if (force) {
      _pendingForceResize = true;
    }
    if (_videoOutputPolicy.deferResize) {
      _resizeDebounceTimer?.cancel();
      _resizeDebounceTimer = null;
      _deferredResizePending = true;
      return;
    }
    _resizeDebounceTimer?.cancel();
    _resizeDebounceTimer = Timer(const Duration(milliseconds: 60), () {
      if (_disposed) return;
      final forceNow = _pendingForceResize;
      _pendingForceResize = false;
      _applyViewportSize(force: forceNow);
    });
  }

  void _applyViewportSize({bool force = false}) {
    final pw = _videoOutputPolicy.physicalWidth;
    final ph = _videoOutputPolicy.physicalHeight;
    if (pw == null || ph == null || pw <= 0 || ph <= 0) {
      if (_lastAppliedWidth != null || _lastAppliedHeight != null || force) {
        _lastAppliedWidth = null;
        _lastAppliedHeight = null;
        _forceControllerSize(width: null, height: null);
      }
      return;
    }
    // media_kit's width/height already include pixel aspect and rotation.
    final size = _videoOutputPolicy.fitVideo(
      width: _player.state.width,
      height: _player.state.height,
    );
    if (size == null) return;
    final targetWidth = size.width;
    final targetHeight = size.height;
    if (!force &&
        !VideoOutputPolicy.significantSizeChange(
          previousWidth: _lastAppliedWidth,
          previousHeight: _lastAppliedHeight,
          width: targetWidth,
          height: targetHeight,
        )) {
      return;
    }
    _lastAppliedWidth = targetWidth;
    _lastAppliedHeight = targetHeight;
    _forceControllerSize(width: targetWidth, height: targetHeight);
    if (!_disposed && !_upscalingDimensionsController.isClosed) {
      _upscalingDimensionsController.add(null);
    }
  }

  void _forceControllerSize({required int? width, required int? height}) {
    final controller = _videoController;
    if (controller == null) return;
    unawaited(() async {
      try {
        await controller.setSize(width: width, height: height);
      } catch (_) {
        // Clear cached dimensions so the next viewport or source event retries.
        if (identical(_videoController, controller) &&
            _lastAppliedWidth == width &&
            _lastAppliedHeight == height) {
          _lastAppliedWidth = null;
          _lastAppliedHeight = null;
        }
      }
    }());
  }

  /// The load attempt of the most recent [open] or [stop] request.
  int get requestedBoundary => _identity.boundaryCounter;

  /// Serializes engine opens so a rapid next/previous can never attach a stale
  /// source. Each queued open re-checks that it is still the newest request
  /// immediately before the engine is told to load anything; a superseded open
  /// completes without touching the engine.
  Future<void>? _openTail;
  Completer<void>? _surfaceWait;

  void _cancelSurfaceWait() {
    final wait = _surfaceWait;
    if (wait != null && !wait.isCompleted) wait.complete();
  }

  @override
  Future<void> open(String path, {bool play = true}) async {
    // Registering the request with the identity tracker must stay synchronous:
    // it assigns the boundary later opens use to detect they were superseded.
    final boundary = _identity.beginOpen(path);
    _cancelSurfaceWait();
    _desiredPlaying = play;
    _activeStreamHeaders = null;
    _lastHttpErrorStatus = null;
    _selectedVideoTrackId = null;
    _streamingCoordinator.cancelActiveAttempt(
      reason: 'superseded by open boundary $boundary',
    );
    _diagnostics?.record(
      'playback.open',
      sourceId: MediaSource.redact(path),
      message: 'boundary $boundary, play $play',
    );
    unawaited(_startNativeObservation());
    _emit(
      _state.copyWith(
        sourceStart: boundary,
        isPlaying: play,
        isBuffering: true,
        completed: false,
        position: Duration.zero,
        duration: Duration.zero,
        chapters: const <PlaybackChapter>[],
        clearError: true,
        clearNativeSource: true,
        sourceLoaded: false,
        streamPlaybackState: const StreamPlaybackState(),
      ),
    );
    _lastAppliedWidth = null;
    _lastAppliedHeight = null;
    final previous = _openTail;
    final done = Completer<void>();
    _openTail = done.future;
    unawaited(_runQueuedOpen(path, play, boundary, previous, done));
    return done.future;
  }

  Future<void> _waitForVideoSurface(VideoController controller) async {
    final rect = controller.rect;
    final ready = Completer<void>();
    _surfaceWait = ready;
    void check() {
      if ((rect.value?.width ?? 0) > 1 && !ready.isCompleted) ready.complete();
    }

    rect.addListener(check);
    try {
      check();
      // A mislabeled audio file or a hidden output may never publish video.
      await ready.future.timeout(
        const Duration(milliseconds: 1500),
        onTimeout: () {},
      );
    } finally {
      _surfaceWait = null;
      rect.removeListener(check);
    }
  }

  Future<void> _runQueuedOpen(
    String path,
    bool play,
    int boundary,
    Future<void>? previous,
    Completer<void> done,
  ) async {
    try {
      // One open reaches the engine at a time; the newest request always wins.
      try {
        await previous;
      } on Object {
        // A failed earlier open must not stop the newest request.
      }
      if (done.isCompleted || _disposed) return;
      if (_identity.boundaryCounter != boundary) {
        _diagnostics?.record(
          'playback.open',
          sourceId: MediaSource.redact(path),
          message: 'boundary $boundary superseded before the engine open',
        );
        return;
      }
      if (MediaCatalog.kindFromExtension(path) != MediaKind.audio) {
        // Attach the video output before opening so video sources keep their
        // first-frame path. Known audio sources never allocate it.
        videoController;
      }
      _scheduleResize(force: true);

      String targetUrl = path;
      Map<String, String>? headers;
      bool isLive = false;
      int attemptId = 0;
      if (MediaSource.isNetworkUrl(path)) {
        final prepared = await _streamingCoordinator.prepareStream(
          path,
          play: play,
        );
        if (_identity.boundaryCounter != boundary ||
            done.isCompleted ||
            _disposed) {
          return;
        }
        if (prepared == null) {
          return;
        }
        attemptId = prepared.attemptId;
        targetUrl = prepared.playableUrl;
        headers = prepared.httpHeaders;
        _activeStreamHeaders = headers;
        isLive = prepared.isLive;
        if (targetUrl != path) {
          _identity.registerResolvedSource(boundary, targetUrl);
        }
        if (_player.platform is NativePlayer) {
          final platform = _player.platform as NativePlayer;
          await _setExternalAudioFile(platform, prepared.audioUrl);
          if (_disposed ||
              _identity.boundaryCounter != boundary ||
              !_streamingCoordinator.ownsAttempt(attemptId)) {
            return;
          }
          if (!prepared.isAutoQuality &&
              _streamingCoordinator.activeFormat == StreamFormat.hls &&
              prepared.selectedRendition?.bitrate != null &&
              prepared.selectedRendition!.bitrate! > 0) {
            await platform
                .setProperty(
                  'hls-bitrate',
                  '${prepared.selectedRendition!.bitrate}',
                  waitForInitialization: false,
                )
                .timeout(const Duration(seconds: 1))
                .catchError((Object _) {});
          } else if (prepared.isAutoQuality &&
              _streamingCoordinator.activeFormat == StreamFormat.hls) {
            await platform
                .setProperty('hls-bitrate', 'max', waitForInitialization: false)
                .timeout(const Duration(seconds: 1))
                .catchError((Object _) {});
          }
        }
      } else {
        _streamingCoordinator.stop();
        if (_player.platform is NativePlayer) {
          await _setExternalAudioFile(_player.platform as NativePlayer, null);
        }
      }

      if (_disposed || _identity.boundaryCounter != boundary) return;
      await _applyBufferingPolicy(
        isNetwork:
            MediaSource.isNetworkUrl(path) ||
            MediaEntry.isBufferedNetworkSource(path),
        isLive: isLive,
        shouldContinue: () =>
            !_disposed && _identity.boundaryCounter == boundary,
      );
      if (done.isCompleted ||
          _disposed ||
          _identity.boundaryCounter != boundary) {
        return;
      }

      final events = _observedNativeEvents;
      if (events is MediaKitNativeMediaEvents) {
        await events.setThroughputEnabled(attemptId != 0);
        if (_disposed || _identity.boundaryCounter != boundary) return;
      }
      _activeEngineAttemptId = attemptId;
      _activeEngineBoundary = boundary;
      if (_appliedUpscalingShaders != null &&
          _appliedUpscalingShaders!.isNotEmpty) {
        await applyUpscalingShaders(const <String>[]);
      }
      if (_disposed || _identity.boundaryCounter != boundary) return;
      _syncVideoDecoding(_videoOutputPolicy.visible);
      final controller = _videoController;
      final autoplay = play || _traceAutoplay;
      // A cold Windows output starts with a 1x1 placeholder. Let libmpv
      // decode the first frame paused while ANGLE allocates the real surface
      // and compiles its shaders, before audio starts advancing the clock.
      final preroll =
          autoplay &&
          Platform.isWindows &&
          _videoOutputPolicy.visible &&
          controller != null &&
          _player.platform is NativePlayer &&
          !MediaEntry.isBufferedNetworkSource(path) &&
          MediaCatalog.kindFromExtension(path) == MediaKind.video &&
          (controller.rect.value?.width ?? 0) <= 1;
      await _player.open(
        Media(targetUrl, httpHeaders: headers),
        play: autoplay && !preroll,
      );
      if (preroll && !_disposed && _identity.boundaryCounter == boundary) {
        await _waitForVideoSurface(controller);
        if (!_disposed &&
            _identity.boundaryCounter == boundary &&
            (_desiredPlaying || _traceAutoplay) &&
            !_player.state.playing &&
            !_player.state.completed) {
          await _player.play();
        }
      }
      if (_disposed || _identity.boundaryCounter != boundary) return;
      _reconcileVideoSuspensionAfterLoad();
      _ensureTraceTimer();
      if (!_identity.observationActive && !_disposed) {
        _emit(_stamped(_state.copyWith(isBuffering: _player.state.buffering)));
      }
    } on Object catch (error, stackTrace) {
      if (!done.isCompleted) {
        done.completeError(error, stackTrace);
      }
      return;
    } finally {
      if (!done.isCompleted) done.complete();
    }
  }

  @override
  Future<void> prepare() {
    final existing = _prepareFuture;
    if (existing != null) return existing;
    final future = _prepare();
    _prepareFuture = future;
    return future;
  }

  Future<void> _prepare() async {
    await _startNativeObservation();
    await loadEngineVersion();
  }

  /// Watches the native engine's own source lifecycle.
  ///
  /// Registration also delivers libmpv's current value for each property, so a
  /// source that is already attached is reported as soon as observation starts.
  /// The event subscription exists before registration begins, so those first
  /// reports are attributed instead of being dropped.
  Future<void> _startNativeObservation() async {
    if (_observationStarted || _disposed) return;
    _observationStarted = true;
    final events =
        _nativeEvents ??
        (_player.platform is NativePlayer
            ? MediaKitNativeMediaEvents(_player)
            : const DisabledNativeMediaEvents());
    _observedNativeEvents = events;
    _nativeSubscription = events.events.listen(_handleNativeEvent);
    final watch = Stopwatch()..start();
    final bool supported;
    try {
      supported = await events.start();
    } on Object catch (error) {
      _identity.activateObservation(supported: false);
      _diagnostics?.record(
        'native.observe',
        message: 'unsupported',
        error: error,
      );
      return;
    }
    if (_disposed) return;
    _identity.activateObservation(supported: supported);
    _diagnostics?.record(
      'native.observe',
      message: supported ? 'supported' : 'unsupported',
      error: 'after ${watch.elapsedMilliseconds} ms',
    );
    // Activation can resolve the source that was requested while the observers
    // were still being registered; publish it so no load stays unconfirmed.
    _emit(_stamped(_state));
  }

  /// Reads the loaded engine version once, during bootstrap.
  Future<void> loadEngineVersion() async {
    if (_engineVersionLoaded || _disposed) return;
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    _engineVersionLoaded = true;
    try {
      final version =
          (await platform
                  .getProperty('mpv-version')
                  .timeout(const Duration(seconds: 3)))
              .trim();
      if (version.isNotEmpty && !_disposed) {
        _engineVersion = EnginePathResolver.formatVersion(version);
        _diagnostics?.record('engine.version', message: _engineVersion);
      }
    } on Object {
      // Some libmpv builds omit this property; keep the explicit fallback.
      _engineVersionLoaded = false;
    }
  }

  Future<void> _applyBufferingPolicy({
    required bool isNetwork,
    bool isLive = false,
    bool force = false,
    bool Function()? shouldContinue,
  }) async {
    // The engine keeps these options across sources, so repeating the same
    // native writes before every local-file open only delays playback.
    final lowSpec = _appliedPlaybackSettings.isLowSpecOrRamPreserved;
    if (!force &&
        _appliedBufferingPolicyNetwork == isNetwork &&
        _appliedBufferingPolicyLive == isLive &&
        _appliedBufferingPolicyLowSpec == lowSpec &&
        _appliedBufferingPolicyLimitCache == _limitDemuxerCache) {
      return;
    }
    final nativePlayer = _player.platform;
    if (nativePlayer is! NativePlayer) return;
    try {
      await _streamingCoordinator.applyStreamingSettings(
        nativePlayer,
        isNetwork: isNetwork,
        isLive: isLive,
        isLowSpec: lowSpec,
        limitDemuxerCache: _limitDemuxerCache,
        shouldContinue: shouldContinue ?? () => !_disposed,
      );
      if (shouldContinue?.call() == false || _disposed) return;
      _appliedBufferingPolicyNetwork = isNetwork;
      _appliedBufferingPolicyLive = isLive;
      _appliedBufferingPolicyLowSpec = lowSpec;
      _appliedBufferingPolicyLimitCache = _limitDemuxerCache;
    } on Object catch (error) {
      _diagnostics?.record('playback.buffering_policy', error: error);
    }
  }

  @override
  Future<void> stop() async {
    _cancelSurfaceWait();
    _hiddenVideoSuspendTimer?.cancel();
    _hiddenVideoSuspendTimer = null;
    final boundary = _identity.beginStop();
    _diagnostics?.record('playback.stop', message: 'boundary $boundary');
    _streamingCoordinator.stop();
    _activeEngineAttemptId = 0;
    _activeEngineBoundary = 0;
    _lastHttpErrorStatus = null;
    _selectedVideoTrackId = null;
    _desiredPlaying = false;
    _activeStreamHeaders = null;
    final hasActiveVideo =
        _videoController != null && _state.videoTracks.isNotEmpty;
    _emit(
      _state.copyWith(
        sourceStart: boundary,
        isPlaying: false,
        isBuffering: false,
        completed: false,
        position: Duration.zero,
        duration: Duration.zero,
        chapters: const <PlaybackChapter>[],
        clearError: true,
        clearNativeSource: true,
        sourceLoaded: false,
        streamPlaybackState: const StreamPlaybackState(),
      ),
    );
    final previous = _openTail;
    final done = Completer<void>();
    _openTail = done.future;
    unawaited(_runQueuedStop(boundary, hasActiveVideo, previous, done));
    return done.future;
  }

  Future<void> _runQueuedStop(
    int boundary,
    bool hasActiveVideo,
    Future<void>? previous,
    Completer<void> done,
  ) async {
    try {
      try {
        await previous;
      } on Object {
        // A failed earlier open must not prevent stopping the engine.
      }
      if (done.isCompleted || _disposed) return;
      if (_identity.boundaryCounter != boundary) {
        // A newer open or stop superseded this request.
        return;
      }
      if (_player.platform is NativePlayer) {
        await _setExternalAudioFile(_player.platform as NativePlayer, null);
      }
      if (_disposed || _identity.boundaryCounter != boundary) return;
      if (hasActiveVideo) {
        try {
          // pause() waits for video-controller initialization/frame rendering; keep it best-effort.
          await _player.pause().timeout(const Duration(milliseconds: 200));
        } catch (_) {}
      }
      if (_disposed || _identity.boundaryCounter != boundary) return;
      if (_appliedUpscalingShaders != null &&
          _appliedUpscalingShaders!.isNotEmpty) {
        await applyUpscalingShaders(const <String>[]);
      }
      if (_disposed || _identity.boundaryCounter != boundary) return;
      await _player.stop();
      if (!_disposed && _identity.boundaryCounter == boundary) {
        unawaited(trimVideoMemory());
      }
    } on Object catch (error, stackTrace) {
      if (!done.isCompleted) {
        done.completeError(error, stackTrace);
      }
      return;
    } finally {
      if (!done.isCompleted) done.complete();
    }
  }

  @override
  Future<void> play() {
    _desiredPlaying = true;
    return _player.play();
  }

  @override
  Future<void> pause() {
    _desiredPlaying = false;
    return _player.pause();
  }

  @override
  Future<void> seek(Duration position) {
    if (_streamingCoordinator.ownsAttempt(_activeEngineAttemptId)) {
      _streamingCoordinator.updatePosition(position);
    }
    return _player.seek(position);
  }

  @override
  Future<void> setVolume(double value) => _player.setVolume(value);

  @override
  Future<void> setRate(double value) => _player.setRate(value);

  @override
  Future<void> setShuffle(bool value) => _player.setShuffle(value);

  @override
  // Queue repeat is implemented by PlayerController. The media_kit player
  // contains only one source at a time, so native playlist repeat would loop
  // before the controller can advance its own queue.
  Future<void> setRepeatMode(String value) =>
      _player.setPlaylistMode(PlaylistMode.none);

  @override
  Future<void> setAudioTrack(AudioTrack track) => _player.setAudioTrack(track);

  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) =>
      _player.setSubtitleTrack(track);

  @override
  Future<void> frameStep({required bool forward}) async {
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    await platform.command([forward ? 'frame-step' : 'frame-back-step']);
  }

  @override
  Future<void> loadSubtitle(String path) async {
    final uri = Uri.tryParse(path);
    final scheme = uri?.scheme.toLowerCase();
    final subtitlePath =
        scheme == 'http' || scheme == 'https' || scheme == 'file'
        ? path
        : Uri.file(path, windows: Platform.isWindows).toString();
    await _player.setSubtitleTrack(SubtitleTrack.uri(subtitlePath));
  }

  @override
  Future<PlaybackSettingsApplyResult> applyPlaybackSettings(
    PlaybackSettings settings,
  ) {
    if (_disposed) {
      return Future<PlaybackSettingsApplyResult>.value(
        const PlaybackSettingsApplyResult(
          supported: false,
          reason: 'The playback engine is closing.',
        ),
      );
    }
    final normalized = settings.normalized();
    final existing = _pendingPlaybackSettings;
    if (existing != null && existing.settings == normalized) {
      return existing.completer.future;
    }
    if (existing != null) {
      _completeSettingsRequest(
        existing,
        const PlaybackSettingsApplyResult(supported: true, superseded: true),
      );
    }
    final pending = _PendingPlaybackSettings(normalized);
    _pendingPlaybackSettings = pending;
    _startPlaybackSettingsDrain();
    return pending.completer.future;
  }

  void _startPlaybackSettingsDrain() {
    if (_playbackSettingsDrain != null) return;
    late final Future<void> drain;
    drain = _drainPlaybackSettings().whenComplete(() {
      if (identical(_playbackSettingsDrain, drain)) {
        _playbackSettingsDrain = null;
        if (_pendingPlaybackSettings != null) _startPlaybackSettingsDrain();
      }
    });
    _playbackSettingsDrain = drain;
  }

  Future<void> _drainPlaybackSettings() async {
    while (!_disposed) {
      final request = _pendingPlaybackSettings;
      if (request == null) return;
      _pendingPlaybackSettings = null;
      _activePlaybackSettings = request;
      PlaybackSettingsApplyResult result;
      try {
        result = await _applyPlaybackSettings(request.settings);
      } on Object catch (error) {
        result = PlaybackSettingsApplyResult(
          supported: false,
          reason: 'Could not apply mpv settings: $error',
        );
      }
      _completeSettingsRequest(request, result);
      if (identical(_activePlaybackSettings, request)) {
        _activePlaybackSettings = null;
      }
    }

    final pending = _pendingPlaybackSettings;
    _pendingPlaybackSettings = null;
    if (pending != null) {
      const result = PlaybackSettingsApplyResult(
        supported: false,
        reason: 'The playback engine is closing.',
      );
      _completeSettingsRequest(pending, result);
    }
  }

  void _completeSettingsRequest(
    _PendingPlaybackSettings request,
    PlaybackSettingsApplyResult result,
  ) {
    if (!request.completer.isCompleted) request.completer.complete(result);
  }

  Future<PlaybackSettingsApplyResult> _applyPlaybackSettings(
    PlaybackSettings settings,
  ) async {
    final previousLowSpec = _appliedPlaybackSettings.isLowSpecOrRamPreserved;
    _appliedPlaybackSettings = settings;
    _preferHardwareDecoding = settings.preferHardwareDecoding;
    final appliedNetwork = _appliedBufferingPolicyNetwork;
    if (appliedNetwork != null &&
        previousLowSpec != settings.isLowSpecOrRamPreserved) {
      unawaited(
        _applyBufferingPolicy(
          isNetwork: appliedNetwork,
          isLive: _appliedBufferingPolicyLive ?? false,
          force: true,
        ),
      );
    }
    final controller = _videoController;
    if (controller != null) {
      try {
        // A runtime property write is deferred until VideoController has
        // completed its native initialization, even while no source is open.
        await controller.platform.future.timeout(const Duration(seconds: 4));
      } on Object catch (error) {
        return PlaybackSettingsApplyResult(
          supported: false,
          reason: 'The native video output is not ready: $error',
        );
      }
    }
    if (_disposed) {
      return const PlaybackSettingsApplyResult(
        supported: false,
        reason: 'The playback engine is closing.',
      );
    }
    final nativePlayer = _player.platform;
    if (nativePlayer is! NativePlayer) {
      return const PlaybackSettingsApplyResult(
        supported: false,
        reason: 'The active playback engine does not expose mpv settings.',
      );
    }
    try {
      // Ensure the native libmpv handle is created before calling setProperty
      // with waitForInitialization: false (otherwise ctx can still be null).
      await _player.handle.timeout(const Duration(seconds: 4));
    } on Object catch (error) {
      return PlaybackSettingsApplyResult(
        supported: false,
        reason: 'The playback engine is not ready: $error',
      );
    }
    if (_disposed) {
      return const PlaybackSettingsApplyResult(
        supported: false,
        reason: 'The playback engine is closing.',
      );
    }

    final properties = <String, String>{
      'hwdec': _resolveHwdec(settings.preferHardwareDecoding),
      ...enginePlaybackProperties(
        openGlEs: Platform.isWindows || Platform.isLinux,
      ),
      ...settings.rendererProperties,
      'brightness': settings.brightness.toString(),
      'contrast': settings.contrast.toString(),
      'saturation': settings.saturation.toString(),
      'gamma': settings.gamma.toString(),
      'audio-delay': settings.audioDelaySeconds.toString(),
      'sub-delay': settings.subtitleDelaySeconds.toString(),
    };
    final applied = <String>[];
    final failed = <String>[];
    final dirtyEntries = <MapEntry<String, String>>[];
    for (final entry in properties.entries) {
      if (_confirmedPlaybackProperties[entry.key] == entry.value) {
        applied.add(entry.key);
      } else {
        dirtyEntries.add(entry);
      }
    }
    if (dirtyEntries.isNotEmpty) {
      for (final entry in dirtyEntries) {
        if (_disposed) break;
        var ok = false;
        try {
          // Apply properties sequentially so libmpv's option setters never
          // race each other over FFI, then read back to confirm.
          await nativePlayer
              .setProperty(entry.key, entry.value, waitForInitialization: false)
              .timeout(const Duration(seconds: 2));
          if (_disposed) break;
          final actual = await nativePlayer
              .getProperty(entry.key, waitForInitialization: false)
              .timeout(const Duration(seconds: 2));
          ok = _propertyMatches(actual, entry.value);
        } on Object {
          ok = false;
        }
        if (ok) {
          applied.add(entry.key);
          _confirmedPlaybackProperties[entry.key] = entry.value;
        } else {
          failed.add(entry.key);
          _confirmedPlaybackProperties.remove(entry.key);
        }
      }
      if (_disposed) {
        return PlaybackSettingsApplyResult(
          supported: false,
          appliedProperties: List<String>.unmodifiable(applied),
          failedProperties: List<String>.unmodifiable(failed),
          reason: 'The playback engine is closing.',
        );
      }
    }
    return PlaybackSettingsApplyResult(
      appliedProperties: List<String>.unmodifiable(applied),
      failedProperties: List<String>.unmodifiable(failed),
      reason: failed.isEmpty
          ? null
          : 'mpv did not confirm: ${failed.join(', ')}',
    );
  }

  @override
  ({int? sourceWidth, int? sourceHeight, int? targetWidth, int? targetHeight})
  get upscalingDimensions => (
    sourceWidth: _player.state.width,
    sourceHeight: _player.state.height,
    targetWidth: _lastAppliedWidth,
    targetHeight: _lastAppliedHeight,
  );

  @override
  Stream<void> get upscalingDimensionsChanged =>
      _upscalingDimensionsController.stream;

  @override
  Future<bool> applyUpscalingShaders(List<String> shaderPaths) async {
    if (_disposed) return false;
    if (_appliedUpscalingShaders != null &&
        listEquals(_appliedUpscalingShaders, shaderPaths)) {
      return true;
    }
    final controller = _videoController;
    if (controller != null) {
      try {
        await controller.platform.future.timeout(const Duration(seconds: 4));
      } on Object {
        return false;
      }
    }
    if (_disposed) return false;
    final nativePlayer = _player.platform;
    if (nativePlayer is! NativePlayer) return false;
    try {
      await _player.handle.timeout(const Duration(seconds: 4));
    } on Object {
      return false;
    }
    if (_disposed) return false;
    try {
      await nativePlayer
          .setPropertyList(
            'glsl-shaders',
            shaderPaths,
            waitForInitialization: false,
          )
          .timeout(const Duration(seconds: 2));
      _appliedUpscalingShaders = List<String>.unmodifiable(shaderPaths);
      _diagnostics?.record(
        'upscaling.shaders',
        message: shaderPaths.isEmpty
            ? 'Cleared glsl-shaders'
            : 'Applied ${shaderPaths.length} shader(s)',
      );
      return true;
    } on Object catch (error) {
      _appliedUpscalingShaders = null;
      _diagnostics?.record('upscaling.shaders', error: error);
      return false;
    }
  }

  @override
  Future<int?> readFrameDropCount() async {
    if (_disposed || !_hasRuntimePropertyBridge) return null;
    try {
      final raw = await _propertyReader('frame-drop-count');
      if (raw == null) return null;
      return int.tryParse(raw.trim());
    } on Object {
      return null;
    }
  }

  void _ensureTraceTimer() {
    if (!_traceEnabled || _diagnostics == null || _disposed) return;
    if (_traceTimer != null) return;
    _traceTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_disposed || _traceInFlight) return;
      _traceInFlight = true;
      unawaited(
        _sampleTrace().whenComplete(() {
          _traceInFlight = false;
        }),
      );
    });
  }

  Future<void> _sampleTrace() async {
    final diagnostics = _diagnostics;
    if (diagnostics == null || _disposed) return;
    final boundary = _identity.boundaryCounter;
    if (_traceLastBoundary != boundary) {
      _traceLastBoundary = boundary;
      _traceLastOutputDrops = 0;
      _traceLastDecoderDrops = 0;
    }
    String? outDropsRaw;
    String? decDropsRaw;
    String? avsyncRaw;
    String? cacheRaw;
    String? hwdecRaw;
    String? vfFpsRaw;
    try {
      outDropsRaw = await _propertyReader('frame-drop-count');
      decDropsRaw = await _propertyReader('decoder-frame-drop-count');
      avsyncRaw = await _propertyReader('avsync');
      cacheRaw = await _propertyReader('demuxer-cache-duration');
      hwdecRaw = await _propertyReader('hwdec-current');
      vfFpsRaw = await _propertyReader('estimated-vf-fps');
    } catch (_) {
      return;
    }
    if (_disposed || _identity.boundaryCounter != boundary) return;
    final outDrops = int.tryParse(outDropsRaw?.trim() ?? '') ?? 0;
    final decDrops = int.tryParse(decDropsRaw?.trim() ?? '') ?? 0;
    final outDelta = outDrops >= _traceLastOutputDrops
        ? outDrops - _traceLastOutputDrops
        : outDrops;
    final decDelta = decDrops >= _traceLastDecoderDrops
        ? decDrops - _traceLastDecoderDrops
        : decDrops;
    _traceLastOutputDrops = outDrops;
    _traceLastDecoderDrops = decDrops;

    var nativeSummary = '';
    final vc = _videoController;
    if (vc != null) {
      try {
        final platform = await vc.platform.future;
        final stats = await platform.getNativeStats();
        if (_disposed || _identity.boundaryCounter != boundary) return;
        if (stats.isNotEmpty) {
          nativeSummary =
              ' backend=${stats['backend']}'
              ' gen=${stats['outputGeneration'] ?? 0}'
              ' seq=${stats['frameSeq'] ?? 0}'
              ' cb=${stats['descriptorCallbacks'] ?? 0}'
              ' swMiss=${stats['swMissedPublishes'] ?? 0}'
              ' gpuMiss=${stats['gpuMissedPublishes'] ?? 0}'
              ' rfail=${stats['renderFailures'] ?? 0}'
              ' ifail=${stats['importFailures'] ?? 0}'
              ' coal=${stats['coalescedWakeups'] ?? 0}'
              ' wUs=${stats['lastNotifyToWorkerUs'] ?? 0}'
              ' rUs=${stats['lastMpvRenderUs'] ?? 0}'
              ' maxRUs=${stats['maxMpvRenderUs'] ?? 0}'
              ' cUs=${stats['lastCopySubmitUs'] ?? 0}'
              ' aUs=${stats['lastAcquireUs'] ?? 0}';
        }
      } catch (_) {}
    }
    if (_disposed || _identity.boundaryCounter != boundary) return;

    diagnostics.record(
      'playback.trace',
      sourceId: _state.nativeSource,
      message:
          'tMs=${_traceClock.elapsedMilliseconds}'
          ' b=$boundary'
          ' playing=${_state.isPlaying}'
          ' posMs=${_state.position.inMilliseconds}'
          ' hwdec=${hwdecRaw?.trim() ?? 'unavail'}'
          ' vfFps=${vfFpsRaw?.trim() ?? 'unavail'}'
          ' outDropD=$outDelta'
          ' decDropD=$decDelta'
          ' avsync=${avsyncRaw?.trim() ?? 'unavail'}'
          ' cache=${cacheRaw?.trim() ?? 'unavail'}'
          '$nativeSummary',
    );
  }

  static bool _propertyMatches(String actual, String requested) {
    final expectedNumber = double.tryParse(requested);
    if (expectedNumber != null) {
      final actualNumber = double.tryParse(actual.trim());
      return actualNumber != null &&
          actualNumber.isFinite &&
          (actualNumber - expectedNumber).abs() < 0.0001;
    }
    return actual.trim().toLowerCase() == requested.toLowerCase();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _cancelSurfaceWait();
    const closingResult = PlaybackSettingsApplyResult(
      supported: false,
      reason: 'The playback engine is closing.',
    );
    final activeSettings = _activePlaybackSettings;
    if (activeSettings != null) {
      _completeSettingsRequest(activeSettings, closingResult);
    }
    final pendingSettings = _pendingPlaybackSettings;
    _pendingPlaybackSettings = null;
    if (pendingSettings != null) {
      _completeSettingsRequest(pendingSettings, closingResult);
    }
    _resizeDebounceTimer?.cancel();
    _resizeDebounceTimer = null;
    _hiddenVideoSuspendTimer?.cancel();
    _hiddenVideoSuspendTimer = null;
    _traceTimer?.cancel();
    _traceTimer = null;
    await _upscalingDimensionsController.close();
    for (final subscription in _subscriptions) {
      try {
        await subscription.cancel();
      } on Object {
        // Keep tearing down the remaining subscriptions and the native player.
      }
    }
    _subscriptions.clear();
    try {
      await _nativeSubscription?.cancel();
    } on Object {
      // Native observation teardown must not block player disposal.
    }
    _nativeSubscription = null;
    if (_ownsNativeEvents) {
      try {
        await _observedNativeEvents?.dispose();
      } on Object {
        // Native event teardown is best effort.
      }
    }
    try {
      await _stateController.close();
    } on Object {
      // Native player disposal must still run if the Dart stream has an issue.
    }
    _streamingCoordinator.dispose();
    await _player.dispose();
  }

  void _rememberPlaylistEntry(int entryId, int boundary, int attemptId) {
    _playlistEntryToBoundary.remove(entryId);
    _playlistEntryToBoundary[entryId] = boundary;
    _playlistEntryToAttemptId.remove(entryId);
    _playlistEntryToAttemptId[entryId] = attemptId;
    while (_playlistEntryToBoundary.length > 64) {
      final oldest = _playlistEntryToBoundary.keys.first;
      _playlistEntryToBoundary.remove(oldest);
      _playlistEntryToAttemptId.remove(oldest);
    }
  }

  /// Attributes one engine event to the source the engine reported.
  void _handleNativeEvent(NativeMediaEvent event) {
    if (_disposed) return;
    if (event.kind == NativeMediaEventKind.started) {
      if (event.source.trim().isEmpty) {
        // MPV_EVENT_START_FILE arrives with a playlistEntryId and no source
        // string (the `path` property follows separately). Map the entry ID
        // now so the matching MPV_EVENT_END_FILE can be attributed reliably.
        final entryId = event.playlistEntryId;
        if (entryId != null &&
            _activeEngineBoundary > 0 &&
            _activeEngineBoundary == _identity.boundaryCounter) {
          _rememberPlaylistEntry(
            entryId,
            _activeEngineBoundary,
            _activeEngineAttemptId,
          );
          if (_streamingCoordinator.ownsAttempt(_activeEngineAttemptId)) {
            _streamingCoordinator.handleNativeLifecycleEvent(
              event,
              attemptId: _activeEngineAttemptId,
            );
          }
        }
        return;
      }
      final attachment = _identity.attachStarted(event.source);
      if (!attachment.hasSource) return;
      if (event.playlistEntryId != null) {
        _rememberPlaylistEntry(
          event.playlistEntryId!,
          attachment.boundary,
          attachment.boundary == _activeEngineBoundary
              ? _activeEngineAttemptId
              : 0,
        );
      }
      if (attachment.boundary != _identity.boundaryCounter) return;
    }
    final eventBoundary = event.playlistEntryId != null
        ? _playlistEntryToBoundary[event.playlistEntryId!]
        : _identity.attached.boundary;
    final eventAttemptId = event.playlistEntryId != null
        ? _playlistEntryToAttemptId[event.playlistEntryId!]
        : _activeEngineAttemptId;
    if (eventBoundary == null ||
        eventBoundary != _identity.boundaryCounter ||
        eventBoundary != _activeEngineBoundary) {
      return;
    }
    final streamOwned =
        eventAttemptId != null &&
        _streamingCoordinator.ownsAttempt(eventAttemptId);
    if (streamOwned) {
      _streamingCoordinator.handleNativeLifecycleEvent(
        event,
        attemptId: eventAttemptId,
        httpStatusCode: event.kind == NativeMediaEventKind.ended
            ? _lastHttpErrorStatus
            : null,
      );
      if (event.kind == NativeMediaEventKind.demuxerStatsChanged &&
          _identity.attached.loaded) {
        if (event.timePos != null) {
          _streamingCoordinator.updatePosition(event.timePos!);
        }
        _streamingCoordinator.updateDemuxerStats(
          bufferedDuration: event.demuxerCacheDuration,
          rawInputRate: event.rawInputRate,
          pausedForCache: event.pausedForCache,
          width: event.dwidth,
          height: event.dheight,
        );
      }
    }
    if (event.kind == NativeMediaEventKind.demuxerStatsChanged) return;
    if (event.kind == NativeMediaEventKind.ended &&
        event.playlistEntryId != null) {
      _playlistEntryToAttemptId.remove(event.playlistEntryId!);
      _playlistEntryToBoundary.remove(event.playlistEntryId!);
    }

    _diagnostics?.record(
      'native.event',
      sourceId: event.source.isEmpty ? null : MediaSource.redact(event.source),
      message: event.kind.name,
    );
    switch (event.kind) {
      case NativeMediaEventKind.started:
        if (event.source.trim().isEmpty) return;
        _lastAppliedWidth = null;
        _lastAppliedHeight = null;
        _scheduleResize(force: true);
        // The started event is the point where the new file's own `vid`
        // selection is definitely in effect; make sure a hidden output is not
        // decoding it.
        _reconcileVideoSuspensionAfterLoad();
        _emit(_stamped(applyNativeEvent(_state, event)));
      case NativeMediaEventKind.loaded:
        final attachment = _identity.attachLoaded();
        if (!attachment.hasSource) return;
        _scheduleResize(force: true);
        _emit(_stamped(applyNativeEvent(_state, event)));
      case NativeMediaEventKind.ended:
        final attachment = _identity.attachEnded();
        if (!attachment.hasSource) return;
        _emit(_stamped(applyNativeEvent(_state, event)));
      case NativeMediaEventKind.seekableChanged:
        _emit(_stamped(applyNativeEvent(_state, event)));
      case NativeMediaEventKind.chaptersChanged:
        _emit(_stamped(applyNativeEvent(_state, event)));
      case NativeMediaEventKind.demuxerStatsChanged:
        break;
    }
  }

  StreamSubscription<Object?> _listen<T>(
    Stream<T> stream,
    PlaybackSnapshot Function(PlaybackSnapshot state, T value) update,
  ) {
    return stream.listen(
      (value) => _emit(_stamped(update(_state, value))),
      onError: (Object error) =>
          _emit(_stamped(_state.copyWith(error: error.toString()))),
    );
  }

  PlaybackSnapshot _stamped(PlaybackSnapshot state) {
    final attachment = _identity.attached;
    if (state.sourceStart == attachment.boundary &&
        state.nativeSource == attachment.source &&
        state.sourceLoaded == attachment.loaded) {
      return state;
    }
    return state.copyWith(
      sourceStart: attachment.boundary,
      nativeSource: attachment.source,
      clearNativeSource: !attachment.hasSource,
      sourceLoaded: attachment.loaded,
    );
  }

  /// Attributes an engine failure to the load attempt it belongs to.
  ///
  /// libmpv reports a load it refused without ever notifying `path`, so the
  /// outstanding request is the only identity that can describe the failure.
  PlaybackSnapshot _stampedFailure(String message) {
    final attachment = _identity.unresolvedRequest ?? _identity.attached;
    return _state.copyWith(
      error: message,
      sourceStart: attachment.boundary,
      nativeSource: attachment.source,
      clearNativeSource: !attachment.hasSource,
      sourceLoaded: attachment.loaded,
    );
  }

  void _emit(PlaybackSnapshot state) {
    if (_disposed) return;
    _state = state;
    // Listeners may issue a playback command that publishes again; the emitter
    // keeps that nested publish from reaching the stream re-entrantly.
    _emitter.add(state);
  }

  static PlaybackSnapshot _snapshotFrom(PlayerState state) => PlaybackSnapshot(
    isPlaying: state.playing,
    isBuffering: state.buffering,
    completed: state.completed,
    position: state.position,
    duration: state.duration,
    volume: state.volume,
    rate: state.rate,
    shuffle: state.shuffle,
    videoTracks: List<VideoTrack>.unmodifiable(state.tracks.video),
    audioTracks: List<AudioTrack>.unmodifiable(state.tracks.audio),
    subtitleTracks: List<SubtitleTrack>.unmodifiable(state.tracks.subtitle),
    currentAudioTrack: state.track.audio,
    currentSubtitleTrack: state.track.subtitle,
  );
}

class _PendingPlaybackSettings {
  _PendingPlaybackSettings(this.settings);

  PlaybackSettings settings;
  final Completer<PlaybackSettingsApplyResult> completer =
      Completer<PlaybackSettingsApplyResult>();
}
