import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/accepted_message.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/notification_reply.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_messaging_actions.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import '../../../database/store/store_fixture.dart';

class _Delegate implements MethodChannelServiceDelegate {
  @override
  final bool headless = true;
  @override
  bool shouldIgnoreMessage = false;
  @override
  bool isRunning = false;
  @override
  Uint8List? previousArt;
}

class _ReadMarker extends SharedPreferencesMessagingActions {
  _ReadMarker(super.service);
  @override
  Future<DateTime?> getChatReadAt(String chatGuid) async => null;
}

class _Background extends LifecycleService {
  @override
  bool get isAlive => false;
}

class _Notices extends NotificationsService {
  final failed = Completer<void>();

  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async {
    if (!failed.isCompleted) failed.complete();
  }
}

class _HeldChatLookupStore implements MessagingStore {
  _HeldChatLookupStore(this.inner);
  final MessagingStore inner;
  final captured = Completer<void>();
  final release = Completer<void>();
  bool held = false;

  @override
  Db get db => inner.db;

  @override
  Future<Message?> messageById(int id) => inner.messageById(id);

  @override
  Future<Chat?> chatByGuid(String guid) async {
    final chat = await inner.chatByGuid(guid);
    if (!held) {
      held = true;
      captured.complete();
      await release.future;
    }
    return chat;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _epoch = 'fixture-live-process';
const _call = MethodCall('ReplyChat');

Future<Object> _reply(MethodChannelHandlers handler, Map<String, dynamic> args) async {
  try {
    return (await handler.handle(_call, args)) as Object;
  } on PlatformException catch (error) {
    return error.code;
  }
}

// Reopen SQLite in a separate Dart isolate, modeling another engine in the
// same native process. There is deliberately no initialized HTTP transport.
Future<Object> _replay(String path, String origin, Map<String, dynamic> args, {String epoch = _epoch}) =>
    Isolate.run(() async {
      Database.initComplete.complete();
      GetIt.I.registerSingleton(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton(HttpService()..originOverride = origin);
      GetIt.I.registerSingleton(OutgoingMessageHandler());
      final db = Db.file(File(path));
      MessagingStore.use(MessagingStore(db));
      try {
        return await _reply(MethodChannelHandlers(_Delegate(), replyProcessEpoch: epoch), args);
      } finally {
        await db.close();
      }
    });

void main() {
  final tmp = <Directory>[];
  tearDown(() {
    for (final dir in tmp) {
      dir.deleteSync(recursive: true);
    }
    tmp.clear();
  });
  for (final (label, completedDdl) in [
    ('uninterrupted', 0),
    ('after first column', 1),
    ('after second column', 2),
    ('after all columns', 3),
    ('after index with unread schema already installed', 4),
  ]) {
    test('v10 upgrade preserves the replay fence on reopen ($label)', () async {
      final directory = Directory.systemTemp.createTempSync('notification-reply-v10-');
      final file = File('${directory.path}/reply.sqlite');
      addTearDown(() => directory.deleteSync(recursive: true));
      // Keep the normal schema and reconstruct only the auxiliary v10 table.
      final initial = Db.file(file);
      await initial.select('PRAGMA user_version');
      await initial.close();
      final legacy = sqlite3.open(file.path);
      try {
        legacy.execute('DROP TABLE notification_replies');
        if (completedDdl < 4) {
          legacy.execute('DROP TABLE live_unread_arrivals');
          legacy.execute('DROP TABLE apple_read_cutoffs');
        }
        legacy.execute("""
        CREATE TABLE notification_replies (
          gesture_id TEXT PRIMARY KEY NOT NULL, work_id TEXT UNIQUE NOT NULL,
          envelope_hash TEXT NOT NULL, config_hash TEXT NOT NULL, part_hash TEXT NOT NULL,
          temp_guid TEXT UNIQUE NOT NULL, row_id INTEGER NOT NULL,
          phase TEXT NOT NULL CHECK (phase IN ('prepared', 'dispatching', 'accepted', 'unconfirmed')),
          owner_epoch TEXT, accepted_guid TEXT,
          CHECK ((phase = 'prepared') = (owner_epoch IS NULL)),
          CHECK ((phase = 'accepted') = (accepted_guid IS NOT NULL))
        )
      """);
        legacy.execute("INSERT INTO notification_replies VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", [
          'gesture',
          'work',
          'envelope',
          'config',
          'part',
          'temp-old',
          42,
          'dispatching',
          'old-owner',
          null,
        ]);
        legacy.execute('PRAGMA user_version = 10');
        // Stage historical reply DDL prefixes, including the complete combined DDL at an old version.
        for (final statement in [
          'ALTER TABLE notification_replies ADD COLUMN claimed_origin_guid TEXT',
          'ALTER TABLE notification_replies ADD COLUMN permanent_guid TEXT',
          'ALTER TABLE notification_replies ADD COLUMN permanent_row_id INTEGER',
          'CREATE UNIQUE INDEX notification_reply_permanent_owner ON notification_replies (permanent_guid)',
        ].take(completedDdl)) {
          legacy.execute(statement);
        }
        expect(legacy.select('PRAGMA user_version').single.values.single, 10);
      } finally {
        legacy.dispose();
      }
      final expected = <String, Object?>{
        'gesture_id': 'gesture',
        'work_id': 'work',
        'envelope_hash': 'envelope',
        'config_hash': 'config',
        'part_hash': 'part',
        'temp_guid': 'temp-old',
        'row_id': 42,
        'phase': 'dispatching',
        'owner_epoch': 'old-owner',
        'accepted_guid': null,
        'claimed_origin_guid': null,
        'permanent_guid': null,
        'permanent_row_id': null,
      };
      // Open once to migrate and again to verify persisted schema and data.
      for (var open = 0; open < 2; open++) {
        final reopened = Db.file(file);
        try {
          expect((await reopened.select('PRAGMA user_version')).single.values.single, 12);
          expect(await reopened.select('SELECT * FROM notification_replies'), [expected]);
          expect(await reopened.select('SELECT * FROM live_unread_arrivals'), isEmpty);
          expect(await reopened.select('SELECT * FROM apple_read_cutoffs'), isEmpty);
          final indexes = await reopened.select('PRAGMA index_list(notification_replies)');
          expect(indexes.singleWhere((row) => row['name'] == 'notification_reply_permanent_owner')['unique'], 1);
          final ownerIndex = await reopened.select('PRAGMA index_info(notification_reply_permanent_owner)');
          expect(ownerIndex.single['name'], 'permanent_guid');
          expect((await reopened.select('PRAGMA integrity_check')).single.values.single, 'ok');
        } finally {
          await reopened.close();
        }
      }
    });
  }
  storeTests((fixture) {
    for (final (label, ambiguous, delivered, sentOnly, edge) in [
      ('definitive rejection', false, false, false, ''),
      ('missing confirmation', true, false, false, ''),
      ('late rejection after clean delivery', false, true, false, ''),
      ('sent-only resolves missing confirmation', true, false, true, ''),
      ('sent-only does not resolve explicit rejection', false, false, true, ''),
      ('link update ABORT rolls back promotion and can be retried', false, false, false, 'abort'),
      (
        'merged copies preserve the notification destination even with newer activity elsewhere',
        false,
        false,
        false,
        'merged-pinned',
      ),
      ('HTTP success joins the exact already-promoted row', false, false, false, 'success'),
      ('Mark Read while Reply response is held', false, false, false, 'held-mark-read'),
      ('Mark Read before Reply starts', false, false, false, 'mark-read-first'),
      ('deleted permanent owner is not matched to a recreated GUID', false, false, false, 'recreated'),
      ('fresh epoch accepts a clean receipt on the exact promoted row', false, true, false, 'fresh-epoch'),
      ('message status and reply ledger roll back together on settlement ABORT', true, false, false, 'settle-abort'),
      ('same content without explicit alias is not a permanent owner', false, false, false, 'no-alias'),
      ('dispose settles the durable reply currently dispatching', false, false, false, 'dispose-active'),
      ('dispose settles a durable reply already queued behind dispatch', false, false, false, 'dispose-queued'),
    ]) {
      final combinesMarkRead = edge == 'held-mark-read' || edge == 'mark-read-first';
      final httpSuccess = edge == 'success' || edge == 'merged-pinned' || combinesMarkRead;
      final testName = combinesMarkRead
          ? '#3/#15: $label preserves unread authority and sends once per Reply gesture'
          : 'redelivery polls one reply and the queue advances before its late outcome ($label)';
      test(testName, () async {
        if (!Database.initComplete.isCompleted) Database.initComplete.complete();
        isIsolateOverride = true;
        addTearDown(() => isIsolateOverride = false);
        T register<T extends Object>(T service) {
          GetIt.I.registerSingleton<T>(service);
          addTearDown(() => GetIt.I.unregister<T>());
          return service;
        }

        final prefs = register(SharedPreferencesService());
        prefs.messaging = _ReadMarker(prefs);
        register(SettingsService()..settings = (Settings()..apiTimeout.value = 600));
        register(ChatsService());
        register<LifecycleService>(_Background());
        final notices = _Notices();
        register<NotificationsService>(notices);
        register(OutgoingMessageHandler());
        final f = fixture();
        final dir = Directory.systemTemp.createTempSync('notification-reply-test-');
        register(FilesystemService()..appDocDir = dir);
        final file = File('${dir.path}/test.sqlite');
        await f.db.close();
        f.db = Db.file(file);
        f.store = MessagingStore(f.db);
        MessagingStore.use(f.store);
        tmp.add(dir);

        final handle = await f.handle('reply@example.com');
        final seeded = await f.chat('iMessage;-;reply@example.com', handles: [handle]);
        await f.db.write((tx) => tx.execute('UPDATE chats SET group_id = ? WHERE id = ?', ['fixture', seeded.id]));
        final chat = (await f.store.chatByGuid(seeded.guid))!;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final http = register(HttpService()..originOverride = 'http://127.0.0.1:${server.port}');
        await http.init();
        final firstPost = Completer<String>();
        final followingPost = Completer<void>();
        final release = Completer<void>();
        final sent = <String>[];
        addTearDown(() async {
          if (!release.isCompleted) release.complete();
          http.dio.close(force: true);
          await server.close(force: true);
        });
        server.listen((request) async {
          expect(request.method, 'POST');
          expect(request.uri.path, endsWith('/message/text'));
          final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
          final text = body['message'] as String;
          sent.add(text);
          request.response.headers.contentType = ContentType.json;
          if (text == 'first reply' && edge == 'merged-pinned') expect(body['chatGuid'], chat.guid);
          if (text == 'first reply' && !firstPost.isCompleted) {
            firstPost.complete(body['tempGuid'] as String);
            await release.future;
            if (httpSuccess) {
              request.response.write(
                jsonEncode({
                  'data': Message(
                    guid: 'promoted-reply',
                    dateCreated: ms(t0),
                    isFromMe: true,
                    isSent: true,
                    text: text,
                  ).toMap(),
                }),
              );
            } else {
              request.response
                ..statusCode = ambiguous ? 200 : 400
                ..write(ambiguous ? '{"data":null}' : '{"status":400,"message":"Synthetic rejection"}');
            }
          } else {
            if (text == 'following send') followingPost.complete();
            request.response.write(
              jsonEncode({
                'data': Message(
                  guid: 'accepted-${sent.length}',
                  dateCreated: DateTime.now(),
                  isFromMe: true,
                  isSent: true,
                  text: text,
                ).toMap(),
              }),
            );
          }
          await request.response.close();
        });

        final args = {
          'protocolVersion': 1,
          'chatGuid': chat.guid,
          'messageGuid': 'incoming',
          'text': 'first reply',
          'workId': 'd9a3edad-d770-4815-adad-f67ef45261d9',
          'gestureId': '5191611b-6067-420a-af41-241160455719',
          'presentationToken': '1244dae5-25df-4e31-b6ff-09891f942f61',
          'notificationId': 42,
          'tag': 'fixture-notification',
        };
        final handler = MethodChannelHandlers(
          _Delegate(),
          replyProcessEpoch: _epoch,
          markNotificationChatRead: (_) async => true,
        );
        const notConfirmed = 'reply-not-confirmed';
        Future<Map<String, Object?>> receipt(Map<String, dynamic> envelope) async => (await f.db.select(
          'SELECT * FROM notification_replies WHERE gesture_id = ?',
          [envelope['gestureId']],
        )).single;

        // Same destination and identities as the positive control, but no version.
        expect(await _reply(handler, {...args}..remove('protocolVersion')), notConfirmed);
        expect(await f.db.select('SELECT * FROM notification_replies'), isEmpty);
        expect(await f.db.select('SELECT id FROM messages'), isEmpty);
        expect(sent, isEmpty);

        const markRead = MethodCall('MarkChatRead');
        Future<bool?> unread() => f.store.chatUnread(chat.id!, chat.guid);
        Future<List<Map<String, Object?>>> arrivals() => f.db.select('SELECT * FROM live_unread_arrivals');
        Future<Map<String, dynamic>> admit(String guid, int timestamp) async {
          final result = await f.store.addMessageToChat(
            Message(guid: guid, dateCreated: ms(timestamp), isFromMe: false, appleChatGuid: chat.guid),
            [],
            chat,
            Message(dateCreated: ms(0)),
            liveOriginGuid: chat.guid,
            checkForMessageText: true,
          );
          expect(result['unreadGeneration'], isNotEmpty);
          return {'chatGuid': chat.guid, 'messageGuid': guid, 'unreadGeneration': result['unreadGeneration']};
        }

        Future<void> readCurrent(Map<String, dynamic> payload) async {
          expect(await unread(), isTrue);
          expect(await handler.handle(markRead, payload).timeout(const Duration(seconds: 5)), isTrue);
          expect(await unread(), isFalse, reason: 'acknowledging a current action must actually clear stored unread');
          expect(await arrivals(), isEmpty);
        }

        final tap = combinesMarkRead
            ? {
                ...await admit(args['messageGuid'] as String, t0 - 1000),
                'notificationId': args['notificationId'],
                'tag': args['tag'],
                'readPresentation': 'fixture-read-presentation',
              }
            : null;
        if (edge == 'mark-read-first') {
          await readCurrent(tap!);
          expect(await f.db.select('SELECT * FROM notification_replies'), isEmpty);
          expect(sent, isEmpty);
        }

        if (edge == 'merged-pinned') {
          final newerCopy = await f.chat('SMS;-;reply@example.com', handles: [handle]);
          await f.db.write((tx) async {
            await tx.execute('UPDATE chats SET thread_key = ? WHERE id IN (?, ?)', [
              'reply-thread',
              chat.id,
              newerCopy.id,
            ]);
          });
          await f.message('incoming', chat, t0, from: handle, appleChatGuid: chat.guid);
          await f.message(
            'newer-other-copy',
            chat,
            t0 + 1,
            appleChatGuid: newerCopy.guid,
            edit: (m) => m.isSent = true,
          );
        }

        var firstSettled = false;
        final first = _reply(handler, args).whenComplete(() => firstSettled = true);
        final temp = await firstPost.future.timeout(const Duration(seconds: 5));
        final rowId = (await f.store.messageByGuid(temp))!.id;
        expect(await receipt(args), containsPair('row_id', rowId));
        expect(await receipt(args), containsPair('phase', 'dispatching'));
        if (edge == 'dispose-active') {
          OutgoingMsgHandler.dispose();
          expect(await first.timeout(const Duration(seconds: 5)), notConfirmed);
          expect(firstSettled, isTrue);
          expect(sent, ['first reply']);
          return;
        }
        if (edge == 'dispose-queued') {
          final queuedArgs = {
            ...args,
            'text': 'queued durable reply',
            'workId': 'bf8e1e9d-5af6-4d05-bd14-cd855b986467',
            'gestureId': 'adbb3936-a04b-4ae3-9c46-d37c83dc0c2e',
            'presentationToken': '895cdffa-2b47-436c-b543-30773c253bb8',
          };
          final durable = NotificationReply.fromEnvelope(queuedArgs, _epoch)!;
          final prepared = await OutgoingMsgHandler.prepareDurableReply(durable, queuedArgs['text'] as String);
          expect(prepared.phase, 'prepared');
          final queued = OutgoingMsgHandler.queueDurableReply(durable, prepared.chat!, prepared.message!);
          OutgoingMsgHandler.dispose();
          expect(await queued.timeout(const Duration(seconds: 5)), ReplySendOutcome.unconfirmed);
          expect(sent, ['first reply']);
          return;
        }
        // Simulate a WorkManager deadline, not native WorkManager execution.
        expect(await _replay(file.path, http.origin, args), isFalse);
        List<Map<String, Object?>>? newerAuthority;
        if (tap != null) {
          final dispatching = await receipt(args);
          if (edge == 'held-mark-read') {
            await readCurrent(tap);
          } else {
            expect(await unread(), isFalse, reason: 'submitting Reply must not undo the prior Mark Read');
            expect(await arrivals(), isEmpty);
          }
          expect(await receipt(args), dispatching, reason: 'Mark Read must leave the durable dispatch claim intact');
          final newer = await admit('newer-incoming', t0 + 1000);
          expect(newer['unreadGeneration'], isNot(tap['unreadGeneration']));
          expect(await unread(), isTrue);
          newerAuthority = await arrivals();
          expect(
            newerAuthority.single,
            allOf(
              containsPair('chat_id', chat.id),
              containsPair('message_guid', newer['messageGuid']),
              containsPair('generation', newer['unreadGeneration']),
            ),
          );
          expect(sent, ['first reply']);
        } else {
          final nextDone = Completer<void>();
          await OutgoingMsgHandler.queue(
            OutgoingMessage(
              chat: chat,
              message: Message(text: 'following send', isFromMe: true, dateCreated: DateTime.now()),
              completer: nextDone,
            ),
          );
          await followingPost.future.timeout(const Duration(seconds: 5));
          await nextDone.future.timeout(const Duration(seconds: 5));
        }
        expect(release.isCompleted, isFalse, reason: 'the loopback server still owes the first HTTP response');
        expect(firstSettled, isFalse, reason: 'the original Reply must still be waiting for its outcome');
        expect(await _replay(file.path, http.origin, args), isFalse);
        // The late HTTP result must resolve against a distinct, already-promoted
        // row; matching by content/timestamp or only looking up temp GUID is wrong.
        final existing = await f.message(
          'promoted-reply',
          chat,
          t0,
          text: 'first reply',
          deliveredMs: delivered ? t0 + 1 : null,
        );
        expect(existing.id, isNot(rowId));
        Future<Message> promote() => reconcileAcceptedMessage(
          chat,
          temp,
          Message(
            guid: 'promoted-reply',
            dateCreated: ms(t0),
            isFromMe: true,
            text: 'first reply',
            isSent: sentOnly ? true : null,
          ),
        );
        if (edge == 'abort') {
          final tempBefore = (await f.db.select('SELECT * FROM messages WHERE guid = ?', [temp])).single;
          final permanentBefore = (await f.db.select('SELECT * FROM messages WHERE id = ?', [existing.id])).single;
          final recordBefore = await receipt(args);
          await f.db.write(
            (tx) => tx.execute("""
            CREATE TRIGGER reject_reply_link BEFORE UPDATE OF permanent_guid ON notification_replies
            BEGIN SELECT RAISE(ABORT, 'fixture: reject reply link'); END
          """),
          );
          await expectLater(promote(), throwsA(predicate((e) => e.toString().contains('fixture: reject reply link'))));
          expect(await receipt(args), recordBefore);
          expect((await f.db.select('SELECT * FROM messages WHERE guid = ?', [temp])).single, tempBefore);
          expect((await f.db.select('SELECT * FROM messages WHERE id = ?', [existing.id])).single, permanentBefore);
          expect(
            await f.db.select('SELECT value FROM storage_meta WHERE key = ?', ['outgoing_attempt_alias:$temp']),
            isEmpty,
          );
          expect(await _replay(file.path, http.origin, args), isFalse);
          await f.db.write((tx) => tx.execute('DROP TRIGGER reject_reply_link'));
        }
        if (edge == 'no-alias') {
          expect(await receipt(args), containsPair('permanent_guid', null));
        } else {
          await promote();
          expect(await f.store.messageByGuid(temp), isNull);
          expect(
            await receipt(args),
            allOf(
              containsPair('permanent_guid', 'promoted-reply'),
              containsPair('permanent_row_id', existing.id),
              containsPair('phase', 'dispatching'),
            ),
          );
        }
        if (edge == 'recreated') {
          await f.store.deleteMessage('promoted-reply');
          final recreated = await f.message('promoted-reply', chat, t0, text: 'first reply');
          expect(recreated.id, isNot(existing.id));
        }
        expect(await _replay(file.path, http.origin, args), isFalse);
        if (edge == 'fresh-epoch' || edge == 'settle-abort') {
          // The original request is deliberately held; changing only the epoch
          // models a process restart without claiming native/process-death coverage.
          Future<Object> freshReplay() => _replay(file.path, http.origin, args, epoch: 'fixture-fresh-process');
          Future<Map<String, Object?>> permanentRow() async =>
              (await f.db.select('SELECT * FROM messages WHERE id = ?', [existing.id])).single;
          final before = await permanentRow();
          if (edge == 'settle-abort') {
            expect(before['error'], 0);
            final ledgerBefore = await receipt(args);
            // Fail at the ledger update only after the permanent message write.
            await f.db.write(
              (tx) => tx.execute('''
              CREATE TRIGGER reject_reply_settlement BEFORE UPDATE OF phase ON notification_replies
              WHEN NEW.phase = 'unconfirmed' AND EXISTS (
                SELECT 1 FROM messages WHERE id = NEW.permanent_row_id AND error <> 0
              )
              BEGIN SELECT RAISE(ABORT, 'fixture: reject reply settlement'); END
            '''),
            );
            await expectLater(
              freshReplay(),
              throwsA(predicate((e) => e.toString().contains('fixture: reject reply settlement'))),
            );
            expect(await permanentRow(), before);
            expect(await receipt(args), ledgerBefore);
            await f.db.write((tx) => tx.execute('DROP TRIGGER reject_reply_settlement'));
            expect(await freshReplay(), notConfirmed);
            expect((await permanentRow())['error'], isNot(0));
            expect(await receipt(args), containsPair('phase', 'unconfirmed'));
          } else {
            expect(await freshReplay(), isTrue);
            expect(await permanentRow(), before);
            expect(
              await receipt(args),
              allOf(containsPair('phase', 'accepted'), containsPair('accepted_guid', 'promoted-reply')),
            );
          }
          expect(await f.store.messageByGuid(temp), isNull);
          expect(sent, ['first reply', 'following send']);
        }
        release.complete();
        final outcome = await first.timeout(const Duration(seconds: 5));
        final promoted = (await f.store.messageByGuid('promoted-reply'))!;
        final replay = await _replay(file.path, http.origin, args);
        final settled = await receipt(args);
        expect(settled, containsPair('row_id', rowId));
        final expectedBeforeFresh = ['first reply', if (!combinesMarkRead) 'following send'];
        expect(sent, expectedBeforeFresh);
        if (tap != null) {
          expect(outcome, isTrue);
          expect(replay, isTrue);
          expect(settled, containsPair('accepted_guid', 'promoted-reply'));
          expect(await unread(), isTrue, reason: 'late Reply settlement must not clear a newer arrival');
          expect(await arrivals(), newerAuthority);
          expect(
            await handler.handle(markRead, tap),
            'mark-read-stale',
            reason: 'the consumed action is a terminal no-op',
          );
          expect(await unread(), isTrue);
          expect(await arrivals(), newerAuthority);
        }
        // A fresh user action can intentionally reply twice with identical text.
        final newWork = {
          ...args,
          'workId': 'd9a3edad-d770-4815-adad-f67ef45261d0',
          'gestureId': '5191611b-6067-420a-af41-241160455710',
        };
        expect(await _reply(handler, newWork), isTrue);
        expect(await _replay(file.path, http.origin, newWork), isTrue);
        final accepted = await receipt(newWork);
        expect(accepted, containsPair('phase', 'accepted'));
        expect(accepted['row_id'], isNot(anyOf(rowId, promoted.id)));
        expect(sent, [...expectedBeforeFresh, 'first reply']);
        if (tap != null) {
          expect(await receipt(args), settled);
          expect(await unread(), isTrue);
          expect(await arrivals(), newerAuthority);
        }

        final confirmed = delivered || (ambiguous && sentOnly) || httpSuccess;
        final notOwned = edge == 'recreated' || edge == 'no-alias';
        if (edge == 'no-alias') expect((await f.store.messageByGuid(temp))!.isSendUnconfirmed, isTrue);
        if (!notOwned) expect(promoted.id, existing.id);
        // Keep the original late-outcome expectations: failure must not be
        // hidden by the protocol/fixture migration.
        expect(
          {
            'outcome': outcome,
            'replay': replay,
            'phase': settled['phase'],
            'error': promoted.error,
            'delivered': promoted.isDelivered,
            'unconfirmed': promoted.isSendUnconfirmed,
            'failure notice': notices.failed.isCompleted,
          },
          {
            'outcome': confirmed ? true : notConfirmed,
            'replay': confirmed ? true : notConfirmed,
            'phase': confirmed ? 'accepted' : 'unconfirmed',
            'error': confirmed || notOwned ? 0 : isNot(0),
            'delivered': delivered,
            'unconfirmed': ambiguous && !confirmed,
            'failure notice': !ambiguous && !confirmed && !notOwned,
          },
        );
        if (edge == 'success') {
          // Stage the #3 v11 layout, retaining real receipts from the send above.
          // The fresh replay isolate must open/migrate it before using the ledger.
          await f.db.write((tx) async {
            await tx.execute('DROP TABLE live_unread_arrivals');
            await tx.execute('DROP TABLE apple_read_cutoffs');
            await tx.execute('PRAGMA user_version = 11');
          });
          expect((await f.db.select('PRAGMA user_version')).single.values.single, 11);
          expect(await _replay(file.path, http.origin, args, epoch: 'fixture-after-upgrade'), isTrue);
          expect((await f.db.select('PRAGMA user_version')).single.values.single, 12);
          expect(await receipt(args), settled);
          expect(await f.db.select('SELECT * FROM live_unread_arrivals'), isEmpty);
          expect(await f.db.select('SELECT * FROM apple_read_cutoffs'), isEmpty);
          expect(sent, ['first reply', 'following send', 'first reply']);
        }
      }, timeout: const Timeout(Duration(seconds: 25)));
    }

    test('replayed durable reply owns its persisted GUID before awaited reads finish', () async {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      T register<T extends Object>(T service) {
        GetIt.I.registerSingleton<T>(service);
        addTearDown(() async {
          if (GetIt.I.isRegistered<T>()) await GetIt.I.unregister<T>();
        });
        return service;
      }

      register(SettingsService()..settings = Settings());
      register(HttpService()..originOverride = 'http://127.0.0.1:1');
      register(ChatsService());
      final f = fixture();
      final chat = await f.chat('iMessage;-;replay-owner@example.com');
      final args = {
        'protocolVersion': 1,
        'chatGuid': chat.guid,
        'messageGuid': 'incoming-replay-owner',
        'text': 'durable replay',
        'workId': 'c74b315c-7f6a-4a14-9da2-7554a4b682ac',
        'gestureId': '50e2469d-22d6-4b52-a5f8-734b83ec1dfd',
        'presentationToken': 'b7669da9-ae25-4d7b-a00f-e8a9e31de2aa',
        'notificationId': 73,
        'tag': 'fixture-replay-owner',
      };
      final durable = NotificationReply.fromEnvelope(args, _epoch)!;
      final seedHandler = OutgoingMessageHandler();
      final prepared = await seedHandler.prepareDurableReply(durable, args['text'] as String);
      final persisted = prepared.message!;
      seedHandler.dispose();

      final heldStore = _HeldChatLookupStore(f.store);
      MessagingStore.use(heldStore);
      final replayHandler = OutgoingMessageHandler();
      addTearDown(() {
        if (!heldStore.release.isCompleted) heldStore.release.complete();
        replayHandler.dispose();
        MessagingStore.use(f.store);
      });

      final replay = replayHandler.prepareDurableReply(durable, args['text'] as String);
      await heldStore.captured.future.timeout(const Duration(seconds: 5));
      final duringReplay = await replayHandler.reconcileLoadedSend(chat, persisted);
      expect(duringReplay.sendStatus, MessageSendStatus.pending);
      heldStore.release.complete();
      expect((await replay).message?.guid, persisted.guid);
      expect((await f.store.messageByGuid(persisted.guid!))!.sendStatus, MessageSendStatus.pending);
    });
  });
}
