import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:characters/characters.dart';

/// Android incoming-notification policy, not an Android platform limit.
/// Only loaded text reaction targets are formatted; all wording and fallbacks
/// remain owned by the shared formatter.
String androidNotificationText(Message message) =>
    message.getNotificationText(formatReactionQuote: _formatReactionQuote);

String _formatReactionQuote(String quote) {
  final normalized = quote.replaceAll(RegExp(r'\s+', unicode: true), ' ').trim();
  final graphemes = normalized.characters;
  if (graphemes.length <= 80) return normalized;
  return '${graphemes.take(80)}…';
}
