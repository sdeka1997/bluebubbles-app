import 'dart:io';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/chat_repo.dart';
import 'package:bluebubbles/database/sqlite/app_database.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/sync_batch_writer.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/helpers/types/extensions/extensions.dart';
import 'package:bluebubbles/models/models.dart' show ServerDetails;
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/isolates/isolate_actions.dart';
import 'package:bluebubbles/services/isolates/incremental_sync_isolate.dart';
import 'package:bluebubbles/services/network/api/chat_api.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/network/api/server_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

final legacyMessages = [
  for (final outgoing in [true, false])
    <String, dynamic>{
      'guid': outgoing ? 'legacy-sent' : 'legacy-received',
      'originalROWID': outgoing ? 150 : 149,
      'text': '',
      'dateCreated': outgoing ? 1600000002000 : 1600000001000,
      'isFromMe': outgoing,
      'handleId': outgoing ? 0 : 9,
      if (!outgoing) 'handle': {'address': 'legacy@example.test', 'originalROWID': 9, 'service': 'iMessage'},
      'chats': [
        {
          'guid': 'iMessage;-;legacy@example.test',
          'chatIdentifier': 'legacy@example.test',
          'style': 45,
          'participants': [
            {'address': 'legacy@example.test', 'originalROWID': 9, 'service': 'iMessage'},
          ],
        },
      ],
      'attachments': [
        for (final guid in ['legacy-photo-a', 'legacy-photo-b'])
          {'guid': guid, 'mimeType': 'image/jpeg', 'transferName': '$guid.jpg'},
      ],
    },
];

Future<void> legacyFile(File file, {List<Map<String, dynamic>>? messages}) async {
  final db = Db.file(file);
  await SqliteSyncBatch.bulkSyncData(db, {'messagesData': messages ?? legacyMessages});
  await db.close();
  final raw = sqlite.sqlite3.open(file.path);
  try {
    for (final row in raw.select(
      "SELECT name FROM sqlite_master WHERE type='trigger' AND sql LIKE '%message_attachments%'",
    )) {
      final name = row['name'] as String;
      expect(name, matches(r'^\w+$'));
      raw.execute('DROP TRIGGER $name');
    }
    raw.execute('DROP TABLE message_attachments');
    for (final trigger in attachmentFlagTriggers) {
      raw.execute(trigger);
    }
    raw.execute("UPDATE attachments SET message_id=(SELECT id FROM messages WHERE guid='legacy-received')");
    raw.execute(attachmentFlagRecompute);
    raw.execute('PRAGMA user_version=13');
  } finally {
    raw.dispose();
  }
}

class _MemorySettings extends Settings {
  @override
  Future<Settings> saveManyAsync(List<String> keys) async => this;
  @override
  Future<Settings> saveOneAsync(String key) async => this;
}

class _Settings extends SettingsService {
  @override
  ServerDetails get serverDetails =>
      const ServerDetails(macOSVersion: 15, macOSMinorVersion: 0, serverVersion: '1.7.0', serverVersionCode: 247);
}

class _LocalSyncIsolate extends IncrementalSyncIsolate {
  @override
  void broadcast(IsolateRequestType type, dynamic input) {}

  @override
  Future<T> send<T>(IsolateRequestType type, {dynamic input, Duration? customTimeout}) async {
    final action = IsolateActons.actions[type];
    if (action == null) throw StateError('Missing production isolate route');
    return await action(input) as T;
  }
}

class _Foreground extends LifecycleService {
  @override
  bool get isAlive => true;
}

class _Sync extends SyncService {
  @override
  Future<bool> performContactSyncToHandles() async => true;
  @override
  Future<bool> performContactSyncToServer() async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('startup repairs old missing photo links even when incremental sync has no new messages', () async {
    final folder = Directory.systemTemp.createTempSync('legacy-association-startup-');
    final file = File('${folder.path}/synthetic.sqlite');
    await legacyFile(file);
    final db = Db.file(file);
    MessagingStore.use(MessagingStore(db));
    isIsolateOverride = false;
    final settings = _MemorySettings()
      ..sqliteLastIncrementalSyncRowId.value = 500
      ..sqliteLastIncrementalSync.value = 1600000010000
      ..showIncrementalSync.value = false;
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    GetIt.I.registerSingleton<SettingsService>(_Settings()..settings = settings);
    GetIt.I.registerSingleton<LifecycleService>(_Foreground());
    final isolate = _LocalSyncIsolate();
    GetIt.I.registerSingleton<IncrementalSyncIsolate>(isolate);
    GetIt.I.registerSingleton<GlobalIsolate>(isolate);
    final requests = <RequestOptions>[];
    final unexpected = <String>[];
    final http = HttpService()..originOverride = 'http://legacy-fixture.invalid';
    http.dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            requests.add(options);
            dynamic data;
            var status = 200;
            if (options.uri.path.endsWith('/chat/query')) {
              data = {
                'data': [],
                'metadata': {'total': 0},
              };
            } else if (options.uri.path.endsWith('/message/query')) {
              final body = options.data as Map;
              final where = body['where'] as List;
              if (where.any((item) => (item as Map)['statement'].toString().contains('message_attachment_join'))) {
                expect(body['with'], ['attachments']);
                expect(body['convertAttachments'], isFalse);
                final args = (where.single as Map)['args'] as Map;
                data = {
                  'data': args['repairBefore'] == null ? legacyMessages : [],
                  'metadata': {'total': 2},
                };
              } else if (where.isNotEmpty) {
                data = {
                  'data': [],
                  'metadata': {'total': 0},
                };
              } else {
                data = {
                  'data': [
                    {'guid': 'synthetic-newest', 'originalROWID': 500},
                  ],
                  'metadata': {'total': 1},
                };
              }
            } else if (options.uri.path.contains('/server/')) {
              status = 404; // Optional Apple-state routes are not needed for this regression.
              data = {
                'error': {'message': 'Synthetic optional route unavailable'},
              };
            } else {
              unexpected.add(options.uri.path);
              status = 404;
              data = {
                'error': {'message': 'Unexpected synthetic request'},
              };
            }
            handler.resolve(Response(requestOptions: options, statusCode: status, data: data));
          },
        ),
      );
    http.message = MessageApi(http);
    http.chat = ChatApi(http);
    http.server = ServerApi(http);
    GetIt.I.registerSingleton<HttpService>(http);
    try {
      expect((await db.select('PRAGMA user_version')).single.values.single, 14);
      final before = (await ChatRepo(db).byGuid('iMessage;-;legacy@example.test'))!.dbLatestMessage.target!;
      expect(before.guid, 'legacy-sent');
      expect(before.dbAttachments, isEmpty);
      expect(before.getNotificationText(), 'Empty message');
      final sync = _Sync();
      await sync.startIncrementalSync();
      await sync.attachmentAssociationRepair;
      expect(unexpected, isEmpty);
      expect(requests.where((r) => r.uri.path.endsWith('/message/query')).length, greaterThanOrEqualTo(2));
      final after = (await ChatRepo(db).byGuid('iMessage;-;legacy@example.test'))!.dbLatestMessage.target!;
      expect(after.guid, 'legacy-sent');
      expect(
        after.getNotificationText(),
        '2 Photos',
        reason: 'unchanged native messages behind the saved cursor need automatic association recovery',
      );
    } finally {
      isolate.close();
      MessagingStore.use(null);
      isIsolateOverride = false;
      await GetIt.I.reset();
      await db.close();
      folder.deleteSync(recursive: true);
    }
  });
}
