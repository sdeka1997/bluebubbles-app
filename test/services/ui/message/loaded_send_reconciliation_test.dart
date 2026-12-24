import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _UnusedController implements ConversationViewController {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUp(() {
    isIsolateOverride = true;
    Get.testMode = true;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<ChatsService>(ChatsService());
    GetIt.I.registerSingleton<OutgoingMessageHandler>(OutgoingMessageHandler());
  });

  tearDown(() async {
    GetIt.I<OutgoingMessageHandler>().dispose();
    await GetIt.I.unregister<OutgoingMessageHandler>();
    await GetIt.I.unregister<ChatsService>();
    await GetIt.I.unregister<SettingsService>();
    Get.reset();
    isIsolateOverride = false;
  });

  storeTests((fixture) {
    test('unknown temp send can be removed from BubbleBeam only', () async {
      final chat = await fixture().chat('iMessage;-;orphan-cleanup');
      final pending = await fixture().message('temp-orphan-cleanup', chat, t0);
      final service = MessagesService(chat.guid);
      service.init(chat, (_) {}, (_, {oldGuid}) {}, (_) {}, (_) {}, []);
      await service.loadChunk(_UnusedController());

      expect(service.canRemoveLocalOrphan(pending.guid!), isTrue);
      expect(await service.removeLocalOrphan(pending.guid!), isTrue);

      expect(await fixture().store.messageById(pending.id!), isNull);
      expect(service.messageStates.containsKey(pending.guid), isFalse);
    });

    test('local search hydration reconciles an abandoned temp send before creating state', () async {
      final chat = await fixture().chat('iMessage;-;abandoned-search');
      final pending = await fixture().message('temp-abandoned-search', chat, t0);
      final service = MessagesService(chat.guid)..chat = chat;

      await service.loadSearchChunk(pending, SearchMethod.local);

      final persisted = (await fixture().store.messageById(pending.id!))!;
      expect(persisted.sendStatus, MessageSendStatus.unknown);
      expect(service.messageStates[pending.guid]!.message.sendStatus, MessageSendStatus.unknown);
      expect(service.messageStates[pending.guid]!.isSending.value, isFalse);
    });

    test('conversation load persists an abandoned local send as unknown', () async {
      final chat = await fixture().chat('iMessage;-;abandoned');
      final pending = await fixture().message('temp-abandoned-load', chat, t0);
      final service = MessagesService(chat.guid)..chat = chat;

      expect(await service.loadChunk(_UnusedController()), isTrue);

      final persisted = (await fixture().store.messageById(pending.id!))!;
      expect(persisted.sendStatus, MessageSendStatus.unknown);
      expect(service.messageStates[pending.guid]!.message.sendStatus, MessageSendStatus.unknown);
      expect(service.messageStates[pending.guid]!.isSending.value, isFalse);
      expect(service.messageStates[pending.guid]!.hasError.value, isFalse);
    });
  });
}
