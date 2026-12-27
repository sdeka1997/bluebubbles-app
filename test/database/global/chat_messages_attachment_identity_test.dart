import 'package:bluebubbles/database/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
