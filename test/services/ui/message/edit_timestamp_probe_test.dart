import 'dart:io';

import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/misc/message_properties.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/helpers/types/extensions/extensions.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _Chats extends ChatsService {
  @override
  bool updateChat(Chat updated, {bool override = false, bool immediate = true}) => true;
}

AttributedBody body(String text) => AttributedBody(
  string: text,
  runs: [
    Run(range: [0, text.length], attributes: Attributes(messagePart: 0)),
  ],
);

Future<void> mountLabel(WidgetTester tester, ChatState chatState, MessageState bubble) => tester.pumpWidget(
  MaterialApp(
    home: Scaffold(
      body: ChatStateScope(
        chatState: chatState,
        child: MessageStateScope(
          messageState: bubble,
          child: Obx(() => MessageProperties(part: bubble.parts.single)),
        ),
      ),
    ),
  ),
);

enum _Scenario { earlierReply, laterReply, rejected, rejectedAfterNewerRevision }

void main() {
  storeTests((fixture) {
    for (final scenario in _Scenario.values) {
      testWidgets('optimistic edit: ${scenario.name}', (tester) async {
        final dir = Directory.systemTemp.createTempSync('edit-label-probe-');
        final events = EventDispatcher();
        final incoming = IncomingMessageHandler();
        isIsolateOverride = false;
        GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
        GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
        GetIt.I.registerSingleton<ChatsService>(_Chats());
        GetIt.I.registerSingleton<EventDispatcher>(events);
        GetIt.I.registerSingleton<IncomingMessageHandler>(incoming);
        addTearDown(() async {
          incoming.dispose();
          events.close();
          isIsolateOverride = false;
          await GetIt.I.unregister<HttpService>();
          await GetIt.I.unregister<IncomingMessageHandler>();
          await GetIt.I.unregister<EventDispatcher>();
          await GetIt.I.unregister<ChatsService>();
          await GetIt.I.unregister<FilesystemService>();
          await GetIt.I.unregister<SettingsService>();
          dir.deleteSync(recursive: true);
        });
        late Chat chat;
        late Message original;
        await tester.runAsync(() async {
          final handle = await fixture().handle('edit-probe@example.test');
          chat = await fixture().chat('iMessage;-;edit-probe', handles: [handle]);
          await fixture().db.write(
            (tx) => tx.execute('UPDATE chats SET group_id = ? WHERE id = ?', ['edit-probe', chat.id]),
          );
          await fixture().message('real-edit-probe', chat, t0, text: 'before', appleChatGuid: chat.guid);
          original = (await fixture().store.messageByGuid('real-edit-probe'))!;
        });
        final bubble = MessageState(original)..buildMessageParts();
        var mainUpdates = 0;
        final service = registerMessagesSvc(
          MessagesService(chat.guid)
            ..chat = chat
            ..updateFunc = (_, {oldGuid}) => mainUpdates++,
        );
        addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
        service.struct.addMessages([original]);
        service.messageStates[original.guid!] = bubble;
        final chatState = ChatState(Chat(guid: chat.guid, chatIdentifier: 'Fixture'));
        RequestOptions? request;
        RequestInterceptorHandler? response;
        final dio = Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (r, h) {
                request = r;
                response = h;
              },
            ),
          );
        final http = HttpService()
          ..originOverride = 'https://example.test'
          ..dio = dio;
        GetIt.I.registerSingleton<HttpService>(http..message = MessageApi(http));
        await mountLabel(tester, chatState, bubble);
        expect(find.text('Edited', findRichText: true), findsNothing);
        expect(bubble.parts.single.displayText, 'before');

        final submissionTime = DateTime.now().toUtc();
        late Future<void> submission;
        await tester.runAsync(() async {
          submission = service.editMessage(original, 0, 'after');
          for (var i = 0; i < 80 && request == null; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 15));
          }
        });
        await tester.pump();
        expect(request, isNotNull, reason: 'edit request must reach the Dio interceptor');
        expect(request!.method, 'POST');
        expect(request!.path, endsWith('/message/real-edit-probe/edit'));
        expect((request!.data as Map)['editedMessage'], 'after');
        final wireMs = submissionTime.millisecondsSinceEpoch + (scenario == _Scenario.earlierReply ? -10 : 60000);
        expect(bubble.parts.single.displayText, 'after');
        expect(bubble.parts.single.edits, isEmpty);
        expect(find.text('Edited', findRichText: true), findsNothing);
        Message revision(String text, int wireMs) => Message(
          guid: original.guid,
          text: text,
          dateCreated: ms(t0),
          dateEdited: ms(wireMs),
          isFromMe: true,
          attributedBody: [body(text)],
          messageSummaryInfo: [
            MessageSummaryInfo(
              retractedParts: [],
              originalTextRange: {},
              editedParts: [0],
              editedContent: {
                '0': [
                  EditedContent(text: Content(values: [body('before')])),
                  EditedContent(text: Content(values: [body(text)])),
                ],
              },
            ),
          ],
        );
        Future<void> accept(Message message) => incoming.handle(
          IncomingPayload(
            type: MessageEventType.updatedMessage,
            source: MessageSource.socket,
            chat: chat,
            message: message,
          ),
        );
        final rejected = scenario == _Scenario.rejected || scenario == _Scenario.rejectedAfterNewerRevision;
        if (rejected) {
          final newer = scenario == _Scenario.rejectedAfterNewerRevision;
          await tester.runAsync(() async {
            if (newer) await accept(revision('newer revision', wireMs));
            response!.resolve(
              Response(
                requestOptions: request!,
                statusCode: 400,
                data: {
                  'status': 400,
                  'error': {'message': 'edit rejected'},
                },
              ),
            );
            await submission.timeout(const Duration(seconds: 4));
          });
          await tester.pumpAndSettle();
          final stored = (await tester.runAsync(() => fixture().store.messageByGuid(original.guid!)))!;
          expect(stored.text, newer ? 'newer revision' : 'before');
          expect(bubble.parts.single.displayText, stored.text);
          expect(bubble.dateEdited.value, newer ? ms(wireMs) : null);
          expect(bubble.message.dateEdited, stored.dateEdited);
          expect(bubble.error.value, newer ? 0 : ClientMessageError.editFailed.code);
          expect(find.text('Edited', findRichText: true), newer ? findsOneWidget : findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
          dio.close();
          return;
        }
        final reply = revision('after', wireMs).toMap();
        expect(Message.fromMap(reply).messageSummaryInfo.single.editedParts, [0]);
        // Keep Dio and SQLite work in real async; pump the label after the
        // handler's real timeline callback proves acceptance has completed.
        await tester.runAsync(() async {
          response!.resolve(Response(requestOptions: request!, statusCode: 200, data: {'status': 200, 'data': reply}));
          await submission.timeout(const Duration(seconds: 4));
          for (var i = 0; i < 80 && mainUpdates == 0; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 15));
          }
        });
        expect(mainUpdates, 1, reason: 'real incoming path must dispatch the API response');
        expect(bubble.error.value, 0);
        await tester.pumpAndSettle();
        final stored = (await tester.runAsync(() => fixture().store.messageByGuid(original.guid!)))!;
        expect(stored.dateEdited!.millisecondsSinceEpoch, wireMs);
        expect(stored.text, 'after');
        expect(stored.messageSummaryInfo.single.editedParts, [0]);
        final fresh = MessageState(stored)..buildMessageParts();
        expect(fresh.parts.single.edits.single.displayText, 'before');
        expect(find.text('Edited', findRichText: true), findsOneWidget);
        expect(bubble.parts.single.edits.single.displayText, 'before');
        expect(bubble.parts.single.displayText, 'after');
        expect(bubble.dateEdited.value, ms(wireMs));
        expect(bubble.message.dateEdited, ms(wireMs));
        if (scenario == _Scenario.earlierReply) {
          await tester.runAsync(() => accept(revision('stale replay', wireMs - 1)));
          await tester.pumpAndSettle();
          expect(mainUpdates, 2);
          final afterReplay = (await tester.runAsync(() => fixture().store.messageByGuid(original.guid!)))!;
          expect(afterReplay.text, 'after');
          expect(afterReplay.dateEdited, ms(wireMs));
          expect(bubble.parts.single.displayText, 'after');
          expect(bubble.parts.single.edits.single.displayText, 'before');
          expect(bubble.dateEdited.value, ms(wireMs));
          expect(find.text('Edited', findRichText: true), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await mountLabel(tester, chatState, fresh);
        expect(find.text('Edited', findRichText: true), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        dio.close();
      }, timeout: const Timeout(Duration(seconds: 20)));
    }
  });
}
