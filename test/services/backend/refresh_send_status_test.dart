import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/message_repair_inventory.dart';
import 'package:bluebubbles/services/backend/check_pending_send_status.dart';
import 'package:bluebubbles/services/backend/refresh_send_status.dart';
import 'package:bluebubbles/services/network/api/base_api.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../database/store/store_fixture.dart';

class Loopback implements BaseApi {
  Loopback(this.origin);
  @override
  final String origin;
  @override
  final dio = Dio();
  @override
  String get apiRoot => '$origin/api/v1';
  @override
  Map<String, String> get headers => {};
  @override
  Map<String, dynamic> buildQueryParams([Map<String, dynamic> params = const {}]) => params;
  @override
  Future<Response> runApiGuarded(Future<Response> Function() func, {bool checkOrigin = true}) => func();
  @override
  Future<Response> returnSuccessOrError(Response r) async => r;
}

void main() {
  storeTests((fixture) {
    late Chat chat;
    late Message target;
    late HttpServer server;
    late Loopback base;
    late Map<String, dynamic> data;
    late int code;
    late List<(String, String, String?)> requests;
    Future<void> Function()? beforeReply;
    setUp(() async {
      final f = fixture();
      chat = await f.chat('iMessage;-;synthetic@example.test');
      target = await f.message(
        'synthetic-permanent',
        chat,
        t0,
        appleChatGuid: chat.guid,
        edit: (m) => m.isSent = false,
      );
      await f.message('unrelated', chat, t0 + 1, appleChatGuid: chat.guid, edit: (m) => m.isSent = false);
      await f.attachment('preserved-attachment', target);
      requests = [];
      beforeReply = null;
      code = 200;
      data = {
        'guid': target.guid,
        'isFromMe': true,
        'error': 0,
        'isSent': true,
        'text': 'do not copy',
        'dateCreated': t0 + 100,
        'chats': [
          {'guid': chat.guid},
        ],
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      base = Loopback('http://127.0.0.1:${server.port}');
      server.listen((req) async {
        requests.add((req.method, req.uri.path, req.uri.queryParameters['with']));
        await beforeReply?.call();
        req.response.statusCode = code;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'status': code, 'data': data}));
        await req.response.close();
      });
    });
    tearDown(() async {
      base.dio.close(force: true);
      await server.close(force: true);
    });
    Future<RefreshSendStatusResult> run([String? guid]) =>
        refreshSendStatus(MessageApi(base), chat.id!, guid ?? target.guid!);
    Future<List<Map<String, Object?>>> rows() => fixture().db.select('SELECT * FROM messages ORDER BY id');
    for (final batch in [false, true]) {
      for (final duringUpdate in [false, true]) {
        test('${batch ? 'batch' : 'exact'} status fails closed with regroup pending '
            '${duringUpdate ? 'after the receipt update' : 'at writer entry'}', () async {
          final db = fixture().db;
          // Changing this stale topology is outside a status-only check.
          await db.database.customStatement("UPDATE chats SET thread_key = 'stale-key' WHERE id = ?", [chat.id]);
          if (duringUpdate) {
            await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
            await db.database.customStatement('''CREATE TRIGGER status_marks_regroup AFTER UPDATE OF is_sent ON messages
              BEGIN INSERT OR IGNORE INTO storage_meta (key, value) VALUES ('regroup_pending', '1'); END''');
          } else {
            await db.database.customStatement(
              "INSERT OR IGNORE INTO storage_meta (key, value) VALUES ('regroup_pending', '1')",
            );
          }
          Future<List<List<Map<String, Object?>>>> snapshot() async => [
            await rows(),
            await db.select('SELECT * FROM chats ORDER BY id'),
            await db.select('SELECT * FROM attachments ORDER BY id'),
            await db.select("SELECT * FROM storage_meta WHERE key = 'regroup_pending'"),
          ];
          final before = await snapshot();
          if (batch) {
            final counts = await checkPendingSendStatus(
              MessageApi(base),
              fixture().store,
              target.id!,
              cancelToken: CancelToken(),
            );
            expect((counts.updated, counts.unavailable), (0, 1));
          } else {
            expect((await run()).outcome, RefreshSendStatusOutcome.unavailable);
          }
          expect(await snapshot(), before);
          expect(requests, [('GET', '/api/v1/message/${target.guid}', 'chat')]);
        });
      }
    }
    test('batch uses exact sequential GETs across pages and reports mixed outcomes', () async {
      final before = await rows();
      final attachments = await fixture().db.select('SELECT * FROM attachments');
      final progress = <int>[];
      final counts = await checkPendingSendStatus(
        MessageApi(base),
        fixture().store,
        await MessageRepairInventory(fixture().db).statusCeiling(),
        cancelToken: CancelToken(),
        pageSize: 1,
        onProgress: (counts) => progress.add(counts.checked),
      );
      expect(requests, [
        ('GET', '/api/v1/message/${target.guid}', 'chat'),
        ('GET', '/api/v1/message/unrelated', 'chat'),
      ]);
      expect(progress, [1, 2]);
      expect((counts.updated, counts.unavailable, counts.checked, counts.cancelled), (1, 1, 2, false));
      expect(await rows(), [
        {...before.first, 'is_sent': 1},
        before.last,
      ]);
      expect(await fixture().db.select('SELECT * FROM attachments'), attachments);
    });
    test('cancel during an exact GET neither repairs it nor starts later GETs', () async {
      final before = await rows();
      final entered = Completer<void>();
      final reply = Completer<void>();
      beforeReply = () async {
        entered.complete();
        await reply.future;
      };
      final token = CancelToken();
      final checking = checkPendingSendStatus(
        MessageApi(base),
        fixture().store,
        await MessageRepairInventory(fixture().db).statusCeiling(),
        cancelToken: token,
      );
      await entered.future.timeout(const Duration(seconds: 3));
      token.cancel();
      final counts = await checking.timeout(const Duration(seconds: 3));
      reply.complete();
      expect(counts.cancelled, isTrue);
      expect(counts.updated, 0);
      expect(requests, [('GET', '/api/v1/message/${target.guid}', 'chat')]);
      expect(await rows(), before);
    });
    test('one exact GET upgrades pending -> sent; all other columns and attachments unchanged', () async {
      final before = await rows();
      final attachments = await fixture().db.select('SELECT * FROM attachments');
      expect((await fixture().store.messageByGuid(target.guid!))!.sendStatus, MessageSendStatus.pending);
      final result = await run();
      expect(result.outcome, RefreshSendStatusOutcome.updated);
      expect(result.message!.sendStatus, MessageSendStatus.sent);
      expect(result.message!.dbAttachments.single.guid, 'preserved-attachment');
      expect(requests, [('GET', '/api/v1/message/${target.guid}', 'chat')]);
      expect((await fixture().store.messageByGuid(target.guid!))!.sendStatus, MessageSendStatus.sent);
      expect(await rows(), [
        {...before.first, 'is_sent': 1},
        before.last,
      ]);
      expect(await fixture().db.select('SELECT * FROM attachments'), attachments);
      final repeat = await run();
      expect(repeat.outcome, RefreshSendStatusOutcome.alreadyOnDevice);
      expect(repeat.message!.sendStatus, MessageSendStatus.sent);
      expect(requests, hasLength(1));
    });
    for (final scenario in [
      '404',
      '500',
      'wrong guid',
      'incoming',
      'wrong origin',
      'omitted evidence',
      'pending',
      'error',
      'missing error',
      'conflicting error',
      'invalid flags',
      'invalid date',
    ]) {
      test('$scenario leaves the database unchanged', () async {
        switch (scenario) {
          case '404':
            code = 404;
          case '500':
            code = 500;
          case 'wrong guid':
            data['guid'] = 'unrelated';
          case 'incoming':
            data['isFromMe'] = false;
          case 'wrong origin':
            data['chats'] = [
              {'guid': 'another-origin'},
            ];
          case 'omitted evidence':
            data.remove('isSent');
          case 'pending':
            data['isSent'] = false;
          case 'error':
            data['error'] = 7;
            data['isDelivered'] = true;
          case 'missing error':
            data.remove('error');
          case 'conflicting error':
            data['_error'] = 7;
          case 'invalid flags':
            data['isDelivered'] = 1;
          case 'invalid date':
            data['dateRead'] = -1;
        }
        final before = await rows();
        expect((await run()).message, isNull);
        expect(await rows(), before);
        expect(requests, hasLength(1));
      });
    }
    for (final (name, change) in [
      ('newer receipt', 'is_delivered = 1, date_read_us = 1600000000002000'),
      ('origin changed', "apple_chat_guid = 'other-origin'"),
      ('unlinked', 'chat_id = NULL'),
      ('deleted', 'date_deleted_us = 1600000000002000'),
      ('new failure', 'error = 7'),
      ('became incoming', 'is_from_me = 0'),
    ]) {
      test('$name arriving during GET is not overwritten', () async {
        late List<Map<String, Object?>> raced;
        beforeReply = () async {
          await fixture().db.write((tx) => tx.execute('UPDATE messages SET $change WHERE id = ?', [target.id]));
          raced = await rows();
        };
        final result = await run();
        if (name == 'newer receipt') {
          expect(result.outcome, RefreshSendStatusOutcome.alreadyOnDevice);
          expect(result.message!.sendStatus, MessageSendStatus.read);
        } else {
          expect(result.outcome, RefreshSendStatusOutcome.unavailable);
          expect(result.message, isNull);
        }
        expect(await rows(), raced);
        expect(requests, hasLength(1));
      });
    }
    test('local edit during GET survives the status update', () async {
      late List<Map<String, Object?>> raced;
      beforeReply = () async {
        await fixture().db.write(
          (tx) => tx.execute('UPDATE messages SET text = ?, date_edited_us = ? WHERE id = ?', [
            'newer local edit',
            (t0 + 1) * 1000,
            target.id,
          ]),
        );
        raced = await rows();
      };
      expect((await run()).outcome, RefreshSendStatusOutcome.updated);
      expect(await rows(), [
        {...raced.first, 'is_sent': 1},
        raced.last,
      ]);
    });
    test('missing and temporary identities do not fetch or create rows', () async {
      final before = await rows();
      expect((await run('not-present')).outcome, RefreshSendStatusOutcome.unavailable);
      expect((await run('temp-123')).outcome, RefreshSendStatusOutcome.unavailable);
      expect(await rows(), before);
      expect(requests, isEmpty);
    });
    test('chat deletion during GET prevents refresh', () async {
      late List<Map<String, Object?>> raced;
      beforeReply = () async {
        await fixture().db.write(
          (tx) => tx.execute('UPDATE chats SET date_deleted_us = ? WHERE id = ?', [(t0 + 1) * 1000, chat.id]),
        );
        raced = await rows();
      };
      expect((await run()).outcome, RefreshSendStatusOutcome.unavailable);
      expect(await rows(), raced);
    });
    test('read evidence advances delivered but retains a newer stored delivery time', () async {
      beforeReply = () => fixture().db.write(
        (tx) => tx.execute('UPDATE messages SET is_delivered = 1, date_delivered_us = ? WHERE id = ?', [
          (t0 + 10) * 1000,
          target.id,
        ]),
      );
      data['dateDelivered'] = t0 + 5;
      data['dateRead'] = t0 + 20;
      expect((await run()).outcome, RefreshSendStatusOutcome.updated);
      final after = (await fixture().store.messageByGuid(target.guid!))!;
      expect(after.sendStatus, MessageSendStatus.read);
      expect(after.dateDelivered, ms(t0 + 10));
      expect(after.dateRead, ms(t0 + 20));
    });
  });
}
