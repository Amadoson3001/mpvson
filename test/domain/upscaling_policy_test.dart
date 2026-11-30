import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:mpvson/data/services/upscaling_shader_store.dart';
import 'package:mpvson/domain/models/gpu_adapter.dart';
import 'package:mpvson/domain/models/hardware_profile.dart';
import 'package:mpvson/domain/models/playback_settings.dart';
import 'package:mpvson/domain/models/upscaling_policy.dart';

void main() {
  group('resolveUpscalingAvailability', () {
    const balancedProfile = HardwareProfile(
      tier: HardwareTier.balanced,
      cpuCount: 6,
    );
    const highDiscreteProfile = HardwareProfile(
      tier: HardwareTier.high,
      cpuCount: 8,
      hasDiscreteGpu: true,
      activeGpu: GpuAdapter(
        name: 'NVIDIA GeForce RTX 3060',
        vendorId: 0x10DE,
        deviceId: 0x2504,
        kind: GpuAdapterKind.discrete,
      ),
    );
    const lowProfile = HardwareProfile(
      tier: HardwareTier.low,
      cpuCount: 2,
      isSoftwareGpu: true,
    );

    test('returns unsupported on low tier or software GPU', () {
      final result = resolveUpscalingAvailability(
        hardwareProfile: lowProfile,
        settings: PlaybackSettings.defaults,
      );
      expect(result.isSupported, isFalse);
      expect(result.capability, UpscalingCapability.unsupported);
      expect(result.disabledReason, 'Unavailable on this GPU');
    });

    test('returns unsupported in Performance quality preset', () {
      final result = resolveUpscalingAvailability(
        hardwareProfile: highDiscreteProfile,
        settings: const PlaybackSettings(
          qualityPreset: PlaybackQualityPreset.performance,
        ),
      );
      expect(result.isSupported, isFalse);
      expect(result.disabledReason, 'Disabled in Performance profile');
    });

    test('returns unsupported while RAM preservation is enabled', () {
      final result = resolveUpscalingAvailability(
        hardwareProfile: highDiscreteProfile,
        settings: const PlaybackSettings(ramPreservation: true),
      );
      expect(result.isSupported, isFalse);
      expect(result.disabledReason, 'Disabled while RAM preservation is on');
    });

    test('returns light on balanced tier', () {
      final result = resolveUpscalingAvailability(
        hardwareProfile: balancedProfile,
        settings: PlaybackSettings.defaults,
      );
      expect(result.isSupported, isTrue);
      expect(result.capability, UpscalingCapability.light);
    });

    test('returns enhanced on high tier with discrete GPU', () {
      final result = resolveUpscalingAvailability(
        hardwareProfile: highDiscreteProfile,
        settings: PlaybackSettings.defaults,
      );
      expect(result.isSupported, isTrue);
      expect(result.capability, UpscalingCapability.enhanced);
    });
  });

  group('detectUpscalingContent', () {
    test('detects anime from path, release group naming, or styled subs', () {
      expect(
        detectUpscalingContent(
          sourcePath: r'D:\Videos\Anime\Show - 01.mkv',
          subtitleTracks: const <SubtitleTrack>[],
          audioTracks: const <AudioTrack>[],
        ),
        UpscalingContentKind.anime,
      );
      expect(
        detectUpscalingContent(
          sourcePath: '[SubsPlease] Frieren - 01 (720p).mkv',
          subtitleTracks: const <SubtitleTrack>[],
          audioTracks: const <AudioTrack>[],
        ),
        UpscalingContentKind.anime,
      );
      expect(
        detectUpscalingContent(
          sourcePath: r'D:\Downloads\Untitled.mkv',
          subtitleTracks: const <SubtitleTrack>[
            SubtitleTrack('1', 'Signs & Songs', 'eng'),
          ],
          audioTracks: const <AudioTrack>[],
        ),
        UpscalingContentKind.anime,
      );
    });

    test('detects anime from Japanese audio paired with subtitles', () {
      expect(
        detectUpscalingContent(
          sourcePath: r'D:\Movies\Untitled.mkv',
          subtitleTracks: const <SubtitleTrack>[
            SubtitleTrack('1', 'English', 'eng'),
          ],
          audioTracks: const <AudioTrack>[
            AudioTrack('1', 'Japanese', 'jpn'),
          ],
        ),
        UpscalingContentKind.anime,
      );
    });

    test('detects numeric anime download naming and leaves music videos as movies', () {
      expect(
        detectUpscalingContent(
          sourcePath: r'C:\Users\mtech\Downloads\7449_08_HD.mp4',
          subtitleTracks: const <SubtitleTrack>[],
          audioTracks: const <AudioTrack>[],
          duration: const Duration(minutes: 23, seconds: 40),
        ),
        UpscalingContentKind.anime,
      );
      expect(
        detectUpscalingContent(
          sourcePath:
              r'E:\Music\Arabic music\Maha Ftouni - Agmal Farha (Official Lyric Video).mp4',
          subtitleTracks: const <SubtitleTrack>[],
          audioTracks: const <AudioTrack>[],
          duration: const Duration(minutes: 3, seconds: 38),
        ),
        UpscalingContentKind.movies,
      );
    });

    test('defaults to movies for regular live-action', () {
      expect(
        detectUpscalingContent(
          sourcePath: r'D:\Movies\Inception.2010.720p.BluRay.mkv',
          subtitleTracks: const <SubtitleTrack>[
            SubtitleTrack('1', 'English', 'eng'),
          ],
          audioTracks: const <AudioTrack>[
            AudioTrack('1', 'English', 'eng'),
          ],
        ),
        UpscalingContentKind.movies,
      );
    });
  });

  group('shouldBypassUpscaling', () {
    test('allows upscaling 720p to 1080p and bypasses near-native or 4K', () {
      expect(
        shouldBypassUpscaling(
          sourceWidth: 1280,
          sourceHeight: 720,
          targetWidth: 1920,
          targetHeight: 1080,
        ),
        isFalse,
      );
      // 1.05x (< 1.15x) is bypassed.
      expect(
        shouldBypassUpscaling(
          sourceWidth: 1820,
          sourceHeight: 1024,
          targetWidth: 1920,
          targetHeight: 1080,
        ),
        isTrue,
      );
      expect(
        shouldBypassUpscaling(
          sourceWidth: 1920,
          sourceHeight: 1080,
          targetWidth: 1920,
          targetHeight: 1080,
        ),
        isTrue,
      );
      expect(
        shouldBypassUpscaling(
          sourceWidth: 3840,
          sourceHeight: 2160,
          targetWidth: 3840,
          targetHeight: 2160,
        ),
        isTrue,
      );
    });
  });

  group('resolveUpscalingDecision', () {
    const light = UpscalingAvailability(capability: UpscalingCapability.light);
    const enhanced = UpscalingAvailability(
      capability: UpscalingCapability.enhanced,
    );

    test('uses light single-pass for slight upscales (< 1.25x) even on high GPU', () {
      final slightMovie = resolveUpscalingDecision(
        mode: UpscalingMode.auto,
        method: UpscalingMethod.auto,
        intensity: 0.5,
        availability: enhanced,
        detectedContent: UpscalingContentKind.movies,
        sourceWidth: 1600,
        sourceHeight: 900,
        targetWidth: 1920,
        targetHeight: 1080,
      );
      expect(slightMovie.bypassed, isFalse);
      expect(slightMovie.shaders, const <UpscalingShaderId>[
        UpscalingShaderId.fsr,
      ]);
      expect(slightMovie.effectiveMethod, UpscalingMethod.fast);
    });

    test('supports all 4 UpscalingMethod modes and intensity gating', () {
      final fast = resolveUpscalingDecision(
        mode: UpscalingMode.anime,
        method: UpscalingMethod.fast,
        intensity: 0.8,
        availability: enhanced,
        detectedContent: UpscalingContentKind.anime,
        sourceWidth: 1280,
        sourceHeight: 720,
        targetWidth: 1920,
        targetHeight: 1080,
      );
      expect(fast.shaders, const <UpscalingShaderId>[
        UpscalingShaderId.anime4kUpscaleM,
      ]);

      final balanced = resolveUpscalingDecision(
        mode: UpscalingMode.anime,
        method: UpscalingMethod.balanced,
        intensity: 0.5,
        availability: light,
        detectedContent: UpscalingContentKind.anime,
        sourceWidth: 1280,
        sourceHeight: 720,
        targetWidth: 1920,
        targetHeight: 1080,
      );
      expect(balanced.shaders, const <UpscalingShaderId>[
        UpscalingShaderId.anime4kClampHighlights,
        UpscalingShaderId.anime4kUpscaleM,
      ]);

      final detailDefaultIntensity = resolveUpscalingDecision(
        mode: UpscalingMode.movies,
        method: UpscalingMethod.detail,
        intensity: 0.5,
        availability: enhanced,
        detectedContent: UpscalingContentKind.movies,
        sourceWidth: 1280,
        sourceHeight: 720,
        targetWidth: 1920,
        targetHeight: 1080,
      );
      expect(detailDefaultIntensity.shaders, const <UpscalingShaderId>[
        UpscalingShaderId.fsrcnnx8,
      ]);
    });

    test('supports 3-stage watchdog fallback (drop CAS -> step down -> pause)', () {
      final full = resolveUpscalingDecision(
        mode: UpscalingMode.auto,
        method: UpscalingMethod.auto,
        intensity: 0.8,
        availability: enhanced,
        detectedContent: UpscalingContentKind.anime,
        sourceWidth: 1280,
        sourceHeight: 720,
        targetWidth: 1920,
        targetHeight: 1080,
      );
      expect(full.shaders, const <UpscalingShaderId>[
        UpscalingShaderId.anime4kClampHighlights,
        UpscalingShaderId.anime4kRestoreM,
        UpscalingShaderId.anime4kUpscaleM,
        UpscalingShaderId.casScaled,
      ]);

      final stage1 = resolveUpscalingDecision(
        mode: UpscalingMode.auto,
        method: UpscalingMethod.auto,
        intensity: 0.8,
        availability: enhanced,
        detectedContent: UpscalingContentKind.anime,
        sourceWidth: 1280,
        sourceHeight: 720,
        targetWidth: 1920,
        targetHeight: 1080,
        dropExtraSharpen: true,
      );
      expect(stage1.shaders, const <UpscalingShaderId>[
        UpscalingShaderId.anime4kClampHighlights,
        UpscalingShaderId.anime4kRestoreM,
        UpscalingShaderId.anime4kUpscaleM,
      ]);

      final stage2 = resolveUpscalingDecision(
        mode: UpscalingMode.auto,
        method: UpscalingMethod.auto,
        intensity: 0.5,
        availability: enhanced,
        detectedContent: UpscalingContentKind.anime,
        sourceWidth: 1280,
        sourceHeight: 720,
        targetWidth: 1920,
        targetHeight: 1080,
        dropExtraSharpen: true,
        steppedDown: true,
      );
      expect(stage2.shaders, const <UpscalingShaderId>[
        UpscalingShaderId.anime4kUpscaleM,
      ]);
      expect(stage2.capabilityUsed, UpscalingCapability.light);

      final stage3 = resolveUpscalingDecision(
        mode: UpscalingMode.auto,
        method: UpscalingMethod.auto,
        intensity: 0.5,
        availability: enhanced,
        detectedContent: UpscalingContentKind.anime,
        sourceWidth: 1280,
        sourceHeight: 720,
        targetWidth: 1920,
        targetHeight: 1080,
        dropExtraSharpen: true,
        steppedDown: true,
        pausedForPerformance: true,
      );
      expect(stage3.shaders, isEmpty);
      expect(stage3.pausedForPerformance, isTrue);
    });
  });

  group('PlaybackSettings upscaling serialization', () {
    test('defaults and roundtrips mode, method, and clamped intensity', () {
      final empty = PlaybackSettings.fromJson(<String, Object?>{});
      expect(empty.upscalingMode, UpscalingMode.off);
      expect(empty.upscalingMethod, UpscalingMethod.auto);
      expect(empty.upscalingIntensity, 0.5);

      final clamped = PlaybackSettings.fromJson(<String, Object?>{
        'upscalingMode': 'anime',
        'upscalingMethod': 'detail',
        'upscalingIntensity': 2.5,
      });
      expect(clamped.upscalingMode, UpscalingMode.anime);
      expect(clamped.upscalingMethod, UpscalingMethod.detail);
      expect(clamped.upscalingIntensity, 1.0);

      for (final method in UpscalingMethod.values) {
        final original = PlaybackSettings(
          upscalingMode: UpscalingMode.auto,
          upscalingMethod: method,
          upscalingIntensity: 0.7,
        );
        final decoded = PlaybackSettings.fromJson(original.toJson());
        expect(decoded.upscalingMethod, method);
        expect(decoded.upscalingIntensity, 0.7);
      }
    });
  });
}
