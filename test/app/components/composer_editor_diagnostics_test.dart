import 'dart:convert';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/helpers/composer_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bluebubbles/utils/composer_editor_diagnostics.dart';

void main() {
  setUp(() {
    // Host tests reset lifecycle to null; ordinary capture cases are foreground.
    TestWidgetsFlutterBinding.ensureInitialized().handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });
  for (final initialState in [AppLifecycleState.inactive, null]) {
    testWidgets('mount while $initialState suppresses native boundary until resume', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      const channel = MethodChannel('com.bluebubbles.messaging');
      final ring = ComposerEditorDiagnostics.instance..clear();
      final controller = TextEditingController();
      final key = GlobalKey<ComposerProbeState>();
      var editorCalls = 0;
      var powerCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'composer-power-snapshot') {
          powerCalls++;
          return [0, 50];
        }
        editorCalls++;
        return List<int>.filled(16, 0);
      });
      try {
        if (initialState == null) {
          tester.binding.resetInternalState();
        } else {
          tester.binding.handleAppLifecycleStateChanged(initialState);
        }
        expect(tester.binding.lifecycleState, initialState);
        await tester.pumpWidget(
          MaterialApp(
            home: ComposerProbe(key: key, controller: controller, focusNode: null, child: const SizedBox()),
          ),
        );
        key.currentState!.acceptedTap();
        await tester.pump(const Duration(milliseconds: 300));
        expect(editorCalls, 0);
        expect(jsonDecode(ring.exportJson()), isEmpty);
        // Power snapshots retain their existing mount/resume policy.
        expect(powerCalls, 1);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump(const Duration(milliseconds: 300));
        expect(editorCalls, 1);
        expect(powerCalls, 2);
        final rows = jsonDecode(ring.exportJson()) as List;
        expect(rows, hasLength(1));
        expect(rows.single[1], 8); // Resume only: no stale mount/tap events.
      } finally {
        await tester.pumpWidget(const SizedBox());
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        controller.dispose();
        debugDefaultTargetPlatformOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      }
    });
  }
  testWidgets('native boundary is sparse, discards late disposal and lifecycle replies', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const channel = MethodChannel('com.bluebubbles.messaging');
    final ring = ComposerEditorDiagnostics.instance..clear();
    final controller = TextEditingController();
    final focus = FocusNode();
    var calls = 0;
    Completer<Object?>? pending;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'composer-power-snapshot') return [0, 50];
      calls++;
      return pending == null ? List<int>.filled(16, 0) : pending.future;
    });
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: ComposerProbe(controller: controller, focusNode: focus, child: const SizedBox()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(calls, 1);
      expect(jsonDecode(ring.exportJson()), hasLength(1));
      for (var i = 0; i < 50; i++) {
        controller.text = 'PRIVATE_$i';
      }
      await tester.pump(const Duration(seconds: 3));
      expect(calls, 1);
      pending = Completer<Object?>();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 300));
      expect(calls, 2);
      await tester.pumpWidget(const SizedBox());
      ring.clear();
      pending.complete(List<int>.filled(16, 1));
      await tester.pump(const Duration(seconds: 3));
      expect(jsonDecode(ring.exportJson()), isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      focus.dispose();
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    }
  });
  for (final mode in ['missing', 'malformed', 'timeout', 'background']) {
    testWidgets('native snapshot unknown and lifecycle fallback: $mode', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      const channel = MethodChannel('com.bluebubbles.messaging');
      final ring = ComposerEditorDiagnostics.instance..clear();
      final controller = TextEditingController();
      final pending = Completer<Object?>();
      final key = GlobalKey<ComposerProbeState>();
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'composer-power-snapshot') return [0, 50];
        calls++;
        if (mode == 'missing') throw MissingPluginException();
        if (mode == 'malformed') return ['PRIVATE'];
        return pending.future;
      });
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: ComposerProbe(key: key, controller: controller, focusNode: null, child: const SizedBox()),
          ),
        );
        for (var i = 0; i < 100; i++) {
          key.currentState!.acceptedTap();
        }
        await tester.pump(const Duration(milliseconds: 150));
        expect(calls, 1);
        if (mode == 'background') {
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          pending.complete(List<int>.filled(16, 0));
          await tester.pump();
          expect(jsonDecode(ring.exportJson()), isEmpty);
        } else {
          await tester.pump(const Duration(seconds: 3));
          final rows = jsonDecode(ring.exportJson()) as List;
          expect(rows, hasLength(1));
          expect(rows.single[1], 5); // mount + accepted tap, not pointer-down
          expect(rows.single.skip(2).every((v) => v == -1), isTrue);
          if (mode == 'timeout') {
            pending.complete(List<int>.filled(16, 0));
            await tester.pump();
            expect(jsonDecode(ring.exportJson()), rows);
          }
        }
      } finally {
        await tester.pumpWidget(const SizedBox());
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        controller.dispose();
        debugDefaultTargetPlatformOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      }
    });
  }
  test('bounded numeric editor evidence rejects payloads and malformed snapshots', () {
    final ring = ComposerEditorDiagnostics();
    for (var i = 0; i < 200; i++) {
      ring.record(
        [i, 1, 1, 1, 1, 1],
        [
          'PRIVATE',
          {'contact': 'SECRET'},
        ],
      );
    }
    final rows = jsonDecode(ring.exportJson()) as List;
    expect(rows.length, 64);
    expect(rows.last.take(6), [199, 1, 1, 1, 1, 1]);
    expect(rows.every((r) => r.length == 22 && r.skip(6).every((v) => v == -1)), isTrue);
    expect(ring.exportJson(), isNot(contains('PRIVATE')));
    expect(ring.exportJson(), isNot(contains('SECRET')));
    ring.clear();
    expect(jsonDecode(ring.exportJson()), isEmpty);
  });
}
