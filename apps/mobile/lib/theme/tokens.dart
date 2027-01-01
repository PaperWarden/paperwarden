/// Sizes from the approved drawings.
library;

import 'package:flutter/material.dart';

/// Spacing scale, in logical pixels.
abstract final class Space {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;
  static const double xxl = 24;
  static const double xxxl = 32;
}

/// The smallest side of anything that can be tapped.
const double tapTarget = 48;

/// How long things take to move.
abstract final class Motion {
  /// A change the finger made: a tick, a button.
  static const quick = Duration(milliseconds: 160);

  /// Something arriving: a screen, a sheet.
  static const arrive = Duration(milliseconds: 260);

  /// The jacket closing over a paper, the one slow movement.
  static const close = Duration(milliseconds: 520);

  /// [duration], or none when the system asks for less motion.
  static Duration of(BuildContext context, Duration duration) =>
      MediaQuery.disableAnimationsOf(context) ? Duration.zero : duration;
}

/// How wide [label] is on one line.
double widthOf(
  BuildContext context,
  String label,
  TextStyle? style, [
  TextScaler? scaler,
]) {
  final painter = TextPainter(
    text: TextSpan(text: label, style: style),
    textDirection: Directionality.of(context),
    textScaler: scaler ?? MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width.ceilToDouble();
}

/// Whether text is so large that what was side by side goes one under the
/// other.
bool largeText(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(16) >= 16 * 1.3;
