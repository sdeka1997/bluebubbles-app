import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/backend/actions/chat_actions.dart';
import 'package:bluebubbles/services/backend/interfaces/chat_interface.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/sync/apple_state_catch_up.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_messaging_actions.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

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

class _Notices extends NotificationsService {
  final shown = <(String, String)>[];
  final generations = <String?>[];
  @override
  Future<void> createNotification(
    Chat chat,
    Message message, {
    bool silent = false,
    String? unreadGeneration,
  }) async {
    shown.add((chat.guid, message.guid!));
    generations.add(unreadGeneration);
  }

  @override
  Future<void> clearDesktopNotificationsForChat(String chatGuid) async {}

  @override
  Future<Set<int>?> shownChatNotificationIds() async => {};
}

class _Chats extends ChatsService {
  _Chats(this.fixture);
  final StoreFixture Function() fixture;
  List<Chat> visible = [];
  @override
  List<Chat> get allChats => visible;
  @override
  Future<Chat?> fetchChat(String chatGuid, {dynamic withParticipants = true, dynamic withLastMessage = false}) =>
      fixture().store.chatByGuid(chatGuid); // synthetic local hydration; no network
}

// Stops after ingress hydration (and any legacy prefs read), before the
// real SQLite transaction. No admission/write behavior is substituted.
class _GateLiveWriter extends MessagingStore {
  _GateLiveWriter(super.db);
  final entered = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<Map<String, dynamic>> addMessageToChat(
    Message inputMessage,
    List<Attachment> inputAttachments,
    Chat inputChat,
    Message inputLatest, {
    required bool checkForMessageText,
    String? liveOriginGuid,
    DateTime? chatReadAt,
  }) async {
    if (liveOriginGuid != null && !entered.isCompleted) {
      entered.complete();
      await resume.future;
    }
    return super.addMessageToChat(
      inputMessage,
      inputAttachments,
      inputChat,
      inputLatest,
      checkForMessageText: checkForMessageText,
      liveOriginGuid: liveOriginGuid,
      chatReadAt: chatReadAt,
    );
  }
}

class _ReadPrefs extends SharedPreferencesService {
  _ReadPrefs() {
    messaging = _ReadCutoff(this);
  }
}

class _ReadCutoff extends SharedPreferencesMessagingActions {
  _ReadCutoff(super.service);
  final Map<String, DateTime> values = {};

  @override
  Future<DateTime?> getChatReadAt(String chatGuid) async => values[chatGuid];

  @override
  Future<void> setChatReadAt(String chatGuid, DateTime at) async => values[chatGuid] = at;
}

// Use a real same-code isolate port for the newly returned hydrated objects.
Future<Map<String, dynamic>> _writeLiveInWorker(String path, Map<String, dynamic> data) => Isolate.run(() async {
  final db = Db.file(File(path));
  MessagingStore.use(MessagingStore(db));
  try {
    return await ChatActions.addMessageToChat(data);
  } finally {
    await db.close();
  }
});

