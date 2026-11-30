import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import '../../data/services/upscaling_shader_store.dart';
import 'hardware_profile.dart';
import 'playback_settings.dart';

/// User-facing smart upscaling mode.
enum UpscalingMode { off, auto, movies, anime }

extension UpscalingModeLabel on UpscalingMode {
  String get label => switch (this) {
    UpscalingMode.off => 'Off',
    UpscalingMode.auto => 'Auto (smart)',
    UpscalingMode.movies => 'Movies',
    UpscalingMode.anime => 'Anime',
  };
}

/// User-facing upscaling method / shader pipeline preference.
enum UpscalingMethod { auto, fast, balanced, detail }

extension UpscalingMethodLabel on UpscalingMethod {
  String get label => switch (this) {
    UpscalingMethod.auto => 'Auto (smart)',
    UpscalingMethod.fast => 'Fast (FSR)',
    UpscalingMethod.balanced => 'Balanced (AI)',
    UpscalingMethod.detail => 'AI Detail',
  };

  String get description => switch (this) {
    UpscalingMethod.auto =>
      'Chooses the best shader for your GPU and video scale.',
    UpscalingMethod.fast =>
      'Lowest GPU usage for maximum responsiveness.',
    UpscalingMethod.balanced =>
      'Balanced AI scaling with low latency.',
    UpscalingMethod.detail =>
      'Strongest AI restoration and detail on discrete GPUs.',
  };
}

/// Content classification used to select the shader pipeline.
enum UpscalingContentKind { movies, anime }

extension UpscalingContentKindLabel on UpscalingContentKind {
  String get label => switch (this) {
    UpscalingContentKind.movies => 'Movies',
    UpscalingContentKind.anime => 'Anime',
  };
}

/// GPU-derived upscaling capability tier.
enum UpscalingCapability { unsupported, light, enhanced }

/// Whether smart upscaling can run under the current hardware & preset state.
@immutable
class UpscalingAvailability {
  const UpscalingAvailability({
    required this.capability,
    this.disabledReason,
  });

  final UpscalingCapability capability;
  final String? disabledReason;

  bool get isSupported => capability != UpscalingCapability.unsupported;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UpscalingAvailability &&
          runtimeType == other.runtimeType &&
          capability == other.capability &&
          disabledReason == other.disabledReason;

  @override
  int get hashCode => Object.hash(capability, disabledReason);
}

/// Resolves whether upscaling is available and at which capability tier.
UpscalingAvailability resolveUpscalingAvailability({
  required HardwareProfile hardwareProfile,
  required PlaybackSettings settings,
}) {
  if (hardwareProfile.tier == HardwareTier.low ||
      hardwareProfile.isSoftwareGpu) {
    return const UpscalingAvailability(
      capability: UpscalingCapability.unsupported,
      disabledReason: 'Unavailable on this GPU',
    );
  }
  if (settings.qualityPreset == PlaybackQualityPreset.performance) {
    return const UpscalingAvailability(
      capability: UpscalingCapability.unsupported,
      disabledReason: 'Disabled in Performance profile',
    );
  }
  if (settings.ramPreservation) {
    return const UpscalingAvailability(
      capability: UpscalingCapability.unsupported,
      disabledReason: 'Disabled while RAM preservation is on',
    );
  }
  if (hardwareProfile.tier == HardwareTier.high &&
      hardwareProfile.hasDiscreteGpu) {
    return const UpscalingAvailability(
      capability: UpscalingCapability.enhanced,
    );
  }
  return const UpscalingAvailability(capability: UpscalingCapability.light);
}

final RegExp _releaseGroupPattern = RegExp(r'^\[[^\]]{2,32}\]');
final RegExp _episodeMarkerPattern = RegExp(
  r'(?:\s-\s\d{1,3}\b|s\d{1,2}e\d{1,3}\b)',
);
final RegExp _animeIdEpisodePattern = RegExp(
  r'^\d{3,6}[_-]\d{1,3}[_-](?:hd|sd|fhd|720p?|1080p?|480p?)\b',
);
final RegExp _explicitEpisodePattern = RegExp(
  r'(?:\bep\d{1,3}\b|\bepisode[\s._-]*\d{1,3}\b)',
);

const List<String> _animePathMarkers = <String>[
  'anime',
  'subsplease',
  'erai-raws',
  'horriblesubs',
  'judas',
  'ember',
  'commie',
  'nyaa',
  'crunchyroll',
  'funimation',
  'aniplex',
  'hi10p',
  'ghibli',
];

