import 'package:flutter/material.dart';

/// Shared breathing room for date/time and transport section labels.
const timelineSeparatorPadding = EdgeInsets.all(14.0);

TextStyle timelineSeparatorTextStyle(BuildContext context, {required bool hasBackground}) {
  final theme = Theme.of(context);
  return theme.textTheme.labelSmall!.copyWith(
    color: hasBackground ? theme.colorScheme.onSurfaceVariant : theme.colorScheme.outline,
    fontWeight: FontWeight.normal,
  );
}
