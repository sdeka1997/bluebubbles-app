import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:bluebubbles/services/backend/filesystem/filesystem_service.dart';
import 'package:get_it/get_it.dart';
import 'package:flutter/material.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/helpers/composer_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bluebubbles/utils/composer_diagnostics.dart';

void main() {
  test('app log ZIP includes numeric diagnostics and clear logs clears memory', () async {
    final directory = await Directory.systemTemp.createTemp('composer-export-');
    final fs = FilesystemService()..appDocDir = directory;
    final logger = BaseLogger();
    GetIt.I.registerSingleton<FilesystemService>(fs);
    GetIt.I.registerSingleton<BaseLogger>(logger);
    try {
      await Directory(fs.logsPath).create();
      await File('${fs.logsPath}/test.log').writeAsString('fixture');
      ComposerDiagnostics.instance.clear();
      ComposerDiagnostics.instance.record(event: 16, length: 42);
      final path = await logger.compressLogs();
      final archive = ZipDecoder().decodeBytes(await File(path).readAsBytes());
      final entry = archive.findFile('composer-diagnostics-v1.json')!;
      expect((jsonDecode(utf8.decode(entry.content as List<int>)) as List).single[1], 42);
      logger.clearLogs();
      expect(jsonDecode(ComposerDiagnostics.instance.exportJson()), isEmpty);
    } finally {
      await GetIt.I.reset();
      await directory.delete(recursive: true);
    }
  });

  testWidgets('coalesces input, observes layout and paint, rebinds and disposes', (tester) async {
    final ring = ComposerDiagnostics.instance;
    ring.clear();
    final a = TextEditingController();
    final b = TextEditingController();
    final focus = FocusNode();
    Widget host(TextEditingController c) => MaterialApp(
      home: Scaffold(
        body: ComposerProbe(
          controller: c,
          focusNode: focus,
          child: TextField(controller: c, focusNode: focus),
        ),
      ),
    );
    await tester.pumpWidget(host(a));
    for (var i = 0; i < 50; i++) {
      a.text = 'PRIVATE_SENTINEL_$i';
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    var rows = jsonDecode(ring.exportJson()) as List;
    expect(rows.length, 1);
    expect(rows.last[1], a.text.length);
    expect(rows.last[6], greaterThan(0));
    expect(rows.last[7], greaterThan(0));
    expect(rows.last[9], greaterThan(0));
    expect(rows.last[10], greaterThanOrEqualTo(0));
    expect(rows.last[12], greaterThanOrEqualTo(50));
    expect(ring.exportJson(), isNot(contains('PRIVATE_SENTINEL')));
    await tester.pumpWidget(host(b));
    await tester.pump(const Duration(milliseconds: 300));
    ring.clear();
    a.text = 'OLD';
    await tester.pump(const Duration(milliseconds: 300));
    expect(jsonDecode(ring.exportJson()), isEmpty);
    b.text = 'NEW';
    await tester.pump(const Duration(milliseconds: 300));
    expect((jsonDecode(ring.exportJson()) as List).last[1], 3);
    b.text = 'pending';
    await tester.pumpWidget(const SizedBox());
    ring.clear();
    await tester.pump(const Duration(seconds: 1));
    expect(jsonDecode(ring.exportJson()), isEmpty);
    a.dispose();
    b.dispose();
    focus.dispose();
  });

  test('ring retains only newest 128 content-free fixed-width rows', () {
    final ring = ComposerDiagnostics();
    for (var i = 0; i < 1000; i++) {
      ring.record(event: 1, length: i);
    }
    final rows = jsonDecode(ring.exportJson()) as List;
    expect(rows.length, 128);
    expect(rows.last[1], 999);
    expect(ring.exportJson().length, lessThan(20 * 1024));
    expect(rows.every((r) => (r as List).every((v) => v is int)), isTrue);
    ring.clear();
    expect(jsonDecode(ring.exportJson()), isEmpty);
  });
}
