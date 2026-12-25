import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/actions/send_message_actions.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/notification_reply.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_messaging_actions.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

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

Future<void> _replySendWorker(List<dynamic> args) => GlobalIsolate.sharedIsolateEntryPoint(
  args,
  (_) async {
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    GetIt.I.registerSingleton(SettingsService()..settings = _settings());
    await GetIt.I.registerSingleton(HttpService()).init();
  },
  {
    IsolateRequestType.sendTextMessage: SendMessageActions.sendTextMessage,
    // Test setup only: the worker opens its own connection to the same file.
    IsolateRequestType.testReturnInput: (data) async {
      final (String path, String origin) = data as (String, String);
      MessagingStore.use(MessagingStore(Db.file(File(path))));
      HttpSvc.originOverride = origin;
      return true;
    },
  },
);

class _ReplySendIsolate extends GlobalIsolate {
  _ReplySendIsolate() : super(idleTimeout: null, taskTimeout: const Duration(seconds: 15));

  @override
  Function get getIsolateEntryPoint => _replySendWorker;
}

const _chatGuid = 'iMessage;-;reply@example.com';
const _args = {
  'protocolVersion': 1,
  'chatGuid': _chatGuid,
  'messageGuid': 'incoming-fixture',
  'text': 'synthetic review reply',
  'workId': 'd9a3edad-d770-4815-adad-f67ef45261d9',
  'gestureId': '5191611b-6067-420a-af41-241160455719',
  'presentationToken': '1244dae5-25df-4e31-b6ff-09891f942f61',
  'notificationId': 42,
  'tag': 'fixture-notification',
};

class _Harness {
  final StoreFixture f;
  final Settings settings;
  final HttpService http;
  final HttpServer server;
  final requests = <({String method, String path, String? auth, String? fresh, String? stale, Map? body})>[];
  final arrived = Completer<void>();
  final release = Completer<int>();

  _Harness(this.f, this.settings, this.http, this.server) {
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add((
        method: request.method,
        path: request.uri.path,
        auth: request.uri.queryParameters['guid'],
        fresh: request.headers.value('x-fixture-fresh'),
        stale: request.headers.value('x-fixture-stale'),
        body: body.isEmpty ? null : jsonDecode(body) as Map,
      ));
      if (!arrived.isCompleted) arrived.complete();
      request.response.statusCode = await release.future;
      request.response.headers.contentType = ContentType.json;
      if (request.response.statusCode == 303) request.response.headers.set('location', '/redirected');
      request.response.write(
        jsonEncode({
          'data': {'guid': 'fixture-accepted', 'isFromMe': true, 'isSent': true, 'text': _args['text']},
        }),
      );
      await request.response.close();
    });
  }

  Future<Object> reply({Map<String, dynamic> args = _args}) async {
    final channel = MethodChannelHandlers(_Delegate(), replyProcessEpoch: 'fixture-epoch');
    try {
      return (await channel.handle(const MethodCall('ReplyChat'), args)) as Object;
    } on PlatformException catch (error) {
      return error.code;
    }
  }

  Future<(NotificationReply, Chat, Message)> prepareReply() async {
    final reply = NotificationReply.fromEnvelope(_args, 'fixture-epoch')!;
    final prepared = await OutgoingMsgHandler.prepareDurableReply(reply, _args['text'] as String);
    return (reply, prepared.chat!, prepared.message!);
  }

  Future<ReplySendOutcome> queuePrepared((NotificationReply, Chat, Message) prepared) =>
      OutgoingMsgHandler.queueDurableReply(prepared.$1, prepared.$2, prepared.$3);

  Future<Map<String, Object?>> record() async => (await f.db.select('SELECT * FROM notification_replies')).single;

  Future<Map<String, Object?>> row() async =>
      (await f.db.select('SELECT id, guid, error FROM messages WHERE is_from_me = 1')).single;

  void changeConfig() {
    http.originOverride = 'http://127.0.0.1:${server.port}/other-config';
    settings.guidAuthKey.value = 'new-fixture-auth';
    settings.customHeaders.value = {'x-fixture-fresh': 'new'};
    http.updateHeaders();
  }
}

Settings _settings() => Settings()
  ..apiTimeout.value = 300
  ..guidAuthKey.value = 'original-fixture-auth'
  ..customHeaders.value = {'x-fixture-stale': 'old'};

