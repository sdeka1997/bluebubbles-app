import 'dart:convert';
import 'package:bluebubbles/utils/composer_editor_diagnostics.dart';
import 'dart:async';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:bluebubbles/services/backend/filesystem/filesystem_service.dart';
import 'package:get_it/get_it.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/helpers/composer_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bluebubbles/utils/composer_diagnostics.dart';

void main() {
  testWidgets('power snapshot on mount and resume only, numeric and independent of percent', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const channel = MethodChannel('com.bluebubbles.messaging');
    var calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'composer-editor-snapshot') return null;
      expect(call.method, 'composer-power-snapshot');
      calls++;
      return [calls == 1 ? 1 : 0, calls == 1 ? 87 : 5];
    });
    final ring = ComposerDiagnostics.instance..clear();
    final controller = TextEditingController();
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: ComposerProbe(
            controller: controller,
            focusNode: null,
            child: Material(child: TextField(controller: controller)),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      var row = (jsonDecode(ring.exportJson()) as List).last as List;
      expect(row.length, 16);
      expect(row.sublist(13, 15), [1, 87]);
      expect(row[15], greaterThanOrEqualTo(0));
      for (var i = 0; i < 50; i++) {
        controller.text = 'PRIVATE_$i';
      }
      await tester.pump(const Duration(minutes: 5));
      expect(calls, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      controller.text = 'after resume';
      await tester.pump(const Duration(milliseconds: 300));
      row = (jsonDecode(ring.exportJson()) as List).last as List;
      expect(row.sublist(13, 15), [0, 5]);
      expect(calls, 2);
      expect(ring.exportJson(), isNot(contains('PRIVATE')));
      await tester.pumpWidget(const SizedBox());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(calls, 2);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    }
  });

  for (final mode in ['desktop', 'missing', 'error', 'malformed', 'partial', 'late', 'timeout']) {
    testWidgets('power snapshot safely handles $mode', (tester) async {
      debugDefaultTargetPlatformOverride = mode == 'desktop' ? TargetPlatform.linux : TargetPlatform.android;
      const channel = MethodChannel('com.bluebubbles.messaging');
      final pending = Completer<Object?>();
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'composer-editor-snapshot') return null;
        calls++;
        if (mode == 'missing') throw MissingPluginException();
        if (mode == 'error') throw PlatformException(code: 'unavailable');
        if (mode == 'late' || mode == 'timeout') return pending.future;
        if (mode == 'partial') return [0, -1];
        return [true, 101];
      });
      final ring = ComposerDiagnostics.instance..clear();
      final controller = TextEditingController();
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ComposerProbe(controller: controller, focusNode: null, child: const SizedBox()),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        final row = (jsonDecode(ring.exportJson()) as List).last as List;
        expect(row.sublist(13, 15), mode == 'partial' ? [0, -1] : [-1, -1]);
        expect(calls, mode == 'desktop' ? 0 : 1);
        if (mode == 'timeout') {
          await tester.pump(const Duration(seconds: 3));
          pending.complete([1, 50]);
          await tester.pump();
          controller.text = 'still unknown';
          await tester.pump(const Duration(milliseconds: 300));
          expect((jsonDecode(ring.exportJson()) as List).last.sublist(13), [-1, -1, -1]);
        }
        await tester.pumpWidget(const SizedBox());
        ring.clear();
        if (mode == 'late') pending.complete([1, 50]);
        await tester.pump(const Duration(seconds: 3));
        expect(jsonDecode(ring.exportJson()), isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        controller.dispose();
        debugDefaultTargetPlatformOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      }
    });
  }

  test('schema validates power values and enforces exact maximum byte bound', () {
    final ring = ComposerDiagnostics();
    const max = 2147483647;
    for (var i = 0; i < 128; i++) {
      ring.record(
        event: max,
        length: max,
        selection: max,
        composing: max,
        focus: max,
        spanLength: max,
        width: max,
        height: max,
        alpha: max,
        paintAge: max,
        truncated: max,
        changes: max,
        batterySaver: 99,
        batteryPercent: 100,
        powerAge: max,
      );
    }
    final rows = jsonDecode(ring.exportJson()) as List;
    expect(rows.every((r) => r.length == 16 && r[13] == -1 && r[14] == 100), isTrue);
    // The real stopwatch is narrower; replace only time with its allowed maximum.
    for (final row in rows) {
      row[2] = max;
    }
    expect(utf8.encode(jsonEncode(rows)).length, 20865);
    expect(utf8.encode(ring.exportJson()).length, lessThanOrEqualTo(20865));
    ring.record(event: 16, length: 1, batteryPercent: 101);
    expect((jsonDecode(ring.exportJson()) as List).last.sublist(13), [-1, -1, -1]);
  });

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
      ComposerDiagnostics.instance.record(event: 16, length: 42, batterySaver: 1, batteryPercent: 87, powerAge: 9);
      ComposerEditorDiagnostics.instance.clear();
      ComposerEditorDiagnostics.instance.record([1, 2, 1, 1, 1, 1], List<int>.filled(16, 0));
      final path = await logger.compressLogs();
      final archive = ZipDecoder().decodeBytes(await File(path).readAsBytes());
      final entry = archive.findFile('composer-diagnostics-v2.json')!;
      final exported = (jsonDecode(utf8.decode(entry.content as List<int>)) as List).single as List;
      expect(exported[1], 42);
      expect(exported.sublist(13), [1, 87, 9]);
      expect(archive.findFile('composer-diagnostics-v1.json'), isNull);
      final editor = archive.findFile('composer-editor-v1.json')!;
      expect(jsonDecode(utf8.decode(editor.content as List<int>)), hasLength(1));
      logger.clearLogs();
      expect(jsonDecode(ComposerEditorDiagnostics.instance.exportJson()), isEmpty);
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
