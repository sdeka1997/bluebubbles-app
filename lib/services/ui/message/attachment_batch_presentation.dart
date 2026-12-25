import 'package:bluebubbles/database/models.dart';

class AttachmentBatchInfo {
  const AttachmentBatchInfo({required this.id, required this.index, required this.count});

  final String id;
  final int index;
  final int count;

  static AttachmentBatchInfo? fromMessage(Message message) {
    final raw = message.metadata?['attachmentBatch'];
    if (raw is! Map) return null;
    final id = raw['id'];
    final index = raw['index'];
    final count = raw['count'];
    if (id is! String || id.isEmpty || index is! int || count is! int || count < 2 || index < 0 || index >= count) {
      return null;
    }
    return AttachmentBatchInfo(id: id, index: index, count: count);
  }
}

class AttachmentBatchPresentation {
  const AttachmentBatchPresentation({
    required this.isLeader,
    required this.members,
    required this.attachments,
  });

  final bool isLeader;
  final List<Message> members;
  final List<Attachment> attachments;

  static Map<Message, AttachmentBatchPresentation> forTimeline(
    List<Message> timeline, {
    bool Function(Message message)? ownsReceipt,
  }) {
    final grouped = <String, List<MapEntry<Message, AttachmentBatchInfo>>>{};
    for (final message in timeline) {
      final info = AttachmentBatchInfo.fromMessage(message);
      if (info == null) continue;
      grouped.putIfAbsent(info.id, () => []).add(MapEntry(message, info));
    }

    final presentations = Map<Message, AttachmentBatchPresentation>.identity();
    for (final entries in grouped.values) {
      final count = entries.first.value.count;
      if (entries.length != count ||
          entries.any((entry) => entry.value.count != count || entry.key.error != 0)) {
        continue;
      }

      final indexed = <int, Message>{};
      var valid = true;
      for (final entry in entries) {
        if (indexed.containsKey(entry.value.index)) {
          valid = false;
          break;
        }
        indexed[entry.value.index] = entry.key;
      }
      if (!valid || !List.generate(count, indexed.containsKey).every((present) => present)) continue;

      final members = [for (var index = 0; index < count; index++) indexed[index]!];
      final attachments = [for (final member in members) ...member.dbAttachments];
      Message? receiptOwner;
      if (ownsReceipt != null) {
        for (final member in members) {
          if (ownsReceipt(member)) receiptOwner = member;
        }
      }
      final leader = receiptOwner ?? members.last;
      for (final entry in entries) {
        presentations[entry.key] = AttachmentBatchPresentation(
          isLeader: identical(entry.key, leader),
          members: members,
          attachments: attachments,
        );
      }
    }
    return presentations;
  }
}
