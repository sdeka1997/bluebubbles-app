// Explicit-run derivative of persisted_unread_frontier_probe.dart. Candidate boundaries are test-only.
import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/chat_repo.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

typedef Tap = ({String chat, String guid, String generation});

class Probe {
  Probe(this.file);
  final File file;
  late SqliteFixture f;
  late Handle sender;
  late Chat chat;
  Db get db => f.db;

  Future<void> open() async {
    f = SqliteFixture();
    await f.db.close();
    f.db = Db.file(file);
    MessagingStore.use(f.store);
  }

  Future<void> create() async {
    await open();
    await db.write(
      (tx) => tx.execute('''
      CREATE TABLE probe_unread_frontier (
        chat_id INTEGER PRIMARY KEY REFERENCES chats(id) ON DELETE CASCADE,
        message_guid TEXT NOT NULL, generation TEXT NOT NULL
      )'''),
    );
    sender = await f.handle('fixture@example.test', rowId: 1);
    chat = await f.chat('iMessage;-;fixture@example.test', handles: [sender], identifier: sender.address);
  }

  Future<Chat> addCopy() => f.chat('SMS;-;fixture@example.test', handles: [sender], identifier: sender.address);

  Message msg(String guid, int time, {String? origin, int item = 0, bool appRead = false}) => Message(
    guid: guid,
    text: 'synthetic',
    dateCreated: ms(time),
    dateRead: appRead ? ms(time) : null,
    isFromMe: false,
    handleId: sender.originalROWID,
    appleChatGuid: origin ?? chat.guid,
    itemType: item,
  );

  Future<Tap?> live(
    Message m,
    String generation, {
    String? source,
    DateTime? chatReadAt,
    Future<void> Function()? beforeCommit,
  }) => db.write((tx) async {
    final incomingGuid = source ?? chat.guid;
    final shown = (await f.store.shownChatByGuid(incomingGuid))!;
    // Test seam: use the real save, but keep the incoming unread decision in
    // THIS transaction rather than the production post-save Chat toggle.
    if (await f.store.messageByGuid(m.guid!) != null) return null;
    final added = await shown.addMessage(m, changeUnreadStatus: false);
    final accepted = added.message;
    // This committed admission is authoritative for both unread and the
    // downstream notice opportunity. Preview order has no vote.
    if (accepted.id == null ||
        accepted.guid != m.guid ||
        accepted.guid == null ||
        accepted.dateCreated == null ||
        accepted.dateDeleted != null ||
        accepted.isFromMe != false ||
        !accepted.isTranscriptVisible ||
        unreadAfterIncomingMessage(
              isFromMe: accepted.isFromMe!,
              dateRead: accepted.dateRead,
              dateCreated: accepted.dateCreated,
              chatReadAt: chatReadAt,
            ) !=
            true) {
      return null;
    }
    final found = await tx.select('SELECT chat_id FROM messages WHERE guid = ?', [m.guid]);
    if (found.single['chat_id'] != shown.id) throw StateError('unexpected filing');
    await ChatRepo(tx).setUnread(tx, [shown.id!], true);
    await tx.execute(
      '''INSERT INTO probe_unread_frontier(chat_id, message_guid, generation) VALUES (?, ?, ?)
          ON CONFLICT(chat_id) DO UPDATE SET message_guid = excluded.message_guid, generation = excluded.generation''',
      [shown.id, m.guid, generation],
    );
    await beforeCommit?.call();
    return (chat: incomingGuid, guid: m.guid!, generation: generation);
  });

  Future<void> importHistory(Message m) async {
    final chatData = <String, dynamic>{
      'guid': chat.guid,
      'chatIdentifier': sender.address,
      'participants': [sender.toMap()],
      'hasUnreadMessage': false,
    };
    await f.store.syncBatch({
      'chatData': chatData,
      'messagesData': [m.toMap()],
    });
  }

