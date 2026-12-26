import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/data/repositories/session_repository.dart';
import 'package:mpvson/data/services/playback_service.dart';
import 'package:mpvson/domain/models/player_hotkeys.dart';
import 'package:mpvson/ui/core/app_theme.dart';
import 'package:mpvson/ui/player/player_controller.dart';
import 'package:mpvson/ui/player/widgets/player_context_menu.dart';

class _Playback extends Fake implements PlaybackService {
  @override
  PlaybackSnapshot state = const PlaybackSnapshot();

  @override
  Stream<PlaybackSnapshot> get states => const Stream.empty();

  @override
  Future<void> open(String path, {bool play = true}) async {
    state = PlaybackSnapshot(
      sourceStart: 1,
      nativeSource: path,
      sourceLoaded: true,
      duration: const Duration(minutes: 2),
      isPlaying: play,
    );
  }

  @override
  Future<void> dispose() async {}
}

class _Controller extends PlayerController {
  _Controller({required super.playback, required super.sessions});
  void markChanged() => notifyListeners();
}

void main() {
  testWidgets('popup builds on demand, fits and scrolls in compact windows', (
    tester,
  ) async {
    final player = _Controller(
      playback: _Playback(),
      sessions: SessionRepository(),
    );
    addTearDown(player.dispose);
    final menu = MenuController();
    var reads = 0;
    var queue = false;
    await tester.binding.setSurfaceSize(const Size(700, 520));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      final loader = FontLoader('Onest')
        ..addFont(rootBundle.load('assets/fonts/Onest-Variable.ttf'));
      await loader.load();
    });
    await player.openPaths(['https://example.com/sample.mp4']);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: PlayerContextMenu(
            playerController: player,
            menuController: menu,
            onOpenFiles: () {},
            onOpenUrl: () {},
            onToggleQueue: () {
              queue = true;
            },
            onSettings: () {},
            onLoadSubtitle: () {},
            onToggleMute: () {},
            onAdjustVolume: (_) {},
            onMenuVisibilityChanged: (_) {},
            onFullscreen: () {},
            onToggleMiniPlayer: () {},
            onSaveScreenshot: () {},
            onCopyUrl: () {},
            shortcutLabel: (action) {
              reads++;
              return PlayerHotkeys.defaults.bindingFor(action).label;
            },
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    player.markChanged();
    await tester.pump();
    expect(reads, 0);
    menu.open(position: const Offset(100, 100));
    await tester.pumpAndSettle();
    expect(reads, greaterThan(0));
    expect(find.text('Settings').hitTestable(), findsOneWidget);
    expect(find.text('Pause').hitTestable(), findsOneWidget);
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(tester.getCenter(find.text('Show queue')));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    final queueButton = tester.widget<MenuItemButton>(
      find.widgetWithText(MenuItemButton, 'Show queue'),
    );
    final fill = queueButton.style!.backgroundColor!;
    expect(fill.resolve({WidgetState.hovered}), Colors.transparent);
    expect(fill.resolve({WidgetState.focused}), isNot(Colors.transparent));
    expect(
      Focus.of(tester.element(find.text('Save screenshot'))).hasFocus,
      isTrue,
    );
    await mouse.removePointer();
    await tester.tap(find.text('Show queue'));
    await tester.pumpAndSettle();
    expect(queue, isTrue);
    final closedReads = reads;
    player.markChanged();
    await tester.pump();
    expect(reads, closedReads);
    await tester.binding.setSurfaceSize(const Size(360, 260));
    menu.open(position: const Offset(320, 240));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Settings').hitTestable(), findsOneWidget);
    menu.close();
    await tester.pumpAndSettle();
  });
}
