import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/scheduler.dart';

/// Desktop-tuned [ScrollBehavior] for Mpvson.
///
/// Removes unnecessary Android stretch/glow overscroll shaders on desktop
/// platforms while supporting mouse, touch, trackpad, and stylus devices.
class AppScrollBehavior extends MaterialScrollBehavior {
  const AppScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const <PointerDeviceKind>{
    PointerDeviceKind.touch,
    PointerDeviceKind.mouse,
    PointerDeviceKind.trackpad,
    PointerDeviceKind.stylus,
  };

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.linux)) {
      return child;
    }
    return super.buildOverscrollIndicator(context, child, details);
  }
}

/// A [ScrollController] that interpolates discrete desktop mouse-wheel notches
/// on every vsync frame (60Hz / 120Hz / 144Hz / 240Hz+) while preserving
/// instant 1:1 trackpad, scrollbar drag, touch drag, and keyboard scrolling.
class SmoothScrollController extends ScrollController {
  SmoothScrollController({
    super.initialScrollOffset = 0.0,
    super.keepScrollOffset = true,
    super.debugLabel,
    super.onAttach,
    super.onDetach,
  });

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _SmoothScrollPosition(
      physics: physics,
      context: context,
      initialPixels: initialScrollOffset,
      keepScrollOffset: keepScrollOffset,
      oldPosition: oldPosition,
      debugLabel: debugLabel,
    );
  }
}

/// Owns a [SmoothScrollController] for stateless scrollable views and disposes
/// it automatically when removed from the tree.
class SmoothScrollBuilder extends StatefulWidget {
  const SmoothScrollBuilder({
    super.key,
    required this.builder,
    this.debugLabel,
  });

  final Widget Function(
    BuildContext context,
    SmoothScrollController controller,
  )
  builder;
  final String? debugLabel;

  @override
  State<SmoothScrollBuilder> createState() => _SmoothScrollBuilderState();
}

class _SmoothScrollBuilderState extends State<SmoothScrollBuilder> {
  late final SmoothScrollController _controller = SmoothScrollController(
    debugLabel: widget.debugLabel,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _controller);
}

class _SmoothScrollPosition extends ScrollPositionWithSingleContext {
  _SmoothScrollPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  /// Exponential decay time constant in seconds.
  ///
  /// 48 ms reaches ~95% of a notch in ~140 ms and settles cleanly within
  /// ~220 ms, yielding ~20-25 smooth vsync frames per notch at 144Hz without
  /// feeling sluggish or mushy.
  static const double _wheelTimeConstantSeconds = 0.048;

  /// Remaining distance threshold (in logical pixels) at which the wheel
  /// animation snaps to the exact target and stops ticking.
  static const double _wheelSettleEpsilon = 0.5;

  /// Deltas smaller than this are treated as high-frequency precision trackpad
  /// events and applied 1:1 immediately with zero added smoothing.
  static const double _minSmoothDelta = 12.0;

  Ticker? _wheelTicker;
  bool _wheelActive = false;
  bool _startingWheel = false;
  double _wheelTargetPixels = 0.0;
  Duration? _lastTickElapsed;

  bool get _isReducedMotion {
    final notificationCtx = context.notificationContext;
    if (notificationCtx != null &&
        (MediaQuery.maybeDisableAnimationsOf(notificationCtx) ?? false)) {
      return true;
    }
    return WidgetsBinding
        .instance
        .platformDispatcher
        .accessibilityFeatures
        .disableAnimations;
  }