  Future<bool> unread() async => (await f.store.chatByGuid(chat.guid))!.hasUnreadMessage!;
  Future<String?> preview() async => (await f.store.chatByGuid(chat.guid))!.dbLatestMessage.target?.guid;
  Future<String?> generation() async =>
      (await db.select('SELECT generation FROM probe_unread_frontier WHERE chat_id = ?', [
            chat.id,
          ])).firstOrNull?['generation']
          as String?;

  Future<void> independentUnread(bool value) => db.write((tx) async {
    // Test seam for explicit/manual or server-authored state: no message can
    // claim this unread. Must invalidate even on a true -> true reassertion.
    await ChatRepo(tx).setUnread(tx, [chat.id!], value);
    await tx.execute('DELETE FROM probe_unread_frontier WHERE chat_id = ?', [chat.id]);
  });

  Future<bool> tap(Tap? action) => db.write((tx) async {
    if (action == null) return false;
    final origin = await ChatRepo(tx).byGuid(action.chat);
    if (origin == null || origin.dateDeleted != null) return false;
    final shown = await f.store.shownChatByGuid(action.chat);
    if (shown == null || shown.dateDeleted != null || shown.hasUnreadMessage != true) return false;
    final rows = await tx.select(
      '''
      SELECT tapped.id FROM messages tapped
      WHERE tapped.guid = ? AND tapped.chat_id = ? AND tapped.date_deleted_us IS NULL
        AND tapped.is_from_me = 0 AND tapped.date_created_us IS NOT NULL
        AND NOT (coalesce(tapped.item_type, 0) = 3 AND coalesce(tapped.group_action_type, 0) = 3)
        AND EXISTS (
          SELECT 1 FROM probe_unread_frontier u WHERE u.chat_id = tapped.chat_id
            AND u.message_guid = tapped.guid AND u.generation = ?
        )''',
      [action.guid, shown.id, action.generation],
    );
    if (rows.isEmpty) return false; // local typed no-op, not the native bool contract
    await ChatRepo(tx).setUnread(tx, [shown.id!], false);
    await tx.execute('DELETE FROM probe_unread_frontier WHERE chat_id = ?', [shown.id]);
    return true;
  });
}

class _NoticeSink extends NotificationsService {
  _NoticeSink() {
    headless = true;
  }
  final shown = <String>[];
  @override
  Future<void> createNotification(Chat chat, Message message, {bool silent = false, String? unreadGeneration}) async {
    shown.add(message.guid!);
  }
}

