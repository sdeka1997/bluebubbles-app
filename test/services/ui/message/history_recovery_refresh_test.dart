import 'dart:async';
import 'dart:io';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_restore.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/ui/message/history_recovery_refresh.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';
import '../../../database/store/store_fixture.dart';

class HeldPageStore implements MessagingStore {
  HeldPageStore(this.inner);
  final MessagingStore inner;
  final captured = Completer<void>();
  final release = Completer<void>();
  bool held = false;
  Future<MessagePage> hold(Future<MessagePage> read) async {
    final page = await read;
    if (!held) {
      held = true;
      captured.complete();
      await release.future;
    }
    return page;
  }

  @override
  Future<MessagePage> olderMessagePage(int chatId, {MessagePageCursor? after, required int limit}) =>
      hold(inner.olderMessagePage(chatId, after: after, limit: limit));
  @override
  Future<MessagePage> messagePageAround(int chatId, int aroundId, {required int limit}) =>
      hold(inner.messagePageAround(chatId, aroundId, limit: limit));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class HeldChunkService extends MessagesService {
  HeldChunkService(super.tag);
  final captured = Completer<void>();
  final release = Completer<void>();
  bool held = false;
  @override
  Future<List<Message>> loadOlderPage({int limit = 25, int? recoveryGeneration}) async {
    final page = await super.loadOlderPage(limit: limit, recoveryGeneration: recoveryGeneration);
    if (!held) {
      held = true;
      captured.complete();
      await release.future;
    }
    return page;
  }
}

// Hold after the real around-page acceptance, before loadSearchChunk resumes.
class HeldSearchService extends HeldChunkService {
  HeldSearchService(super.tag);

