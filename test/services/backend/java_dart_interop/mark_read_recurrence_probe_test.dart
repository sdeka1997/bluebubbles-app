import 'dart:io';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/action_handler.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _Delegate implements MethodChannelServiceDelegate {
  @override
  bool get headless => true;
  @override
  bool get shouldIgnoreMessage => false;
  @override
  bool isRunning = false;
  @override
  Uint8List? previousArt;
}

void main() {
  storeTests((fixture) {
    setUp(() {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      isIsolateOverride = true;
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
    });
    tearDown(() async {
      isIsolateOverride = false;
      GetIt.I<ChatsService>().close();
      await GetIt.I.unregister<ChatsService>();
    });

    for (final reaction in [false, true]) {
      for (final serverUnreadUpdate in [false, true]) {
        test(
          '${reaction ? "reaction" : "text"}: active Mark-read after server unread update=$serverUnreadUpdate',
          () async {
            final directory = Directory.systemTemp.createTempSync('mark-read-synthetic-');
            final file = File('${directory.path}/synthetic.sqlite');
            await fixture().db.close();
            fixture().db = Db.file(file);
            fixture().store = MessagingStore(fixture().db);
            MessagingStore.use(fixture().store);
            final chat = await fixture().chat('iMessage;+;synthetic-notification', unread: false);
            final admission = await fixture().store.addMessageToChat(
              Message(
                guid: 'synthetic-incoming',
                dateCreated: ms(t0),
                isFromMe: false,
                appleChatGuid: chat.guid,
                associatedMessageGuid: reaction ? 'p:0/synthetic-base' : null,
                associatedMessageType: reaction ? 'laugh' : null,
              ),
              [],
              chat,
              Message(dateCreated: ms(0)),
              liveOriginGuid: chat.guid,
              checkForMessageText: true,
            );
            expect(admission['unreadGeneration'], isNotEmpty);
            // The displayed immutable action keeps its admitted identity. Android's
            // live trace established that its exact presentation passed validation.
            final action = {
              'chatGuid': chat.guid,
              'messageGuid': 'synthetic-incoming',
              'unreadGeneration': admission['unreadGeneration'],
              MethodChannelHandlers.activePresentationValidated: true,
            };
            if (serverUnreadUpdate) {
              await ActionHandler().handleEvent(
                'chat-read-status-changed',
                {'chatGuid': chat.guid, 'read': false},
                'SyntheticSocket',
                useQueue: false,
              );
            }
            await fixture().db.close();
            fixture().db = Db.file(file);
            fixture().store = MessagingStore(fixture().db);
            MessagingStore.use(fixture().store);
            expect((await fixture().store.chatByGuid(chat.guid))!.hasUnreadMessage, isTrue);
            var serverReads = 0;
            final result = await MethodChannelHandlers(
              _Delegate(),
              markNotificationChatRead: (_) async {
                serverReads++;
                return true;
              },
            ).handle(const MethodCall('MarkChatRead'), action);
            final authorityRows = await fixture().db.select('SELECT generation FROM live_unread_arrivals');
            expect(authorityRows, isEmpty);
            expect(
              result,
              isTrue,
              reason:
                  'a validated active presentation for a still-unread chat must remain usable after a server unread update',
            );
            expect(serverReads, 1);
            expect((await fixture().store.chatByGuid(chat.guid))!.hasUnreadMessage, isFalse);
          },
        );
      }
    }
  });
}
