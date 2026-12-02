import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:flutter/services.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

class _Headless implements MethodChannelServiceDelegate {
  @override
  bool get headless => true;
  @override
  bool get shouldIgnoreMessage => false;
  @override
  bool isRunning = false;
  @override
  Uint8List? previousArt;
}

class _Notices extends NotificationsService {
  int failures = 0;
  int cleared = 0;
  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async {
    failures++;
  }

  @override
  Future<void> clearFailedToSend(int chatId) async {
    cleared++;
  }
}

class _Background extends LifecycleService {
  @override
  bool get isAlive => false;
}

void main() {
  storeTests((fixture) {
    late IncomingMessageHandler incoming;
    late OutgoingMessageHandler outgoing;
    late _Notices notices;
    late Chat chat;
    setUp(() async {
      isIsolateOverride = true;
      incoming = IncomingMessageHandler();
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      GetIt.I.registerSingleton<IncomingMessageHandler>(incoming);
      outgoing = OutgoingMessageHandler();
      notices = _Notices();
      GetIt.I.registerSingleton<NotificationsService>(notices);
      GetIt.I.registerSingleton<LifecycleService>(_Background());
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
      final handle = await fixture().handle('sequence@example.com');
      chat = await fixture().chat('iMessage;-;sequence@example.com', handles: [handle]);
      await fixture().db.write(
        (tx) => tx.execute('UPDATE chats SET group_id = ? WHERE id = ?', ['test-group', chat.id]),
      );
    });
    tearDown(() async {
      incoming.dispose();
      await GetIt.I.unregister<IncomingMessageHandler>();
      isIsolateOverride = false;
      await GetIt.I.unregister<NotificationsService>();
      await GetIt.I.unregister<LifecycleService>();
      await GetIt.I.unregister<ChatsService>();
    });

    for (final importFirst in [false, true]) {
      for (final linked in [false, true]) {
        test('separate delivered row importFirst=$importFirst; late confirmation linked=$linked', () async {
          final pending = await fixture().message('temp-sequence', chat, t0, text: 'repeat');
          // Independent import has the server GUID but no temp-to-real mapping.
          Future<Message> importDelivered() =>
              fixture().message('real-sequence', chat, t0, text: 'repeat', deliveredMs: t0 + 1);
          Message? imported;
          if (importFirst) imported = await importDelivered();
          final failed = await outgoing.debugFinalizeOutgoingFailure(
            chat,
            pending,
            pending.guid!,
            Exception('late transport abort'),
          );
          expect(failed.error, isNot(0));
          expect(notices.failures, 1);
          final delivered = imported ?? await importDelivered();
          expect(delivered.id, isNot(pending.id));
          expect((await fixture().store.allMessageIds()).length, 2);

          expect(
            await MethodChannelHandlers(_Headless()).handle(const MethodCall('new-message'), {
              ...delivered.toMap(),
              'chats': [],
              'tempGuid': linked ? pending.guid : null,
            }),
            isTrue,
          );
          // Matching text/time is deliberately NOT identity. Only the server's
          // explicit tempGuid authorizes deleting the failed local row.
          expect(await fixture().store.messageByGuid(pending.guid!), linked ? isNull : isNotNull);
          expect((await fixture().store.allMessageIds()).length, linked ? 1 : 2);
          expect((await fixture().store.messageByGuid(delivered.guid!))!.dateDelivered, isNotNull);
          expect(notices.cleared, linked ? 1 : 0);
        });
      }
    }
  });
}
