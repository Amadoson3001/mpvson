import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../app.dart' show AppPreferencesScope;
import '../../../domain/models/hardware_profile.dart';
import 'motion_stub.dart' if (dart.library.io) 'motion_io.dart';

/// Shared timing and reduced-motion behavior for the desktop interface.
abstract final class AppMotion {
  static const Duration instant = Duration.zero;

  // --- Material 3 Expressive motion roles --------------------------------
  //
  // Two families, because they cost different things per frame:
  //
  //  * **Spatial** roles move a surface between two places — docking the
  //    video, pushing the queue aside, expanding a sheet. The surface's
  //    geometry changes, so layout runs on every tick.
  //  * **Effects** roles fade, scale or recolor a surface where it already
  //    is. Compositor only, so they can afford to be shorter.
  //
  // Every named duration below is one of these roles, so a reviewer can tell
  // from the name whether a transition costs layout or only compositing, and
  // [scaled] has one vocabulary to apply the animation-speed preference to.
  //
  // Curve families follow the same split: [enter]/[exit] are the effects
  // curves, while [panelEnterCurve], [spatialProgressCurve],
  // [sheetEnterCurve] and [sheetExitCurve] are the spatial ones.

  /// Short spatial move: the docked video expanding back into the stage, a
  /// side panel retracting.
  static const Duration spatialFast = Duration(milliseconds: 200);

  /// Default spatial move: a surface settling into a new seat.
  static const Duration spatialDefault = Duration(milliseconds: 240);

  /// Long spatial move: a panel pushing the video aside, where the neighbor
  /// has to make room at the same pace.
  static const Duration spatialSlow = Duration(milliseconds: 300);

  /// Micro feedback: a press, a toggle.
  static const Duration effectsFast = Duration(milliseconds: 90);

  /// Default fade or recolor of a surface in place.
  static const Duration effectsDefault = Duration(milliseconds: 150);

  /// Long fade: a full-stage cross-fade, an emphasized arrival.
  static const Duration effectsSlow = Duration(milliseconds: 240);

  static const Duration quick = effectsFast;
  static const Duration standard = effectsDefault;
  static const Duration emphasized = effectsSlow;
  static const Duration reveal = Duration(milliseconds: 160);

  /// Slide and fade used by toasts entering and leaving a corner.
  static const Duration toast = Duration(milliseconds: 180);
  static const Duration toastExit = Duration(milliseconds: 140);
  static const Duration chromeEnter = Duration(milliseconds: 180);
  static const Duration chromeExit = Duration(milliseconds: 260);
  static const Duration press = Duration(milliseconds: 80);
  static const Duration hover = Duration(milliseconds: 120);
  static const Duration stage = Duration(milliseconds: 140);

  /// Sheet expansion and collapse timings for Now Playing morph transition.
  static const Duration sheetEnter = spatialDefault;
  static const Duration sheetExit = spatialFast;

  /// Side-panel push-aside timings: the queue slides in beside the video while
  /// the picture makes room at the same pace.
  static const Duration panelEnter = spatialSlow;
  static const Duration panelExit = spatialFast;

  /// The docked video's expand (reverse) timing. Same role as the panel
  /// retract: the stage is only taking back a seat it gave up.
  static const Duration dockExpand = spatialFast;

  /// Start scale for the dialog morph. The surface grows from the trigger
  /// point with a leading opacity ramp.
  static const double dialogMorphBeginScale = 0.92;

  /// Effects curves: decelerate in, accelerate out.
  static const Curve enter = Cubic(0.16, 1, 0.3, 1);
  static const Curve exit = Cubic(0.4, 0, 1, 1);

  /// Gentle start, long cushioned arrival for panels pushing the video aside.
  static const Curve panelEnterCurve = Cubic(0.2, 0, 0, 1);

  /// Spatial progress for docked mini video (M3 emphasized deceleration).
  static const Curve spatialProgressCurve = Cubic(0.22, 1, 0.36, 1);

