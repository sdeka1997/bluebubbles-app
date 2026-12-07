import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/backend/notifications/android_reaction_quote.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

Message reaction(Message? target, {String type = 'love'}) => Message(
  isFromMe: false,
  associatedMessageGuid: 'target',
  associatedMessageType: type,
  text: 'Loved “unloaded target”',
)..reactionTarget.target = target;

void main() {
  setUpAll(() => GetIt.I.registerSingleton<BaseLogger>(BaseLogger()));
  tearDownAll(() => GetIt.I.reset());

  test('normalizes only the quoted target and retains wording and actor', () {
    final message = reaction(Message(text: '  first\n\n second\t third  '));
    expect(androidNotificationText(message), 'Someone loved “first second third”');
    expect(message.getNotificationText(), 'Someone loved “  first\n\n second\t third  ”');
  });

  test('short and exactly 80 grapheme quotes are unchanged', () {
    for (final text in ['hello', List.filled(80, 'a').join()]) {
      final message = reaction(Message(text: text));
      expect(androidNotificationText(message), message.getNotificationText());
    }
  });

  test('caps at 80 graphemes without splitting emoji or combining marks', () {
    for (final cluster in ['a', '😀', '👨‍👩‍👧‍👦', '👍🏽', '🇺🇸', 'e\u0301']) {
      final prefix = List.filled(80, cluster).join();
      final message = reaction(Message(text: '${prefix}z'));
      expect(androidNotificationText(message), 'Someone loved “$prefix…”');
    }
  });

  test('subject and paragraphs share the quote budget', () {
    final message = reaction(Message(subject: 'Title', text: 'one\r\n\ttwo\u2028three'));
    expect(androidNotificationText(message), 'Someone loved “Title one two three”');
  });

  test('ordinary messages stay byte unchanged including long paragraphs', () {
    final message = Message(isFromMe: false, text: '  hello\n\n${List.filled(100, '😀').join()}  ');
    expect(androidNotificationText(message), message.getNotificationText());
  });

  test('preserves removals and custom reaction wording', () {
    for (final type in ['-love', '😀', '-😀']) {
      final message = reaction(Message(text: 'short'), type: type);
      expect(androidNotificationText(message), message.getNotificationText());
    }
  });

  test('Invisible Ink, attachment and unloaded fallbacks stay unchanged', () {
    final targets = <Message?>[
      Message(text: 'secret', expressiveSendStyleId: 'com.apple.MobileSMS.expressivesend.invisibleink'),
      Message(hasAttachments: true)..dbAttachments.add(Attachment(mimeType: 'image/jpeg')),
      null,
    ];
    for (final target in targets) {
      final message = reaction(target);
      expect(androidNotificationText(message), message.getNotificationText());
      expect(androidNotificationText(message), isNot(contains('secret')));
    }
  });
}
