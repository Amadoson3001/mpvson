import 'package:flutter/widgets.dart';

import '../../../core/app_motion.dart';

/// The containing dialog or sheet already animates on entry. On a tab change
/// keep one readable, stationary page and let the selection move instead.
class SettingsTransition extends StatefulWidget {
  const SettingsTransition({
    super.key,
    required this.section,
    required this.child,
  });

  final Enum section;
  final Widget child;

  @override
  State<SettingsTransition> createState() => _SettingsTransitionState();
}

class _SettingsTransitionState extends State<SettingsTransition>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this, value: 1);
  late final _opacity = _controller.drive(
    Tween<double>(
      begin: 0.78,
      end: 1,
    ).chain(CurveTween(curve: AppMotion.standardCurve)),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.lowPower(context)) _controller.value = 1;
  }

  @override
  void didUpdateWidget(SettingsTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.section == oldWidget.section) return;
    if (AppMotion.lowPower(context)) {
      _controller.value = 1;
      return;
    }
    _controller.duration = AppMotion.scaled(context, AppMotion.reveal);
    // Rapid selections share the ongoing reveal to avoid repeated flashes.
    if (!_controller.isAnimating) _controller.forward(from: 0);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _opacity,
    child: RepaintBoundary(
      child: KeyedSubtree(key: ValueKey(widget.section), child: widget.child),
    ),
  );
}