  /// Ultra-smooth sheet deceleration curve (fast start, cushioned arrival).
  static const Curve sheetEnterCurve = Cubic(0.12, 1.0, 0.24, 1.0);

  /// Snappy departure curve for collapsing sheets.
  static const Curve sheetExitCurve = Cubic(0.38, 0.0, 0.85, 0.25);

  /// The balanced curve used by standard transitions.
  ///
  /// `standard` is reserved for the standard duration above; a distinct name
  /// avoids a collision between a [Duration] and a [Curve] in Dart.
  static const Curve standardCurve = Curves.easeOutCubic;

  /// Critically damped spring for docking the video into the mini slot.
  static final SpringDescription dockSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 420.0,
        ratio: 1.0,
      );

  /// Snappier critically damped spring for expanding the docked video back.
  static final SpringDescription dockExpandSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 500.0,
        ratio: 1.0,
      );

  /// Critically damped spring for sliding side panels and drawers.
  static final SpringDescription panelSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 420.0,
        ratio: 1.0,
      );

  /// Critically damped spring for bottom-to-full-screen sheets.
  static final SpringDescription sheetSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 370.0,
        ratio: 1.0,
      );

  /// Snappy critically damped spring for small tactile controls (switches).
  static final SpringDescription microSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 680.0,
        ratio: 1.0,
      );

  /// Critically damped spring for the collapsible library sidebar (`64px <-> 208px`).
  ///
  /// Zero overshoot prevents the neighboring content stage and divider from
  /// bouncing, while preserving physical inertia and velocity across rapid
  /// mid-flight reversals.
  static final SpringDescription sidebarSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 520.0,
        ratio: 1.0,
      );

  /// Snappy critically damped spring for the sliding navigation indicator pill.
  static final SpringDescription indicatorSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 580.0,
        ratio: 1.0,
      );

  /// Scales a [SpringDescription] by the user's animation speed preference
  /// while keeping its damping ratio invariant.
  ///
  /// Since settling time scales inversely with natural frequency $\sqrt{k/m}$,
  /// stretching time by `scale` means dividing stiffness by `scale^2`.
  static SpringDescription scaledSpring(
    BuildContext context,
    SpringDescription base,
  ) {
    final scale = speedScale(context);
    if (scale <= 0.0 || (scale - 1.0).abs() < 0.001) return base;
    final ratio = base.damping / (2.0 * math.sqrt(base.mass * base.stiffness));
    return SpringDescription.withDampingRatio(
      mass: base.mass,
      stiffness: base.stiffness / (scale * scale),
      ratio: ratio,
    );
  }

  static HardwareProfile _hardwareProfile = kIsWeb
      ? const HardwareProfile(tier: HardwareTier.balanced, cpuCount: 8)
      : _detectInitialHardwareProfile();

  static final ValueNotifier<bool> hardwareConstrainedListenable =
      ValueNotifier<bool>(_hardwareProfile.isConstrained);

  static HardwareProfile _detectInitialHardwareProfile() {
    final constrained = detectConstrainedHardware();
    final cpus = detectProcessorCount();
    final initial = HardwareProfile.initial(cpuCount: cpus);
    if (!constrained && initial.isConstrained) {
      return HardwareProfile(tier: HardwareTier.balanced, cpuCount: cpus);
    }
    return initial;
  }

  /// Latest host hardware capability profile (CPU, GPU, and system RAM).
  static HardwareProfile get hardwareProfile => _hardwareProfile;

  /// Updates motion & effect heuristics once asynchronous GPU/RAM probes
  /// finish on startup (no-op in tests unless explicitly invoked).
  static void updateHardwareProfile(HardwareProfile profile) {
    if (_hardwareProfile == profile) return;
    _hardwareProfile = profile;
    if (hardwareConstrainedListenable.value != profile.isConstrained) {
      hardwareConstrainedListenable.value = profile.isConstrained;
    }
  }

  static bool reduce(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  /// Reduced motion or constrained CPU/GPU/RAM hardware. Decorative scale,
  /// blur and multi-layer transitions are skipped without changing layout.
  static bool lowPower(BuildContext context) =>
      reduce(context) || _hardwareProfile.isConstrained;

  /// User-chosen pace from Settings → Animation (1.0 when unset).
  static double speedScale(BuildContext context) =>
      AppPreferencesScope.of(context)?.animationSpeed.scale ?? 1.0;

  static Duration _atSpeed(Duration preferred, double scale) =>
      Duration(milliseconds: (preferred.inMilliseconds * scale).round());

  /// [preferred] stretched by the user's animation speed, or instant when
  /// animations are turned off.
  static Duration scaled(BuildContext context, Duration preferred) =>
      reduce(context) ? instant : _atSpeed(preferred, speedScale(context));

  static Duration duration(BuildContext context, Duration preferred) =>
      scaled(context, preferred);

  /// Surface transition for stage/view swaps: the outgoing surface fades out
  /// while the incoming one fades in.
  static Widget stageTransition(
    BuildContext context,
    Widget child,
    Animation<double> animation, {
    bool forward = true,
    bool isCurrent = true,
  }) {
    if (lowPower(context)) return child;
    return FadeTransition(opacity: animation, child: child);
  }
}

