import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import '../../../domain/models/media_source.dart';
import '../../../domain/models/player_hotkeys.dart';
import '../../../domain/models/stream_rendition.dart';
import '../../core/app_motion.dart';
import '../../core/app_theme.dart';
import '../player_controller.dart';

/// A native-feeling context menu for the video surface.
///
/// The wrapper only handles secondary clicks. The child remains responsible
/// for its primary gestures, pointer wheel, and double-click behavior.
class PlayerContextMenu extends StatelessWidget {
  const PlayerContextMenu({
    super.key,
    required this.playerController,
    required this.menuController,
    required this.child,
    required this.onOpenFiles,
    required this.onOpenUrl,
    required this.onToggleQueue,
    required this.onSettings,
    required this.onLoadSubtitle,
    required this.onToggleMute,
    required this.onAdjustVolume,
    required this.onMenuVisibilityChanged,
    this.onFullscreen,
    this.onToggleMiniPlayer,
    this.onSaveScreenshot,
    this.onCopyUrl,
    this.onShowInFolder,
    this.isFullscreen = false,
    this.isMiniPlayer = false,
    this.queueOpen = false,
    this.shortcutLabel,
  });

  final PlayerController playerController;
  final MenuController menuController;
  final Widget child;
  final VoidCallback onOpenFiles;
  final VoidCallback onOpenUrl;
  final VoidCallback onToggleQueue;
  final VoidCallback onSettings;
  final VoidCallback onLoadSubtitle;
  final VoidCallback onToggleMute;

