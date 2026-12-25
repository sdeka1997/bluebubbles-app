// Run only via drive_durable_reply.py. Synthetic data, real SQLite and loopback HTTP.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/notification_reply.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_messaging_actions.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:dio/dio.dart';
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

class _Notices extends NotificationsService {
  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async {}
}

void main() {
  storeTests((fixture) {
    test('notification reply worker at committed prep and pre-I/O barrier', () async {
      final mode = Platform.environment['BB_CRASH_MODE'];
      if (mode == null) return;
      expect(mode, anyOf('prepare', 'marked', 'body', 'recover'));
      final root = Platform.environment['BB_CRASH_ROOT']!;
      final port = int.parse(Platform.environment['BB_CRASH_PORT']!);
      void report(String name, Map<String, dynamic> data) {
        final file = File('$root/$name');
        File('${file.path}.tmp').writeAsStringSync(jsonEncode(data), flush: true);
        File('${file.path}.tmp').renameSync(file.path);
      }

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
      register<NotificationsService>(_Notices());
      register(OutgoingMessageHandler());
      final f = fixture();
      await f.db.close();
      f.db = Db.file(File('$root/reply.sqlite'));
      f.store = MessagingStore(f.db);
      MessagingStore.use(f.store);
      const chatGuid = 'iMessage;-;reply@example.com';
      if (mode != 'recover') {
        final handle = await f.handle('reply@example.com');
        final chat = await f.chat(chatGuid, handles: [handle]);
        await f.db.write((tx) => tx.execute('UPDATE chats SET group_id = ? WHERE id = ?', ['fixture', chat.id]));
      }
      expect(await f.store.chatByGuid(chatGuid), isNotNull);
      final pragmas = {
        'journal': (await f.db.select('PRAGMA journal_mode')).single['journal_mode'],
        'sync': (await f.db.select('PRAGMA synchronous')).single['synchronous'],
      };
      final http = register(HttpService()..originOverride = 'http://127.0.0.1:$port');
      await http.init();
      addTearDown(() => http.dio.close(force: true));
      late Future<Object> Function() poll;
      http.dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) async {
            if (options.uri.host != '127.0.0.1' ||
                options.uri.port != port ||
                options.uri.path != '/api/v1/message/text' ||
                options.method != 'POST') {
              handler.reject(DioException(requestOptions: options, error: 'Unexpected test traffic'));
              return;
            }
            if (mode == 'marked') {
              final data = options.data is String ? jsonDecode(options.data as String) : options.data as Map;
              final liveReplay = await poll();
              expect(liveReplay, isFalse);
              report('barrier.json', {'pid': pid, 'tempGuid': data['tempGuid'], 'liveReplay': liveReplay, ...pragmas});
              // Do not call handler.next. No adapter I/O until this process is killed.
              return;
            }
            handler.next(options);
          },
        ),
      );

      const call = MethodCall('ReplyChat');
      const args = {
        'chatGuid': chatGuid,
        'messageGuid': 'incoming-fixture',
        'text': 'synthetic crash reply',
        'workId': 'd9a3edad-d770-4815-adad-f67ef45261d9',
        'protocolVersion': 1,
        'gestureId': '5191611b-6067-420a-af41-241160455719',
        'presentationToken': '1244dae5-25df-4e31-b6ff-09891f942f61',
        'notificationId': 42,
        'tag': 'fixture-notification',
      };
      final processEpoch = 'synthetic-process-epoch-$pid';
      final channel = MethodChannelHandlers(_Delegate(), replyProcessEpoch: processEpoch);
      Future<Object> reply(Map<String, dynamic> envelope) async {
        try {
          return (await channel.handle(call, envelope)) as Object;
        } on PlatformException catch (error) {
          return {'error': error.code};
        }
      }

      poll = () => reply(args);
      late final Object replay;
      if (mode == 'prepare' || mode == 'body') {
        final durableReply = NotificationReply.fromEnvelope(args, processEpoch)!;
        final prepared = await OutgoingMsgHandler.prepareDurableReply(durableReply, args['text'] as String);
        report('barrier.json', {'pid': pid, 'tempGuid': prepared.message!.guid, ...pragmas});
        if (mode == 'prepare') await Completer<void>().future;
        replay = await OutgoingMsgHandler.queueDurableReply(durableReply, prepared.chat!, prepared.message!);
      } else {
        replay = await reply(args);
      }
      if (mode != 'recover') fail('Sender settled before intended SIGKILL: $replay');
      final repeated = await reply(args);
      expect(repeated, replay);
      expect(await reply({...args, 'text': 'conflicting replay'}), {'error': 'reply-not-confirmed'});
      final legacy = {...args}..remove('protocolVersion');
      expect(await reply(legacy), {'error': 'reply-not-confirmed'});
      // A fresh unknown legacy work ID must also fail without creating a row.
      expect(await reply({...legacy, 'workId': 'd9a3edad-d770-4815-adad-f67ef45261d1'}), {
        'error': 'reply-not-confirmed',
      });
      const oldWork = 'd9a3edad-d770-4815-adad-f67ef45261d2';
      const oldKey = 'notification_reply:$oldWork';
      await f.db.writeSendOutcome(
        (tx) => tx.execute('INSERT INTO storage_meta (key, value) VALUES (?, ?)', [oldKey, 'pending']),
      );
      expect(await reply({...legacy, 'workId': oldWork}), {'error': 'reply-not-confirmed'});
      expect(await reply({...args, 'workId': oldWork, 'gestureId': '5191611b-6067-420a-af41-241160455712'}), {
        'error': 'reply-not-confirmed',
      });
      expect((await f.db.select('SELECT value FROM storage_meta WHERE key = ?', [oldKey])).single['value'], 'pending');
      report('replay.json', {
        'pid': pid,
        'result': replay,
        'repeated': repeated,
        'conflictingEnvelopeBlocked': true,
        'legacyBlocked': true,
        'oldClaimUpconversionBlocked': true,
        ...pragmas,
      });
      // Same chat and same real path, but a distinct gesture. Positive control for
      // the reopened process, Dio, exact commit and parent-side capture.
      final control = await reply({
        ...args,
        'workId': 'd9a3edad-d770-4815-adad-f67ef45261d0',
        'gestureId': '5191611b-6067-420a-af41-241160455710',
        'text': 'synthetic fresh control',
      });
      report('control.json', {'result': control});
      expect(control, isTrue);
    }, timeout: const Timeout(Duration(seconds: 45)));
  });
}
