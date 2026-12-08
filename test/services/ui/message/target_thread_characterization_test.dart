// Regresses the characterized thread-only boundary, NOT the phone's arrival history.
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:get_it/get_it.dart';

void main() {
  test('thread-only original accepts status and edit updates without timeline insertion', () {
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    addTearDown(() => GetIt.I.unregister<BaseLogger>());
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
    expect(state.message.isSent, isTrue);
    expect(state.dateEdited.value, accepted.dateEdited);
    expect(state.message.text, 'redacted edit');
    expect(service.messageStates.length, 1);
    expect(service.messageStates['parent'], same(state));
  });
}