  /// Receives a signed adjustment in volume percentage points.
  final ValueChanged<double> onAdjustVolume;
  final ValueChanged<bool> onMenuVisibilityChanged;
  final VoidCallback? onFullscreen;
  final VoidCallback? onToggleMiniPlayer;
  final VoidCallback? onSaveScreenshot;
  final VoidCallback? onCopyUrl;
  final VoidCallback? onShowInFolder;
  final bool isFullscreen;
  final bool isMiniPlayer;
  final bool queueOpen;
  final String Function(PlayerAction action)? shortcutLabel;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: playerController,
    // Keep the video surface as AnimatedBuilder.child so controller ticks
    // rebuild the menu model without marking the texture tree dirty.
    builder: (context, videoChild) => Stack(
      fit: StackFit.passthrough,
      children: [
        GestureDetector(
          behavior: HitTestBehavior.translucent,
          onSecondaryTapDown: (details) {
            menuController.open(position: details.localPosition);
          },
          onTapDown: (_) {
            if (menuController.isOpen) menuController.close();
          },
          child: videoChild,
        ),
        Positioned(
          left: 0,
          top: 0,
          child: MenuAnchor(
            controller: menuController,
            consumeOutsideTap: false,
            animated: !AppMotion.reduce(context),
            style: _popupMenuStyle(context),
            onOpen: () => onMenuVisibilityChanged(true),
            onClose: () => onMenuVisibilityChanged(false),
            menuChildren: _menuChildren(context),
            builder: (context, controller, _) => const SizedBox.shrink(),
          ),
        ),
      ],
    ),
    child: child,
  );

  List<Widget> _menuChildren(BuildContext context) {
    final canPlay = playerController.current != null;
    final canSeek =
        playerController.hasMedia && playerController.duration > Duration.zero;
    final hasMedia = playerController.hasMedia;
    final accent = Theme.of(context).colorScheme.primary;

    return [
      _menuAction(
        context,
        icon: playerController.isPlaying
            ? Icons.pause_rounded
            : Icons.play_arrow_rounded,
        animateLeadingIcon: !AppMotion.reduce(context),
        label: playerController.isPlaying ? 'Pause' : 'Play',
        trailing: shortcutLabel?.call(PlayerAction.playPause) ?? 'Space',
        onPressed: canPlay
            ? () => unawaited(playerController.togglePlayPause())
            : null,
      ),
      _submenu(
        context,
        icon: Icons.fast_forward_rounded,
        label: 'Seek',
        children: [
          _menuAction(
            context,
            icon: Icons.replay_10_rounded,
            label: 'Back 10 seconds',
            onPressed: canSeek
                ? () => unawaited(
                    playerController.seekRelative(const Duration(seconds: -10)),
                  )
                : null,
          ),
          _menuAction(
            context,
            icon: Icons.forward_10_rounded,
            label: 'Forward 10 seconds',
            onPressed: canSeek
                ? () => unawaited(
                    playerController.seekRelative(const Duration(seconds: 10)),
                  )
                : null,
          ),
        ],
      ),
      _submenu(
        context,
        icon: Icons.speed_rounded,
        label: 'Playback speed',
        children: _speedOptions(context, accent),
      ),
      if (playerController.transportState.isStreaming &&
          playerController.transportState.availableRenditions.isNotEmpty)
        _submenu(
          context,
          icon: Icons.high_quality_rounded,
          label: 'Quality',
          children: _qualityOptions(context, accent),
        ),
      _submenu(
        context,
        icon: Icons.audiotrack_rounded,
        label: 'Audio',
        children: _audioOptions(context, hasMedia, accent),
      ),
      _submenu(
        context,
        icon: Icons.subtitles_rounded,
        label: 'Subtitles',
        children: _subtitleOptions(context, hasMedia, accent),
      ),
      _submenu(
        context,
        icon: Icons.volume_up_rounded,
        label: 'Volume',
        children: [
          _menuAction(
            context,
            icon: Icons.add_rounded,
            label: 'Increase volume',
            trailing: '+5',
            onPressed: () => onAdjustVolume(5),
          ),
          _menuAction(
            context,
            icon: Icons.remove_rounded,
            label: 'Decrease volume',
            trailing: '−5',
            onPressed: () => onAdjustVolume(-5),
          ),
          const _MenuDivider(),
          _menuAction(
            context,
            icon: playerController.volume <= 0
                ? Icons.volume_up_rounded
                : Icons.volume_off_rounded,
            label: playerController.volume <= 0 ? 'Unmute' : 'Mute',
            trailing: shortcutLabel?.call(PlayerAction.mute) ?? 'M',
            onPressed: onToggleMute,
          ),
        ],
      ),
      const _MenuDivider(),
      _submenu(
        context,
        icon: Icons.folder_open_rounded,
        label: 'Open',
        children: [
          _menuAction(
            context,
            icon: Icons.video_file_outlined,
            label: 'Files',
            trailing: 'Ctrl+O',
            onPressed: onOpenFiles,
          ),
          _menuAction(
            context,
            icon: Icons.link_rounded,
            label: 'URL',
            trailing: 'Ctrl+L',
            onPressed: onOpenUrl,
          ),
        ],
      ),
      _menuAction(
        context,
        icon: queueOpen ? Icons.view_sidebar_rounded : Icons.queue_play_next,
        label: queueOpen ? 'Hide queue' : 'Show queue',
        trailing: shortcutLabel?.call(PlayerAction.queue) ?? 'P',
        onPressed: onToggleQueue,
      ),
      if (hasMedia && playerController.isVideo && onSaveScreenshot != null)
        _menuAction(
          context,
          icon: Icons.camera_alt_outlined,
          label: 'Save screenshot',
          trailing: shortcutLabel?.call(PlayerAction.screenshot) ?? 'S',
          onPressed: onSaveScreenshot,
        ),
      if (hasMedia &&
          playerController.current != null &&
          MediaSource.isNetworkUrl(playerController.current!.path) &&
          onCopyUrl != null)
        _menuAction(
          context,
          icon: Icons.content_copy_rounded,
          label: 'Copy stream URL',
          onPressed: onCopyUrl,
        ),
      if (hasMedia &&
          playerController.current != null &&
          !MediaSource.isNetworkUrl(playerController.current!.path) &&
          onShowInFolder != null)
        _menuAction(
          context,
          icon: Icons.drive_file_move_outlined,
          label: 'Show in folder',
          onPressed: onShowInFolder,
        ),
      if (onFullscreen != null)
        _menuAction(
          context,
          icon: isFullscreen
              ? Icons.fullscreen_exit_rounded
              : Icons.fullscreen_rounded,
          label: isFullscreen ? 'Exit fullscreen' : 'Fullscreen',
          trailing: shortcutLabel?.call(PlayerAction.fullscreen) ?? 'F11',
          onPressed: onFullscreen,
        ),
      if (onToggleMiniPlayer != null)
        _menuAction(
          context,
          icon: Icons.picture_in_picture_alt_rounded,
          label: isMiniPlayer ? 'Exit mini player' : 'Mini player',
          trailing: shortcutLabel?.call(PlayerAction.miniPlayer),
          onPressed: onToggleMiniPlayer,
        ),
      _menuAction(
        context,
        icon: Icons.settings_outlined,
        label: 'Settings',
        onPressed: onSettings,
      ),
    ];
  }

  List<Widget> _speedOptions(BuildContext context, Color accent) => [
    for (final rate in _playbackRates)
      _menuAction(
        context,
        icon: null,
        label: _speedLabel(rate),
        checked: (playerController.rate - rate).abs() < 0.01,
        accent: accent,
        onPressed: () => unawaited(playerController.setRate(rate)),
      ),
  ];

  List<Widget> _qualityOptions(BuildContext context, Color accent) {
    final renditions = playerController.transportState.availableRenditions;
    final selected = playerController.transportState.selectedRendition;
    final active = playerController.transportState.activeRendition;
    final isAuto = selected == null || selected.isAuto;

    return [
      _menuAction(
        context,
        icon: null,
        label: isAuto && active != null
            ? 'Auto (${active.qualityLabel})'
            : 'Auto',
        checked: isAuto,
        accent: accent,
        onPressed: () => unawaited(
          playerController.selectStreamQuality(StreamRendition.auto),
        ),
      ),
      if (renditions.isNotEmpty) const _MenuDivider(),
      for (final rendition in renditions)
        if (!rendition.isAuto)
          _menuAction(
            context,
            icon: null,
            label: rendition.bitrate != null
                ? '${rendition.qualityLabel} (${(rendition.bitrate! / 1000000).toStringAsFixed(1)} Mbps)'
                : rendition.qualityLabel,
            checked: !isAuto && (selected.id == rendition.id),
            accent: accent,
            onPressed: () =>
                unawaited(playerController.selectStreamQuality(rendition)),
          ),
    ];
  }

  List<Widget> _audioOptions(
    BuildContext context,
    bool hasMedia,
    Color accent,
  ) {
    if (!hasMedia) return const [];

    final tracks = _audioTrackOptions(playerController.audioTracks);
    return [
      for (final track in tracks)
        _menuAction(
          context,
          icon: null,
          label: _trackLabel(track.id, track.title, track.language),
          checked: playerController.currentAudioTrack.id == track.id,
          accent: accent,
          onPressed: () => unawaited(playerController.setAudioTrack(track)),
        ),
    ];
  }

  List<Widget> _subtitleOptions(
    BuildContext context,
    bool hasMedia,
    Color accent,
  ) {
    if (!hasMedia) {
      return [
        _menuAction(
          context,
          icon: Icons.note_add_outlined,
          label: 'Load subtitle file',
          onPressed: null,
        ),
      ];
    }

    final tracks = _subtitleTrackOptions(playerController.subtitleTracks);
    return [
      for (final track in tracks)
        _menuAction(
          context,
          icon: null,
          label: _trackLabel(track.id, track.title, track.language),
          checked: playerController.currentSubtitleTrack.id == track.id,
          accent: accent,
          onPressed: () => unawaited(playerController.setSubtitleTrack(track)),
        ),
      const _MenuDivider(),
      _menuAction(
        context,
        icon: Icons.note_add_outlined,
        label: 'Load subtitle file',
        onPressed: onLoadSubtitle,
      ),
    ];
  }

  static SubmenuButton _submenu(
    BuildContext context, {
    required IconData icon,
    required String label,
    required List<Widget> children,
  }) => SubmenuButton(
    animated: !AppMotion.reduce(context),
    style: _submenuButtonStyle(context),
    menuStyle: _submenuPopupMenuStyle(context),
    leadingIcon: SizedBox(width: 18, child: Icon(icon, size: 16)),
    menuChildren: children,
    child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
  );

  static MenuItemButton _menuAction(
    BuildContext context, {
    required IconData? icon,
    required String label,
    required VoidCallback? onPressed,
    String? trailing,
    bool checked = false,
    Color? accent,
    bool animateLeadingIcon = false,
  }) => MenuItemButton(
    onPressed: onPressed,
    semanticsLabel: checked ? '$label, selected' : label,
    style: _menuItemButtonStyle(context),
    leadingIcon: SizedBox(
      width: 18,
      child: _leadingMenuIcon(icon, animated: animateLeadingIcon),
    ),
    trailingIcon: checked
        ? Icon(Icons.check_rounded, size: 16, color: accent)
        : (trailing != null && trailing.isNotEmpty)
        ? Padding(
            padding: const EdgeInsets.only(left: 16),
            child: Text(
              trailing,
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                color: context.palette.muted,
                fontSize: AppType.caption,
                fontWeight: FontWeight.w500,
              ),
            ),
          )
        : null,
    child: Semantics(
      checked: checked,
      selected: checked,
      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
    ),
  );

  static Widget? _leadingMenuIcon(IconData? icon, {required bool animated}) {
    if (icon == null) return null;
    if (!animated) return Icon(icon, size: 16);

    return AnimatedSwitcher(
      duration: AppMotion.quick,
      switchInCurve: AppMotion.enter,
      switchOutCurve: AppMotion.exit,
      transitionBuilder: (child, animation) =>
          FadeTransition(opacity: animation, child: child),
      child: Icon(icon, key: ValueKey(icon), size: 16),
    );
  }
}