  @override
  Future<List<Message>> loadAroundPage(Message around, {int limit = 25, int? recoveryGeneration}) async {
    final page = await super.loadAroundPage(around, limit: limit, recoveryGeneration: recoveryGeneration);
    if (!held) {
      held = true;
      captured.complete();
      await release.future;
    }
    return page;
  }
}

class UnusedController implements ConversationViewController {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUp(() {
    isIsolateOverride = true;
    Get.testMode = true;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<ChatsService>(ChatsService());
    GetIt.I.registerSingleton<HandleService>(HandleService());
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = Directory.systemTemp);
    GetIt.I.registerSingleton<ThemesService>(ThemesService());
  });
  tearDown(() async {
    Get.reset();
    await GetIt.I.unregister<SettingsService>();
    await GetIt.I.unregister<ChatsService>();
    await GetIt.I.unregister<HandleService>();
    await GetIt.I.unregister<FilesystemService>();
    await GetIt.I.unregister<ThemesService>();
    isIsolateOverride = false;
  });
  storeTests((fixture) {
    for (final kind in ['older', 'around', 'chunk', 'search']) {
      for (final pageFirst in [false, true]) {
        test('held $kind page cannot revive moved row pageFirst=$pageFirst', () async {
          final f = fixture();
          final source = await f.chat('source', identifier: 'Source');
          final destination = await f.chat('destination', identifier: 'Destination');
          final moved = await f.message('moved', source, t0 + 1000, appleChatGuid: destination.guid);
          final survivor = await f.message('survivor', source, t0);
          final filing =
              (await f.db.select("SELECT sql FROM sqlite_master WHERE name='messages_file_update'")).single['sql']
                  as String;
          await f.db.database.customStatement('DROP TRIGGER messages_file_update');
          await f.db.database.customStatement('UPDATE messages SET chat_id=? WHERE id=?', [source.id, moved.id]);
          await f.db.database.customStatement(filing);
          final service = registerMessagesSvc(
            (kind == 'search'
                  ? HeldSearchService(source.guid)
                  : kind == 'chunk'
                  ? HeldChunkService(source.guid)
                  : MessagesService(source.guid))
              ..chat = source,
          );
          final held = HeldPageStore(f.store);
          if (kind != 'chunk' && kind != 'search') MessagingStore.use(held);
          final Future<dynamic> loading = kind == 'search'
              ? service.loadSearchChunk(survivor, SearchMethod.local)
              : kind == 'around'
              ? service.loadAroundPage(survivor)
              : kind == 'chunk'
              ? service.loadChunk(UnusedController())
              : service.loadOlderPage();
          final captured = (kind == 'chunk' || kind == 'search')
              ? (service as HeldChunkService).captured
              : held.captured;
          final release = (kind == 'chunk' || kind == 'search') ? (service as HeldChunkService).release : held.release;
          await captured.future;
          if (pageFirst) {
            release.complete();
            await loading;
            expect(service.struct.getMessage('moved'), isNotNull);
          }
          final dir = Directory.systemTemp.createTempSync('held-page-recovery');
          try {
            final restorer = HistoryRecoveryRestore(f.db, dir);
            final plan = await restorer.review(destination.guid);
            final result = await restorer.restore(plan, {moved.id!}, 'held');
            MessagingStore.use(f.store);
            await refreshCommittedHistory(result);
            if (!pageFirst) {
              final cursorAfterRecovery = service.olderCursor;
              final guidsAfterRecovery = service.struct.messages.map((message) => message.guid).toList();
              release.complete();
              await loading;
              expect(service.olderCursor, cursorAfterRecovery);
              expect(service.struct.messages.map((message) => message.guid).toList(), guidsAfterRecovery);
            }
            expect(service.struct.getMessage('moved'), isNull);
            expect(service.getMessageStateIfExists('moved'), isNull);
            expect(
              service.struct.getMessage('survivor'),
              !pageFirst && (kind == 'older' || kind == 'around') ? isNull : isNotNull,
            );
            expect((await f.store.messageByGuid('moved'))!.chat.targetId, destination.id);
          } finally {
            MessagingStore.use(f.store);
            dir.deleteSync(recursive: true);
          }
        });
      }
    }
    test('committed recovery refreshes owners and truthful latest without live callbacks or writes', () async {
      final f = fixture();
      final destination = await f.chat('destination', identifier: 'Destination');
      final source = await f.chat('source', identifier: 'Source');
      for (var i = 0; i < 60; i++) {
        await f.message('m$i', destination, t0 + i * 1000);
      }
      final recovered = await f.message('recovered', source, t0 + 100000, appleChatGuid: destination.guid);
      final old = await f.message('old', null, t0 - 100000, appleChatGuid: destination.guid);
      final reply = await f.message('reply', destination, t0 + 59001, threadOriginator: 'recovered');
      // Synthetic legacy misfiling, not an incoming-path reproduction. Restore
      // the original trigger before review so all real guards remain active.
      final filing =
          (await f.db.select("SELECT sql FROM sqlite_master WHERE name = 'messages_file_update'")).single['sql']
              as String;
      await f.db.database.customStatement('DROP TRIGGER messages_file_update');
      await f.db.database.customStatement('UPDATE messages SET chat_id = ? WHERE id = ?', [source.id, recovered.id]);
      await f.db.database.customStatement(filing);
      final destService = registerMessagesSvc(MessagesService(destination.guid)..chat = destination);
      final sourceService = registerMessagesSvc(MessagesService(source.guid)..chat = source);
      await destService.loadOlderPage();
      await sourceService.loadOlderPage();
      final cursor = destService.olderCursor;
      final owner = Object();
      destService.owner = owner;
      destService.struct.addThreadOriginator((await f.store.messageByGuid('recovered'))!);
      var refreshed = 0;
      destService.recoveryChanged = () => refreshed++;
      destService.newFunc = (_) => fail('not a new incoming message');
      destService.updateFunc = (_, {String? oldGuid}) => fail('not a live update');
      destService.removeFunc = (_) => fail('not a live deletion');
      // Transient Chat avoids asynchronous thread-name reads in ChatState.
      final destState = ChatState(Chat(guid: destination.guid, chatIdentifier: 'Destination'));
      final sourceState = ChatState(Chat(guid: source.guid, chatIdentifier: 'Source'));
      ChatsSvc.chatStates[destination.guid] = destState;
      ChatsSvc.chatStates[source.guid] = sourceState;
      destState.textFieldText.value = 'unsaved draft';
      sourceState.updateLatestMessageInternal((await f.store.messageByGuid('recovered'))!);
      final dir = Directory.systemTemp.createTempSync('refresh-recovery-');
      try {
        final restorer = HistoryRecoveryRestore(f.db, dir);
        final plan = await restorer.review(destination.guid);
        expect(
          plan.inventory.rows
              .where((r) => r['guid'] == 'recovered' || r['guid'] == 'old')
              .map((r) => r['classification']),
          everyElement(startsWith('ambiguous')),
          reason: plan.inventory.rows.where((r) => r['guid'] == 'recovered' || r['guid'] == 'old').toString(),
        );
        final result = await restorer.restore(plan, {recovered.id!, old.id!}, 'committed');
        expect(result.associations.map((r) => r.guid).toSet(), {'recovered', 'old'});
        expect(result.affectedChatIds, {source.id, destination.id});
        final generation = await f.db.select('SELECT * FROM history_recovery_clock');
        await refreshCommittedHistory(result);
        expect(destService.struct.getMessage('recovered'), isNotNull);
        expect(sourceService.struct.getMessage('recovered'), isNull);
        expect(destService.struct.threads('recovered', 0).map((m) => m.guid), contains(reply.guid));
        expect(destService.olderCursor, same(cursor));
        expect(destService.owner, same(owner));
        expect(refreshed, 1);
        expect(destState.textFieldText.value, 'unsaved draft');
        expect(destState.latestMessage.value?.guid, 'recovered');
        expect(destState.latestMessage.value?.isSent, isNull);
        expect(sourceState.latestMessage.value, isNull);
        expect(await f.db.select('SELECT * FROM history_recovery_clock'), generation);
        expect(
          destService.struct.getMessage('old'),
          isNull,
          reason: 'outside loaded page; jump must fetch surrounding rows',
        );
        final nextPage = await destService.loadOlderPage(limit: 3);
        expect(nextPage.map((m) => m.guid), ['m35', 'm34', 'm33']);
        final around = await destService.loadAroundPage((await f.store.messageByGuid('old'))!, limit: 3);
        expect(around.map((m) => m.guid), contains('old'));
        expect(destService.struct.getMessage('old'), isNotNull);
      } finally {
        destState.dispose();
        sourceState.dispose();
        dir.deleteSync(recursive: true);
      }
    });
  });
}
