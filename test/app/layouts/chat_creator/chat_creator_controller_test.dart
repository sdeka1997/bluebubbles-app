import 'package:bluebubbles/app/layouts/chat_creator/chat_creator_controller.dart';
import 'package:bluebubbles/database/io/chat.dart';
import 'package:bluebubbles/database/models.dart' show PlatformFile;
import 'package:bluebubbles/helpers/types/classes/chat_service_type.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ChatCreatorController.preferredMatch', () {
    final iMessage = Chat.fromMap({'guid': 'iMessage;-;+15550000001', 'serviceName': 'iMessage'});
    final sms = Chat.fromMap({'guid': 'SMS;-;+15550000001', 'serviceName': 'SMS'});
    final rcs = Chat.fromMap({'guid': 'any;-;+15550000001', 'serviceName': 'RCS'});

    test('prefers the chat on the chosen service', () {
      expect(ChatCreatorController.preferredMatch([sms, iMessage], ChatServiceType.iMessage), same(iMessage));
      expect(ChatCreatorController.preferredMatch([iMessage, sms], ChatServiceType.sms), same(sms));
    });

    test('treats an RCS chat as a text chat', () {
      expect(ChatCreatorController.preferredMatch([iMessage, rcs], ChatServiceType.sms), same(rcs));
    });

    test('falls back to the first match on another service', () {
      // A folded service twin can be the only thread left for the contact.
      expect(ChatCreatorController.preferredMatch([rcs], ChatServiceType.iMessage), same(rcs));
    });

    test('returns null without a match', () {
      expect(ChatCreatorController.preferredMatch(const [], ChatServiceType.iMessage), isNull);
    });
  });

  group('ChatCreatorController new-chat content', () {
    test('an attachment without text is valid initial content', () {
      expect(ChatCreatorController.hasNewChatContent(text: '', attachmentCount: 1), isTrue);
    });

    test('attachments remain queued after creation sends the text', () {
      final attachment = PlatformFile(name: 'photo.jpg', size: 1, path: '/photo.jpg');
      final pending = ChatCreatorController.pendingSendAfterNewChat(
        text: 'caption',
        attachments: [attachment],
        textSentWithCreation: true,
      );

      expect(pending, isNotNull);
      expect(pending!.text, isEmpty);
      expect(pending.attachments, [attachment]);
    });

    test('attachment-only direct and group conversations use provisional targets', () {
      expect(
        ChatCreatorController.shouldUseProvisionalTarget(text: '', attachmentCount: 1, recipientCount: 1),
        isTrue,
      );
      expect(
        ChatCreatorController.shouldUseProvisionalTarget(text: 'caption', attachmentCount: 1, recipientCount: 1),
        isFalse,
      );
      expect(
        ChatCreatorController.shouldUseProvisionalTarget(text: '', attachmentCount: 1, recipientCount: 2),
        isTrue,
      );
    });

    test('a provisional group requires globally enabled Private API before creation', () {
      expect(
        ChatCreatorController.canCreateProvisionalGroup(recipientCount: 2, privateApiEnabled: true),
        isTrue,
      );
      expect(
        ChatCreatorController.canCreateProvisionalGroup(recipientCount: 2, privateApiEnabled: false),
        isFalse,
      );
      expect(
        ChatCreatorController.canCreateProvisionalGroup(recipientCount: 1, privateApiEnabled: false),
        isTrue,
      );
    });
  });
}
