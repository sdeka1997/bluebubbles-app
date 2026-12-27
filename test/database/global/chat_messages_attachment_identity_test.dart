import 'package:bluebubbles/database/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final removed in ['native-a', 'native-b']) {
    test('shared viewer assets retain the surviving message context after removing $removed', () {
      final cache = ChatMessages();
      Message parent(String guid) {
        final m = Message(guid: guid);
        for (final key in ['shared-0', 'shared-1']) {
          m.dbAttachments.add(Attachment(guid: key, mimeType: 'image/jpeg')..message.target = m);
        }
        return m;
      }
      cache.addMessages([parent('native-a'), parent('native-b')]);
      expect(cache.attachments, hasLength(2), reason: 'the actual full-screen viewer source has one entry per asset');
      cache.removeMessage(removed);
      final surviving = removed == 'native-a' ? 'native-b' : 'native-a';
      expect(cache.attachments.map((a) => a.guid), unorderedEquals(['shared-0', 'shared-1']));
      expect(cache.attachments.every((a) => a.message.target?.guid == surviving), isTrue);
      cache.updateExisting(Message(guid: surviving));
      expect(cache.attachments, isEmpty, reason: 'the last authoritative owner can release its links');
    });
  }

  test('parent promotion removes old indexed keys while preserving a separate identical-looking selection', () {
    final cache = ChatMessages();
    final first = Attachment(guid: 'temp-photo-0', transferName: 'photo.jpg', mimeType: 'image/jpeg');
    final second = Attachment(guid: 'temp-photo-1', transferName: 'photo.jpg', mimeType: 'image/jpeg');
    final pending = Message(guid: 'temp-parent')..dbAttachments.addAll([first, second]);
    final separate = Attachment(guid: 'separate-photo', transferName: 'photo.jpg', mimeType: 'image/jpeg');
    cache.addMessages([pending, Message(guid: 'separate-parent')..dbAttachments.add(separate)]);
    // AttachmentState changes these objects before the accepted parent arrives.
    first.guid = 'native-photo-0';
    second.guid = 'native-photo-1';
    final accepted = Message(guid: 'native-parent')
      ..dbAttachments.addAll([
        Attachment(guid: 'native-photo-0', transferName: 'photo.jpg', mimeType: 'image/jpeg'),
        Attachment(guid: 'native-photo-1', transferName: 'photo.jpg', mimeType: 'image/jpeg'),
      ]);
    cache.updateExisting(accepted, oldGuid: 'temp-parent');
    expect(
      cache.attachments.map((a) => a.guid),
      unorderedEquals(['native-photo-0', 'native-photo-1', 'separate-photo']),
    );
    expect(cache.getAttachment('temp-photo-0'), isNull);
    expect(cache.getAttachment('temp-photo-1'), isNull);
    cache.removeMessage('native-parent');
    expect(cache.attachments.map((a) => a.guid), ['separate-photo']);
    expect(cache.getMessage('separate-parent'), isNotNull);
    cache.flush();
    expect(cache.attachments, isEmpty);
    cache.addMessages([accepted]);
    expect(cache.attachments.map((a) => a.guid), ['native-photo-0', 'native-photo-1']);
  });
}
