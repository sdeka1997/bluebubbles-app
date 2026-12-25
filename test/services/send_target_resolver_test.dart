import 'package:bluebubbles/services/backend/send_target_resolver.dart';
import 'package:bluebubbles/helpers/types/classes/chat_service_type.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a new 1:1 iMessage chat carries what the Mac needs to open it', () {
    final chat = SendTargetResolver.newDirectChat('+15550000001', ChatServiceType.iMessage);
    expect(chat.guid, 'iMessage;-;+15550000001');
    expect(chat.service.isIMessageService, isTrue);
    expect(chat.isGroup, isFalse);
  });

  test('a new 1:1 text chat preserves the selected service', () {
    final chat = SendTargetResolver.newDirectChat('+155****0001', ChatServiceType.sms);
    expect(chat.guid, 'SMS;-;+155****0001');
    expect(chat.service.isIMessageService, isFalse);
    expect(chat.isGroup, isFalse);
  });

  test('a provisional new group preserves all recipients and service', () {
    final chat = SendTargetResolver.newGroupChat(
      ['+155****0001', 'a@example.com'],
      ChatServiceType.iMessage,
    );
    expect(chat.guid, startsWith('new-group;-;'));
    expect(chat.service.isIMessageService, isTrue);
    expect(chat.isGroup, isTrue);
    expect(chat.participants.map((person) => person.address), containsAll(['+155****0001', 'a@example.com']));
  });
}