void main() {
  test('v9 unread stays unanchored; a live admission can be consumed after reopening', () async {
    final directory = Directory.systemTemp.createTempSync('bb-live-unread-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/fixture.db');
    final seed = Db.file(file);
    final chatId = await seed.write((tx) => tx.insert('chats', {'guid': 'v9-chat', 'has_unread_message': 1}));
    await seed.close();
    // The v10 schema changes only this auxiliary table. Remove it and open
    // the file at v9 to exercise the production upgrade without a backfill.
    final historical = sqlite.sqlite3.open(file.path);
    try {
      historical.execute('DROP TABLE live_unread_arrivals');
      historical.execute('PRAGMA user_version = 9');
    } finally {
      historical.dispose();
    }

    final upgraded = Db.file(file);
    final store = MessagingStore(upgraded);
    late final Map<String, dynamic> result;
    try {
      final before = (await store.chatByGuid('v9-chat'))!;
      expect(before.hasUnreadMessage, isTrue);
      expect(await upgraded.select('SELECT * FROM live_unread_arrivals'), isEmpty);
      result = await store.addMessageToChat(
        Message(guid: 'fresh', appleChatGuid: before.guid, dateCreated: ms(t0), isFromMe: false),
        [],
        before,
        Message(dateCreated: ms(0)),
        checkForMessageText: true,
        liveOriginGuid: before.guid,
      );
      expect(result['unreadGeneration'], isNotEmpty);
    } finally {
      await upgraded.close();
    }

    final reopened = Db.file(file);
    final reopenedStore = MessagingStore(reopened);
    expect((await reopenedStore.chatByGuid('v9-chat'))?.hasUnreadMessage, isTrue);
    expect((await reopened.select('SELECT * FROM live_unread_arrivals')).single, {
      'chat_id': chatId,
      'message_guid': 'fresh',
      'message_id': result['messageId'],
      'generation': result['unreadGeneration'],
    });
    try {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      MessagingStore.use(reopenedStore);
      final handler = MethodChannelHandlers(
        _Delegate(),
        markNotificationChatRead: (_) async => true,
      );
      expect(
        await handler.handle(const MethodCall('MarkChatRead'), {
          'chatGuid': 'v9-chat',
          'messageGuid': 'fresh',
          'unreadGeneration': result['unreadGeneration'],
        }),
        isTrue,
      );
    } finally {
      MessagingStore.use(null);
      await reopened.close();
    }
    final finalDb = Db.file(file);
    addTearDown(finalDb.close);
    expect((await MessagingStore(finalDb).chatByGuid('v9-chat'))?.hasUnreadMessage, isFalse);
    expect(await finalDb.select('SELECT * FROM live_unread_arrivals'), isEmpty);
    expect(await finalDb.select('PRAGMA foreign_key_check'), isEmpty);
  });

  test('v10 upgrade preserves live authority and Apple cutoff survives reopen and isolate transport', () async {
    final directory = Directory.systemTemp.createTempSync('bb-unread-v11-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/fixture.db');
    const guid = 'persistent-chat';
    final seed = Db.file(file);
    final oldStore = MessagingStore(seed);
    final id = await seed.write(
      (tx) => tx.insert('chats', {'guid': guid, 'has_unread_message': false, 'is_archived': false, 'is_pinned': false}),
    );
    final chat = (await oldStore.chatById(id))!;
    final old = await oldStore.addMessageToChat(
      Message(guid: 'existing-admission', appleChatGuid: guid, dateCreated: ms(t0), isFromMe: false),
      [],
      chat,
      Message(dateCreated: ms(0)),
      checkForMessageText: true,
      liveOriginGuid: guid,
    );
    await seed.close();
    final v10 = sqlite.sqlite3.open(file.path);
    try {
      v10.execute('DROP TABLE apple_read_cutoffs');
      v10.execute('PRAGMA user_version = 10');
    } finally {
      v10.dispose();
    }

    final upgraded = Db.file(file);
    final store = MessagingStore(upgraded);
    try {
      expect(await store.appleReadCutoffForGuid(guid), isNull);
      expect(
        (await upgraded.select('SELECT generation FROM live_unread_arrivals')).single['generation'],
        old['unreadGeneration'],
      );
      expect((await store.chatById(id))?.hasUnreadMessage, isTrue);
      await store.applyTimestampedAppleRead(guid, ms(t0 + 2000));
      expect(await upgraded.select('SELECT * FROM live_unread_arrivals'), isEmpty);
    } finally {
      await upgraded.close();
    }

    Future<Map<String, dynamic>> send(String messageGuid, int offset) => _writeLiveInWorker(file.path, {
      'messageData': Message(
        guid: messageGuid,
        appleChatGuid: guid,
        dateCreated: ms(t0 + offset),
        isFromMe: false,
      ).toMap(),
      'chatData': chat.toMap(),
      'latestMessageData': Message(dateCreated: ms(0)).toMap(),
      'checkForMessageText': true,
      'liveOriginGuid': guid,
    });
    final atCutoff = await send('reopened-at-cutoff', 2000);
    expect(atCutoff['unreadGeneration'], isNull);
    expect((atCutoff['liveOwner'] as Chat).hasUnreadMessage, isFalse);
    expect((atCutoff['liveMessage'] as Message).chat.targetId, id);
    final newer = await send('reopened-newer', 3000);
    expect(newer['unreadGeneration'], isNotEmpty);
    final owner = newer['liveOwner'] as Chat;
    expect(owner.id, id);
    expect(owner.hasUnreadMessage, isTrue);
    expect(owner.dbLatestMessage.target?.guid, 'reopened-newer');
  });

  storeTests((fixture) {
    late Chat chat;
    late Handle sender;
    late MethodChannelHandlers dispatcher;
    late _Notices notices;
    late _Chats chats;

    Future<Chat> load([Chat? c]) async => (await fixture().store.chatByGuid((c ?? chat).guid))!;
    Future<void> configure(Chat c) => fixture().db.write(
      (tx) => tx.execute('UPDATE chats SET group_id = ?, auto_send_read_receipts = 0 WHERE id = ?', [
        'group-${c.id}',
        c.id,
      ]),
    );
    Message message(String guid, int offset, {Chat? origin, bool read = false, bool fromMe = false, int item = 0}) =>
        Message(
          guid: guid,
          text: 'synthetic',
          dateCreated: ms(t0 + offset),
          dateRead: read ? ms(t0 + offset) : null,
          handleId: fromMe ? 0 : sender.originalROWID,
          isFromMe: fromMe,
          itemType: item,
          appleChatGuid: (origin ?? chat).guid,
          groupActionType: item == 3 ? 3 : null,
        );
    Future<bool> deliver(Message m, {Chat? origin}) async {
      const call = MethodCall('new-message');
      expect(dispatcher.hasHandlerFor(call.method), isTrue);
      return dispatcher.handle(call, {
        'data': jsonEncode({
          ...m.toMap(),
          'chats': [(await load(origin)).toMap()],
        }),
      });
    }

    Future<void> push(Message m, {Chat? origin}) async => expect(await deliver(m, origin: origin), isTrue);

    Future<Map<String, Object?>?> frontier([Chat? c]) async => (await fixture().db.select(
      'SELECT message_guid, generation FROM live_unread_arrivals WHERE chat_id = ?',
      [(c ?? chat).id],
    )).singleOrNull;

    Future<void> history(Message m) async {
      await fixture().store.syncBatch({
        'chatData': {
          'guid': chat.guid,
          'chatIdentifier': sender.address,
          'participants': [sender.toMap()],
          'hasUnreadMessage': false,
        },
        'messagesData': [m.toMap()],
      });
    }

    Future<bool> tap(String messageGuid, Object? generation, {Chat? target}) => dispatcher.handle(
      const MethodCall('MarkChatRead'),
      {'chatGuid': (target ?? chat).guid, 'messageGuid': messageGuid, 'unreadGeneration': generation},
    );

    Future<void> mark(bool read, {Chat? origin, int? readAt}) async {
      const call = MethodCall('chat-read-status-changed');
      expect(dispatcher.hasHandlerFor(call.method), isTrue);
      expect(
        await dispatcher.handle(call, {
          'data': {'chatGuid': (origin ?? chat).guid, 'read': read, 'readAt': ?readAt},
        }),
        isTrue,
      );
    }

    setUp(() async {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      isIsolateOverride = true;
      chats = _Chats(fixture);
      notices = _Notices()..headless = true;
      GetIt.I.registerSingleton<ChatsService>(chats);
      GetIt.I.registerSingletonAsync<NotificationsService>(() async => notices);
      await GetIt.I.isReady<NotificationsService>();
      GetIt.I.registerSingleton<IncomingMessageHandler>(IncomingMessageHandler(), dispose: (h) => h.dispose());
      GetIt.I.registerSingleton<ActionHandler>(ActionHandler());
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      sender = await fixture().handle('frontier@example.test', rowId: 1);
      chat = await fixture().chat('iMessage;-;${sender.address}', handles: [sender], identifier: sender.address);
      await configure(chat);
      dispatcher = MethodChannelHandlers(
        _Delegate(),
        markNotificationChatRead: (_) async => true,
      );
    });
    tearDown(() async {
      isIsolateOverride = false;
      chats.close();
      await GetIt.I.unregister<ChatsService>();
      await GetIt.I.unregister<NotificationsService>();
      await GetIt.I.unregister<IncomingMessageHandler>();
      await GetIt.I.unregister<ActionHandler>();
      await GetIt.I.unregister<SettingsService>();
    });

    _GateLiveWriter pauseWriter() {
      final gate = _GateLiveWriter(fixture().db);
      MessagingStore.use(gate);
      addTearDown(() => MessagingStore.use(fixture().store));
      return gate;
    }

    test('live arrival uses the SQLite owner when grouping changes after hydration', () async {
      final copy = await fixture().chat('SMS;-;${sender.address}', handles: [sender], identifier: sender.address);
      await configure(copy);
      expect((await fixture().store.shownChatByGuid(copy.guid))?.id, chat.id);
      final gate = pauseWriter();
      final ingress = push(message('refiled-live', 1000, origin: copy), origin: copy);
      try {
        await gate.entered.future;
        await fixture().store.softDeleteChat(chat.guid);
        expect((await fixture().store.shownChatByGuid(copy.guid))?.id, copy.id);
      } finally {
        gate.resume.complete();
      }
      await ingress;
      expect((await fixture().store.messageByGuid('refiled-live'))?.chat.targetId, copy.id);
      expect((await load()).dateDeleted, isNotNull);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await frontier(), isNull);
      expect((await load(copy)).hasUnreadMessage, isTrue);
      expect(await frontier(copy), {'message_guid': 'refiled-live', 'generation': isNotEmpty});
      expect(notices.shown, [(copy.guid, 'refiled-live')]);
    });

    test('deleting the exact Apple origin after hydration cannot revive it or mint a token', () async {
      final copy = await fixture().chat('SMS;-;${sender.address}', handles: [sender], identifier: sender.address);
      await configure(copy);
      final gate = pauseWriter();
      final ingress = push(message('deleted-origin-live', 1000, origin: copy), origin: copy);
      try {
        await gate.entered.future;
        await fixture().store.softDeleteChat(copy.guid);
      } finally {
        gate.resume.complete();
      }
      await ingress;
      expect((await load(copy)).dateDeleted, isNotNull);
      expect((await fixture().store.messageByGuid('deleted-origin-live'))?.appleChatGuid, copy.guid);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await frontier(), isNull);
      expect(await frontier(copy), isNull);
      expect(notices.shown, isEmpty);
    });

    test('Apple read committed first suppresses a previously staged older arrival', () async {
      GetIt.I.registerSingleton<SharedPreferencesService>(_ReadPrefs());
      addTearDown(() => GetIt.I.unregister<SharedPreferencesService>());
      final gate = pauseWriter();
      final ingress = push(message('late-before-read', 1000));
      try {
        await gate.entered.future;
        await mark(true, readAt: t0 + 2000);
        expect((await load()).hasUnreadMessage, isFalse);
      } finally {
        gate.resume.complete();
      }
      await ingress;
      expect((await fixture().store.messageByGuid('late-before-read'))?.chat.targetId, chat.id);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await frontier(), isNull);
      expect(notices.shown, isEmpty);
      await push(message('after-read', 3000));
      expect((await load()).hasUnreadMessage, isTrue);
      expect(notices.shown, [(chat.guid, 'after-read')]);
    });

    test('Apple read committed second clears an existing admission and its token', () async {
      final copy = await fixture().chat('SMS;-;${sender.address}', handles: [sender], identifier: sender.address);
      await configure(copy);
      await push(message('arrival-first', 1000, origin: copy), origin: copy);
      final first = (await frontier())!;
      expect((await load()).hasUnreadMessage, isTrue);
      expect(notices.shown, [(chat.guid, 'arrival-first')]);
      await mark(true, readAt: t0 + 2000, origin: copy);
      expect((await fixture().store.appleReadCutoffForGuid(chat.guid))?.millisecondsSinceEpoch, t0 + 2000);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await frontier(), isNull);
      await push(message('older-delivered-late', 1500));
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await frontier(), isNull);
      await push(message('later-after-read', 3000));
      final latest = (await frontier())!;
      expect(await tap('arrival-first', first['generation']), isTrue);
      expect((await load()).hasUnreadMessage, isTrue);
      expect(await frontier(), latest);
      expect(notices.shown, [(chat.guid, 'arrival-first'), (chat.guid, 'later-after-read')]);
    });

    test('aborted Apple read rolls back cutoff, unread and existing authority together', () async {
      await push(message('before-rejected-read', 1000));
      final before = await frontier();
      await fixture().db.write(
        (tx) => tx.execute('''
        CREATE TRIGGER reject_read_retirement BEFORE DELETE ON live_unread_arrivals
        BEGIN SELECT RAISE(ABORT, 'reject read retirement'); END
      '''),
      );
      final rejected = throwsA(predicate<Object>((e) => e.toString().contains('reject read retirement')));
      await expectLater(mark(true, readAt: t0 + 3000), rejected);
      expect(await fixture().store.appleReadCutoffForGuid(chat.guid), isNull);
      expect((await load()).hasUnreadMessage, isTrue);
      expect(await frontier(), before);
      await fixture().db.write((tx) => tx.execute('DROP TRIGGER reject_read_retirement'));
      await push(message('before-rejected-cutoff', 2000));
      expect((await frontier())?['message_guid'], 'before-rejected-cutoff');
      expect(notices.shown, [(chat.guid, 'before-rejected-read'), (chat.guid, 'before-rejected-cutoff')]);
      await mark(true, readAt: t0 + 3000);
      expect((await fixture().store.appleReadCutoffForGuid(chat.guid))?.millisecondsSinceEpoch, t0 + 3000);
      expect(await frontier(), isNull);
    });

    test('a rejected post-insert chat save cannot lose a committed live alert', () async {
      // Keep isNewer false so this isolates the awaited post-save upsert, not
      // the separate fire-and-forget latest projection.
      await history(message('import', 2000));
      await fixture().db.write(
        (tx) => tx.execute('''
        CREATE TRIGGER reject_post_insert_chat_save BEFORE UPDATE OF mute_type ON chats
        WHEN NEW.id = ${chat.id} AND EXISTS (SELECT 1 FROM messages WHERE guid = 'committed-live')
        BEGIN SELECT RAISE(ABORT, 'post-insert chat save rejected'); END
      '''),
      );
      // Capture the reply, then establish that the transaction had already
      // succeeded even on the pre-fix failure path.
      final reply = await deliver(message('committed-live', 1000)).then<Object>((v) => v, onError: (Object e) => e);
      expect((await fixture().store.messageByGuid('committed-live'))?.chat.targetId, chat.id);
      expect((await load()).hasUnreadMessage, isTrue);
      expect(await frontier(), {'message_guid': 'committed-live', 'generation': isNotEmpty});
      expect(reply, isTrue);
      expect(notices.shown, [(chat.guid, 'committed-live')]);
      await push(message('committed-live', 1000));
      expect(notices.shown, [(chat.guid, 'committed-live')]);
    });

    test('an actual optional unarchive failure is logged without losing the live notice', () async {
      GetIt.I<SettingsService>().settings.unarchiveOnNewMessage.value = true;
      await (await load()).toggleArchivedAsync(true);
      await fixture().db.write(
        (tx) => tx.execute('''
        CREATE TRIGGER reject_unarchive BEFORE UPDATE OF is_archived ON chats
        WHEN NEW.id = ${chat.id} AND OLD.is_archived = 1 AND NEW.is_archived = 0
        BEGIN SELECT RAISE(ABORT, 'optional unarchive rejected'); END
      '''),
      );
      await push(message('live-while-archived', 1000));
      expect((await load()).isArchived, isTrue);
      expect((await load()).hasUnreadMessage, isTrue);
      expect((await frontier())?['message_guid'], 'live-while-archived');
      expect(notices.shown, [(chat.guid, 'live-while-archived')]);
      await fixture().db.write((tx) => tx.execute('DROP TRIGGER reject_unarchive'));
      await push(message('live-unarchives', 2000));
      expect((await load()).isArchived, isFalse);
      expect(notices.shown, [(chat.guid, 'live-while-archived'), (chat.guid, 'live-unarchives')]);
    });

    test('live arrival below imported preview marks unread and alerts without moving the preview', () async {
      await history(message('import', 2000));
      expect((await load()).hasUnreadMessage, isFalse);
      expect((await load()).dbLatestMessage.target?.guid, 'import');
      expect(notices.shown, isEmpty);
      expect(await frontier(), isNull);
      await push(message('fresh-live', 1000));
      expect((await fixture().store.messageByGuid('fresh-live'))?.chat.targetId, chat.id);
      expect((await load()).dbLatestMessage.target?.guid, 'import');
      expect(notices.shown, [(chat.guid, 'fresh-live')]);
      expect((await load()).hasUnreadMessage, isTrue, reason: 'a qualifying live arrival cannot alert yet stay read');
      expect(await frontier(), {'message_guid': 'fresh-live', 'generation': isNotEmpty});
    });

    test('muted equal-date arrival supersedes the last token without a new alert', () async {
      await push(message('first', 1000));
      final first = (await frontier())!;
      expect(first['message_guid'], 'first');
      expect(notices.generations, [first['generation']]);
      await history(message('historical-preview', 3000));
      expect(await frontier(), first);
      await (await load()).toggleMuteAsync(true);
      await push(message('muted', 1000));
      final muted = (await frontier())!;
      expect(muted['message_guid'], 'muted');
      expect(muted['generation'], isNot(first['generation']));
      expect((await load()).hasUnreadMessage, isTrue);
      expect((await load()).dbLatestMessage.target?.guid, 'historical-preview');
      expect(notices.shown, [(chat.guid, 'first')]);
      expect(notices.generations, [first['generation']], reason: 'presentation keeps its saved generation');
      expect(await tap('first', notices.generations.single), isTrue);
      expect((await load()).hasUnreadMessage, isTrue, reason: 'older tap must preserve the newer muted unread');
      expect(await frontier(), muted);
      expect(await tap('muted', muted['generation']), isTrue);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await frontier(), isNull);
      await push(message('next', 1000));
      final next = await frontier();
      expect(next?['message_guid'], 'next');
      expect(await tap('muted', muted['generation']), isTrue);
      expect((await load()).hasUnreadMessage, isTrue);
      expect(await frontier(), next);
    });

    test('tap compares after the already-held arrival writer commits', () async {
      await push(message('old', 1000));
      final old = (await frontier())!;
      final currentChat = await load();
      final staged = Completer<void>();
      final release = Completer<void>();
      final writer = fixture().db.write((_) async {
        final result = await fixture().store.addMessageToChat(
          message('new', 1000),
          [],
          currentChat,
          Message(dateCreated: ms(0)),
          checkForMessageText: true,
          liveOriginGuid: chat.guid,
        );
        staged.complete();
        await release.future;
        return result;
      });
      // Propagate writer setup errors without waiting forever on the staging gate.
      await Future.any([staged.future, writer]);
      final tapping = tap('old', old['generation']);
      release.complete();
      final newer = await writer;
      expect(newer['unreadGeneration'], isNotEmpty);
      expect(await tapping, isTrue);
      expect((await load()).hasUnreadMessage, isTrue);
      expect(await frontier(), {'message_guid': 'new', 'generation': newer['unreadGeneration']});
    });

    for (final (label, trigger) in [
      ('message', 'BEFORE INSERT ON messages'),
      ('unread', 'BEFORE UPDATE OF has_unread_message ON chats'),
      ('token', 'BEFORE INSERT ON live_unread_arrivals'),
    ]) {
      test('a failed $label write rolls back the live admission and does not alert', () async {
        await fixture().db.write(
          (tx) => tx.execute("CREATE TRIGGER reject_arrival $trigger BEGIN SELECT RAISE(ABORT, 'reject arrival'); END"),
        );
        final arrival = message('rejected', 1000);
        await expectLater(deliver(arrival), throwsA(predicate((Object e) => e.toString().contains('reject arrival'))));
        expect(await fixture().store.messageByGuid('rejected'), isNull);
        expect((await load()).hasUnreadMessage, isFalse);
        expect(await frontier(), isNull);
        expect(notices.shown, isEmpty);
        await fixture().db.write((tx) => tx.execute('DROP TRIGGER reject_arrival'));
        await push(arrival);
        expect((await load()).hasUnreadMessage, isTrue);
        expect((await frontier())?['message_guid'], 'rejected');
        expect(notices.shown, [(chat.guid, 'rejected')]);
      });
    }

    test('production new-message retry and replay of previously imported GUID do not author unread or alert', () async {
      final live = message('live', 2000);
      await push(live);
      expect((await load()).hasUnreadMessage, isTrue);
      expect(notices.shown, [(chat.guid, 'live')]);
      await mark(true);
      expect((await load()).hasUnreadMessage, isFalse);
      final beforeReplay = await frontier();
      // Re-create the queue to drop volatile dedup; SQLite identity must suffice.
      await GetIt.I.unregister<IncomingMessageHandler>();
      GetIt.I.registerSingleton<IncomingMessageHandler>(IncomingMessageHandler(), dispose: (h) => h.dispose());
      await push(live);
      final imported = message('import', 4000);
      await history(imported);
      await push(imported);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await frontier(), beforeReplay);
      expect(notices.shown, [(chat.guid, 'live')]);
    });

    test('production muted inbound authors unread without alert, already-read inbound authors neither', () async {
      final muted = await load();
      muted.muteType = 'mute';
      await muted.saveAsync(updateMuteType: true);
      await push(message('muted-live', 1000));
      expect((await load()).hasUnreadMessage, isTrue);
      await mark(true);
      await push(message('already-read', 2000, read: true));
      expect((await load()).hasUnreadMessage, isFalse);
      expect(notices.shown, isEmpty);
    });

    test('notification taps and Apple read events target the live folded owner', () async {
      final copy = await fixture().chat('SMS;-;${sender.address}', handles: [sender], identifier: sender.address);
      await configure(copy);
      expect((await fixture().store.shownChatByGuid(copy.guid))?.id, chat.id);
      await push(message('copy-live', 1000, origin: copy), origin: copy);
      final m = (await fixture().store.messageByGuid('copy-live'))!;
      expect(m.chat.targetId, chat.id);
      expect(m.appleChatGuid, copy.guid);
      expect(notices.shown, [(chat.guid, 'copy-live')]);
      expect((await frontier())?['message_guid'], 'copy-live');
      expect(await frontier(copy), isNull);
      expect((await load()).hasUnreadMessage, isTrue);
      expect((await load(copy)).hasUnreadMessage, isFalse);
      final generation = (await frontier())?['generation'];
      expect(await tap('copy-live', generation), isTrue); // Native shows the canonical GUID.
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await frontier(), isNull);
      await push(message('copy-next', 2000, origin: copy), origin: copy);
      final nextGeneration = (await frontier())?['generation'];
      expect(await tap('copy-next', nextGeneration, target: copy), isTrue);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await frontier(), isNull);
      await push(message('copy-apple-read', 3000, origin: copy), origin: copy);
      expect((await load()).hasUnreadMessage, isTrue);
      await mark(true, origin: copy);
      expect((await load()).hasUnreadMessage, isFalse);
    });

    test('production flagged manual reassertion and Apple event differ from matching catch-up snapshot', () async {
      await push(message('live', 1000));
      final seen = await load();
      chats.visible = [seen];
      final before = (await fixture().store.chatByGuid(chat.guid))!;
      final plan = planAppleStateCatchUp(
        [before],
        AppleStateSnapshot(readByChat: {chat.guid: false}),
        shownNotificationIds: {},
      );
      expect(plan.readStateChanges, isEmpty);
      // Use ABORT only after establishing unread, to distinguish a real same-bit write from no write.
      await fixture().db.write(
        (tx) => tx.execute('''
        CREATE TRIGGER reject_unread_reassert BEFORE UPDATE OF has_unread_message ON chats
        WHEN OLD.id = ${chat.id} AND OLD.has_unread_message = 1 AND NEW.has_unread_message = 1
        BEGIN SELECT RAISE(ABORT, 'reassertion reached SQLite'); END
      '''),
      );
      final reassertion = throwsA(predicate<Object>((e) => e.toString().contains('reassertion reached SQLite')));
      await AppleStateCatchUp.apply(AppleStateSnapshot(readByChat: {chat.guid: false}));
      await expectLater(seen.toggleHasUnreadAsync(true, force: true, privateMark: false), reassertion);
      // This harness has no mounted state: server path writes with force. The mounted equal-bit skip is traced separately.
      await expectLater(mark(false), reassertion);
      expect((await load()).hasUnreadMessage, isTrue);
    });

    test('production differing Apple catch-up snapshot applies local read', () async {
      await push(message('live', 1000));
      final before = await load();
      expect(before.hasUnreadMessage, isTrue);
      chats.visible = [before];
      await AppleStateCatchUp.apply(AppleStateSnapshot(readByChat: {chat.guid: true}));
      expect((await load()).hasUnreadMessage, isFalse);
    });

    test('production archive preserves unread; mark-all and soft deletion clear it locally', () async {
      await push(message('live', 1000));
      expect((await load()).hasUnreadMessage, isTrue);
      expect(await dispatcher.handle(const MethodCall('ArchiveChat'), {'chatGuid': chat.guid}), isTrue);
      expect((await load()).isArchived, isTrue);
      expect((await load()).hasUnreadMessage, isTrue);
      await ChatInterface.markAllChatsRead(chatIds: [chat.id!], shouldMarkOnServer: false);
      expect((await load()).hasUnreadMessage, isFalse);
      await mark(false);
      expect((await load()).hasUnreadMessage, isTrue);
      await fixture().store.softDeleteChat(chat.guid);
      expect((await load()).hasUnreadMessage, isFalse);
      expect((await load()).dateDeleted, isNotNull);
    });
  });
}
