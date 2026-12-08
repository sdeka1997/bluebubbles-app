import 'package:bluebubbles/helpers/network/metadata_helper.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/isolates/isolate_actions.dart';
import 'package:get_it/get_it.dart';
import 'dart:convert';
import 'dart:async';
import 'package:bluebubbles/services/backend/interfaces/message_interface.dart';
import 'package:bluebubbles/database/store/message_local_patch.dart';
import 'package:bluebubbles/services/backend/actions/message_actions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'store_fixture.dart';

void main() {
  storeTests((fixture) {
    for (final direct in [false, true]) {
      test('metadata snapshots nested payload before async boundary direct=$direct', () async {
        final f = fixture();
        final gate = Completer<void>();
        final bridge = _SerializedBridge(gate: gate.future);
        GetIt.I.registerSingleton<GlobalIsolate>(bridge);
        addTearDown(() => GetIt.I.unregister<GlobalIsolate>());
        final chat = await f.chat('iMessage;-;snapshot');
        await f.message('snapshot', chat, t0, edit: (m) => m.metadata = {'removeMe': 1});
        final nested = <String, dynamic>{
          'list': <dynamic>[
            1,
            {'value': 2},
          ],
        };
        final values = <String, dynamic>{'nested': nested};
        final removed = <String>['removeMe'];
        final patch = MessageLocalPatch.metadata(set: values, remove: removed);
        final locked = Completer<void>();
        final lock = direct
            ? f.db.write((tx) async {
                locked.complete();
                await gate.future;
              })
            : null;
        if (direct) await locked.future;
        final pending = direct
            ? f.store.patchLocalMessage('snapshot', patch)
            : MessageInterface.patchLocalMessage('snapshot', patch);
        (nested['list'] as List)[0] = 9;
        ((nested['list'] as List)[1] as Map)['value'] = 9;
        values['extra'] = 9;
        removed.clear();
        gate.complete();
        if (lock != null) await lock;
        expect(await pending, true);
        expect((await f.store.messageByGuid('snapshot'))!.metadata, {
          'nested': {
            'list': [
              1,
              {'value': 2},
            ],
          },
        });
      });
    }
    test('local patch failure propagates without partially changing the row', () async {
      final f = fixture();
      final bridge = _SerializedBridge();
      GetIt.I.registerSingleton<GlobalIsolate>(bridge);
      addTearDown(() => GetIt.I.unregister<GlobalIsolate>());
      final chat = await f.chat('iMessage;-;failure');
      await f.message('failure', chat, t0);
      await f.db.write(
        (tx) => tx.execute(
          "CREATE TRIGGER reject_local_patch BEFORE UPDATE OF has_effect_played ON messages "
          "BEGIN SELECT RAISE(ABORT, 'local patch rejected'); END",
        ),
      );
      await expectLater(
        MessageInterface.patchLocalMessage('failure', const MessageLocalPatch.effectPlayed()),
        throwsA(isA<Exception>()),
      );
      expect((await f.store.messageByGuid('failure'))!.hasEffectPlayed, false);
      expect(await MessageInterface.patchLocalMessage('absent', const MessageLocalPatch.effectPlayed()), false);
    });
    test('stale effect playback changes only its owned column', () async {
      final f = fixture();
      final bridge = _SerializedBridge();
      GetIt.I.registerSingleton<GlobalIsolate>(bridge);
      addTearDown(() => GetIt.I.unregister<GlobalIsolate>());
      final chat = await f.chat('iMessage;-;effect');
      await f.message('effect', chat, t0, appleChatGuid: chat.guid);
      final stale = (await f.store.messageByGuid('effect'))!;
      await f.db.write(
        (tx) => tx.execute(
          'UPDATE messages SET text = ?, metadata_json = ?, is_bookmarked = ?, date_played_us = ?, error = ? WHERE guid = ?',
          ['new edit', '{"sibling":2}', 1, 123, 42, 'effect'],
        ),
      );
      final before = (await f.db.select('SELECT * FROM messages WHERE guid = ?', ['effect'])).single;
      stale.setEffectPlayed();
      await Future<void>.delayed(Duration.zero);
      await bridge.drain();
      final after = (await f.db.select('SELECT * FROM messages WHERE guid = ?', ['effect'])).single;
      expect((await f.store.messageByGuid('effect'))!.hasEffectPlayed, true);
      for (final key in before.keys.where((key) => key != 'has_effect_played')) {
        expect(after[key], before[key], reason: key);
      }
      expect(bridge.types, [IsolateRequestType.patchLocalMessage]);
    });
    for (final icon in [false, true]) {
      test('downloaded hash patches only owned key icon=$icon', () async {
        final f = fixture();
        final bridge = _SerializedBridge();
        GetIt.I.registerSingleton<GlobalIsolate>(bridge);
        addTearDown(() => GetIt.I.unregister<GlobalIsolate>());
        MetadataHelper.fetcher = _ImageFetcher();
        final chat = await f.chat('iMessage;-;hash');
        await f.message('hash', chat, t0, appleChatGuid: chat.guid, edit: (m) => m.metadata = {'sibling': 1});
        final stale = (await f.store.messageByGuid('hash'))!;
        await f.db.write(
          (tx) => tx.execute('UPDATE messages SET text = ?, metadata_json = ?, error = ? WHERE guid = ?', [
            'new edit',
            '{"sibling":2,"previewFetchedAt":123}',
            42,
            'hash',
          ]),
        );
        final before = (await f.db.select('SELECT * FROM messages WHERE guid = ?', ['hash'])).single;
        await MetadataHelper.resolveCachedImage(stale, 'https://example.com/image', isIcon: icon, bypassGate: true);
        final after = (await f.db.select('SELECT * FROM messages WHERE guid = ?', ['hash'])).single;
        expect(jsonDecode(after['metadata_json']! as String), {
          'sibling': 2,
          'previewFetchedAt': 123,
          icon ? 'previewIconMd5' : 'previewImageMd5': 'download-hash',
        });
        for (final key in before.keys.where((key) => key != 'metadata_json')) {
          expect(after[key], before[key], reason: key);
        }
        expect(bridge.types, [IsolateRequestType.patchLocalMessage]);
      });
    }
    test('stale preview and audio callers send only owned fields through dispatch', () async {
      final f = fixture();
      final bridge = _SerializedBridge();
      GetIt.I.registerSingleton<GlobalIsolate>(bridge);
      addTearDown(() => GetIt.I.unregister<GlobalIsolate>());
      final chat = await f.chat('iMessage;-;callers');
      await f.message('callers', chat, t0, appleChatGuid: chat.guid, edit: (m) => m.metadata = {'sibling': 1});
      final stale = (await f.store.messageByGuid('callers'))!;
      await f.db.write(
        (tx) => tx.execute(
          'UPDATE messages SET text = ?, metadata_json = ?, date_deleted_us = ?, error = ? WHERE guid = ?',
          ['new edit', '{"sibling":2,"otherSlot":3}', 123, 42, 'callers'],
        ),
      );
      MessageMetadataStore.markAttempted(stale);
      await bridge.drain();
      expect((await f.store.messageByGuid('callers'))!.metadata!['sibling'], 2);
      MessageMetadataStore.write(stale, const UrlMetadata(), imageHash: 'hash');
      await bridge.drain();
      MessageMetadataStore.clear(stale);
      await bridge.drain();
      await stale.setBookmark(true);
      stale.setPlayedDate(timestamp: ms(t0 + 300));
      await bridge.drain();
      final saved = (await f.store.messageByGuid('callers'))!;
      expect(saved.metadata, {'sibling': 2, 'otherSlot': 3});
      expect(saved.isBookmarked, true);
      expect(saved.text, 'new edit');
      expect(saved.error, 42);
      expect(saved.dateDeleted?.microsecondsSinceEpoch, 123);
      expect(saved.datePlayed, ms(t0 + 300));
      expect(saved.chat.targetId, chat.id);
      expect(bridge.types, everyElement(IsolateRequestType.patchLocalMessage));
    });
    test('serialized local patches preserve newer content status deletion and sibling keys', () async {
      final f = fixture();
      final chat = await f.chat('iMessage;-;patch');
      await f.message(
        'patch',
        chat,
        t0,
        deleted: true,
        appleChatGuid: chat.guid,
        text: 'new edit',
        deliveredMs: t0 + 100,
        edit: (m) => m.metadata = {'sibling': 1, 'oldPreview': 2},
      );
      final before = (await f.db.select('SELECT * FROM messages WHERE guid = ?', ['patch'])).single;
      Future<bool> send(MessageLocalPatch patch) =>
          MessageActions.patchLocalMessage(jsonDecode(jsonEncode({'guid': 'patch', 'patch': patch.toMap()})));
      expect(await send(const MessageLocalPatch.metadata(set: {'previewFetchedAt': t0}, remove: ['oldPreview'])), true);
      expect(await send(const MessageLocalPatch.bookmark(true)), true);
      expect(await send(MessageLocalPatch.played(ms(t0 + 200))), true);
      final after = (await f.db.select('SELECT * FROM messages WHERE guid = ?', ['patch'])).single;
      for (final key in before.keys.where((k) => !['metadata_json', 'is_bookmarked', 'date_played_us'].contains(k))) {
        expect(after[key], before[key], reason: key);
      }
      final saved = (await f.store.messageByGuid('patch'))!;
      expect(saved.metadata, {'sibling': 1, 'previewFetchedAt': t0});
      expect(saved.isBookmarked, true);
      expect(saved.datePlayed, ms(t0 + 200));
      await Future.wait([
        send(const MessageLocalPatch.metadata(set: {'concurrentA': 1})),
        send(const MessageLocalPatch.metadata(set: {'concurrentB': 2})),
        send(const MessageLocalPatch.bookmark(false)),
        send(MessageLocalPatch.played(null)),
      ]);
      final concurrent = (await f.store.messageByGuid('patch'))!;
      expect(concurrent.metadata, {'sibling': 1, 'previewFetchedAt': t0, 'concurrentA': 1, 'concurrentB': 2});
      expect(concurrent.isBookmarked, false);
      expect(concurrent.datePlayed, isNull);
      expect(
        await MessageActions.patchLocalMessage({
          'guid': 'missing',
          'patch': const MessageLocalPatch.bookmark(true).toMap(),
        }),
        false,
      );
    });
  });
}

class _SerializedBridge implements GlobalIsolate {
  _SerializedBridge({this.gate});
  final Future<void>? gate;
  final pending = <Future<dynamic>>[];
  final types = <IsolateRequestType>[];
  @override
  Future<T> send<T>(IsolateRequestType type, {dynamic input, Duration? customTimeout}) async {
    types.add(type);
    if (gate != null) await gate;
    final future = IsolateActons.actions[type]!(jsonDecode(jsonEncode(input)));
    pending.add(future);
    return await future as T;
  }

  Future<void> drain() async {
    await Future.wait(pending);
    pending.clear();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ImageFetcher implements UrlMetadataFetcher {
  @override
  PreviewImageDownloader get images => _Images();
  @override
  void dispose() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Images implements PreviewImageDownloader {
  @override
  Future<CachedPreviewImage?> download(String url, {bool optimize = true}) async =>
      const CachedPreviewImage(path: '/not-used', hash: 'download-hash', fromDisk: false);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
