import 'package:flutter/material.dart';

/// Centralizes all animation configuration for the message list.
/// This makes animation timing and curves easy to tune without touching the orchestrator logic.
class MessageListAnimationConfig {
  /// Duration for the persistent message-row slide + size transition.
  static const Duration insertionDuration = Duration(milliseconds: 475);

  /// Curve for insertion slide animation
  static const Curve insertionSlideCurve = Curves.easeOut;

  /// Curve for insertion size animation
  static const Curve insertionSizeCurve = Curves.easeOut;

  /// Size transition start ratio (messages start at 30% height)
  static const double sizeTransitionStartRatio = 0.3;

  /// Slide transition start offset (messages slide up from bottom)
  static const Offset slideStartOffset = Offset(0.0, 1.0);

  /// Size transition axis alignment (-1.0 = top aligned, 1.0 = bottom aligned)
  static const double sizeTransitionAxisAlignment = -1.0;
}
