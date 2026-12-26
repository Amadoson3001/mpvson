import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/data/repositories/session_repository.dart';
import 'package:mpvson/domain/models/gpu_adapter.dart';
import 'package:mpvson/domain/models/hardware_profile.dart';
import 'package:mpvson/domain/models/upscaling_policy.dart';
import 'package:mpvson/ui/core/app_theme.dart';
import 'package:mpvson/ui/player/player_controller.dart';
import 'package:mpvson/ui/player/views/settings/settings_playback_section.dart';

import '../../support/fake_playback_service.dart';

void main() {
  testWidgets(
    'Smart upscaling controls gate on GPU and expose style + intensity when active',
    (tester) async {
      late Directory dir;
      late PlayerController controller;
      late FakePlaybackService playback;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('mpvson_upscaling_test_');
        playback = FakePlaybackService();
        final sessions = SessionRepository(directory: dir);
        controller = PlayerController(playback: playback, sessions: sessions);
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await controller.close(release: true);
          controller.dispose();
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        });
      });

      controller.updateHardwareProfile(
        const HardwareProfile(
          tier: HardwareTier.low,
          cpuCount: 2,
          isSoftwareGpu: true,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: SingleChildScrollView(
              child: VideoAudioSettingsSection(controller: controller),
            ),
          ),
        ),
      );
      await tester.pump();

      final modeDropdownFinder = find.descendant(
        of: find.byKey(const ValueKey('playback-upscaling-mode')),
        matching: find.byType(DropdownButton<UpscalingMode>),
      );
      expect(modeDropdownFinder, findsOneWidget);
      expect(
        tester.widget<DropdownButton<UpscalingMode>>(modeDropdownFinder).onChanged,
        isNull,
      );
      expect(find.text('Unavailable on this GPU'), findsOneWidget);
      expect(find.byKey(const ValueKey('playback-upscaling-method')), findsNothing);
      expect(
        find.byKey(const ValueKey('playback-upscaling-intensity')),
        findsNothing,
      );

      controller.updateHardwareProfile(
        const HardwareProfile(
          tier: HardwareTier.high,
          cpuCount: 8,
          hasDiscreteGpu: true,
          activeGpu: GpuAdapter(
            name: 'NVIDIA GeForce RTX 3060',
            vendorId: 0x10DE,
            deviceId: 0x2504,
            kind: GpuAdapterKind.discrete,
          ),
        ),
      );
      await tester.pump();

      expect(
        tester.widget<DropdownButton<UpscalingMode>>(modeDropdownFinder).onChanged,
        isNotNull,
      );

      await tester.tap(modeDropdownFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Auto (smart)').last);
      await tester.pumpAndSettle();

      expect(controller.playbackSettings.upscalingMode, UpscalingMode.auto);
      expect(
        find.byKey(const ValueKey('playback-upscaling-method')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('playback-upscaling-intensity')),
        findsOneWidget,
      );

      final methodDropdownFinder = find.descendant(
        of: find.byKey(const ValueKey('playback-upscaling-method')),
        matching: find.byType(DropdownButton<UpscalingMethod>),
      );
      await tester.tap(methodDropdownFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.text('AI Detail').last);
      await tester.pumpAndSettle();

      expect(controller.playbackSettings.upscalingMethod, UpscalingMethod.detail);
    },
  );
}