const _playbackRates = <double>[0.5, 0.75, 1, 1.25, 1.5, 2];

MenuStyle _popupMenuStyle(BuildContext context) {
  final maxHeight = (MediaQuery.sizeOf(context).height - 24).clamp(
    240.0,
    680.0,
  );
  return _menuPanelStyle(context, context.palette.surface, maxHeight: maxHeight);
}

MenuStyle _submenuPopupMenuStyle(BuildContext context) {
  final maxHeight = (MediaQuery.sizeOf(context).height - 24).clamp(
    240.0,
    440.0,
  );
  return _menuPanelStyle(context, context.palette.card, maxHeight: maxHeight);
}

MenuStyle _menuPanelStyle(
  BuildContext context,
  Color color, {
  required double maxHeight,
}) => MenuStyle(
  backgroundColor: WidgetStatePropertyAll(color),
  surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
  shadowColor: WidgetStatePropertyAll(
    context.palette.background.withValues(alpha: 0.55),
  ),
  elevation: const WidgetStatePropertyAll(10),
  padding: const WidgetStatePropertyAll(EdgeInsets.all(5)),
  maximumSize: WidgetStatePropertyAll(Size(320, maxHeight)),
  shape: WidgetStatePropertyAll(
    RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadii.artwork),
      side: BorderSide(color: context.palette.borderStrong),
    ),
  ),
);

