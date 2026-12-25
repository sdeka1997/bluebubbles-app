// Explicit-run RED on the #15 Android-identity + Apple-routing snapshot.
import 'dart:async';
import 'dart:io';

// The desktop snackbar uses native window chrome unavailable in flutter_tester.
// ignore: depend_on_referenced_packages
import 'package:bitsdojo_window_platform_interface/bitsdojo_window_platform_interface.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/interfaces/chat_interface.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/sync/apple_state_catch_up.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _WindowPlatform extends BitsdojoWindowPlatform {
  @override
  DesktopWindow get appWindow => _Window();
}

class _Window implements DesktopWindow {
  @override
  double get titleBarHeight => 0;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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
  @override
  Future<void> clearDesktopNotificationsForChat(String chatGuid) async {}
  @override
  Future<Set<int>?> shownChatNotificationIds() async => {};
}

class _Chats extends ChatsService {
  List<Chat> visible = [];
  @override
  List<Chat> get allChats => visible;
}

// Widget fixtures don't exercise unrelated asynchronous thread-title lookups.
class _ProjectionStore extends MessagingStore {
  _ProjectionStore(super.db);

  @override
  Future<String?> threadNameOf(Chat chat) async => null;
}

// Delays only delivery of a real, committed result; no replacement SQL.
class _HeldTapStore extends _ProjectionStore {
  _HeldTapStore(super.db);
  final committed = Completer<String?>();
  final deliver = Completer<void>();

  @override
  Future<String?> consumeLiveUnreadArrival(String chatGuid, String messageGuid, String generation) async {
    final changed = await super.consumeLiveUnreadArrival(chatGuid, messageGuid, generation);
    committed.complete(changed);
    await deliver.future;
    return changed;
  }
}

// Withhold only the first explicit unread write's completion, after COMMIT.
class _HeldUnreadStore extends _ProjectionStore {
  _HeldUnreadStore(super.db);
  final committed = Completer<void>();
  final deliver = Completer<void>();

  @override
  Future<int?> saveChat(String guid, Chat chat, Map<String, bool> flags) async {
    final id = await super.saveChat(guid, chat, flags);
    if (flags['updateHasUnreadMessage'] == true && chat.hasUnreadMessage == true && !committed.isCompleted) {
      committed.complete();
      await deliver.future;
    }
    return id;
  }
}

// Holds the first actual SQLite readback, not a fabricated unread value.
class _HeldProjectionStore extends _ProjectionStore {
  _HeldProjectionStore(super.db);
  final sampled = Completer<bool?>();
  final deliver = Completer<void>();
  int readbacks = 0;

  @override
  Future<bool?> chatUnread(int id, String guid) async {
    readbacks++;
    final unread = await super.chatUnread(id, guid);
    if (!sampled.isCompleted) {
      sampled.complete(unread);
      await deliver.future;
    }
    return unread;
  }
}

// Pauses the bulk write so tests can release an older readback during the
// optimistic interval, before the real SQLite commit.
class _HeldBulkStore extends _HeldProjectionStore {
  _HeldBulkStore(super.db, {this.holdReply = false});
  final bool holdReply;
  final writing = Completer<void>();
  final allowWrite = Completer<void>();
  final committed = Completer<void>();
  final allowReply = Completer<void>();

  @override
  Future<List<Chat>> markChatsRead(List<int> chatIds) async {
    writing.complete();
    await allowWrite.future;
    final result = await super.markChatsRead(chatIds);
    committed.complete();
    if (holdReply) await allowReply.future;
    return result;
  }
}

class _FailingReadbackStore extends _ProjectionStore {
  _FailingReadbackStore(super.db);
  int attempts = 0;

  @override
  Future<bool?> chatUnread(int id, String guid) async {
    attempts++;
    throw StateError('injected readback failure');
  }
}

class _RetryBulkStore extends _ProjectionStore {
  _RetryBulkStore(super.db);
  int attempts = 0;

