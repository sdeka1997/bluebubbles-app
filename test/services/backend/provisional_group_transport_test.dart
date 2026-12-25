import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/types/classes/chat_service_type.dart';
import 'package:bluebubbles/services/backend/send_target_resolver.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

void main() {
  late OutgoingMessageHandler handler;

  setUp(() {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    handler = OutgoingMessageHandler();
  });

  tearDown(GetIt.I.reset);

  test('provisional group attachment forces Private API when globally enabled', () {
    SettingsSvc.settings.enablePrivateAPI.value = true;
    SettingsSvc.settings.privateAPIAttachmentSend.value = false;
    final chat = SendTargetResolver.newGroupChat(
      ['alice@example.test', 'bob@example.test'],
      ChatServiceType.iMessage,
    );

    expect(
      handler.debugResolveMethod(Message(), chat: chat, forAttachment: true),
      'private-api',
    );
  });

  test('provisional group attachment fails closed when Private API is disabled', () {
    SettingsSvc.settings.enablePrivateAPI.value = false;
    final chat = SendTargetResolver.newGroupChat(
      ['alice@example.test', 'bob@example.test'],
      ChatServiceType.iMessage,
    );

    expect(
      () => handler.debugResolveMethod(Message(), chat: chat, forAttachment: true),
      throwsStateError,
    );
  });

  test('ordinary attachment keeps the configured AppleScript default', () {
    SettingsSvc.settings.enablePrivateAPI.value = true;
    SettingsSvc.settings.privateAPIAttachmentSend.value = false;
    final chat = SendTargetResolver.newDirectChat('alice@example.test', ChatServiceType.iMessage);

    expect(
      handler.debugResolveMethod(Message(), chat: chat, forAttachment: true),
      'apple-script',
    );
  });
}