ButtonStyle _menuItemButtonStyle(BuildContext context) {
  final accent = Theme.of(context).colorScheme.primary;
  return MenuItemButton.styleFrom(
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    foregroundColor: context.palette.text,
    disabledForegroundColor: context.palette.muted,
    minimumSize: const Size(248, 32),
    padding: const EdgeInsets.symmetric(horizontal: 10),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadii.control),
      side: BorderSide.none,
    ),
    side: BorderSide.none,
    backgroundColor: Colors.transparent,
    overlayColor: accent.withValues(alpha: 0.08),
  ).copyWith(
    side: const WidgetStatePropertyAll(BorderSide.none),
    backgroundColor: WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.hovered) ||
          states.contains(WidgetState.focused)) {
        return accent.withValues(alpha: 0.14);
      }
      return Colors.transparent;
    }),
    iconColor: WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.disabled)) {
        return context.palette.muted;
      }
      if (states.contains(WidgetState.hovered) ||
          states.contains(WidgetState.focused)) {
        return context.palette.text;
      }
      return context.palette.secondaryText;
    }),
  );
}

ButtonStyle _submenuButtonStyle(BuildContext context) {
  final accent = Theme.of(context).colorScheme.primary;
  return SubmenuButton.styleFrom(
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    foregroundColor: context.palette.text,
    disabledForegroundColor: context.palette.muted,
    minimumSize: const Size(248, 32),
    padding: const EdgeInsets.symmetric(horizontal: 10),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadii.control),
      side: BorderSide.none,
    ),
    side: BorderSide.none,
    backgroundColor: Colors.transparent,
    overlayColor: accent.withValues(alpha: 0.08),
  ).copyWith(
    side: const WidgetStatePropertyAll(BorderSide.none),
    backgroundColor: WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.hovered) ||
          states.contains(WidgetState.focused)) {
        return accent.withValues(alpha: 0.14);
      }
      return Colors.transparent;
    }),
    iconColor: WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.disabled)) {
        return context.palette.muted;
      }
      if (states.contains(WidgetState.hovered) ||
          states.contains(WidgetState.focused)) {
        return context.palette.text;
      }
      return context.palette.secondaryText;
    }),
  );
}

class _MenuDivider extends StatelessWidget {
  const _MenuDivider();

  @override
  Widget build(BuildContext context) => const SizedBox(
    height: 7,
    child: Divider(height: 1, indent: 8, endIndent: 8),
  );
}

List<AudioTrack> _audioTrackOptions(List<AudioTrack> tracks) => [
  const AudioTrack('auto', null, null),
  const AudioTrack('no', null, null),
  for (final track in tracks)
    if (track.id != 'auto' && track.id != 'no') track,
];

List<SubtitleTrack> _subtitleTrackOptions(List<SubtitleTrack> tracks) => [
  const SubtitleTrack('auto', null, null),
  const SubtitleTrack('no', null, null),
  for (final track in tracks)
    if (track.id != 'auto' && track.id != 'no') track,
];

String _trackLabel(String id, String? rawTitle, String? rawLanguage) {
  if (id == 'auto') return 'Automatic';
  if (id == 'no') return 'Off';

  final title = (rawTitle ?? '').trim();
  final language = (rawLanguage ?? '').trim();
  if (title.isEmpty && language.isEmpty) return 'Track $id';
  if (title.isEmpty) return language;
  if (language.isEmpty) return title;
  return '$title ($language)';
}

String _speedLabel(double rate) => rate == 1
    ? 'Normal'
    : '${rate == rate.roundToDouble() ? rate.toInt() : rate}×';