const List<String> _animeSubtitleMarkers = <String>[
  'signs',
  'songs',
  'fansub',
  'honorifics',
  '.ass',
  '.ssa',
];

/// Heuristically classifies the active video as anime or live-action movies.
UpscalingContentKind detectUpscalingContent({
  required String? sourcePath,
  required List<SubtitleTrack> subtitleTracks,
  required List<AudioTrack> audioTracks,
  Duration? duration,
}) {
  if (sourcePath != null && sourcePath.isNotEmpty) {
    final lowerPath = sourcePath.toLowerCase();
    for (final marker in _animePathMarkers) {
      if (lowerPath.contains(marker)) {
        return UpscalingContentKind.anime;
      }
    }
    final lastSlash = lowerPath.lastIndexOf(RegExp(r'[/\\]'));
    final filename = lastSlash >= 0
        ? lowerPath.substring(lastSlash + 1)
        : lowerPath;
    if (_releaseGroupPattern.hasMatch(filename) &&
        _episodeMarkerPattern.hasMatch(filename)) {
      return UpscalingContentKind.anime;
    }
    if (_animeIdEpisodePattern.hasMatch(filename)) {
      return UpscalingContentKind.anime;
    }
    final isAnimeEpisodeLength =
        duration == null ||
        duration == Duration.zero ||
        (duration >= const Duration(minutes: 16) &&
            duration <= const Duration(minutes: 32));
    if (isAnimeEpisodeLength && _explicitEpisodePattern.hasMatch(filename)) {
      return UpscalingContentKind.anime;
    }
  }

  final hasStyledAnimeSub = subtitleTracks.any((track) {
    if (track.id == 'auto' || track.id == 'no') return false;
    final title = (track.title ?? '').toLowerCase();
    final id = track.id.toLowerCase();
    for (final marker in _animeSubtitleMarkers) {
      if (title.contains(marker) || id.contains(marker)) return true;
    }
    return false;
  });
  if (hasStyledAnimeSub) {
    return UpscalingContentKind.anime;
  }

  final hasJapaneseAudio = audioTracks.any((track) {
    if (track.id == 'auto' || track.id == 'no') return false;
    final lang = (track.language ?? '').toLowerCase();
    final title = (track.title ?? '').toLowerCase();
    return lang == 'jpn' ||
        lang == 'ja' ||
        lang == 'japanese' ||
        title.contains('japanese');
  });

  if (hasJapaneseAudio) {
    final hasRealSubtitle = subtitleTracks.any((track) {
      if (track.id == 'auto' || track.id == 'no') return false;
      return true;
    });
    if (hasRealSubtitle) {
      return UpscalingContentKind.anime;
    }
  }

  return UpscalingContentKind.movies;
}

/// Computes the uniform scale factor from source to viewport, or `null` when
/// any dimension is missing or non-positive.
double? computeUpscaleFactor({
  required int? sourceWidth,
  required int? sourceHeight,
  required int? targetWidth,
  required int? targetHeight,
}) {
  if (sourceWidth == null ||
      sourceHeight == null ||
      targetWidth == null ||
      targetHeight == null ||
      sourceWidth <= 0 ||
      sourceHeight <= 0 ||
      targetWidth <= 0 ||
      targetHeight <= 0) {
    return null;
  }
  return math.min(targetWidth / sourceWidth, targetHeight / sourceHeight);
}

/// Returns true when upscaling shaders should be skipped (e.g. native 4K or
/// when the video is not meaningfully scaled up).
bool shouldBypassUpscaling({
  required int? sourceWidth,
  required int? sourceHeight,
  required int? targetWidth,
  required int? targetHeight,
}) {
  final factor = computeUpscaleFactor(
    sourceWidth: sourceWidth,
    sourceHeight: sourceHeight,
    targetWidth: targetWidth,
    targetHeight: targetHeight,
  );
  if (factor == null) return true;
  if (sourceHeight! >= 2160) return true;
  if (factor < 1.15) return true;
  return false;
}

/// Resolved upscaling shader pipeline and diagnostic summary.
@immutable
class UpscalingDecision {
  const UpscalingDecision({
    this.shaders = const <UpscalingShaderId>[],
    this.effectiveContent,
    this.capabilityUsed = UpscalingCapability.unsupported,
    this.effectiveMethod = UpscalingMethod.auto,
    this.scaleFactor,
    this.bypassed = false,
    this.dropExtraSharpen = false,
    this.steppedDown = false,
    this.pausedForPerformance = false,
  });