/// A single, restrained aperture reveal for a newly presented screen surface.
///
/// The child is revealed once over [duration], fading in while scaling from
/// [beginScale] to its natural size. Reduced-motion or low-power settings
/// settle immediately without remounting the child.
class AppMotionReveal extends StatefulWidget {
  const AppMotionReveal({
    super.key,
    required this.child,
    this.duration = AppMotion.reveal,
    this.beginScale = 0.985,
  });

  final Widget child;
  final Duration duration;
  final double beginScale;

  @override
  State<AppMotionReveal> createState() => _AppMotionRevealState();
}

class _AppMotionRevealState extends State<AppMotionReveal>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _controller,
    curve: AppMotion.enter,
  );
  late Animation<double> _scale = Tween<double>(
    begin: widget.beginScale,
    end: 1.0,
  ).animate(_curved);
  bool _hasStarted = false;
  bool _skipMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _skipMotion = AppMotion.lowPower(context);
    _controller.duration = AppMotion.duration(context, widget.duration);

    if (_skipMotion) {
      _controller.stop();
      _controller.value = 1;
      _hasStarted = true;
    } else if (!_hasStarted) {
      _hasStarted = true;
      _controller.forward(from: 0);
    }
  }

  @override
  void didUpdateWidget(covariant AppMotionReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.duration != widget.duration) {
      _controller.duration = AppMotion.duration(context, widget.duration);
    }
    if (oldWidget.beginScale != widget.beginScale) {
      _scale = Tween<double>(
        begin: widget.beginScale,
        end: 1.0,
      ).animate(_curved);
    }
  }

  @override
  void dispose() {
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Keep the same element tree when motion preferences change.
    return FadeTransition(
      opacity: _curved,
      // Keep controls usable during the brief opening fade.
      alwaysIncludeSemantics: true,
      child: ScaleTransition(
        scale: _scale,
        child: RepaintBoundary(child: widget.child),
      ),
    );
  }
}

/// Incoming-only compositor reveal for switching library and settings sections
/// without keeping heavy outgoing grids mounted side by side.
class AppSectionReveal extends StatefulWidget {
  const AppSectionReveal({
    super.key,
    required this.child,
    this.duration = AppMotion.stage,
    this.beginOffset = const Offset(0, 0.015),
  });

  final Widget child;
  final Duration duration;
  final Offset beginOffset;

  @override
  State<AppSectionReveal> createState() => _AppSectionRevealState();
}

