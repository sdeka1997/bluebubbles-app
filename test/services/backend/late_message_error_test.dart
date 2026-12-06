import 'dart:convert';

import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:flutter/services.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

class _Chats extends ChatsService {
  @override
  bool updateChat(Chat updated, {bool override = false, bool immediate = true}) => true;
}

class _LocalIsolate extends GlobalIsolate {
  @override
  Future<T> send<T>(IsolateRequestType type, {dynamic input, Duration? customTimeout}) async {
    expect(type, IsolateRequestType.replaceMessage);
    return await MessagingStore.current.replaceMessage(
          input['oldGuid'] as String?,
          Message.fromMap(input['newMessageData']),
        )
        as T;
  }
}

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

void main() {
  storeTests((fixture) {
    late IncomingMessageHandler handler;
    late Chat chat;
    setUp(() async {
      isIsolateOverride = true;
      handler = IncomingMessageHandler();
      GetIt.I.registerSingleton<IncomingMessageHandler>(handler);
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      GetIt.I.registerSingleton<ChatsService>(_Chats());
      GetIt.I.registerSingleton<GlobalIsolate>(_LocalIsolate());
      GetIt.I.registerSingleton<EventDispatcher>(EventDispatcher());
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      final handle = await fixture().handle('late-error@example.com', service: 'RCS');
      chat = await fixture().chat('RCS;+;late-error', handles: [handle]);
      await fixture().db.write(
        (tx) => tx.execute('UPDATE chats SET group_id = ? WHERE id = ?', ['late-error-group', chat.id]),
      );
    });
    tearDown(() async {
      EventDispatcherSvc.close();
      await GetIt.I.unregister<EventDispatcher>();
      await GetIt.I.unregister<GlobalIsolate>();
      handler.dispose();
      await GetIt.I.unregister<IncomingMessageHandler>();
      isIsolateOverride = false;
      await GetIt.I.unregister<ChatsService>();
      await GetIt.I.unregister<SettingsService>();
    });

    for (final read in [false, true]) {
      test('failure survives an acceptance echo and clears only on ${read ? "read" : "delivery"}', () async {
        final failed = await fixture().message('real-recovery', chat, t0, edit: (m) => m.error = 4);
        final state = MessageState(failed);
        final sub = EventDispatcherSvc.stream.listen((event) {
          if (event.type == 'updated-message') state.updateFromMessage(event.data['message'] as Message);
        });
        addTearDown(sub.cancel);
        isIsolateOverride = false;
        Future<void> update(Message m) => handler.handle(
          IncomingPayload(type: MessageEventType.updatedMessage, source: MessageSource.socket, chat: chat, message: m),
        );
        await update(Message(guid: failed.guid, dateCreated: ms(t0), isFromMe: true));
        await Future<void>.delayed(Duration.zero);
        expect((await fixture().store.messageByGuid(failed.guid!))!.error, 4);
        expect(state.hasError.value, isTrue);
        await update(
          Message(
            guid: failed.guid,
            dateCreated: ms(t0),
            isFromMe: true,
            dateRead: read ? ms(t0 + 1) : null,
            dateDelivered: read ? null : ms(t0 + 1),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect((await fixture().store.messageByGuid(failed.guid!))!.error, 0);
        expect(state.hasError.value, isFalse);
      });
    }

    for (final read in [false, true]) {
      test('late failure cannot replace confirmed ${read ? "read" : "delivery"} in storage or active UI', () async {
        final accepted = await fixture().message(
          'real-confirmed',
          chat,
          t0,
          edit: (m) {
            if (read) {
              m.dateRead = ms(t0 + 1);
            } else {
              m.dateDelivered = ms(t0 + 1);
            }
          },
        );
        final state = MessageState(accepted);
        final sub = EventDispatcherSvc.stream.listen((event) {
          if (event.type == 'updated-message') state.updateFromMessage(event.data['message'] as Message);
        });
        addTearDown(sub.cancel);
        isIsolateOverride = false;
        await handler.handle(
          IncomingPayload(
            type: MessageEventType.updatedMessage,
            source: MessageSource.socket,
            chat: chat,
            message: Message(guid: accepted.guid, dateCreated: ms(t0), isFromMe: true, error: 4),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect((await fixture().store.messageByGuid(accepted.guid!))!.error, 0);
        expect(state.hasError.value, isFalse);
        expect(read ? state.dateRead.value : state.dateDelivered.value, ms(t0 + 1));
      });
    }

    for (final push in [false, true]) {
      test('server message-send-error reaches storage via ${push ? "push" : "socket"}', () async {
        final accepted = await fixture().message('real-event-error', chat, t0, service: 'RCS');
        final data = {
          ...accepted.toMap(),
          'error': 4,
          'isSent': false,
          'chats': [chat.toMap()],
        };
        if (push) {
          await MethodChannelHandlers(
            _Headless(),
          ).handle(const MethodCall('message-send-error'), {'data': jsonEncode(data)});
        } else {
          await ActionHandler().handleEvent('message-send-error', data, 'test');
        }
        expect((await fixture().store.messageByGuid(accepted.guid!))!.error, 4);
      });
    }

    test('same-date server error persists after accepted outgoing text and survives reopening', () async {
      final accepted = await fixture().message('real-late-error', chat, t0, service: 'RCS');
      final activeState = MessageState(accepted);
      final sub = EventDispatcherSvc.stream.listen((event) {
        if (event.type == 'updated-message') activeState.updateFromMessage(event.data['message'] as Message);
      });
      addTearDown(sub.cancel);
      isIsolateOverride = false;
      await handler.handle(
        IncomingPayload(
          type: MessageEventType.updatedMessage,
          source: MessageSource.socket,
          chat: chat,
          message: Message.fromMap({...accepted.toMap(), 'error': 4, 'isSent': false}),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(activeState.hasError.value, isTrue);
      expect(activeState.isSuccessfullySent, isFalse);
      final stored = (await fixture().store.messageByGuid(accepted.guid!))!;
      expect(stored.error, 4);
      final state = MessageState(stored);
      expect(state.hasError.value, isTrue);
      expect(state.isSuccessfullySent, isFalse);
    });
  });
}
