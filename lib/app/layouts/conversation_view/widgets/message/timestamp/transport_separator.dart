import 'package:bluebubbles/database/models.dart';
import 'package:flutter/material.dart';

import 'separator_spacing.dart';

class TransportSeparator extends StatelessWidget {
  const TransportSeparator({super.key, required this.service, required this.olderService, this.startsHistory = false});
  final String? service;
  final String? olderService;
  final bool startsHistory;

  /// A group event does not split a run of transport evidence. An ordinary
  /// message with unknown transport does: never guess across that gap.
  static Message? olderTimelineMessage(List<Message> newestFirst, int index) {
    for (var i = index + 1; i < newestFirst.length; i++) {
      final entry = newestFirst[i];
      if (!entry.isGroupEvent) return entry;
    }
    return null;
  }

  static String? _label(String? value) => switch (value?.trim().toUpperCase()) {
    'IMESSAGE' => 'iMessage',
    'SMS' => 'Text Message · SMS',
    'RCS' => 'Text Message · RCS',
    _ => null,
  };

  @override
  Widget build(BuildContext context) {
    final label = _label(service);
    final older = _label(olderService);
    if (label == null || (!startsHistory && (older == null || older == label))) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    return Padding(
      padding: timelineSeparatorPadding,
      child: Center(
        child: Text(label, style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
      ),
    );
  }
}
