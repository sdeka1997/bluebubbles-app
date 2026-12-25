import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/ui/message/attachment_batch_presentation.dart';
import 'package:flutter_test/flutter_test.dart';

Message member(String batch, int index, int count, String attachment) => Message(
      guid: 'message-$index',
      isFromMe: true,
      metadata: {
        'attachmentBatch': {'id': batch, 'index': index, 'count': count},
      },
    )..dbAttachments.add(Attachment(guid: attachment, mimeType: 'image/jpeg'));

void main() {
  test('complete batch has one last-member leader and selection-ordered attachments', () {
    final first = member('batch-1', 0, 3, 'one');
    final second = member('batch-1', 1, 3, 'two');
    final last = member('batch-1', 2, 3, 'three');
    final timeline = [last, second, first];

    final presentations = AttachmentBatchPresentation.forTimeline(timeline);
    final firstView = presentations[first]!;
    final lastView = presentations[last]!;

    expect(presentations, hasLength(3));
    expect(firstView.isLeader, isFalse);
    expect(lastView.isLeader, isTrue);
    expect(lastView.members.map((message) => message.guid), ['message-0', 'message-1', 'message-2']);
    expect(lastView.attachments.map((attachment) => attachment.guid), ['one', 'two', 'three']);
  });

  test('receipt owner becomes the visible leader without changing attachment order', () {
    final first = member('batch-1', 0, 3, 'one');
    final second = member('batch-1', 1, 3, 'two');
    final last = member('batch-1', 2, 3, 'three');

    final presentations = AttachmentBatchPresentation.forTimeline(
      [last, second, first],
      ownsReceipt: (message) => identical(message, second),
    );

    expect(presentations[first]!.isLeader, isFalse);
    expect(presentations[second]!.isLeader, isTrue);
    expect(presentations[last]!.isLeader, isFalse);
    expect(presentations[second]!.attachments.map((attachment) => attachment.guid), ['one', 'two', 'three']);
  });

  test('partial, duplicate, or failed batch fails open as separate messages', () {
    final first = member('batch-1', 0, 3, 'one');
    final duplicate = member('batch-1', 0, 3, 'duplicate');
    final middle = member('batch-1', 1, 3, 'two');
    final last = member('batch-1', 2, 3, 'three');

    expect(AttachmentBatchPresentation.forTimeline([last, first]), isEmpty);
    expect(AttachmentBatchPresentation.forTimeline([last, duplicate, first]), isEmpty);
    middle.error = 4;
    expect(AttachmentBatchPresentation.forTimeline([last, middle, first]), isEmpty);
  });
}
