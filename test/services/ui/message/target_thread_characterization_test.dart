// Characterizes a real boundary defect, NOT the phone's arrival history.
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

void main() {
  test('thread-only original drops accepted status and edit updates at main-struct gate', () {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    addTearDown(() => GetIt.I.unregister<SettingsService>());
    final service = MessagesService('c')..chat = Chat(id: 1, guid: 'c');
    final original = Message(guid: 'parent', text: 'redacted', isFromMe: true, isSent: false);
    service.struct.addThreadOriginator(original);
    final state = MessageState(original);
    service.messageStates['parent'] = state;
    final accepted = Message(
      guid: 'parent',
      text: 'redacted edit',
      isFromMe: true,
      isSent: true,
      dateEdited: DateTime.fromMillisecondsSinceEpoch(1000),
    );
    service.updateMessage(accepted);
    expect(service.struct.getMessage('parent'), isNull);
    expect(service.struct.threads('parent', 0).single, same(original));
    expect(state.message.isSent, isFalse);
    expect(state.dateEdited.value, isNull);
    expect(state.message.text, 'redacted');
  });
}