Future<void> _abortClaimRejection(Db db) => db.write(
  (tx) => tx.execute('''
  CREATE TRIGGER abort_reply_claim_rejection BEFORE UPDATE OF phase ON notification_replies
  WHEN OLD.phase = 'prepared' AND NEW.phase = 'unconfirmed'
  BEGIN SELECT RAISE(ABORT, 'fixture claim rejection rollback'); END
'''),
);

Future<_Harness> _setup(StoreFixture f, {bool cloudflare = false, bool direct = true}) async {
  if (!Database.initComplete.isCompleted) Database.initComplete.complete();
  isIsolateOverride = direct;
  isolateNameOverride = direct ? null : 'main';
  addTearDown(() {
    isIsolateOverride = false;
    isolateNameOverride = null;
  });
  T register<T extends Object>(T service) {
    GetIt.I.registerSingleton<T>(service);
    addTearDown(() => GetIt.I.unregister<T>());
    return service;
  }

  final prefs = register(SharedPreferencesService());
  prefs.messaging = _ReadMarker(prefs);
  final settings = _settings();
  register(SettingsService()..settings = settings);
  register(ChatsService());
  register<LifecycleService>(_Background());
  register(OutgoingMessageHandler());
  final handle = await f.handle('reply@example.com');
  final chat = await f.chat(_chatGuid, handles: [handle]);
  await f.db.write((tx) => tx.execute('UPDATE chats SET group_id = ? WHERE id = ?', ['fixture', chat.id]));
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final http = register(
    HttpService()..originOverride = 'http://127.0.0.1:${server.port}${cloudflare ? '/trycloudflare' : ''}',
  );
  await http.init();
  final h = _Harness(f, settings, http, server);
  addTearDown(() async {
    if (!h.release.isCompleted) h.release.complete(500);
    http.dio.close(force: true);
    await server.close(force: true);
  });
  return h;
}