class _AppSectionRevealState extends State<AppSectionReveal>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _controller,
    curve: AppMotion.enter,
  );
  late Animation<Offset> _slide = Tween<Offset>(
    begin: widget.beginOffset,
    end: Offset.zero,
  ).animate(_curved);
  bool _hasStarted = false;
  bool _skipMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _skipMotion = AppMotion.lowPower(context);
    _controller.duration = AppMotion.duration(context, widget.duration);

    if (_skipMotion) {
      _controller.stop();
      _controller.value = 1;
      _hasStarted = true;
    } else if (!_hasStarted) {
      _hasStarted = true;
      _controller.forward(from: 0);
    }
  }

  @override
  void didUpdateWidget(covariant AppSectionReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.duration != widget.duration) {
      _controller.duration = AppMotion.duration(context, widget.duration);
    }
    if (oldWidget.beginOffset != widget.beginOffset) {
      _slide = Tween<Offset>(
        begin: widget.beginOffset,
        end: Offset.zero,
      ).animate(_curved);
    }
  }

  @override
  void dispose() {
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Keep the same element tree when motion preferences change.
    return FadeTransition(
      opacity: _curved,
      alwaysIncludeSemantics: true,
      child: SlideTransition(
        position: _slide,
        child: RepaintBoundary(child: widget.child),
      ),
    );
  }
}

/// Opens a modal dialog with the app's morph presentation.
///
/// The surface grows out of [anchor] — the global-coordinates origin of the
/// widget that triggered the dialog — with a compositor-driven fade and scale.
/// When [anchor] is omitted the surface scales up from its own center.
Future<T?> showMorphDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  Offset? anchor,
  bool barrierDismissible = true,
  Color barrierColor = Colors.black54,
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierColor: barrierColor,
    barrierLabel:
        Localizations.of<MaterialLocalizations>(
          context,
          MaterialLocalizations,
        )?.modalBarrierDismissLabel ??
        'Close dialog',
    transitionDuration: AppMotion.lowPower(context)
        ? Duration.zero
        : AppMotion.scaled(context, AppMotion.spatialFast),
    pageBuilder: (context, animation, secondaryAnimation) => builder(context),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      return _MorphDialogTransition(
        animation: animation,
        anchor: anchor,
        child: child,
      );
    },
  );
}

class _MorphDialogTransition extends StatefulWidget {
  const _MorphDialogTransition({
    required this.animation,
    required this.anchor,
    required this.child,
  });

  final Animation<double> animation;
  final Offset? anchor;
  final Widget child;

  @override
  State<_MorphDialogTransition> createState() => _MorphDialogTransitionState();
}

class _MorphDialogTransitionState extends State<_MorphDialogTransition> {
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: widget.animation,
    curve: AppMotion.enter,
    reverseCurve: AppMotion.exit,
  );
  late final CurvedAnimation _fadeCurved = CurvedAnimation(
    parent: widget.animation,
    curve: const Interval(0.0, 0.45, curve: Curves.easeOut),
    reverseCurve: const Interval(0.45, 1.0, curve: Curves.easeIn),
  );
  late final Animation<double> _scale = Tween<double>(
    begin: AppMotion.dialogMorphBeginScale,
    end: 1.0,
  ).animate(_curved);

  @override
  void dispose() {
    _fadeCurved.dispose();
    _curved.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    var alignment = Alignment.center;
    final anchor = widget.anchor;
    if (anchor != null) {
      final size = MediaQuery.sizeOf(context);
      if (size.width > 0 && size.height > 0) {
        alignment = Alignment(
          ((anchor.dx / size.width) * 2.0 - 1.0).clamp(-1.0, 1.0),
          ((anchor.dy / size.height) * 2.0 - 1.0).clamp(-1.0, 1.0),
        );
      }
    }

    return FadeTransition(
      opacity: _fadeCurved,
      alwaysIncludeSemantics: true,
      child: ScaleTransition(
        scale: _scale,
        alignment: alignment,
        child: RepaintBoundary(child: widget.child),
      ),
    );
  }
}