  final List<UpscalingShaderId> shaders;
  final UpscalingContentKind? effectiveContent;
  final UpscalingCapability capabilityUsed;
  final UpscalingMethod effectiveMethod;
  final double? scaleFactor;
  final bool bypassed;
  final bool dropExtraSharpen;
  final bool steppedDown;
  final bool pausedForPerformance;

  String statusSummary(
    UpscalingMode mode,
    UpscalingAvailability availability,
  ) {
    if (!availability.isSupported) {
      return availability.disabledReason ?? 'Unavailable on this GPU';
    }
    if (mode == UpscalingMode.off) {
      return 'Sharpens 720p and lower videos for movies and anime.';
    }
    if (pausedForPerformance) {
      return 'Paused to keep playback smooth';
    }
    final prefix = mode == UpscalingMode.auto ? 'Auto — ' : '';
    if (bypassed) {
      return '${prefix}Native resolution, bypassed';
    }
    final contentLabel = (effectiveContent ?? UpscalingContentKind.movies).label;
    final methodLabel = switch (effectiveMethod) {
      UpscalingMethod.fast => 'Fast FSR',
      UpscalingMethod.balanced => 'Balanced AI',
      UpscalingMethod.detail => 'AI Detail',
      UpscalingMethod.auto =>
        capabilityUsed == UpscalingCapability.enhanced
            ? 'Enhanced AI'
            : 'Light AI',
    };
    final scaleText = scaleFactor != null
        ? ' (${scaleFactor!.toStringAsFixed(1)}×)'
        : '';
    return '$prefix$contentLabel · $methodLabel$scaleText';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UpscalingDecision &&
          runtimeType == other.runtimeType &&
          listEquals(shaders, other.shaders) &&
          effectiveContent == other.effectiveContent &&
          capabilityUsed == other.capabilityUsed &&
          effectiveMethod == other.effectiveMethod &&
          scaleFactor == other.scaleFactor &&
          bypassed == other.bypassed &&
          dropExtraSharpen == other.dropExtraSharpen &&
          steppedDown == other.steppedDown &&
          pausedForPerformance == other.pausedForPerformance;

  @override
  int get hashCode => Object.hash(
    Object.hashAll(shaders),
    effectiveContent,
    capabilityUsed,
    effectiveMethod,
    scaleFactor,
    bypassed,
    dropExtraSharpen,
    steppedDown,
    pausedForPerformance,
  );
}

/// Resolves the exact shader list for the active mode, method, intensity,
/// hardware, and video dimensions.
UpscalingDecision resolveUpscalingDecision({
  required UpscalingMode mode,
  UpscalingMethod method = UpscalingMethod.auto,
  double intensity = 0.5,
  required UpscalingAvailability availability,
  required UpscalingContentKind detectedContent,
  int? sourceWidth,
  int? sourceHeight,
  int? targetWidth,
  int? targetHeight,
  bool? bypassedOverride,
  bool dropExtraSharpen = false,
  bool steppedDown = false,
  bool pausedForPerformance = false,
}) {
  if (!availability.isSupported || mode == UpscalingMode.off) {
    return UpscalingDecision(
      capabilityUsed: availability.capability,
      effectiveMethod: method,
    );
  }

  final effectiveContent = switch (mode) {
    UpscalingMode.auto => detectedContent,
    UpscalingMode.movies => UpscalingContentKind.movies,
    UpscalingMode.anime => UpscalingContentKind.anime,
    UpscalingMode.off => UpscalingContentKind.movies,
  };

  final scaleFactor = computeUpscaleFactor(
    sourceWidth: sourceWidth,
    sourceHeight: sourceHeight,
    targetWidth: targetWidth,
    targetHeight: targetHeight,
  );
  final bypassed =
      bypassedOverride ??
      shouldBypassUpscaling(
        sourceWidth: sourceWidth,
        sourceHeight: sourceHeight,
        targetWidth: targetWidth,
        targetHeight: targetHeight,
      );

  final effectiveCapability =
      steppedDown && availability.capability == UpscalingCapability.enhanced
      ? UpscalingCapability.light
      : availability.capability;

  if (pausedForPerformance) {
    return UpscalingDecision(
      effectiveContent: effectiveContent,
      capabilityUsed: effectiveCapability,
      effectiveMethod: method,
      scaleFactor: scaleFactor,
      dropExtraSharpen: dropExtraSharpen,
      steppedDown: steppedDown,
      pausedForPerformance: true,
    );
  }

  if (bypassed) {
    return UpscalingDecision(
      effectiveContent: effectiveContent,
      capabilityUsed: effectiveCapability,
      effectiveMethod: method,
      scaleFactor: scaleFactor,
      bypassed: true,
      dropExtraSharpen: dropExtraSharpen,
      steppedDown: steppedDown,
    );
  }

  final clampedIntensity = intensity.clamp(0.0, 1.0);
  final isEnhanced = effectiveCapability == UpscalingCapability.enhanced;
  final slightUpscale = scaleFactor != null && scaleFactor < 1.25;
  final addGentleSharpen = clampedIntensity >= 0.6 && !dropExtraSharpen;

  final UpscalingMethod resolvedMethod;
  final List<UpscalingShaderId> shaders;

  switch (method) {
    case UpscalingMethod.auto:
      if (slightUpscale || !isEnhanced) {
        resolvedMethod = UpscalingMethod.fast;
        shaders = effectiveContent == UpscalingContentKind.movies
            ? const <UpscalingShaderId>[UpscalingShaderId.fsr]
            : <UpscalingShaderId>[
                UpscalingShaderId.anime4kUpscaleM,
                if (addGentleSharpen && !slightUpscale)
                  UpscalingShaderId.casScaled,
              ];
      } else {
        resolvedMethod = UpscalingMethod.detail;
        shaders = effectiveContent == UpscalingContentKind.movies
            ? <UpscalingShaderId>[
                UpscalingShaderId.fsrcnnx8,
                if (addGentleSharpen) UpscalingShaderId.casScaled,
              ]
            : <UpscalingShaderId>[
                UpscalingShaderId.anime4kClampHighlights,
                UpscalingShaderId.anime4kRestoreM,
                UpscalingShaderId.anime4kUpscaleM,
                if (addGentleSharpen) UpscalingShaderId.casScaled,
              ];
      }
    case UpscalingMethod.fast:
      resolvedMethod = UpscalingMethod.fast;
      shaders = effectiveContent == UpscalingContentKind.movies
          ? const <UpscalingShaderId>[UpscalingShaderId.fsr]
          : const <UpscalingShaderId>[UpscalingShaderId.anime4kUpscaleM];
    case UpscalingMethod.balanced:
      resolvedMethod = UpscalingMethod.balanced;
      if (effectiveContent == UpscalingContentKind.movies) {
        shaders = isEnhanced
            ? <UpscalingShaderId>[
                UpscalingShaderId.fsrcnnx8,
                if (addGentleSharpen) UpscalingShaderId.casScaled,
              ]
            : const <UpscalingShaderId>[UpscalingShaderId.fsr];
      } else {
        shaders = <UpscalingShaderId>[
          UpscalingShaderId.anime4kClampHighlights,
          UpscalingShaderId.anime4kUpscaleM,
          if (addGentleSharpen) UpscalingShaderId.casScaled,
        ];
      }
    case UpscalingMethod.detail:
      resolvedMethod = isEnhanced
          ? UpscalingMethod.detail
          : UpscalingMethod.balanced;
      if (effectiveContent == UpscalingContentKind.movies) {
        shaders = isEnhanced
            ? <UpscalingShaderId>[
                UpscalingShaderId.fsrcnnx8,
                if (addGentleSharpen) UpscalingShaderId.casScaled,
              ]
            : const <UpscalingShaderId>[UpscalingShaderId.fsr];
      } else {
        shaders = isEnhanced
            ? <UpscalingShaderId>[
                UpscalingShaderId.anime4kClampHighlights,
                UpscalingShaderId.anime4kRestoreM,
                UpscalingShaderId.anime4kUpscaleM,
                if (addGentleSharpen) UpscalingShaderId.casScaled,
              ]
            : <UpscalingShaderId>[
                UpscalingShaderId.anime4kClampHighlights,
                UpscalingShaderId.anime4kUpscaleM,
                if (addGentleSharpen) UpscalingShaderId.casScaled,
              ];
      }
  }

  return UpscalingDecision(
    shaders: List<UpscalingShaderId>.unmodifiable(shaders),
    effectiveContent: effectiveContent,
    capabilityUsed: effectiveCapability,
    effectiveMethod: resolvedMethod,
    scaleFactor: scaleFactor,
    dropExtraSharpen: dropExtraSharpen,
    steppedDown: steppedDown,
  );
}
