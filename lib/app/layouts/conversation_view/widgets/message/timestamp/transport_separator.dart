import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:flutter/material.dart';

import 'separator_spacing.dart';

class TransportSeparator extends StatelessWidget {
  const TransportSeparator({
    super.key,
    required this.service,
    required this.olderService,
    this.startsLoadedHistory = false,
  });
  final String? service;
  final String? olderService;
  final bool startsLoadedHistory;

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

  /// A label identifies the recorded transport at the beginning of the loaded
  /// window, or a recorded transition within it. It does not assert that the
  /// server's history is exhausted. Unknown real-message gaps stay unknown.
  String? get resolvedLabel {
    final label = _label(service);
    final older = _label(olderService);
    return label == null || (!startsLoadedHistory && (older == null || older == label)) ? null : label;
  }

  @override
  Widget build(BuildContext context) {
    final label = resolvedLabel;
    if (label == null) return const SizedBox.shrink();
    final hasBackground = ChatStateScope.maybeOf(context)?.hasCustomWallpaper ?? false;
    return Padding(
      padding: timelineSeparatorPadding,
      child: Center(
        child: Text(label, style: timelineSeparatorTextStyle(context, hasBackground: hasBackground)),
      ),
    );
  }
}
