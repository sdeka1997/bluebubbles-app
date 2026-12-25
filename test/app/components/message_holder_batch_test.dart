import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/message_holder.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:flutter_test/flutter_test.dart';

Attachment image(String guid) => Attachment(guid: guid, mimeType: 'image/jpeg');

void main() {
  test('batch presentation replaces member media with one ordered gallery part', () {
    final text = MessagePart(text: 'caption', part: 1);
    final raw = [
      MessagePart(attachments: [image('three')], part: 0),
      text,
    ];
    final batch = [image('one'), image('two'), image('three')];

    final presented = MessageHolder.applyAttachmentBatch(raw, batch);

    expect(presented, hasLength(2));
    expect(presented.first.attachments.map((attachment) => attachment.guid), ['one', 'two', 'three']);
    expect(presented.last, same(text));
  });

  test('ordinary message parts are unchanged without a complete batch', () {
    final raw = [
      MessagePart(attachments: [image('one')], part: 0),
    ];
    expect(MessageHolder.applyAttachmentBatch(raw, const []), same(raw));
  });
}