  @override
  Future<List<Chat>> markChatsRead(List<int> chatIds) async {
    attempts++;
    return super.markChatsRead(chatIds);
  }

  @override
  Future<bool?> chatUnread(int id, String guid) async {
    if (attempts == 1) throw StateError('injected readback failure');
    return super.chatUnread(id, guid);
  }
}

void main() {
  storeTests((fixture) {
    late Chat chat;
    late _Chats chats;
    late MethodChannelHandlers dispatcher;
    final tapCall = const MethodCall('MarkChatRead');

    Future<Chat> load() async => (await fixture().store.chatByGuid(chat.guid))!;
    Future<String?> generation() async =>
        (await fixture().db.select('SELECT generation FROM live_unread_arrivals WHERE chat_id = ?', [
              chat.id,
            ])).firstOrNull?['generation']
            as String?;

    Future<Map<String, dynamic>> admit([String guid = 'first-live', int offset = 1000, Chat? origin]) async {
      final originGuid = (origin ?? chat).guid;
      final result = await fixture().store.addMessageToChat(
        Message(guid: guid, dateCreated: ms(t0 + offset), isFromMe: false, appleChatGuid: originGuid),
        [],
        await load(),
        Message(dateCreated: ms(0)),
        liveOriginGuid: originGuid,
        checkForMessageText: true,
      );
      expect(result['unreadGeneration'], isNotEmpty);
      expect(await generation(), result['unreadGeneration']);
      expect((await load()).hasUnreadMessage, isTrue);
      return {'chatGuid': chat.guid, 'messageGuid': guid, 'unreadGeneration': result['unreadGeneration']};
    }

    Future<void> apple(bool read, {int? readAt}) async {
      await GetIt.I<ActionHandler>().handleEvent('chat-read-status-changed', {
        'chatGuid': chat.guid,
        'read': read,
        if (readAt != null) 'readAt': readAt,
      }, 'test');
    }

    setUp(() async {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      isIsolateOverride = true; // Keep real ChatActions in-process, without native plugins.
      final temp = Directory.systemTemp.createTempSync('bb-unread-authority-');
      chats = _Chats();
      GetIt.I.registerSingleton<ChatsService>(chats);
      GetIt.I.registerSingleton<ActionHandler>(ActionHandler());
      GetIt.I.registerSingleton<NotificationsService>(_Notices());
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = temp);
      addTearDown(() async {
        MessagingStore.use(fixture().store);
        chats.close();
        await GetIt.I.unregister<ChatsService>();
        await GetIt.I.unregister<ActionHandler>();
        await GetIt.I.unregister<NotificationsService>();
        await GetIt.I.unregister<SettingsService>();
        await GetIt.I.unregister<FilesystemService>();
        isIsolateOverride = false;
        await temp.delete(recursive: true);
      });
      chat = await fixture().chat('iMessage;+;authority-target', identifier: 'authority-target');
      dispatcher = MethodChannelHandlers(_Delegate(), markNotificationChatRead: (_) async => true);
    });

    Future<void> assertOldTapNoOp(Map<String, dynamic> payload) async {
      expect(await dispatcher.handle(tapCall, payload), 'mark-read-stale', reason: 'stale work is terminal');
      expect((await load()).hasUnreadMessage, isTrue, reason: 'old alert cannot clear independently authored unread');
      expect(await generation(), isNull, reason: 'independent unread must be unanchored');
    }

    test('manual read then manual unread must not revive the original alert', () async {
      final old = await admit();
      await chats.setChatHasUnread(await load(), false, privateMark: false, clearLocalNotifications: false);
      expect((await load()).hasUnreadMessage, isFalse);
      await chats.setChatHasUnread(await load(), true, privateMark: false);
      expect((await load()).hasUnreadMessage, isTrue);
      await assertOldTapNoOp(old);
    });

    test('explicit same-bit manual unread supersedes alert authority', () async {
      final old = await admit();
      await chats.setChatHasUnread(await load(), true, privateMark: false);
      await assertOldTapNoOp(old);
    });

    for (final loaded in [false, true]) {
      test('same-bit Apple unread supersedes alert authority (loaded state: $loaded)', () async {
        final old = await admit();
        if (loaded) {
          final state = chats.getOrCreateChatState(await load());
          expect(state.hasUnreadMessage.value, isTrue);
        }
        await apple(false);
        await assertOldTapNoOp(old);
      });
    }

    test('matching catch-up and Archive preserve the original usable alert', () async {
      final old = await admit();
      chats.visible = [await load()];
      await AppleStateCatchUp.apply(AppleStateSnapshot(readByChat: {chat.guid: false}));
      expect(await generation(), old['unreadGeneration']);
      expect(await dispatcher.handle(const MethodCall('ArchiveChat'), {'chatGuid': chat.guid}), isTrue);
      expect((await load()).isArchived, isTrue);
      expect(await generation(), old['unreadGeneration']);
      expect(await dispatcher.handle(tapCall, old), isTrue);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await generation(), isNull);
    });

    test('mark-all read must retire the old generation even before another unread', () async {
      await admit();
      await ChatInterface.markAllChatsRead(chatIds: [chat.id!], shouldMarkOnServer: false);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await generation(), isNull, reason: 'mark-all must retire the original authority');
    });

    testWidgets('Mark All Read beats a held unread readback', (tester) async {
      final (state, held) = (await tester.runAsync(() async {
        await admit();
        final held = _HeldProjectionStore(fixture().db);
        final state = chats.getOrCreateChatState(await load());
        MessagingStore.use(held);
        return (state, held);
      }))!;
      await tester.pumpWidget(MaterialApp(home: Obx(() => Text(state.hasUnreadMessage.value ? 'Unread' : 'Read'))));
      expect(find.text('Unread'), findsOneWidget);

      await tester.runAsync(() async {
        final older = chats.refreshMountedUnread(chat.guid);
        try {
          expect(await held.sampled.future.timeout(const Duration(seconds: 5)), isTrue);
          await chats.markAllAsRead(chatGuids: {chat.guid});
          expect((await load()).hasUnreadMessage, isFalse, reason: 'real bulk write committed');
          expect(await generation(), isNull);
          expect(state.hasUnreadMessage.value, isFalse, reason: 'bulk mark read is already visible');
        } finally {
          held.deliver.complete();
          await older;
        }
        expect((await load()).hasUnreadMessage, isFalse);
      });
      await tester.pump();
      expect(find.text('Read'), findsOneWidget, reason: 'older unread readback must not regress mounted state');
      expect(state.chat.hasUnreadMessage, isFalse, reason: 'backing model and badge must agree');
    });

    testWidgets('Mark All Read stays optimistic while the SQLite write is queued', (tester) async {
      final (state, held) = (await tester.runAsync(() async {
        await admit();
        final held = _HeldBulkStore(fixture().db);
        final state = chats.getOrCreateChatState(await load());
        MessagingStore.use(held);
        return (state, held);
      }))!;
      await tester.pumpWidget(MaterialApp(home: Obx(() => Text(state.hasUnreadMessage.value ? 'Unread' : 'Read'))));

      await tester.runAsync(() async {
        final older = chats.refreshMountedUnread(chat.guid);
        Future<void>? bulk;
        try {
          expect(await held.sampled.future.timeout(const Duration(seconds: 5)), isTrue);
          bulk = chats.markAllAsRead();
          await held.writing.future.timeout(const Duration(seconds: 5));
          held.deliver.complete();
          await older;
          expect((await load()).hasUnreadMessage, isTrue, reason: 'the bulk write is still queued');
          expect(state.hasUnreadMessage.value, isFalse, reason: 'the old reply cannot undo optimism');
          expect(state.chat.hasUnreadMessage, isFalse);
          await chats.setChatHasUnread(await load(), true, force: true, privateMark: false);
          expect(state.hasUnreadMessage.value, isTrue, reason: 'a real newer projection is still allowed');
        } finally {
          if (!held.deliver.isCompleted) held.deliver.complete();
          held.allowWrite.complete();
          await older;
          await bulk;
        }
        expect((await load()).hasUnreadMessage, isFalse);
      });
      await tester.pump();
      expect(find.text('Read'), findsOneWidget);
    });

    testWidgets('sync hydration started after Mark All Read does not undo the queued write', (tester) async {
      final (state, held, snapshot) = (await tester.runAsync(() async {
        await admit();
        final held = _HeldBulkStore(fixture().db);
        held.deliver.complete();
        final state = chats.getOrCreateChatState(await load());
        MessagingStore.use(held);
        return (state, held, await load());
      }))!;
      await tester.pumpWidget(MaterialApp(home: Obx(() => Text(state.hasUnreadMessage.value ? 'Unread' : 'Read'))));

      // Start a real hydration while the row is still Unread. Drain its
      // readback (if requested) before allowing the bulk writer to continue.
      Future<void>? bulk;
      try {
        await tester.runAsync(() async {
          bulk = chats.markAllAsRead();
          await held.writing.future.timeout(const Duration(seconds: 5));
          expect(chats.updateChat(snapshot), isTrue);
          if (held.readbacks != 0) {
            expect(await held.sampled.future.timeout(const Duration(seconds: 5)), isTrue);
          }
          expect((await load()).hasUnreadMessage, isTrue);
        });
        await tester.pump();
        expect(find.text('Read'), findsOneWidget, reason: 'hydration read the pre-commit Unread bit');
        expect(state.chat.hasUnreadMessage, isFalse);
      } finally {
        await tester.runAsync(() async {
          held.allowWrite.complete();
          await bulk;
        });
      }
      await tester.pump();
      expect(find.text('Read'), findsOneWidget);
    });

    testWidgets('a failed bulk write and failed readback leave the filtered target retryable', (tester) async {
      final originalWindowPlatform = BitsdojoWindowPlatform.instance;
      BitsdojoWindowPlatform.instance = _WindowPlatform();
      addTearDown(() => BitsdojoWindowPlatform.instance = originalWindowPlatform);
      await tester.pumpWidget(const GetMaterialApp(home: SizedBox.shrink()));
      await tester.runAsync(() async {
        await admit();
        final store = _RetryBulkStore(fixture().db);
        MessagingStore.use(store);
        final state = chats.getOrCreateChatState(await load());
        await fixture().db.write(
          (tx) => tx.execute(
            "CREATE TRIGGER reject_bulk_read BEFORE UPDATE OF has_unread_message ON chats "
            "BEGIN SELECT RAISE(ABORT, 'reject bulk read'); END",
          ),
        );

        await chats.markAllAsRead(chatGuids: {chat.guid});
        expect((await load()).hasUnreadMessage, isTrue, reason: 'the real SQLite write rolled back');
        expect(await generation(), isNotNull);
        expect(state.hasUnreadMessage.value, isFalse, reason: 'failed readback leaves the local bit unconfirmed');
        await fixture().db.write((tx) => tx.execute('DROP TRIGGER reject_bulk_read'));

        await chats.markAllAsRead(chatGuids: {'different-chat'});
        expect(store.attempts, 1, reason: 'a retry target must still respect the active filter');
        await chats.markAllAsRead(chatGuids: {chat.guid});
        expect(store.attempts, 2);
        expect((await load()).hasUnreadMessage, isFalse);
        expect(await generation(), isNull);
      });
      // Let the failure snackbar and any queued retry snackbar finish in the widget clock.
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      }
      Get.closeAllSnackbars();
      await tester.pumpAndSettle();
    });

    test('a live arrival after bulk commit is projected before the bulk reply', () async {
      await admit();
      final held = _HeldBulkStore(fixture().db, holdReply: true);
      held.deliver.complete();
      MessagingStore.use(held);
      final state = chats.getOrCreateChatState(await load());
      final bulk = chats.markAllAsRead();
      try {
        await held.writing.future.timeout(const Duration(seconds: 5));
        held.allowWrite.complete();
        await held.committed.future.timeout(const Duration(seconds: 5));
        expect((await load()).hasUnreadMessage, isFalse);
        final later = await admit('later-live', 2000);
        await chats.refreshMountedUnread(chat.guid); // Same invalidation used by incoming-message handling.
        expect(state.hasUnreadMessage.value, isTrue);
        expect(await generation(), later['unreadGeneration']);
      } finally {
        if (!held.allowWrite.isCompleted) held.allowWrite.complete();
        held.allowReply.complete();
        await bulk;
      }
      expect(state.hasUnreadMessage.value, isTrue);
      expect(state.chat.hasUnreadMessage, isTrue);
    });

    for (final mounted in [false, true]) {
      test('committed tap is terminal despite unavailable readback (mounted: $mounted)', () async {
        final old = await admit();
        final failing = _FailingReadbackStore(fixture().db);
        if (mounted) chats.getOrCreateChatState(await load());
        MessagingStore.use(failing);

        expect(await dispatcher.handle(tapCall, old), isTrue);
        expect((await load()).hasUnreadMessage, isFalse);
        expect(await generation(), isNull);
        expect(failing.attempts, mounted ? 1 : 0, reason: 'no readback if there is no mounted state');
        expect(await dispatcher.handle(tapCall, old), 'mark-read-stale');
        expect(failing.attempts, mounted ? 1 : 0, reason: 'replay does not re-project a consumed action');
      });
    }

    test('manual read and generation retirement roll back together on SQLite ABORT', () async {
      final old = await admit();
      await fixture().db.write(
        (tx) => tx.execute(
          "CREATE TRIGGER reject_retirement BEFORE DELETE ON live_unread_arrivals "
          "BEGIN SELECT RAISE(ABORT, 'reject authority retirement'); END",
        ),
      );
      await expectLater(
        chats.setChatHasUnread(await load(), false, privateMark: false, clearLocalNotifications: false),
        throwsA(predicate<Object>((e) => e.toString().contains('reject authority retirement'))),
      );
      expect((await load()).hasUnreadMessage, isTrue);
      expect(await generation(), old['unreadGeneration']);
      await fixture().db.write((tx) => tx.execute('DROP TRIGGER reject_retirement'));
      await chats.setChatHasUnread(await load(), false, privateMark: false, clearLocalNotifications: false);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(await generation(), isNull);
    });

    test('authority cannot revive when exact origin is filed away and then back', () async {
      final copy = await fixture().chat('SMS;+;authority-copy', identifier: 'authority-copy');
      final db = fixture().db;
      // Controlled grouping fixture: stage only the two actual thread_key
      // writes; production filing triggers decide the message's SQLite owner.
      final keys = await db.select('SELECT id, thread_key FROM chats');
      final ownerKey = keys.singleWhere((r) => r['id'] == chat.id)['thread_key'];
      expect(ownerKey, isNotNull);
      final copyKey = keys.singleWhere((r) => r['id'] == copy.id)['thread_key'];
      expect(copyKey, isNot(ownerKey));
      Future<void> regroup(Object? key) =>
          db.write((tx) => tx.execute('UPDATE chats SET thread_key = ? WHERE id = ?', [key, copy.id]));
      await regroup(ownerKey);
      final old = await admit('folded-live', 1000, copy);
      Future<int> filing() async => (await fixture().store.messageByGuid('folded-live'))!.chat.targetId;
      expect(await filing(), chat.id);
      await regroup(copyKey);
      expect(await filing(), copy.id);
      expect(await dispatcher.handle(tapCall, old), 'mark-read-stale');
      expect((await load()).hasUnreadMessage, isTrue, reason: 'while moved away the tap is stale');
      await regroup(ownerKey);
      expect(await filing(), chat.id);
      await assertOldTapNoOp(old);
    });

    test('older Apple timestamp must not clear an arrival after the committed cutoff', () async {
      await apple(true, readAt: t0 + 500);
      final current = await admit();
      await apple(true, readAt: t0 + 250);
      expect((await load()).hasUnreadMessage, isTrue, reason: 'older Apple read cannot clear later live unread');
      expect(await generation(), current['unreadGeneration']);
      expect((await fixture().store.appleReadCutoffForGuid(chat.guid))?.millisecondsSinceEpoch, t0 + 500);
    });

    testWidgets('delayed committed tap cannot overwrite a newer mounted unread projection', (tester) async {
      final (old, state, held) = (await tester.runAsync(() async {
        final old = await admit();
        final state = chats.getOrCreateChatState(await load());
        final held = _HeldTapStore(fixture().db);
        MessagingStore.use(held);
        return (old, state, held);
      }))!;
      expect(state.hasUnreadMessage.value, isTrue);
      // Same production ChatState observable consumed by the list tile; the
      // mounted indicator itself is deliberately reduced to text on this host.
      await tester.pumpWidget(MaterialApp(home: Obx(() => Text(state.hasUnreadMessage.value ? 'Unread' : 'Read'))));
      expect(find.text('Unread'), findsOneWidget);
      await tester.runAsync(() async {
        final tap = dispatcher.handle(tapCall, old);
        try {
          expect(await held.committed.future.timeout(const Duration(seconds: 5)), chat.guid);
          expect((await load()).hasUnreadMessage, isFalse, reason: 'first writer committed before the next write');
          await chats.setChatHasUnread(await load(), true, force: true, privateMark: false);
          expect((await load()).hasUnreadMessage, isTrue);
          expect(state.hasUnreadMessage.value, isTrue);
        } finally {
          held.deliver.complete();
          expect(await tap, isTrue);
        }
        expect((await load()).hasUnreadMessage, isTrue);
      });
      await tester.pump();
      expect(find.text('Unread'), findsOneWidget, reason: 'late read completion must not regress mounted state');
      expect(state.chat.hasUnreadMessage, isTrue);
    });

    testWidgets('delayed committed unread cannot overwrite a newer mounted tap read', (tester) async {
      final state = (await tester.runAsync(() async {
        MessagingStore.use(_ProjectionStore(fixture().db));
        return chats.getOrCreateChatState(await load());
      }))!;
      await tester.pumpWidget(MaterialApp(home: Obx(() => Text(state.hasUnreadMessage.value ? 'Unread' : 'Read'))));
      expect(find.text('Read'), findsOneWidget);
      await tester.runAsync(() async {
        final held = _HeldUnreadStore(fixture().db);
        MessagingStore.use(held);
        final mark = chats.setChatHasUnread(await load(), true, force: true, privateMark: false);
        try {
          await held.committed.future.timeout(const Duration(seconds: 5));
          expect((await load()).hasUnreadMessage, isTrue);
          final newer = await admit();
          expect(await dispatcher.handle(tapCall, newer), isTrue);
          expect((await load()).hasUnreadMessage, isFalse);
          expect(state.hasUnreadMessage.value, isFalse);
        } finally {
          held.deliver.complete();
          await mark;
        }
        expect((await load()).hasUnreadMessage, isFalse);
      });
      await tester.pump();
      expect(find.text('Read'), findsOneWidget, reason: 'late unread completion must not regress mounted state');
      expect(state.chat.hasUnreadMessage, isFalse, reason: 'the model used by toggle menus must agree with the badge');
    });

    testWidgets('first mount after notification mark-read reconciles a stale unread snapshot', (tester) async {
      final state = (await tester.runAsync(() async {
        MessagingStore.use(_ProjectionStore(fixture().db));
        final notification = await admit();
        final stale = await load();
        expect(chats.getChatState(stale.guid), isNull);

        expect(await dispatcher.handle(tapCall, notification), isTrue);
        final committed = await load();
        expect(committed.id, stale.id, reason: 'both snapshots describe the same SQLite row');
        expect(committed.hasUnreadMessage, isFalse, reason: 'the notification read committed before mount');
        expect(await generation(), isNull, reason: 'the notification token was consumed');
        expect(stale.hasUnreadMessage, isTrue, reason: 'the pending mount still holds the pre-commit snapshot');
        expect(chats.getChatState(stale.guid), isNull, reason: 'there was no live state for the commit to update');

        final firstMount = chats.getOrCreateChatState(stale);
        // Let any mount work on the in-process SQLite connection finish. Do
        // not call a refresh or deliver another hydration event from the test.
        await Future<void>(() {});
        return firstMount;
      }))!;

      await tester.pumpWidget(MaterialApp(home: Obx(() => Text(state.hasUnreadMessage.value ? 'Unread' : 'Read'))));
      expect(find.text('Read'), findsOneWidget, reason: 'the first mounted badge must reflect the committed read');
      expect(state.chat.hasUnreadMessage, isFalse, reason: 'the backing Chat and the badge must agree');
    });

    testWidgets('a stale chat snapshot cannot overwrite the mounted unread bit', (tester) async {
      final (stale, state) = (await tester.runAsync(() async {
        MessagingStore.use(_ProjectionStore(fixture().db));
        final stale = await load();
        final state = chats.getOrCreateChatState(await load());
        await chats.setChatHasUnread(await load(), true, force: true, privateMark: false);
        return (stale, state);
      }))!;
      await tester.pumpWidget(MaterialApp(home: Obx(() => Text(state.hasUnreadMessage.value ? 'Unread' : 'Read'))));
      expect(find.text('Unread'), findsOneWidget);
      await tester.runAsync(() async {
        chats.updateChat(stale, override: true);
        expect((await load()).hasUnreadMessage, isTrue);
      });
      await tester.pump();
      expect(find.text('Unread'), findsOneWidget);
      expect(state.chat.hasUnreadMessage, isTrue);
    });

    for (final replaceOwner in [false, true]) {
      testWidgets('obsolete unread readback is ignored (replace owner: $replaceOwner)', (tester) async {
        final (old, original, held) = (await tester.runAsync(() async {
          final old = await admit();
          final held = _HeldProjectionStore(fixture().db);
          final original = chats.getOrCreateChatState(await load());
          // Hold the tap's post-commit readback, not the initial mount readback.
          MessagingStore.use(held);
          return (old, original, held);
        }))!;
        await tester.pumpWidget(
          MaterialApp(home: Obx(() => Text(original.hasUnreadMessage.value ? 'Unread' : 'Read'))),
        );
        expect(find.text('Unread'), findsOneWidget);
        final mounted = (await tester.runAsync(() async {
          final tap = dispatcher.handle(tapCall, old);
          try {
            expect(await held.sampled.future.timeout(const Duration(seconds: 5)), isFalse);
            expect((await load()).hasUnreadMessage, isFalse);
            if (replaceOwner) {
              await admit('newer-live', 2000);
              chats.chatStates.remove(chat.guid);
              return chats.getOrCreateChatState(await load());
            }
            // Same-bit relative to the mounted state, but advances SQLite and
            // submits a newer projection while the old readback is suspended.
            await chats.setChatHasUnread(await load(), true, force: true, privateMark: false);
            return original;
          } finally {
            held.deliver.complete();
            expect(await tap, isTrue);
          }
        }))!;
        await tester.pumpWidget(MaterialApp(home: Obx(() => Text(mounted.hasUnreadMessage.value ? 'Unread' : 'Read'))));
        expect(find.text('Unread'), findsOneWidget);
        expect(mounted.chat.hasUnreadMessage, isTrue);
        expect(original.hasUnreadMessage.value, isTrue, reason: 'do not write into a displaced state');
      });
    }
  });
}