  @override
  void pointerScroll(double delta) {
    if (delta == 0.0) {
      _cancelWheelAnimation(notifyEnd: true);
      super.pointerScroll(0.0);
      return;
    }

    if (!hasContentDimensions ||
        _isReducedMotion ||
        delta.abs() < _minSmoothDelta) {
      _cancelWheelAnimation(notifyEnd: true);
      super.pointerScroll(delta);
      return;
    }

    // Reversing wheel direction mid-flight resets the target from the live
    // scroll offset so direction changes feel instantaneous.
    final sameDirection =
        _wheelActive && (_wheelTargetPixels - pixels).sign == delta.sign;
    final base = sameDirection ? _wheelTargetPixels : pixels;
    final nextTarget = (base + delta).clamp(minScrollExtent, maxScrollExtent);

    if ((nextTarget - pixels).abs() < 0.25) {
      if (_wheelActive) _finishWheelAnimation();
      return;
    }

    _wheelTargetPixels = nextTarget;
    updateUserScrollDirection(
      -delta > 0.0 ? ScrollDirection.forward : ScrollDirection.reverse,
    );

    if (!_wheelActive) {
      _startingWheel = true;
      try {
        goIdle();
      } finally {
        _startingWheel = false;
      }
      _wheelActive = true;
      _lastTickElapsed = null;
      isScrollingNotifier.value = true;
      didStartScroll();
      _wheelTicker ??= context.vsync.createTicker(_onWheelTick);
      if (!_wheelTicker!.isActive) {
        _wheelTicker!.start();
      }
    }
  }

  void _onWheelTick(Duration elapsed) {
    if (!_wheelActive || !hasContentDimensions) {
      _cancelWheelAnimation(notifyEnd: true);
      return;
    }

    // First tick advances immediately using a nominal 120Hz step so frame 1
    // responds without a zero-delta stall; subsequent ticks use exact vsync dt.
    final dt = _lastTickElapsed == null
        ? (1.0 / 120.0)
        : ((elapsed - _lastTickElapsed!).inMicroseconds / 1000000.0).clamp(
            0.001,
            0.05,
          );
    _lastTickElapsed = elapsed;

    final target = _wheelTargetPixels.clamp(minScrollExtent, maxScrollExtent);
    final remaining = target - pixels;
    if (remaining.abs() <= _wheelSettleEpsilon) {
      final oldPixels = pixels;
      forcePixels(target);
      if (pixels != oldPixels) {
        didUpdateScrollPositionBy(pixels - oldPixels);
      }
      _finishWheelAnimation();
      return;
    }

    final factor = 1.0 - math.exp(-dt / _wheelTimeConstantSeconds);
    final next = (pixels + remaining * factor).clamp(
      minScrollExtent,
      maxScrollExtent,
    );
    final oldPixels = pixels;
    forcePixels(next);
    if (pixels != oldPixels) {
      didUpdateScrollPositionBy(pixels - oldPixels);
    }

    if ((target - pixels).abs() <= _wheelSettleEpsilon || pixels == oldPixels) {
      if (pixels != target) {
        final beforeSnap = pixels;
        forcePixels(target);
        if (pixels != beforeSnap) {
          didUpdateScrollPositionBy(pixels - beforeSnap);
        }
      }
      _finishWheelAnimation();
    }
  }

  void _finishWheelAnimation() {
    _wheelTicker?.stop();
    if (!_wheelActive) return;
    _wheelActive = false;
    _lastTickElapsed = null;
    didEndScroll();
    isScrollingNotifier.value = false;
    goBallistic(0.0);
  }

  void _cancelWheelAnimation({required bool notifyEnd}) {
    _wheelTicker?.stop();
    if (!_wheelActive) return;
    _wheelActive = false;
    _lastTickElapsed = null;
    if (notifyEnd) {
      didEndScroll();
      isScrollingNotifier.value = false;
    }
  }

  @override
  void beginActivity(ScrollActivity? newActivity) {
    if (!_startingWheel && _wheelActive) {
      _cancelWheelAnimation(notifyEnd: false);
    }
    super.beginActivity(newActivity);
  }

  @override
  void jumpTo(double value) {
    if (_wheelActive) {
      _cancelWheelAnimation(notifyEnd: true);
    }
    super.jumpTo(value);
  }

  @override
  Future<void> animateTo(
    double to, {
    required Duration duration,
    required Curve curve,
  }) {
    if (_wheelActive) {
      _cancelWheelAnimation(notifyEnd: false);
    }
    return super.animateTo(to, duration: duration, curve: curve);
  }

  @override
  void dispose() {
    _wheelTicker?.dispose();
    _wheelTicker = null;
    _wheelActive = false;
    super.dispose();
  }
}
