import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/backend/filesystem/filesystem_service.dart';
import 'package:bluebubbles/utils/target_message_capture.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'sqlite_seed.dart';

// Delay only the first capture snapshot; all SQL and ZIP serialization stay real.
class _GateDb implements Db {
  _GateDb(this.real);
  final Db real;
  Completer<void>? gate;
  Completer<void>? entered;
  @override
  Future<T> snapshot<T>(Future<T> Function(DbReader) fn) async {
    final pending = gate;
    gate = null;
    if (pending != null) {
      entered?.complete();
      await pending.future;
    }
    return real.snapshot(fn);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('clear during stalled ZIP suppresses late archive without deleting newer export', () async {
    final dir = Directory.systemTemp.createTempSync('clear-zip-');
    final real = Db.memory();
    final db = _GateDb(real);
    final logger = BaseLogger();
    final fs = FilesystemService()..appDocDir = dir;
    MessagingStore.use(MessagingStore(db));
    GetIt.I.registerSingleton<FilesystemService>(fs);
    GetIt.I.registerSingleton<BaseLogger>(logger);
    final config = jsonEncode([
      {'guid': '3F075DCC-6B43-4201-88F2-A1C784F684B6', 'chat': 'copy-one'},
    ]);
    final gate = Completer<void>();
    try {
      Directory(fs.logsPath).createSync();
      File('${fs.logsPath}/fixture.log').writeAsStringSync('before-clear-secret');
      await (Seed()..chat(1, guid: 'copy-one')).into(real);
      await TargetMessageCapture.capture('copy-one', config: config);
      db.gate = gate;
      db.entered = Completer<void>();
      final exporting = logger.compressLogs(targetMessageConfig: config);
      final outcome = exporting.then<Object>((path) => path, onError: (Object error) => error);
      await db.entered!.future;
      logger.clearLogs();
      File('${fs.logsPath}/after-clear.log').writeAsStringSync('after-clear');
      // A newer default-off export must neither wait on SQL nor be deleted by the old worker.
      final newer = await logger.compressLogs(targetMessageConfig: '').timeout(const Duration(seconds: 2));
      gate.complete();
      expect(await outcome, isA<StateError>());
      expect(TargetMessageCapture.export(config)['captures'], isEmpty);
      final zips = dir.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.zip')).toList();
      expect(zips.map((f) => f.path), [newer]);
      final archive = ZipDecoder().decodeBytes(File(newer).readAsBytesSync());
      expect(archive.findFile('target-message-v1.json'), isNull);
      expect(archive.findFile('target-message-retained-v2.json'), isNull);
      expect(archive.findFile('fixture.log'), isNull);
      expect(archive.findFile('after-clear.log'), isNotNull);
      expect(File('${fs.logsPath}/after-clear.log').existsSync(), true);
    } finally {
      if (!gate.isCompleted) gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      TargetMessageCapture.clear();
      MessagingStore.use(null);
      await real.close();
      await GetIt.I.reset();
      dir.deleteSync(recursive: true);
    }
  });

  test('stalled fresh export still returns retained ZIP with numeric timeout', () async {
    final dir = Directory.systemTemp.createTempSync('bounded-zip-');
    final real = Db.memory();
    final db = _GateDb(real);
    final logger = BaseLogger();
    final fs = FilesystemService()..appDocDir = dir;
    MessagingStore.use(MessagingStore(db));
    GetIt.I.registerSingleton<FilesystemService>(fs);
    GetIt.I.registerSingleton<BaseLogger>(logger);
    final config = jsonEncode([
      {'guid': '3F075DCC-6B43-4201-88F2-A1C784F684B6', 'chat': 'copy-one'},
    ]);
    final gate = Completer<void>();
    try {
      Directory(fs.logsPath).createSync();
      File('${fs.logsPath}/fixture.log').writeAsStringSync('fixture');
      await (Seed()..chat(1, guid: 'copy-one')).into(real);
      await TargetMessageCapture.capture('copy-one', config: config);
      db.gate = gate;
      final path = await logger.compressLogs(targetMessageConfig: config).timeout(const Duration(seconds: 7));
      final archive = ZipDecoder().decodeBytes(File(path).readAsBytesSync());
      final fresh = jsonDecode(utf8.decode(archive.findFile('target-message-v1.json')!.content as List<int>));
      expect(fresh, [
        {'capture_timeout': 1},
      ]);
      final retained = jsonDecode(
        utf8.decode(archive.findFile('target-message-retained-v2.json')!.content as List<int>),
      );
      expect(retained['captures'], hasLength(1));
      expect(retained['captures'][0]['row_present'], 0);
    } finally {
      gate.complete();
      // Timeout bounds waiting, not the underlying SELECT-only work.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      TargetMessageCapture.clear();
      MessagingStore.use(null);
      await real.close();
      await GetIt.I.reset();
      dir.deleteSync(recursive: true);
    }
  });

  test('actual ZIP serializes stalled capture, completed snapshots and clear invalidation', () async {
    final dir = Directory.systemTemp.createTempSync('pending-zip-');
    final fs = FilesystemService()..appDocDir = dir;
    final logger = BaseLogger();
    final real = Db.memory();
    final db = _GateDb(real);
    MessagingStore.use(MessagingStore(db));
    GetIt.I.registerSingleton<FilesystemService>(fs);
    GetIt.I.registerSingleton<BaseLogger>(logger);
    final config = jsonEncode([
      {'guid': '3F075DCC-6B43-4201-88F2-A1C784F684B6', 'chat': 'copy-one'},
      {'guid': '3E38B910-509D-4611-A901-5E1B37E74F69', 'chat': 'copy-two'},
    ]);
    Future<Map> zip() async {
      final archive = ZipDecoder().decodeBytes(
        await File(await logger.compressLogs(targetMessageConfig: config)).readAsBytes(),
      );
      return jsonDecode(utf8.decode(archive.findFile('target-message-retained-v2.json')!.content as List<int>)) as Map;
    }

    try {
      Directory(fs.logsPath).createSync();
      File('${fs.logsPath}/fixture.log').writeAsStringSync('fixture');
      await (Seed()
            ..chat(1, guid: 'copy-one')
            ..chat(2, guid: 'copy-two'))
          .into(real);
      final feedback = <int>[];
      final gate = Completer<void>();
      db.gate = gate;
      final capture = TargetMessageCapture.capture('canonical', config: config, feedback: feedback.add);
      final pending = await zip();
      expect(pending['pending'], 1);
      expect(pending['captures'], isEmpty);
      expect(pending['pending_captures'], hasLength(2));
      for (final row in pending['pending_captures'] as List) {
        expect(row['active_chat_matches'], 0);
        expect(row['runtime']['service_present'], 0);
        expect(row['phase'], 1);
      }
      expect(feedback, isEmpty);
      gate.complete();
      await capture;
      final completed = await zip();
      expect(completed['pending'], 0);
      expect(completed['pending_captures'], isEmpty);
      expect(completed['captures'], hasLength(2));
      expect(feedback, [0]);
      for (var i = 0; i < 2; i++) {
        expect(completed['captures'][i]['runtime_at_us'], pending['pending_captures'][i]['runtime_at_us']);
        expect(completed['captures'][i]['row_present'], 0);
      }
      final secondGate = Completer<void>();
      db.gate = secondGate;
      final second = TargetMessageCapture.capture('canonical', config: config, feedback: feedback.add);
      expect((await zip())['pending'], 1);
      logger.clearLogs();
      File('${fs.logsPath}/after-clear.log').writeAsStringSync('fixture');
      final cleared = await zip();
      expect(cleared['pending'], 0);
      expect(cleared['pending_captures'], isEmpty);
      expect(cleared['captures'], isEmpty);
      secondGate.complete();
      await second;
      expect((await zip())['captures'], isEmpty);
      expect(feedback, [0]);
    } finally {
      TargetMessageCapture.clear();
      MessagingStore.use(null);
      await real.close();
      await GetIt.I.reset();
      dir.deleteSync(recursive: true);
    }
  });
}