void main() {
  late Directory dir;
  late Probe p;
  setUpAll(() {
    if (!Database.initComplete.isCompleted) Database.initComplete.complete();
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    if (!GetIt.I.isRegistered<BaseLogger>()) GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
  });
  tearDownAll(() => GetIt.I.unregister<SettingsService>());
  setUp(() async {
    isIsolateOverride = true;
    dir = Directory.systemTemp.createTempSync('bb-frontier-');
    p = Probe(File('${dir.path}/fixture.sqlite'));
    await p.create();
  });
  tearDown(() async {
    isIsolateOverride = false;
    MessagingStore.use(null);
    await p.db.close();
    await dir.delete(recursive: true);
  });

  for (final (label, delta) in [('older creation/larger local ID', -1000), ('later creation/new preview', 1000)]) {
    test('history differential: $label does not block the genuine tap after reopen', () async {
      final tap = await p.live(p.msg('alert', t0), 'g1');
      expect(tap, isNotNull);
      final incoming = (await p.f.store.messageByGuid('alert'))!;
      await p.importHistory(p.msg('imported', t0 + delta));
      final imported = (await p.f.store.messageByGuid('imported'))!;
      expect(imported.id, greaterThan(incoming.id!));
      expect(imported.chat.targetId, p.chat.id);
      expect(imported.dateRead, isNull);
      expect(await p.preview(), delta > 0 ? 'imported' : 'alert');
      expect(await p.unread(), isTrue);
      await p.db.close();
      await p.open();
      expect(await p.generation(), 'g1');
      expect(await p.tap(tap), isTrue, reason: 'import did not create an unread arrival');
      expect(await p.unread(), isFalse);
      expect(await p.tap(tap), isFalse);
    });
  }

  for (final (label, delta, type) in [('later', 1000, 0), ('equal creation time', 0, 0), ('status row', 1000, 4)]) {
    test('$label arrival advances the frontier even when already unread', () async {
      final old = (await p.live(p.msg('first', t0), 'g1'))!;
      final next = (await p.live(p.msg('next', t0 + delta, item: type), 'g2'))!;
      expect(await p.preview(), type == 4 ? 'first' : 'next');
      expect(await p.generation(), 'g2');
      expect(await p.tap(old), isFalse);
      expect(await p.tap((chat: next.chat, guid: next.guid, generation: old.generation)), isFalse);
      expect(await p.unread(), isTrue);
      expect(await p.tap(next), isTrue);
      expect(await p.unread(), isFalse);
    });
  }

  test('live arrival after history import replaces authority, not the import itself', () async {
    final old = (await p.live(p.msg('first', t0), 'g1'))!;
    await p.importHistory(p.msg('imported', t0 + 1));
    expect(await p.generation(), 'g1');
    final next = (await p.live(p.msg('next', t0 + 2), 'g2'))!;
    await p.db.close();
    await p.open();
    expect(await p.tap(old), isFalse);
    expect(await p.tap((chat: next.chat, guid: 'first', generation: next.generation)), isFalse);
    expect(await p.unread(), isTrue);
    expect(await p.tap(next), isTrue);
  });

  test('one committed live decision drives unread frontier and permits notice below imported preview', () async {
    final sink = _NoticeSink();
    Future<Tap?> liveAndPresent(Message message, String generation, {DateTime? chatReadAt}) async {
      final tap = await p.live(message, generation, chatReadAt: chatReadAt);
      if (tap != null) {
        final accepted = (await p.f.store.messageByGuid(tap.guid))!;
        final shown = (await p.f.store.shownChatByGuid(tap.chat))!;
        // Observe committed admission before calling real notification policy;
        // only platform delivery is stubbed. No candidate token goes to Android.
        expect(shown.hasUnreadMessage, isTrue);
        expect(await p.generation(), generation);
        await sink.tryCreateNewMessageNotification(accepted, shown);
      }
      return tap;
    }

    await p.importHistory(p.msg('future-preview', t0 + 3000));
    expect(await p.unread(), isFalse);
    expect(await liveAndPresent(p.msg('future-preview', t0 + 3000), 'import-replay'), isNull);
    final old = (await liveAndPresent(p.msg('first', t0), 'g1'))!;
    expect(await p.preview(), 'future-preview');
    expect(sink.shown, ['first']);
    final shown = (await p.f.store.chatByGuid(p.chat.guid))!;
    shown.muteType = 'mute';
    await shown.saveAsync(updateMuteType: true);

    final current = (await liveAndPresent(p.msg('late-live', t0 + 1000), 'g2'))!;
    expect(await p.preview(), 'future-preview');
    expect(sink.shown, ['first'], reason: 'presentation suppression must not preserve old read authority');
    expect(await liveAndPresent(p.msg('apple-read', t0 + 1500, appRead: true), 'read'), isNull);
    expect(await liveAndPresent(p.msg('cutoff', t0 + 2000), 'cutoff', chatReadAt: ms(t0 + 2000)), isNull);
    expect(await liveAndPresent(p.msg('late-live', t0 + 1000), 'retry'), isNull);
    await p.db.close();
    await p.open();
    expect(await p.generation(), 'g2');
    expect(await p.tap(old), isFalse);
    expect(await p.unread(), isTrue);
    expect(await p.tap(current), isTrue); // injected action; muted event had no posted action
  });

  test('work redelivery and duplicate live delivery cannot erase an independent newer unread', () async {
    final old = (await p.live(p.msg('first', t0), 'g1'))!;
    expect(await p.tap(old), isTrue);
    final current = (await p.live(p.msg('next', t0 + 1), 'g2'))!;
    expect(await p.live(p.msg('first', t0), 'duplicate'), isNull);
    expect(await p.tap(old), isFalse);
    expect(await p.generation(), 'g2');
    expect(await p.unread(), isTrue);
    expect(await p.tap(current), isTrue);
  });

  test('preexisting and manual/server-style unanchored unread fail closed, including reassertion', () async {
    await p.importHistory(p.msg('imported', t0 - 1000));
    await p.independentUnread(true);
    expect(await p.generation(), isNull);
    expect(await p.tap(null), isFalse);
    expect(await p.tap((chat: p.chat.guid, guid: 'imported', generation: 'guessed')), isFalse);
    final old = (await p.live(p.msg('first', t0), 'g1'))!;
    await p.independentUnread(false);
    await p.independentUnread(true);
    expect(await p.tap(old), isFalse);
    final current = (await p.live(p.msg('next', t0 + 1), 'g2'))!;
    await p.independentUnread(true);
    expect(await p.tap(current), isFalse);
    expect(await p.unread(), isTrue);
    expect(await p.generation(), isNull);
  });

  test('merged Apple copies share canonical protection; foreign target is not authority', () async {
    final old = (await p.live(p.msg('first', t0), 'g1'))!;
    final copy = await p.addCopy();
    final other = await p.f.chat('iMessage;+;unrelated', unread: true);
    final current = (await p.live(p.msg('next', t0 + 1, origin: copy.guid), 'g2', source: copy.guid))!;
    expect((await p.f.store.shownChatByGuid(copy.guid))?.id, p.chat.id);
    final row = (await p.db.select('SELECT chat_id, apple_chat_guid FROM messages WHERE guid = ?', ['next'])).single;
    expect(row, {'chat_id': p.chat.id, 'apple_chat_guid': copy.guid});
    expect(await p.tap((chat: other.guid, guid: current.guid, generation: current.generation)), isFalse);
    expect(await p.tap(old), isFalse);
    expect(await p.tap(current), isTrue);
    expect((await p.f.store.chatByGuid(other.guid))?.hasUnreadMessage, isTrue);
  });

  test('already-read arrivals do not acquire authority', () async {
    final current = (await p.live(p.msg('first', t0), 'g1'))!;
    expect(await p.live(p.msg('apple-read', t0 + 1, appRead: true), 'g2'), isNull);
    expect(await p.preview(), 'apple-read');
    expect(await p.generation(), 'g1');
    expect(await p.tap(current), isTrue);
  });

  test('tap released after held live writer observes that committed frontier', () async {
    final old = (await p.live(p.msg('first', t0), 'g1'))!;
    final entered = Completer<void>();
    final release = Completer<void>();
    final writer = p.live(
      p.msg('next', t0 + 1),
      'g2',
      beforeCommit: () async {
        entered.complete();
        await release.future;
      },
    );
    await Future.any([entered.future, writer]);
    final tap = p.tap(old);
    release.complete();
    expect(await writer, isNotNull);
    expect(await tap, isFalse);
    expect(await p.generation(), 'g2');
    expect(await p.unread(), isTrue);
  });

  test('live save and authority roll back together', () async {
    final current = (await p.live(p.msg('first', t0), 'g1'))!;
    await expectLater(
      p.live(
        p.msg('aborted', t0 + 1),
        'g2',
        beforeCommit: () async {
          throw StateError('rollback probe');
        },
      ),
      throwsStateError,
    );
    expect(await p.f.store.messageByGuid('aborted'), isNull);
    expect(await p.generation(), 'g1');
    expect(await p.tap(current), isTrue);
  });
}
