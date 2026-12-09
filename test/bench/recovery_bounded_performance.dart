// Explicit benchmark diagnostics; never shipped as application logging.
// ignore_for_file: avoid_print
import 'dart:io';
import 'dart:isolate';
import 'package:bluebubbles/database/sqlite/history_recovery_preview.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_restore.dart';
import 'package:flutter_test/flutter_test.dart';
import '../database/sqlite/history_recovery_preview_test.dart' show seedMessage;

class MeasuredDb implements Db {
  MeasuredDb(this.inner);
  final Db inner;
  int writeMs = 0;
  SendPort? receipt;
  @override
  Future<T> recoveryWrite<T>(File file, Future<T> Function(WriteTx) fn) async {
    final clock = Stopwatch()..start();
    final result = await inner.recoveryWrite(file, (tx) async {
      receipt?.send('go');
      return fn(tx);
    });
    writeMs = clock.elapsedMilliseconds;
    return result;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  Future<List<Map<String, Object?>>> select(String sql, [List<Object?> args = const []]) => inner.select(sql, args);
  @override
  Future<T> snapshot<T>(Future<T> Function(DbReader) fn) => inner.snapshot(fn);
  @override
  Future<void> backupForRecovery(File file) => inner.backupForRecovery(file);
  @override
  Future<T> write<T>(Future<T> Function(WriteTx) fn) async {
    final clock = Stopwatch()..start();
    final result = await inner.write(fn);
    writeMs = clock.elapsedMilliseconds;
    return result;
  }
}

Future<void> receiptWorker(List<Object> args) async {
  final send = args[1] as SendPort;
  final db = Db.file(File(args[0] as String));
  final port = ReceivePort();
  try {
    await db.select('SELECT count(*) FROM chats');
    send.send(port.sendPort);
    await port.first;
    final clock = Stopwatch()..start();
    await db.write((tx) => tx.execute('UPDATE messages SET date_read_us = 999 WHERE id = 100001'));
    send.send(clock.elapsedMilliseconds);
  } catch (e) {
    send.send(e.toString());
  } finally {
    port.close();
    await db.close();
  }
}

void main() {
  test('synthetic full database comparison cost', () async {
    final directory = Directory.systemTemp.createTempSync('recovery-performance');
    final db = Db.file(File('${directory.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      directory.deleteSync(recursive: true);
    });
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
    await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
    await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'text': 'x' * 1024});
    final columns = (await db.select('PRAGMA table_info(messages)')).map((r) => r['name'] as String).toList();
    final expressions = columns
        .map(
          (c) => c == 'id'
              ? 'n+1'
              : c == 'guid'
              ? "'bench-' || n"
              : c == 'apple_chat_guid'
              ? "CASE WHEN n <= 10000 THEN 'shown' ELSE NULL END"
              : 'm.$c',
        )
        .join(',');
    await db.database.customStatement(
      'WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<100000) INSERT INTO messages (${columns.join(',')}) SELECT $expressions FROM seq, messages m WHERE m.id=1',
    );
    await db.database.customStatement("UPDATE messages SET text = ? WHERE id = 1", ['z' * (1024 * 1024)]);
    for (final analyzed in [false, true]) {
      if (analyzed) await db.database.customStatement('ANALYZE');
      final clock = Stopwatch()..start();
      late HistoryRecoveryInventory inventory;
      final statements = await db.recordStatements(() async {
        inventory = await HistoryRecoveryPreview(db).scan('shown');
      });
      expect(inventory.totalCount, 10001);
      expect(inventory.rows.length, 100);
      expect((inventory.rows.first['text'] as String).length, 256);
      for (final statement in statements.where((s) => s.$1.startsWith('WITH'))) {
        final plan = await db.select('EXPLAIN QUERY PLAN ${statement.$1}', statement.$2);
        final detail = plan.map((r) => r['detail']).join('\n');
        expect(RegExp(r'SCAN m(?:$|\s)').hasMatch(detail), isFalse, reason: detail);
        print('PLAN analyzed=$analyzed $detail');
      }
      print(
        'INVENTORY analyzed=$analyzed elapsed_ms=${clock.elapsedMilliseconds} rows=${inventory.totalCount} returned=${inventory.rows.length} rss_bytes=${ProcessInfo.currentRss}',
      );
    }
    final wrapped = MeasuredDb(db);
    final receipts = ReceivePort();
    final events = receipts.asBroadcastStream();
    final ready = events.first;
    await Isolate.spawn(receiptWorker, <Object>['${directory.path}/live.sqlite', receipts.sendPort]);
    wrapped.receipt = await ready as SendPort;
    final receiptResult = events.first;
    final rssBefore = ProcessInfo.currentRss;
    final restore = HistoryRecoveryRestore(wrapped, Directory('${directory.path}/backups'));
    final plan = await restore.review('shown');
    final clock = Stopwatch()..start();
    await restore.restore(plan, {1}, 'performance');
    final receiptMs = await receiptResult;
    receipts.close();
    expect(receiptMs, isA<int>());
    expect((await db.select('SELECT date_read_us FROM messages WHERE id=100001')).single['date_read_us'], 999);
    print(
      'PERFORMANCE rows=100001 payload_bytes_per_row=1024 largest_text_bytes=1048576 receipt_wait_ms=$receiptMs rss_before=$rssBefore rss_after=${ProcessInfo.currentRss} total_ms=${clock.elapsedMilliseconds} writer_ms=${wrapped.writeMs} process_peak_rss_bytes=${ProcessInfo.maxRss}',
    );
  }, timeout: const Timeout(Duration(seconds: 240)));
}
