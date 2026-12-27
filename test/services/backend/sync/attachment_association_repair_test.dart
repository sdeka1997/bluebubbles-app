import 'dart:convert';
import 'dart:io';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/attachment_association_repair.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/backend/sync/attachment_association_repair.dart';
import 'package:bluebubbles/services/backend/sync/sync_windows.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'legacy_attachment_startup_test.dart' show legacyFile, legacyMessages;

void main() {
  late Directory folder;
  late File file;
  late Db db;
  late sqlite.Database native;
  late Settings settings;
  late List<int?> cursors;
  int? failAt;
  var mutateDates = false;
  var changeAuth = false;
  var pause = false;

  Future<Map<String, dynamic>> checkpoint() async =>
      jsonDecode(
            (await db.select(
                  "SELECT value FROM storage_meta WHERE key='attachment_association_repair_v1'",
                )).single['value']
                as String,
          )
          as Map<String, dynamic>;

  Future<int> linkCount() async =>
      (await db.select('SELECT count(*) AS n FROM message_attachments')).single['n'] as int;

  setUp(() async {
    folder = Directory.systemTemp.createTempSync('association-repair-');
    file = File('${folder.path}/synthetic.sqlite');
    await legacyFile(
      file,
      messages: [
        ...legacyMessages,
        {...legacyMessages.last, 'guid': 'historical-cached', 'originalROWID': 1, 'dateCreated': 1600000000000},
      ],
    );
    db = Db.file(file);
    MessagingStore.use(MessagingStore(db));
    await db.select('PRAGMA user_version');
    await db.write(
      (tx) => tx.execute('UPDATE attachments SET is_downloaded=1,width=17,height=23,metadata_json=?', [
        '{"syntheticProcessed":true}',
      ]),
    );
    settings = Settings()
      ..serverAddress.value = 'http://association-fixture.invalid'
      ..guidAuthKey.value = 'synthetic-auth'
      ..sqliteLastIncrementalSyncRowId.value = 500;
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
    cursors = [];
    failAt = null;
    mutateDates = false;
    changeAuth = false;
    pause = false;
    syncPausedForBackground = false;
    native = sqlite.sqlite3.openInMemory();
    native.execute('CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, date_created INTEGER)');
    native.execute('CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT)');
    native.execute('CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER)');
    native.execute('CREATE INDEX native_memberships ON message_attachment_join(message_id)');
    native.execute("INSERT INTO attachment VALUES (71,'legacy-photo-a'),(72,'legacy-photo-b')");
    for (var id = 1; id <= 152; id++) {
      final guid = switch (id) {
        150 => 'legacy-sent',
        149 => 'legacy-received',
        1 => 'historical-cached',
        _ => 'uncached-$id',
      };
      native.execute('INSERT INTO message VALUES (?,?,?)', [id, guid, id.isEven ? 100000 - id : id]);
      native.execute('INSERT INTO message_attachment_join VALUES (?,71),(?,72)', [id, id]);
    }
    final http = HttpService()..originOverride = settings.serverAddress.value;
    http.dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            expect(request.uri.path.endsWith('/message/query'), isTrue);
            final body = request.data as Map;
            expect(body['with'], ['attachments']);
            expect(body['convertAttachments'], isFalse);
            final condition = (body['where'] as List).single as Map;
            final sql = condition['statement'] as String;
            final args = condition['args'] as Map;
            cursors.add(args['repairBefore'] as int?);
            if (cursors.length == failAt) {
              handler.resolve(
                Response(
                  requestOptions: request,
                  statusCode: 503,
                  data: {
                    'error': {'message': 'Synthetic interruption'},
                  },
                ),
              );
              return;
            }
            // Execute the actual client's selector against the producer's native join
            // schema. Outer date order deliberately disagrees with native ROWID order.
            final bindings = [for (final name in RegExp(r':(\w+)').allMatches(sql)) args[name.group(1)]];
            final rows = native.select(
              'SELECT message.ROWID AS originalROWID,message.guid FROM message message '
              'WHERE $sql ORDER BY date_created DESC,message.ROWID DESC LIMIT ?',
              [...bindings, body['limit']],
            );
            final payload = [
              for (final row in rows)
                {
                  'originalROWID': row['originalROWID'],
                  'guid': row['guid'],
                  'text': 'unrelated native snapshot body',
                  'isFromMe': false,
                  'error': 47,
                  'attachments': [
                    for (final guid in ['legacy-photo-a', 'legacy-photo-b']) {'guid': guid, 'isDownloaded': false},
                  ],
                },
            ];
            if (mutateDates) native.execute('UPDATE message SET date_created=date_created+900000 WHERE ROWID<53');
            if (changeAuth) settings.guidAuthKey.value = 'changed-synthetic-auth';
            if (pause) syncPausedForBackground = true;
            handler.resolve(Response(requestOptions: request, statusCode: 200, data: {'data': payload}));
          },
        ),
      );
    http.message = MessageApi(http);
    GetIt.I.registerSingleton<HttpService>(http);
  });

  tearDown(() async {
    syncPausedForBackground = false;
    MessagingStore.use(null);
    await GetIt.I.reset();
    await db.close();
    native.dispose();
    folder.deleteSync(recursive: true);
  });

  test(
    'native keyset repairs cached links across date changes without importing messages or overwriting fields',
    () async {
      mutateDates = true;
      // Stale native joins must not exhaust a page ahead of real parents.
      for (var id = 1000; id < 1100; id++) {
        native.execute('INSERT INTO message_attachment_join VALUES (?,71)', [id]);
      }
      final fields = await db.select(
        'SELECT id,guid,text,date_created_us,is_from_me,error,metadata_json FROM messages ORDER BY id',
      );
      final assets = await db.select('SELECT * FROM attachments ORDER BY id');
      expect(await linkCount(), 2);
      expect(await AttachmentAssociationRepair.run(), 4);
      expect(cursors, [null, 53, 1]);
      expect(await linkCount(), 6);
      expect(
        await db.select('SELECT id,guid,text,date_created_us,is_from_me,error,metadata_json FROM messages ORDER BY id'),
        fields,
      );
      expect(await db.select('SELECT * FROM attachments ORDER BY id'), assets);
      expect(settings.sqliteLastIncrementalSyncRowId.value, 500);
      expect((await checkpoint())['complete'], isTrue);
      expect(await AttachmentAssociationRepair.run(), 0);
      expect(cursors, [null, 53, 1], reason: 'the completed one-time pass makes no further requests');
    },
  );

  test('a failed page keeps committed progress and resumes after a file-backed restart', () async {
    failAt = 2;
    expect(await AttachmentAssociationRepair.run(), 2);
    expect((await checkpoint())['beforeRowId'], 53);
    expect((await checkpoint())['complete'], isFalse);
    await db.close();
    db = Db.file(file);
    MessagingStore.use(MessagingStore(db));
    failAt = null;
    cursors.clear();
    expect(await AttachmentAssociationRepair.run(), 2);
    expect(cursors, [53, 1]);
    expect(await linkCount(), 6);
    expect(await db.select('PRAGMA foreign_key_check'), isEmpty);
  });

  test('changed authentication and background pause cannot commit an outstanding response', () async {
    changeAuth = true;
    expect(await AttachmentAssociationRepair.run(), 0);
    expect(await linkCount(), 2);
    expect((await checkpoint())['beforeRowId'], isNull);
    expect((await checkpoint()).toString(), isNot(contains('synthetic-auth')));
    changeAuth = false;
    pause = true;
    expect(await AttachmentAssociationRepair.run(), 0);
    expect(await linkCount(), 2);
    pause = false;
    syncPausedForBackground = false;
    expect(await AttachmentAssociationRepair.run(), 4);
    expect(await linkCount(), 6);
  });

  test('stale checkpoints cannot rewind and cancellation rolls back links and progress together', () async {
    final repo = AttachmentAssociationRepairRepo(db);
    final first = await repo.checkpoint('synthetic-scope');
    const row = NativeAttachmentAssociations(150, 'legacy-sent', {'legacy-photo-a', 'legacy-photo-b'});
    var checks = 0;
    await expectLater(
      repo.apply(first, [row], mayApply: () => ++checks == 1),
      throwsA(isA<AttachmentRepairInterrupted>()),
    );
    expect(await linkCount(), 2);
    expect((await repo.checkpoint('synthetic-scope')).raw, first.raw);
    expect(await repo.apply(first, [row], mayApply: () => true), 2);
    expect(await repo.apply(first, [row], mayApply: () => true), isNull);
    expect((await repo.checkpoint('synthetic-scope')).beforeRowId, 150);
  });

  test('repair never resurrects removed assets, missing parents or soft-deleted messages', () async {
    await MessagingStore.current.deleteAttachment('legacy-photo-b');
    await db.write((tx) => tx.execute("UPDATE messages SET date_deleted_us=1 WHERE guid='historical-cached'"));
    expect(await AttachmentAssociationRepair.run(), 1);
    expect((await db.select('SELECT count(*) AS n FROM messages')).single['n'], 3);
    expect((await db.select('SELECT count(*) AS n FROM attachments')).single['n'], 1);
    expect((await MessagingStore.current.messageByGuid('historical-cached'))!.dbAttachments, isEmpty);
  });

  test('malformed or out-of-window native evidence is rejected', () {
    expect(() => parseAttachmentAssociationPage(null), throwsStateError);
    expect(
      () => parseAttachmentAssociationPage([
        {'guid': 'g', 'originalROWID': 1},
      ]),
      throwsStateError,
    );
    expect(
      () => parseAttachmentAssociationPage([
        {
          'guid': 'g',
          'originalROWID': 10,
          'attachments': [
            {'guid': 'a'},
          ],
        },
      ], beforeRowId: 10),
      throwsStateError,
    );
    expect(
      () => parseAttachmentAssociationPage([
        {
          'guid': 'temp-local',
          'originalROWID': 1,
          'attachments': [
            {'guid': 'a'},
          ],
        },
      ]),
      throwsStateError,
    );
  });
}
