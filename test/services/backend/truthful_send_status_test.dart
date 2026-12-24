import 'dart:io';
import 'dart:async';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reaction/reaction.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/timestamp/delivered_indicator.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/attachment_state.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get_it/get_it.dart';
import '../../database/store/store_fixture.dart';

class _Messages extends MessagesService {
  _Messages(super.tag, this.state);
  final MessageState state;
  final statuses = <MessageSendStatus>[];
  @override
  MessageState? getMessageStateIfExists(String guid) => guid == state.guid.value ? state : null;
  @override
  void updateMessage(Message updated, {String? oldGuid}) {
    statuses.add(updated.sendStatus);
    state.updateFromMessage(updated);
  }

  @override
  void notifyAttachmentSendComplete(
    String tempMessageGuid,
    String realMessageGuid,
    String tempAttachmentGuid,
    Attachment resolvedAttachment,
  ) {}
}

class _ScopeChat implements ChatState {
  _ScopeChat(this.chat);
  @override
  final Chat chat;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TrackingChats extends ChatsService {
  ChatState? state;
  @override
  ChatState? getChatState(String guid) => state;
  @override
  bool updateChat(Chat updated, {bool override = false, bool immediate = true}) => true;
  @override
  void updateChatLatestMessage(
    String guid,
    Message message, {
    bool allowOlder = false,
    bool repositionImmediate = true,
  }) => state!.updateLatestMessageInternal(message);
}

class _AcceptedQueue extends OutgoingMessageHandler {
  _AcceptedQueue(this.response);
  final Map<String, dynamic> response;
  final finalized = Completer<void>();
  @override
  Future<void> sendMessage(Chat c, Message m, Message? selected, String? reaction) => debugSendWithRace(
    tempGuid: m.guid!,
    chat: c,
    httpCall: () async => response,
    onSuccess: (data) async {
      await debugFinalizeOutgoingSuccess(c, m.guid!, data);
      finalized.complete();
    },
    onError: (e, st) async => finalized.completeError(e, st),
  );
}

class _GatedStore extends MessagingStore {
  _GatedStore(super.db);
  final entered = Completer<void>();
  final release = Completer<void>();
  bool held = false;
  @override
  Future<Message?> messageByGuid(String guid) async {
    final message = await super.messageByGuid(guid);
    if (!held && guid == 'real-order' && Zone.current[#bluebubblesDbTransaction] != null) {
      held = true;
      entered.complete();
      await release.future;
    }
    return message;
  }
}

class _ObservedStore extends MessagingStore {
  _ObservedStore(super.db);
  final comparisonTransactions = <Object?>[];
  @override
  Future<Message?> messageByGuid(String guid) {
    comparisonTransactions.add(Zone.current[#bluebubblesDbTransaction]);
    return super.messageByGuid(guid);
  }
}

void main() {
  storeTests((fixture) {
    setUp(() => GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings()));
    tearDown(() => GetIt.I.unregister<SettingsService>());

    test('permanent attachment whose GUID begins with temp stays complete', () {
      final state = AttachmentState(Attachment(guid: 'temporary-apple-guid', isDownloaded: true, isOutgoing: true));

      expect(state.transferState.value, AttachmentTransferState.complete);
    });

    test('local temp attachment never reconstructs as a completed upload', () {
      final state = AttachmentState(Attachment(guid: 'temp-orphan', isDownloaded: true, isOutgoing: true));

      expect(state.transferState.value, AttachmentTransferState.idle);
      expect(state.isSending.value, isTrue);
    });

    test('socket failure wins before stale HTTP acceptance; actual matcher dispatch stays failed', () async {
      final dir = Directory.systemTemp.createTempSync('truthful-status-');
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
      addTearDown(() async {
        await GetIt.I.unregister<FilesystemService>();
        dir.deleteSync(recursive: true);
      });
      final chats = _TrackingChats();
      GetIt.I.registerSingleton<ChatsService>(chats);
      addTearDown(() => GetIt.I.unregister<ChatsService>());
      final chat = await fixture().chat('iMessage;-;race');
      final temp = await fixture().message('temp-race', chat, t0);
      final failed = await fixture().message(
        'real-race',
        chat,
        t0,
        edit: (m) {
          m.error = 4;
          m.isSent = false;
        },
      );
      chats.state = ChatState(chat)..updateLatestMessageInternal(Message(guid: failed.guid, isSent: true));
      final state = MessageState(temp);
      Get.put<MessagesService>(_Messages(chat.guid, state), tag: chat.guid);
      addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
      final parent = MessageState(Message(guid: 'parent'));
      await OutgoingMessageHandler().debugFinalizeOutgoingSuccess(chat, temp.guid!, {
        'data': Message(guid: failed.guid, dateCreated: ms(t0), isSent: true).toMap(),
      }, onExtra: (accepted) async => parent.updateAssociatedMessageInternal(accepted, tempGuid: 'temp-race'));
      expect(parent.associatedMessages.single.sendStatus, MessageSendStatus.failed);
      expect(chats.state!.latestMessage.value!.sendStatus, MessageSendStatus.failed);
      expect((await fixture().store.messageByGuid(failed.guid!))!.error, 4);
      expect(await fixture().store.messageByGuid('temp-race'), null);
      expect(state.hasError.value, true);
      expect(state.isSuccessfullySent, false);
    });
    for (final incomingFirst in [true, false]) {
      test('controlled incoming and HTTP ordering agrees in DB bubble tile (incomingFirst=$incomingFirst)', () async {
        final dir = Directory.systemTemp.createTempSync('ordered-status-');
        GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
        final chats = _TrackingChats();
        GetIt.I.registerSingleton<ChatsService>(chats);
        GetIt.I.registerSingleton<EventDispatcher>(EventDispatcher());
        final incoming = IncomingMessageHandler();
        final outgoing = OutgoingMessageHandler();
        addTearDown(() async {
          incoming.dispose();
          outgoing.dispose();
          EventDispatcherSvc.close();
          await GetIt.I.unregister<EventDispatcher>();
          await GetIt.I.unregister<ChatsService>();
          await GetIt.I.unregister<FilesystemService>();
          MessagingStore.use(fixture().store);
          dir.deleteSync(recursive: true);
        });
        final handle = await fixture().handle('order@example.com');
        final chat = await fixture().chat('iMessage;-;order', handles: [handle]);
        await fixture().db.write((tx) => tx.execute('UPDATE chats SET group_id = ? WHERE id = ?', ['order', chat.id]));
        final real = await fixture().message('real-order', chat, t0, edit: (m) => m.isSent = false);
        await fixture().message('temp-order', chat, t0);
        chats.state = ChatState(Chat(guid: chat.guid))..updateLatestMessageInternal(real);
        final bubble = MessageState(Message.fromMap(real.toMap()));
        Get.put<MessagesService>(_Messages(chat.guid, bubble), tag: chat.guid);
        addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
        final sub = EventDispatcherSvc.stream.listen((event) {
          if (event.type == 'updated-message') bubble.updateFromMessage(event.data['message'] as Message);
        });
        addTearDown(sub.cancel);
        final gated = _GatedStore(fixture().db);
        MessagingStore.use(gated);
        Future<void> socket() => incoming.handle(
          IncomingPayload(
            type: MessageEventType.updatedMessage,
            source: MessageSource.socket,
            chat: chat,
            message: Message(guid: real.guid, dateCreated: ms(t0), isSent: false, error: 4),
          ),
        );
        Future<void> http() => outgoing.debugFinalizeOutgoingSuccess(chat, 'temp-order', {
          'data': Message(guid: real.guid, dateCreated: ms(t0), isSent: true).toMap(),
        });
        final first = incomingFirst ? socket() : http();
        await gated.entered.future;
        final second = incomingFirst ? http() : socket();
        gated.release.complete();
        await Future.wait([first, second]);
        await Future<void>.delayed(Duration.zero);
        expect((await fixture().store.messageByGuid(real.guid!))!.sendStatus, MessageSendStatus.failed);
        expect(bubble.message.sendStatus, MessageSendStatus.failed);
        expect(chats.state!.latestMessage.value!.sendStatus, MessageSendStatus.failed);
        expect(await fixture().store.messageByGuid('temp-order'), null);
      });
    }
    test('incoming comparison and replacement share the SQLite write transaction', () async {
      final chat = await fixture().chat('iMessage;-;atomic');
      final existing = await fixture().message('real-atomic', chat, t0);
      final observed = _ObservedStore(fixture().db);
      MessagingStore.use(observed);
      isIsolateOverride = true;
      addTearDown(() {
        MessagingStore.use(fixture().store);
        isIsolateOverride = false;
      });
      await IncomingMessageHandler().debugReplaceMessage(
        chat,
        existing.guid!,
        existing,
        Message(guid: existing.guid, dateCreated: ms(t0), isSent: true),
      );
      expect(observed.comparisonTransactions, isNotEmpty);
      expect(observed.comparisonTransactions, everyElement(isNotNull));
      expect(observed.comparisonTransactions.toSet(), hasLength(1));
      expect((await fixture().store.messageByGuid(existing.guid!))!.isSent, true);
    });
    test('attachment success never dispatches rejected status between attachment repairs', () async {
      final dir = Directory.systemTemp.createTempSync('attachment-status-');
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
      isIsolateOverride = true;
      addTearDown(() async {
        isIsolateOverride = false;
        await GetIt.I.unregister<FilesystemService>();
        await GetIt.I.unregister<ChatsService>();
        dir.deleteSync(recursive: true);
      });
      final chat = await fixture().chat('iMessage;-;attachment');
      final temp = await fixture().message('temp-attachment', chat, t0);
      final failed = await fixture().message('real-attachment', chat, t0, edit: (m) => m.error = 4);
      await fixture().attachment('temp-attachment', temp);
      await fixture().attachment('attachment-a', failed);
      await fixture().attachment('attachment-b', failed);
      final state = MessageState(failed);
      final messages = _Messages(chat.guid, state);
      Get.put<MessagesService>(messages, tag: chat.guid);
      addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
      await OutgoingMessageHandler().debugFinalizeAttachmentSuccess(chat, 'temp-attachment', {
        'data': {
          ...Message(guid: failed.guid, dateCreated: ms(t0), isSent: true).toMap(),
          'attachments': [
            {'guid': 'attachment-a'},
            {'guid': 'attachment-b'},
          ],
        },
      });
      expect(messages.statuses, isNotEmpty);
      expect(messages.statuses, everyElement(MessageSendStatus.failed));
      expect(state.hasError.value, true);
      expect((await fixture().store.messageByGuid(failed.guid!))!.error, 4);
    });
    for (final explicitNull in [false, true]) {
      test('legacy acceptance clears local pending (null=$explicitNull)', () async {
        final dir = Directory.systemTemp.createTempSync('legacy-status-');
        GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
        GetIt.I.registerSingleton<ChatsService>(ChatsService());
        addTearDown(() async {
          await GetIt.I.unregister<FilesystemService>();
          await GetIt.I.unregister<ChatsService>();
          dir.deleteSync(recursive: true);
        });
        final chat = await fixture().chat('iMessage;-;legacy');
        final temp = Message(dateCreated: ms(t0), isSent: true)..generateTempGuid();
        // Persisted temp rows from the earlier client encoded local pending as false.
        temp.isSent = false;
        final tempGuid = temp.guid!;
        await fixture().store.saveMessage(temp, chat: chat, updateIsBookmarked: false);
        final state = MessageState(temp);
        expect(state.isSending.value, true);
        Get.put<MessagesService>(_Messages(chat.guid, state), tag: chat.guid);
        addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
        await OutgoingMessageHandler().debugMatchMessageWithExisting(
          chat,
          tempGuid,
          Message.fromMap({'guid': 'real-legacy', 'dateCreated': t0, if (explicitNull) 'isSent': null}),
        );
        final saved = (await fixture().store.messageByGuid('real-legacy'))!;
        expect(saved.sendStatus, MessageSendStatus.unknown);
        expect(await fixture().store.messageByGuid(tempGuid), null);
        expect(state.message.sendStatus, MessageSendStatus.unknown);
        expect(state.isSending.value, false);
        expect(state.isSuccessfullySent, false);
      });
    }
    testWidgets('legacy queue completion and database reopen remain mounted Unknown', (tester) async {
      final temp = Message(isSent: true, dateCreated: ms(t0))..generateTempGuid();
      final state = MessageState(temp);
      await tester.pumpWidget(
        GetMaterialApp(
          home: Material(
            child: MessageStateScope(messageState: state, child: const DeliveredIndicator(forceShow: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Sending', findRichText: true), findsOneWidget);
      await tester.runAsync(() async {
        final dir = Directory.systemTemp.createTempSync('legacy-queue-');
        GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
        GetIt.I.registerSingleton<ChatsService>(ChatsService());
        var db = Db.file(File('${dir.path}/messages.sqlite'));
        final chat = Chat(guid: 'iMessage;-;queue');
        expect(temp.isSent, null);
        final store = MessagingStore(db);
        MessagingStore.use(store);
        await store.saveMessage(temp, updateIsBookmarked: false);
        Get.put<MessagesService>(_Messages(chat.guid, state), tag: chat.guid);
        final handler = _AcceptedQueue({
          'data': {'guid': 'real-queue', 'dateCreated': t0},
        });
        final done = Completer<void>();
        handler.debugEnqueuePrepared(OutgoingMessage(chat: chat, message: temp, completer: done));
        await done.future;
        await handler.finalized.future;
        expect(handler.pendingChatGuids, isEmpty);
        expect(state.message.sendStatus, MessageSendStatus.unknown);
        await db.close();
        db = Db.file(File('${dir.path}/messages.sqlite'));
        final reopened = (await MessagingStore(db).messageByGuid('real-queue'))!;
        expect(reopened.sendStatus, MessageSendStatus.unknown);
        state.updateFromMessage(reopened);
        await db.close();
        MessagingStore.use(fixture().store);
        handler.dispose();
        Get.delete<MessagesService>(tag: chat.guid, force: true);
        await GetIt.I.unregister<FilesystemService>();
        await GetIt.I.unregister<ChatsService>();
        dir.deleteSync(recursive: true);
      });
      await tester.pump(const Duration(milliseconds: 701));
      await tester.pumpAndSettle();
      expect(find.textContaining('Unknown', findRichText: true), findsOneWidget);
      expect(find.textContaining('Sending', findRichText: true), findsNothing);
      expect(find.textContaining('Sent', findRichText: true), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
    testWidgets('reaction pending tint uses evidence on a real GUID and preserves incoming', (tester) async {
      SettingsSvc.settings.skin.value = Skins.iOS;
      final parent = MessageState(Message(guid: 'parent'));
      Get.put<MessagesService>(_Messages('reaction-chat', parent), tag: 'reaction-chat');
      addTearDown(() => Get.delete<MessagesService>(tag: 'reaction-chat', force: true));
      for (final incoming in [false, true]) {
        final reaction = Message(
          guid: 'real-reaction',
          isSent: false,
          isFromMe: !incoming,
          associatedMessageGuid: 'parent',
          associatedMessageType: 'love',
        );
        parent.updateAssociatedMessageInternal(reaction);
        await tester.pumpWidget(
          GetMaterialApp(
            home: Material(
              child: MessageStateScope(
                messageState: parent,
                child: ReactionWidget(reaction: reaction, chatGuid: 'reaction-chat'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final badge = tester
            .widgetList<Container>(find.byType(Container))
            .singleWhere((c) => c.constraints?.maxWidth == ReactionWidgetState.iosSize);
        final context = tester.element(find.byType(ReactionWidget));
        // No service was recorded for this reaction, so its base is neutral.
        // A real GUID alone must not remove pending dimming from outgoing badges.
        final neutral = Theme.of(context).colorScheme.surfaceContainerHighest;
        expect(badge.color, incoming ? neutral : neutral.darkenAmount(0.2));
        await tester.pumpWidget(const SizedBox());
      }
    });
    testWidgets('group and direct indicator consumers preserve received pending and unknown', (tester) async {
      for (final group in [false, true]) {
        for (final incoming in [false, true]) {
          for (final sent in [null, false]) {
            final message = Message(guid: 'real-consumer', isFromMe: !incoming, isSent: sent, dateCreated: ms(t0));
            final state = MessageState(message);
            await tester.pumpWidget(
              GetMaterialApp(
                home: Material(
                  child: ChatStateScope(
                    chatState: _ScopeChat(Chat(guid: 'iMessage;+;consumer', style: group ? 43 : 45)),
                    child: MessageStateScope(messageState: state, child: const DeliveredIndicator(forceShow: true)),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(
              find.textContaining(
                incoming
                    ? 'Received'
                    : sent == false
                    ? 'Sending'
                    : 'Unknown',
                findRichText: true,
              ),
              findsOneWidget,
            );
            expect(find.textContaining('Sent', findRichText: true), findsNothing);
            expect(message.indicatorToShow, MessageStatusIndicator.NONE);
            await tester.pumpWidget(const SizedBox());
          }
        }
      }
    });
    testWidgets('forced indicator never calls unknown or pending Sent', (tester) async {
      for (final sent in [null, false, true]) {
        final state = MessageState(Message(guid: 'real', isSent: sent, dateCreated: ms(t0)));
        await tester.pumpWidget(
          GetMaterialApp(
            home: Material(
              child: MessageStateScope(messageState: state, child: const DeliveredIndicator(forceShow: true)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('Sent', findRichText: true), sent == true ? findsOneWidget : findsNothing);
        expect(
          find.textContaining(
            sent == false
                ? 'Sending'
                : sent == true
                ? 'Sent'
                : 'Unknown',
            findRichText: true,
          ),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      }
    });
    test('direct confirmation updates recompute status without waiting for reload', () {
      final state = MessageState(Message(guid: 'real', isSent: false, error: 4));
      state.updateDateReadInternal(ms(t0));
      expect(state.hasError.value, false);
      expect(state.isSuccessfullySent, true);
    });
    test('receipt tier and retry never infer sent from creation or prior attempt', () {
      final unknown = Message(guid: 'real', dateCreated: ms(t0));
      expect(unknown.indicatorToShow.name, 'NONE');
      final retry = Message(guid: 'real-failed', isSent: true, error: 4);
      retry.generateTempGuid();
      retry.error = 0;
      expect(retry.sendStatus, MessageSendStatus.pending);
    });
    test('v8 migration leaves old rows unknown; nullable evidence survives reopen', () async {
      final dir = Directory.systemTemp.createTempSync('truthful-migration-');
      final file = File('${dir.path}/messages.sqlite');
      var db = Db.file(file);
      var store = MessagingStore(db);
      await store.saveMessage(Message(guid: 'legacy', dateCreated: ms(t0)), updateIsBookmarked: false);
      await db.write((tx) async {
        await tx.execute('ALTER TABLE messages DROP COLUMN is_sent');
        await tx.execute('PRAGMA user_version = 8');
      });
      await db.close();
      db = Db.file(file);
      store = MessagingStore(db);
      expect((await store.messageByGuid('legacy'))!.isSent, null);
      for (final sent in [null, false, true]) {
        await store.saveMessage(
          Message(guid: 'value-$sent', isSent: sent, dateCreated: ms(t0)),
          updateIsBookmarked: false,
        );
      }
      await db.close();
      db = Db.file(file);
      store = MessagingStore(db);
      for (final sent in [null, false, true]) {
        expect((await store.messageByGuid('value-$sent'))!.isSent, sent);
      }
      await db.close();
      dir.deleteSync(recursive: true);
    });
    test('batch upsert and merge keep nullable evidence from old-server copies', () async {
      final m = await fixture().message('real-batch', null, t0, edit: (m) => m.isSent = true);
      final old = Message(guid: m.guid, dateCreated: ms(t0));
      expect(Message.merge(Message(guid: m.guid), m).isSent, true);
      await fixture().db.write((tx) => MessageRepo(tx).upsert(tx, [old]));
      expect((await fixture().store.messageByGuid(m.guid!))!.isSent, true);
    });
    test('same-date sent update persists; legacy payload cannot erase known send evidence', () async {
      final chat = await fixture().chat('iMessage;-;status');
      final pending = await fixture().message('real-status', chat, t0, edit: (m) => m.isSent = false);
      final sent = Message.fromMap({...pending.toMap(), 'isSent': true});
      expect(sent.supersedes(pending), true);
      await fixture().store.replaceMessage(pending.guid, sent);
      var saved = (await fixture().store.messageByGuid(pending.guid!))!;
      expect(saved.isSent, true);
      await fixture().store.saveMessage(
        Message.fromMap({...saved.toMap(), 'isSent': null}),
        chat: chat,
        updateIsBookmarked: false,
      );
      saved = (await fixture().store.messageByGuid(pending.guid!))!;
      expect(saved.isSent, true);
    });
    test('matrix and reactive transitions share one evidence rule', () {
      for (final sent in [null, false, true]) {
        for (final error in [0, 4]) {
          for (final delivered in [false, true]) {
            for (final incoming in [false, true]) {
              final m = Message(guid: 'real', isSent: sent, error: error, isDelievered: delivered, isFromMe: !incoming);
              final expected = incoming
                  ? MessageSendStatus.received
                  : delivered
                  ? MessageSendStatus.delivered
                  : error != 0
                  ? MessageSendStatus.failed
                  : sent == true
                  ? MessageSendStatus.sent
                  : sent == false
                  ? MessageSendStatus.pending
                  : MessageSendStatus.unknown;
              expect(m.sendStatus, expected);
              final state = MessageState(Message(guid: 'temp-original'));
              state.updateFromMessage(m);
              expect(state.hasError.value, expected == MessageSendStatus.failed);
              expect(state.isSending.value, expected == MessageSendStatus.pending);
              expect(
                state.isSuccessfullySent,
                [MessageSendStatus.sent, MessageSendStatus.delivered].contains(expected),
              );
            }
          }
        }
      }
    });
    test('explicit pending survives JSON and SQLite and is not sent by GUID', () async {
      final m = Message.fromMap({'guid': 'real-pending', 'isFromMe': true, 'dateCreated': t0, 'isSent': false});
      expect(m.toMap()['isSent'], false);
      await fixture().store.saveMessage(m, updateIsBookmarked: false);
      final saved = (await fixture().store.messageByGuid(m.guid!))!;
      expect(saved.toMap()['isSent'], false);
      final state = MessageState(saved);
      expect(state.isSending.value, true);
      expect(state.isSuccessfullySent, false);
    });
  });
}
