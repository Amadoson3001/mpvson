import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../../data/repositories/app_preferences_repository.dart';
import '../../../core/app_theme.dart';
import 'settings_shared_widgets.dart';

class AnimationSettingsSection extends StatelessWidget {
  const AnimationSettingsSection({super.key, required this.appPreferences});

  final AppPreferencesRepository appPreferences;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;

    return SettingsContentContainer(
      child: ListenableBuilder(
        listenable: appPreferences,
        builder: (context, _) {
          final prefs = appPreferences.preferences;
          final enabled = !prefs.reduceMotion;

          const speeds = {
            AnimationSpeed.fast: 'Fast',
            AnimationSpeed.normal: 'Normal',
            AnimationSpeed.slow: 'Slow',
          };
          void selectSpeed(AnimationSpeed? speed) {
            if (speed == null || !enabled) return;
            unawaited(
              appPreferences.updatePreferences(
                prefs.copyWith(animationSpeed: speed),
              ),
            );
          }

          final selector = SegmentedButton<AnimationSpeed>(
            key: const ValueKey('animation-speed-selector'),
            segments: [
              for (final entry in speeds.entries)
                ButtonSegment(value: entry.key, label: Text(entry.value)),
            ],
            selected: {prefs.animationSpeed},
            showSelectedIcon: false,
            style: SegmentedButton.styleFrom(
              selectedBackgroundColor: accent,
              selectedForegroundColor: theme.colorScheme.onPrimary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppRadii.control),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            ),
            onSelectionChanged: enabled
                ? (selection) => selectSpeed(selection.first)
                : null,
          );
          return SettingsCardGroup(
            children: [
              SettingsSwitchTile(
                icon: Icons.auto_awesome_motion_rounded,
                title: 'Smooth animations',
                subtitle: enabled
                    ? 'Turn off to open panels and resize video instantly.'
                    : 'Panels open and video resizes instantly.',
                value: enabled,
                onChanged: (value) => unawaited(
                  appPreferences.updatePreferences(
                    prefs.copyWith(reduceMotion: !value),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 14,
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final scale =
                        MediaQuery.textScalerOf(context).scale(14) / 14;
                    final label = Row(
                      children: [
                        const SettingsIconChip(icon: Icons.speed_rounded),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Text(
                            'Animation speed',
                            style: context.palette.rowPrimary,
                          ),
                        ),
                      ],
                    );
                    if (constraints.maxWidth < 460 * scale) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          label,
                          const SizedBox(height: 12),
                          if (constraints.maxWidth < 240 * scale)
                            DropdownButton<AnimationSpeed>(
                              isExpanded: true,
                              value: prefs.animationSpeed,
                              items: [
                                for (final entry in speeds.entries)
                                  DropdownMenuItem(
                                    value: entry.key,
                                    child: Text(entry.value),
                                  ),
                              ],
                              onChanged: enabled ? selectSpeed : null,
                            )
                          else
                            selector,
                        ],
                      );
                    }
                    return Row(
                      children: [
                        Expanded(child: label),
                        selector,
                      ],
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
