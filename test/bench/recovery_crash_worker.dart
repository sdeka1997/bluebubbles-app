// Explicit subprocess fault harness; deliberately excluded from suite discovery.
import 'dart:io';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_restore.dart';
import 'package:flutter_test/flutter_test.dart';
import '../database/sqlite/history_recovery_preview_test.dart' show seedMessage;

class CrashDb implements Db {
  CrashDb(this.inner, this.directory, this.stage);
  final Db inner;
  final Directory directory;
  final String stage;
  bool armed = false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  Future<List<Map<String, Object?>>> select(String sql, [List<Object?> args = const []]) => inner.select(sql, args);
  @override
  Future<T> snapshot<T>(Future<T> Function(DbReader) fn) => inner.snapshot(fn);
  @override
  Future<void> backupForRecovery(File file) => inner.backupForRecovery(file);
  Never crash() {
    File('${directory.path}/reached-$stage').writeAsStringSync('SIGKILL', flush: true);
    Process.killPid(pid, ProcessSignal.sigkill);
    throw StateError('SIGKILL failed');
  }

  @override
  Future<T> recoveryWrite<T>(File file, Future<T> Function(WriteTx) fn) async {
    final result = await inner.recoveryWrite(file, (tx) async {
      final value = await fn(tx);
      if (armed && stage == 'before') crash();
      return value;
    });
    if (armed && stage == 'after') crash();
    return result;
  }

  @override
  Future<T> write<T>(Future<T> Function(WriteTx) fn) async {
    final result = await inner.write((tx) async {
      final value = await fn(tx);
      if (armed && stage == 'before') crash();
      return value;
    });
    if (armed && stage == 'after') crash();
    return result;
  }
}

void main() {
  test('real process death around production restore commit', () async {
    final directory = Directory(Platform.environment['RECOVERY_CRASH_DIR']!);
    final stage = Platform.environment['RECOVERY_CRASH_STAGE']!;
    final db = Db.file(File('${directory.path}/live.sqlite'));
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
    await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
    await db.database.customStatement('PRAGMA wal_autocheckpoint = 0');
    await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'text': 'recent WAL commit'});
    await seedMessage(db, 2, {'apple_chat_guid': 'shown', 'text': 'unselected'});
    expect(File('${directory.path}/live.sqlite-wal').lengthSync(), greaterThan(0));
    final wrapped = CrashDb(db, directory, stage);
    final recovery = HistoryRecoveryRestore(wrapped, Directory('${directory.path}/backups'));
    final plan = await recovery.review('shown');
    wrapped.armed = true;
    await recovery.restore(plan, {1}, 'crash');
    fail('Expected process death');
  });
}
