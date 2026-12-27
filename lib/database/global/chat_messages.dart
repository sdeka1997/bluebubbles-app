import 'package:bluebubbles/database/models.dart';

class ChatMessages {
  final Map<String, Message> _messages = {};
  final Map<String, Message> _reactions = {};
  final Map<String, Attachment> _attachments = {};
  // Retain the indexed keys independently of mutable Attachment.guid values:
  // transfer-state promotion can change those objects before parent publication.
  final Map<String, Map<String, Attachment>> _attachmentsByMessage = {};
  final Map<String, Set<String>> _attachmentOwners = {};
  final Map<String, Map<String, Message>> _threads = {};
  final Map<String, Map<String, Message>> _edits = {};

  bool get isEmpty => _messages.isEmpty;
  bool get isNotEmpty => _messages.isNotEmpty;
  List<Message> get messages => _messages.values.toList();
  List<Message> get reactions => _reactions.values.toList();
  List<Attachment> get attachments => _attachments.values.toList();
  Iterable<Message> repliesTo(String parentGuid) =>
      (_threads[parentGuid]?.values ?? const <Message>[]).where((message) => message.guid != parentGuid);
  List<Message> threads(String originatorGuid, int originatorPart, {bool returnOriginator = true}) =>
      _threads[originatorGuid]
          ?.values
          .where((e) =>
              (e.normalizedThreadPart == originatorPart && e.guid != originatorGuid) ||
              (returnOriginator ? e.guid == originatorGuid : false))
          .toList() ??
      [];

  void addMessages(List<Message> __messages) {
    for (Message m in __messages) {
      if (m.associatedMessageGuid != null) {
        // add reactions
        _reactions[m.guid!] = m;
      } else {
        // add regular texts
        _messages[m.guid!] = m;
      }
      if (m.threadOriginatorGuid != null && !m.guid!.startsWith("temp") && m.associatedMessageGuid == null) {
        // add threaded messages
        _threads[m.threadOriginatorGuid!] ??= {};
        _threads[m.threadOriginatorGuid]![m.guid!] = m;
      }
      if (_threads.keys.contains(m.guid)) {
        // add thread 'originator'
        _threads[m.guid]![m.guid!] = m;
      }
      _replaceAttachments(m);
    }
  }

  /// Association recovery removes timeline ownership, not replies referencing
  /// this parent from the former conversation.
  void removeTimelineMessage(String guid) {
    _messages.remove(guid);
  }

  void removeMessage(String guid) {
    _forgetAttachments(guid);
    _messages.remove(guid);
    _reactions.remove(guid);
    final result = _threads.remove(guid);
    if (result == null) {
      for (Map element in _threads.values) {
        element.remove(guid);
      }
    }
    final result2 = _edits.remove(guid);
    if (result2 == null) {
      for (Map element in _edits.values) {
        element.remove(guid);
      }
    }
  }

  void removeAttachments(Iterable<String> guids) {
    for (String s in guids) {
      _attachments.remove(s);
      for (final parent in _attachmentOwners.remove(s) ?? const <String>{}) {
        final indexed = _attachmentsByMessage[parent];
        indexed?.remove(s);
        if (indexed?.isEmpty == true) _attachmentsByMessage.remove(parent);
      }
    }
  }

  void _forgetAttachments(String messageGuid) {
    for (final key in (_attachmentsByMessage.remove(messageGuid) ?? const <String, Attachment>{}).keys) {
      final owners = _attachmentOwners[key]!;
      owners.remove(messageGuid);
      if (owners.isEmpty) {
        _attachmentOwners.remove(key);
        _attachments.remove(key);
      } else {
        // Keep a real surviving message context, not a DTO owned by the row
        // just removed. Asset identity remains a single viewer entry.
        _attachments[key] = _attachmentsByMessage[owners.first]![key]!;
      }
    }
  }

  void _replaceAttachments(Message message, {String? oldGuid}) {
    if (oldGuid != null && oldGuid != message.guid) _forgetAttachments(oldGuid);
    _forgetAttachments(message.guid!);
    final indexed = _attachmentsByMessage[message.guid!] = {
      for (final attachment in message.dbAttachments) attachment.guid!: attachment,
    };
    for (final key in indexed.keys) {
      _attachmentOwners.putIfAbsent(key, () => <String>{}).add(message.guid!);
    }
    _attachments.addAll(indexed);
  }

  void addThreadOriginator(Message m) {
    _threads[m.guid!] ??= {};
    _threads[m.guid]![m.guid!] = m;
  }

  Message? getMessage(String guid) {
    return _messages[guid] ?? _reactions[guid];
  }

  /// Existing owners only: looking up an update must not load a timeline row.
  List<Message> existingMessages(String guid) => <Message>[
        if (_messages[guid] != null) _messages[guid]!,
        if (_reactions[guid] != null) _reactions[guid]!,
        for (final thread in _threads.values)
          if (thread[guid] != null) thread[guid]!,
      ];

  /// Replace references without deleting a parent's replies or changing filing.
  void updateExisting(Message message, {String? oldGuid}) {
    final keys = {message.guid!, ?oldGuid};
    void replace(Map<String, Message> map) {
      if (!keys.any(map.containsKey)) return;
      for (final key in keys) {
        map.remove(key);
      }
      map[message.guid!] = message;
    }

    replace(_messages);
    replace(_reactions);
    for (final thread in _threads.values) {
      replace(thread);
    }
    if (oldGuid != null && oldGuid != message.guid && _threads.containsKey(oldGuid)) {
      final replies = _threads.remove(oldGuid)!;
      final destination = _threads[message.guid!] ??= {};
      for (final entry in replies.entries) {
        final reply = entry.value;
        if (reply.threadOriginatorGuid == oldGuid) reply.threadOriginatorGuid = message.guid;
        final accepted = destination[entry.key];
        if (accepted == null) {
          destination[entry.key] = reply;
        } else if (!identical(accepted, reply)) {
          // Both buckets can contain the same reply. Reconcile rather than
          // letting a sparse old-alias copy overwrite accepted evidence.
          Message.merge(accepted, reply);
        }
      }
    }
    _replaceAttachments(message, oldGuid: oldGuid);
  }

  Attachment? getAttachment(String guid) {
    return _attachments[guid];
  }

  // It isn't guaranteed that the thread originator will be in the regular
  // messages list, in case it is much older than the currently loaded messages.
  // Prefer to use this method to find originator.
  /// Existing thread-only parent, without populating a cache or copying replies.
  Message? peekThreadOriginator(String guid) => _threads[guid]?[guid];

  Message? getThreadOriginator(String guid) {
    final fromOriginatorList = _threads[guid]?[guid];
    if (fromOriginatorList == null) {
      final message = getMessage(guid);
      if (message != null) addThreadOriginator(message);
      return message;
    } else {
      return fromOriginatorList;
    }
  }

  Message? getPreviousReply(String threadGuid, int threadPart, String messageGuid) {
    final thread = threads(threadGuid, threadPart)..sort((a, b) => Message.sort(a, b, descending: false));
    final index = thread.indexWhere((element) => element.guid == messageGuid);
    if (index > 0) {
      return thread[index - 1];
    }
    return null;
  }

  void flush() {
    _messages.clear();
    _reactions.clear();
    _attachments.clear();
    _attachmentsByMessage.clear();
    _attachmentOwners.clear();
    _threads.clear();
    _edits.clear();
  }
}
