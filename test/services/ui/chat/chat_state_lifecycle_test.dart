import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _HeldStore implements MessagingStore {
  _HeldStore(this.inner);
  final MessagingStore inner;
  final pending = <Future<dynamic>>[];
  Future<T> track<T>(Future<T> future) {
    pending.add(future);
    return future;
  }

  Completer<String?>? name;
  Completer<int>? count;
  Completer<Chat?>? twin;
  Completer<Chat?>? row;
  Completer<void>? rowStarted;
  bool syntheticWrites = false;
  int activeWriters = 0;
  final writers = <StreamController<List<Chat>>>[];
  @override
  Future<String?> threadNameOf(Chat chat) => track(name?.future ?? inner.threadNameOf(chat));
  @override
  Future<bool?> chatUnread(int id, String guid) => track(inner.chatUnread(id, guid));
  @override
  Future<int> chatCount() => track(count?.future ?? inner.chatCount());
  @override
  Future<Chat?> canonicalTwinOf(Chat chat) => track(twin?.future ?? inner.canonicalTwinOf(chat));
  @override
  Future<Chat?> chatById(int id) {
    if (rowStarted != null && !rowStarted!.isCompleted) rowStarted!.complete();
    return track(row?.future ?? inner.chatById(id));
  }

  @override
  Stream<List<Chat>> chatsWritten() {
    if (!syntheticWrites) return inner.chatsWritten();
    final controller = StreamController<List<Chat>>.broadcast(
      onListen: () => activeWriters++,
      onCancel: () => activeWriters--,
    );
    writers.add(controller);
    return controller.stream;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(invocation.memberName.toString());
}

void main() {
  storeTests((fixture) {
    late Directory files;
    late ChatsService chats;
    late _HeldStore store;
    setUp(() {
      isIsolateOverride = true;
      files = Directory.systemTemp.createTempSync('state-lifecycle-');
      GetIt.I.registerSingleton<SettingsService>(
        SettingsService()..settings = (Settings()..finishedSetup.value = true),
      );
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = files);
      GetIt.I.registerSingleton<HandleService>(HandleService());
      GetIt.I.registerSingleton<CustomGroupsService>(CustomGroupsService());
      store = _HeldStore(fixture().store);
      MessagingStore.use(store);
      chats = ChatsService();
      GetIt.I.registerSingleton<ChatsService>(chats);
    });
    tearDown(() async {
      chats.close();
      HandleSvc.close();
      var drained = 0;
      while (drained < store.pending.length) {
        final waiting = store.pending.sublist(drained);
        drained = store.pending.length;
        await Future.wait(waiting);
      }
      await Future<void>.delayed(Duration.zero);
      for (final writer in store.writers) {
        await writer.close();
      }
      await GetIt.I.unregister<CustomGroupsService>();
      await GetIt.I.unregister<ChatsService>();
      await GetIt.I.unregister<HandleService>();
      await GetIt.I.unregister<FilesystemService>();
      await GetIt.I.unregister<SettingsService>();
      isIsolateOverride = false;
      Get.reset();
      files.deleteSync(recursive: true);
    });

    test('an initially unread lazy state seeds the badge before any later update', () async {
      final chat = await fixture().chat('SMS;-;initial-unread', unread: true);
      chats.getOrCreateChatState(chat);
      await chats.refreshMountedUnread(chat.guid);
      expect(chats.unreadCount.value, 1);
    });

    test('lazy-created state owns exactly one unread subscription and updates the badge', () async {
      final chat = await fixture().chat('SMS;-;lazy');
      final state = chats.getOrCreateChatState(chat);
      await chats.refreshMountedUnread(chat.guid);
      expect(state.hasUnreadMessage.subject.length, 1);
      state.updateHasUnreadInternal(true);
      expect(chats.unreadCount.value, 1);
      expect(chats.getOrCreateChatState(chat), same(state));
      expect(state.hasUnreadMessage.subject.length, 1);
      chats.removeChat(chat);
      await Future<void>.delayed(Duration.zero);
      expect(state.hasUnreadMessage.subject.length, 0);
      expect(chats.unreadCount.value, 0);
    });

    for (final end in ['remove', 'reset', 'close']) {
      test('$end releases participant workers for an unmounted state', () async {
        final handle = await fixture().handle('worker-$end@example.invalid');
        final chat = await fixture().chat('SMS;-;$end', handles: [handle]);
        final state = chats.getOrCreateChatState(chat);
        final participant = HandleSvc.getOrCreateHandleState(handle);
        expect(participant.displayName.subject.length, 1);
        if (end == 'remove') chats.removeChat(chat);
        if (end == 'reset') chats.reset();
        if (end == 'close') chats.close();
        await Future<void>.delayed(Duration.zero);
        expect(participant.displayName.subject.length, 0);
        final oldTitle = state.title.value;
        participant.displayName.value = 'Changed after end';
        expect(state.title.value, oldTitle);
      });
    }

    test('late thread-name lookup cannot mutate a fully released state', () async {
      final chat = await fixture().chat('SMS;-;late-name');
      final held = store..name = Completer<String?>();
      MessagingStore.use(held);
      final state = chats.getOrCreateChatState(chat);
      final before = state.displayName.value;
      chats.removeChat(chat);
      held.name!.complete('Late stored name');
      await Future<void>.delayed(Duration.zero);
      expect(state.displayName.value, before);
    });

    for (final ending in ['reset', 'close']) {
      test('$ending cancels a held initial load before it can publish readiness or watchers', () async {
        final held = store..count = Completer<int>();
        MessagingStore.use(held);
        final loading = chats.init(force: true);
        if (ending == 'reset') {
          chats.reset();
        } else {
          chats.close();
        }
        held.count!.complete(0);
        await loading;
        expect(chats.loadedFirstChatBatch.value, isFalse);
        expect(chats.countSub, isNull);
        expect(chats.chatStates, isEmpty);
      });
    }

    test('reset prevents a late canonical-twin check from adding a stale chat', () async {
      final chat = await fixture().chat('SMS;-;late-add');
      final held = store..twin = Completer<Chat?>();
      MessagingStore.use(held);
      final adding = chats.addChat(chat);
      chats.reset();
      held.twin!.complete(null);
      await adding;
      expect(chats.chatStates, isEmpty);
    });

    test('restarting watchers cancels the prior producer subscription', () async {
      store.syntheticWrites = true;
      chats.initDbWatchers();
      expect(store.activeWriters, 1);
      chats.initDbWatchers();
      expect(store.activeWriters, 1);
      chats.close();
      expect(store.activeWriters, 0);
    });

    test('close fences a watcher callback already awaiting its refreshed chat', () async {
      final chat = await fixture().chat('SMS;-;old-watcher');
      store.syntheticWrites = true;
      store.row = Completer<Chat?>();
      store.rowStarted = Completer<void>();
      chats.initDbWatchers();
      store.writers.single.add([chat]);
      await store.rowStarted!.future;
      chats.close();
      store.row!.complete(chat);
      await Future<void>.delayed(Duration.zero);
      expect(chats.chatStates, isEmpty);
    });

    test('replacing a watcher preserves admitted chat work and still receives the new stream first event', () async {
      final old = await fixture().chat('SMS;-;old-stream');
      final fresh = await fixture().chat('SMS;-;new-stream');
      fresh.dbOnlyLatestMessageDate = DateTime.utc(2026);
      store.syntheticWrites = true;
      store.row = Completer<Chat?>();
      store.rowStarted = Completer<void>();
      chats.initDbWatchers();
      store.writers.first.add([old]);
      await store.rowStarted!.future;
      chats.initDbWatchers();
      final oldArrived = Completer<void>();
      final oldSubscription = chats.chatListVersion.listen((_) {
        if (chats.getChatState(old.guid) != null && !oldArrived.isCompleted) oldArrived.complete();
      });
      addTearDown(oldSubscription.cancel);
      store.row!.complete(old);
      await oldArrived.future;
      final arrived = Completer<void>();
      final subscription = chats.chatListVersion.listen((_) {
        if (chats.getChatState(fresh.guid) != null && !arrived.isCompleted) arrived.complete();
      });
      addTearDown(subscription.cancel);
      store.writers.last.add([fresh]);
      await arrived.future;
      expect(chats.chatStates.keys, containsAll([old.guid, fresh.guid]));
      expect(store.activeWriters, 1);
    });

    test('a retired state cannot recreate participant workers from a late snapshot', () async {
      final first = await fixture().handle('first@example.invalid');
      final second = await fixture().handle('second@example.invalid');
      final chat = await fixture().chat('SMS;-;snapshot', handles: [first]);
      final state = chats.getOrCreateChatState(chat);
      chats.removeChat(chat);
      final replacement = Chat(guid: chat.guid)..handles.add(second);
      state.updateFromChat(replacement);
      expect(HandleSvc.getOrCreateHandleState(second).displayName.subject.length, 0);
    });

    testWidgets('a mounted scope retains participant workers across map reset until its last view closes', (
      tester,
    ) async {
      final (state, participant) = (await tester.runAsync(() async {
        final handle = await fixture().handle('mounted@example.invalid');
        final chat = await fixture().chat('SMS;-;mounted', handles: [handle]);
        final state = chats.getOrCreateChatState(chat);
        await Future.wait(store.pending);
        return (state, HandleSvc.getOrCreateHandleState(handle));
      }))!;
      Widget scope(Key key) => ChatStateScope(key: key, chatState: state, child: const SizedBox());
      await tester.pumpWidget(
        MaterialApp(home: Column(children: [scope(const ValueKey(1)), scope(const ValueKey(2))])),
      );
      chats.reset();
      await tester.pump();
      participant.displayName.value = 'Still visible';
      expect(state.title.value, 'Still visible');
      expect(participant.displayName.subject.length, 1);
      await tester.pumpWidget(MaterialApp(home: scope(const ValueKey(2))));
      await tester.pump();
      expect(participant.displayName.subject.length, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(participant.displayName.subject.length, 0);
    });
  });
}
