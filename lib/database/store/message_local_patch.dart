import 'dart:convert';

/// Local field ownership across the isolate boundary. Never carries a Message
/// snapshot, chat association, content, status, or deletion state.
class MessageLocalPatch {
  const MessageLocalPatch.metadata({Map<String, dynamic> set = const {}, List<String> remove = const []})
    : kind = 'metadata',
      values = set,
      removedKeys = remove,
      bookmark = null,
      playedAt = null;
  const MessageLocalPatch.bookmark(bool value)
    : kind = 'bookmark',
      bookmark = value,
      values = const {},
      removedKeys = const [],
      playedAt = null;
  MessageLocalPatch.played(DateTime? value)
    : kind = 'played',
      playedAt = value,
      values = const {},
      removedKeys = const [],
      bookmark = null;

  const MessageLocalPatch.effectPlayed()
    : kind = 'effectPlayed',
      values = const {},
      removedKeys = const [],
      bookmark = null,
      playedAt = null;

  final String kind;
  final Map<String, dynamic> values;
  final List<String> removedKeys;
  final bool? bookmark;
  final DateTime? playedAt;

  Map<String, dynamic> toMap() => {
    'kind': kind,
    // Snapshot JSON-owned values before an isolate startup or database lock await.
    if (kind == 'metadata') ...{'set': jsonDecode(jsonEncode(values)), 'remove': List<String>.of(removedKeys)},
    if (kind == 'bookmark') 'value': bookmark,
    if (kind == 'played') 'value': playedAt?.microsecondsSinceEpoch,
  };

  factory MessageLocalPatch.fromMap(Map<String, dynamic> map) {
    switch (map['kind']) {
      case 'metadata':
        return MessageLocalPatch.metadata(
          set: Map<String, dynamic>.from(map['set'] as Map),
          remove: List<String>.from(map['remove'] as List),
        );
      case 'effectPlayed':
        return const MessageLocalPatch.effectPlayed();
      case 'bookmark':
        return MessageLocalPatch.bookmark(map['value'] as bool);
      case 'played':
        return MessageLocalPatch.played(
          map['value'] == null ? null : DateTime.fromMicrosecondsSinceEpoch(map['value'] as int),
        );
      default:
        throw ArgumentError('Unknown local message patch');
    }
  }
}
