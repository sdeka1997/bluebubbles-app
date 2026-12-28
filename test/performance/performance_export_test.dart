import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:archive/archive_io.dart';
import 'package:bluebubbles/services/backend/lifecycle/performance_monitor.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:bluebubbles/utils/performance_diagnostics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final monitor = PerformanceMonitor.instance;
  final recorder = PerformanceDiagnostics.instance;
  late BaseLogger logger;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('performance-export-');
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = root);
    logger = BaseLogger();
    GetIt.I.registerSingleton<BaseLogger>(logger);
    await Directory('${root.path}/logs').create();
    await File('${root.path}/logs/synthetic.log').writeAsString('synthetic general log\n');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    monitor.start(logsDirectory: '${root.path}/logs', version: 'synthetic+1');
    await monitor.flush();
  });
  tearDown(() async {
    await monitor.stop();
    await GetIt.I.reset();
    await root.delete(recursive: true);
  });

  test('actual frame callback and lifecycle events persist into ordinary log export', () async {
    binding.platformDispatcher.onReportTimings!([
      ui.FrameTiming(
        vsyncStart: 0,
        buildStart: 0,
        buildFinish: 20000,
        rasterStart: 20000,
        rasterFinish: 150000,
        rasterFinishWallTime: 150000,
      ),
    ]);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.platformDispatcher.onReportTimings!([
      ui.FrameTiming(
        vsyncStart: 0,
        buildStart: 0,
        buildFinish: 999999,
        rasterStart: 999999,
        rasterFinish: 1999999,
        rasterFinishWallTime: 1999999,
      ),
    ]);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final archivePath = await logger.compressLogs(targetMessageConfig: '');
    final archive = ZipDecoder().decodeBytes(await File(archivePath).readAsBytes());
    expect(archive.files.any((file) => file.name == 'performance/schema.json'), true);
    final rows = <List<dynamic>>[];
    for (final file in archive.files.where(
      (file) => file.name.startsWith('performance/') && file.name.endsWith('.jsonl'),
    )) {
      for (final line in const LineSplitter().convert(utf8.decode(file.content as List<int>))) {
        if (line.isEmpty) continue;
        final batch = jsonDecode(line) as Map<String, dynamic>;
        expect(batch['app_version'], 'synthetic+1');
        rows.addAll((batch['events'] as List).cast<List<dynamic>>());
      }
    }
    final schemaFile = archive.files.firstWhere((file) => file.name == 'performance/schema.json');
    final schema = jsonDecode(utf8.decode(schemaFile.content as List<int>));
    for (final row in rows) {
      final name = schema['event_names'][row[3]];
      expect(row.length, 4 + (schema['fields'][name] as List).length, reason: 'schema must match $name');
    }
    final frames = rows.where((row) => row[3] == PerformanceEvent.frames.index).toList();
    expect(
      frames.fold<int>(0, (total, row) => total + (row[4] as int)),
      1,
      reason: 'background frame batches must not count as foreground jank',
    );
    expect(frames.single[7], 1, reason: 'severe actual frame is retained');
    expect(rows.any((row) => row[3] == PerformanceEvent.lifecycle.index), true);
  });

  test('export drains events recorded while an earlier disk write was pending', () async {
    recorder.record(PerformanceEvent.loopLag, [111111]);
    final writing = monitor.flush();
    recorder.record(PerformanceEvent.loopLag, [222222]);
    final files = await monitor.snapshot();
    await writing;
    expect(files.values.map(utf8.decode).join(), contains('222222'));
  });

  test('a real blocked UI event loop produces retained lag and memory evidence', () async {
    await Future<void>.delayed(const Duration(milliseconds: 900));
    final busy = Stopwatch()..start();
    while (busy.elapsedMilliseconds < 400) {
      /* Synthetic UI stall, never run on a user's app. */
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final files = await monitor.snapshot();
    final rows = <List<dynamic>>[];
    for (final entry in files.entries.where((entry) => entry.key.endsWith('.jsonl'))) {
      for (final line in const LineSplitter().convert(utf8.decode(entry.value))) {
        if (line.isEmpty) continue;
        rows.addAll((jsonDecode(line)['events'] as List).cast<List<dynamic>>());
      }
    }
    expect(rows.any((row) => row[3] == PerformanceEvent.loopLag.index && (row[4] as int) >= 100), true);
    expect(rows.any((row) => row[3] == PerformanceEvent.memory.index && (row[4] as int) > 0), true);
  });

  test('Clear Logs removes pre-clear performance data and later performance-only export works', () async {
    recorder.record(PerformanceEvent.loopLag, [777777]);
    await monitor.flush();
    logger.clearLogs();
    await monitor.snapshot();
    recorder.record(PerformanceEvent.loopLag, [333333]);
    final archivePath = await logger.compressLogs(targetMessageConfig: '');
    final archive = ZipDecoder().decodeBytes(await File(archivePath).readAsBytes());
    final text = archive.files
        .where((file) => file.name.startsWith('performance/'))
        .map((file) => utf8.decode(file.content as List<int>))
        .join();
    expect(text, contains('333333'));
    expect(text, isNot(contains('777777')));
  });
}