void main() {
  storeTests((fixture) {
    for (final status in [200, 500]) {
      test('issued reply settles HTTP $status after settings change without repost', () async {
        final h = await _setup(fixture());
        final result = h.reply();
        await h.arrived.future;
        final original = await h.row();
        h.changeConfig();
        expect(await h.reply(), isFalse); // Still the same live owner, even under the new settings.
        h.release.complete(status);
        expect(await result, status == 200 ? true : 'reply-not-confirmed');
        expect(await h.reply(), status == 200 ? true : 'reply-not-confirmed');
        expect(await h.reply(args: {..._args, 'text': 'different'}), 'reply-not-confirmed');
        expect((await h.record())['phase'], status == 200 ? 'accepted' : 'unconfirmed');
        final settled = await h.row();
        expect(settled['id'], original['id']);
        expect(settled['guid'], status == 200 ? 'fixture-accepted' : original['guid']);
        expect(settled['error'], status == 200 ? 0 : 10009);
        expect(h.requests, hasLength(1));
      });
    }

    test('configuration change after preparation terminates without a POST or retry', () async {
      final h = await _setup(fixture());
      final reply = NotificationReply.fromEnvelope(_args, 'fixture-epoch')!;
      final prepared = await OutgoingMsgHandler.prepareDurableReply(reply, _args['text'] as String);
      h.changeConfig();
      expect(
        await OutgoingMsgHandler.queueDurableReply(reply, prepared.chat!, prepared.message!),
        ReplySendOutcome.unconfirmed,
      );
      expect(await h.reply(), 'reply-not-confirmed');
      expect(h.requests, isEmpty);
      h.http.originOverride = 'http://127.0.0.1:${h.server.port}';
      h.settings.guidAuthKey.value = 'original-fixture-auth';
      h.settings.customHeaders.value = {'x-fixture-stale': 'old'};
      h.http.updateHeaders();
      h.release.complete(200);
      expect(await h.reply(), 'reply-not-confirmed');
      expect(h.requests, isEmpty);
      expect((await h.record())['phase'], 'unconfirmed');
    });

    test('claim-time SQLite rollback requests retry until stale preflight is durably rejected', () async {
      final h = await _setup(fixture());
      Future<Map<String, Object?>> fullRow() async =>
          (await h.f.db.select('SELECT * FROM messages WHERE is_from_me = 1')).single;
      late Map<String, Object?> prepared;
      late Map<String, Object?> original;
      final preparedReply = await h.prepareReply();
      prepared = await h.record();
      expect(prepared['phase'], 'prepared');
      original = await fullRow();
      expect(original['error'], 0);
      h.changeConfig();
      await _abortClaimRejection(h.f.db);
      final result = await h.queuePrepared(preparedReply);
      expect(h.requests, isEmpty);
      expect(await h.record(), prepared);
      expect(await fullRow(), original);
      expect(result, ReplySendOutcome.retryable);

      await h.f.db.write((tx) => tx.execute('DROP TRIGGER abort_reply_claim_rejection'));
      expect(await h.reply(), 'reply-not-confirmed');
      expect((await h.record())['phase'], 'unconfirmed');
      expect(await h.row(), {'id': original['id'], 'guid': original['guid'], 'error': 10009});
      h.http.originOverride = 'http://127.0.0.1:${h.server.port}';
      h.settings.guidAuthKey.value = 'original-fixture-auth';
      h.settings.customHeaders.value = {'x-fixture-stale': 'old'};
      h.http.updateHeaders();
      h.release.complete(200);
      expect(await h.reply(), 'reply-not-confirmed');
      expect(h.requests, isEmpty);
    });

    test('claim-time SQLite rollback remains retryable across the send isolate', () async {
      final f = fixture();
      final dir = Directory.systemTemp.createTempSync('bb-claim-reply-');
      final file = File('${dir.path}/reply.sqlite');
      addTearDown(() async {
        await f.reset();
        await dir.delete(recursive: true);
      });
      await f.db.close();
      f.db = Db.file(file);
      f.store = MessagingStore(f.db);
      MessagingStore.use(f.store);
      final h = await _setup(f, direct: false);
      final worker = GetIt.I.registerSingleton<GlobalIsolate>(_ReplySendIsolate());
      addTearDown(() async {
        await worker.drainAndStop();
        await GetIt.I.unregister<GlobalIsolate>();
      });

      final preparedReply = await h.prepareReply();
      expect((await h.record())['phase'], 'prepared');
      h.changeConfig();
      expect(await worker.send<bool>(IsolateRequestType.testReturnInput, input: (file.path, h.http.origin)), isTrue);
      await _abortClaimRejection(f.db);
      final result = await h.queuePrepared(preparedReply);
      expect(h.requests, isEmpty);
      expect((await h.record())['phase'], 'prepared');
      expect((await h.row())['error'], 0);
      expect(result, ReplySendOutcome.retryable);
    });

    test('same-process claimant is retryable only while it is actually dispatching', () async {
      final h = await _setup(fixture());
      final prepared = await h.prepareReply();
      final owner = h.reply();
      await h.arrived.future;
      expect(await h.reply(), isFalse); // Replay sees the live claim during prepare.
      expect(
        await h.queuePrepared(prepared),
        ReplySendOutcome.inProgress,
      ); // Prepared duplicate observes the active transport claim.
      h.release.complete(200);
      expect(await owner, isTrue);
      expect(h.requests, hasLength(1));
    });

    test('already prepared duplicate observes the acceptance of the original claimant', () async {
      final h = await _setup(fixture());
      final prepared = await h.prepareReply();
      h.release.complete(200);
      expect(await h.reply(), isTrue);
      expect(await h.queuePrepared(prepared), ReplySendOutcome.confirmed);
      expect(h.requests, hasLength(1));
    });

    test('tracked POST uses exact configured headers rather than stale Dio defaults', () async {
      final h = await _setup(fixture());
      h.settings.customHeaders.value = {'x-fixture-fresh': 'configured'}; // Dio still has old defaults.
      h.release.complete(200);
      expect(await h.reply(), isTrue);
      final request = h.requests.single;
      expect(request.method, 'POST');
      expect(request.path, '/api/v1/message/text');
      expect(request.auth, 'original-fixture-auth');
      expect(request.body?['message'], _args['text']);
      expect(request.fresh, 'configured');
      expect(request.stale, isNull);
    });

    for (final status in [502, 303]) {
      test('tracked HTTP $status never retries or follows redirect', () async {
        final h = await _setup(fixture(), cloudflare: status == 502);
        h.release.complete(status);
        expect(await h.reply(), 'reply-not-confirmed');
        expect(await h.reply(), 'reply-not-confirmed');
        expect((await h.record())['phase'], 'unconfirmed');
        expect(h.requests.single.method, 'POST');
        if (status == 502) expect(h.requests.single.path, contains('trycloudflare'));
      });
    }
  });
}
