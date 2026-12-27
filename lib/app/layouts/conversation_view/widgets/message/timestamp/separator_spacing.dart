import 'package:flutter/material.dart';

/// Shared breathing room for date/time and transport section labels.
const timelineSeparatorPadding = EdgeInsets.all(14.0);

/// Adjacent headers share one gap instead of stacking two outer paddings.
EdgeInsets timelineSeparatorInsets({bool followsSeparator = false}) =>
    followsSeparator ? timelineSeparatorPadding.copyWith(top: 0) : timelineSeparatorPadding;

TextStyle timelineSeparatorTextStyle(BuildContext context, {required bool hasBackground}) {
  final theme = Theme.of(context);
  return theme.textTheme.labelSmall!.copyWith(
    color: hasBackground ? theme.colorScheme.onSurfaceVariant : theme.colorScheme.outline,
    fontWeight: FontWeight.normal,
  );
}
