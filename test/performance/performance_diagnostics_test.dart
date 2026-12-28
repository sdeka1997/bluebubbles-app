import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bluebubbles/utils/performance_diagnostics.dart';
import 'package:bluebubbles/services/backend/lifecycle/performance_log_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('numeric ring, operation ownership and repeated completion stay bounded', () {
    final recorder = PerformanceDiagnostics(wallTime: () => 123)..enabled = true;
    final spans = List.generate(1000, (_) => recorder.begin(PerformanceOperation.chatOpen));
    expect(recorder.activeCount, PerformanceDiagnostics.maxActive);
    for (final span in spans) {
      span.finish();
      span.finish();
    }
    expect(recorder.activeCount, 0);
    for (var i = 0; i < 10000; i++) {
      recorder.record(PerformanceEvent.scroll, [i]);
    }
    expect(recorder.pendingCount, PerformanceDiagnostics.capacity);
    expect(recorder.dropped, greaterThan(0));
    final rows = recorder.drain();
    final decoded = jsonDecode(jsonEncode(rows)) as List;
    expect(decoded.every((row) => (row as List).every((item) => item is int)), true);
    expect(rows.last.last, 9999);
    expect(recorder.pendingCount, 0);
  });

  test('frame aggregation uses real refresh budget and does not enqueue per frame', () {
    final recorder = PerformanceDiagnostics()..enabled = true;
    recorder.frame(buildUs: 10000, rasterUs: 3000, totalUs: 15000, budgetUs: 8333, vsyncUs: 12000);
    recorder.frame(buildUs: 10000, rasterUs: 20000, totalUs: 110000, budgetUs: 16667);
    expect(recorder.pendingCount, 0);
    final row = recorder.drain().single;
    expect(row[3], PerformanceEvent.frames.index);
    expect(row.sublist(4), [2, 1, 1, 1, 10000, 20000, 110000, 16667, 0, 12000, 1]);
  });

  test('clear invalidates old spans without colliding with new tokens', () {
    final recorder = PerformanceDiagnostics()..enabled = true;
    final old = recorder.begin(PerformanceOperation.chatOpen);
    recorder.clear();
    final current = recorder.begin(PerformanceOperation.sendAdmission);
    old.finish();
    expect(recorder.activeCount, 1);
    current.finish();
    expect(recorder.activeCount, 0);
    expect(recorder.drain().length, 2);
  });

  test('diagnostics preserve async results and original error identity', () async {
    final recorder = PerformanceDiagnostics()..enabled = true;
    expect(await recorder.measure(PerformanceOperation.historyChunk, () async => 42), 42);
    final error = StateError('synthetic');
    await expectLater(
      recorder.measure(PerformanceOperation.historyChunk, () async => throw error),
      throwsA(same(error)),
    );
    final ends = recorder.drain().where((row) => row[3] == PerformanceEvent.end.index).toList();
    expect(ends.map((row) => row[7]), [0, 1]);
    expect(recorder.activeCount, 0);
  });

  test('scroll events are transitions rather than a per-frame stream', () {
    final recorder = PerformanceDiagnostics()..enabled = true;
    for (var i = 0; i < 1000; i++) {
      recorder.setScrolling(true);
    }
    recorder.setScrolling(false);
    expect(recorder.drain().length, 2);
  });

  test('disabled recording never retains operation owners or rows', () async {
    final recorder = PerformanceDiagnostics();
    final span = recorder.begin(PerformanceOperation.chatOpen);
    recorder.record(PerformanceEvent.loopLag, [1000]);
    recorder.frame(buildUs: 10000, rasterUs: 20000, totalUs: 110000, budgetUs: 16667);
    span.finish();
    expect(recorder.activeCount, 0);
    expect(recorder.drain(), isEmpty);
    expect(await recorder.measure(PerformanceOperation.historyLocal, () async => true), true);
  });

  group('retained performance files', () {
    late Directory root;
    setUp(() {
      root = Directory.systemTemp.createTempSync('performance-store-');
    });
    tearDown(() async {
      await root.delete(recursive: true);
    });
    Uint8List packet(int number) =>
        Uint8List.fromList(utf8.encode('\n${jsonEncode({'sample': number, 'padding': 'x' * 250})}\n'));

    test('rotation and process restart retain recent data within the disk cap', () async {
      var store = PerformanceLogStore(root, slots: 3, maxBytes: 1024);
      for (var i = 0; i < 20; i++) {
        await store.append(packet(i));
      }
      final first = await store.snapshot();
      expect(first.length, 3);
      expect(first.values.fold<int>(0, (n, bytes) => n + bytes.length), lessThanOrEqualTo(3 * 1024));
      store = PerformanceLogStore(root, slots: 3, maxBytes: 1024);
      await store.append(packet(20));
      final retained = await store.snapshot();
      final contents = retained.values.map(utf8.decode).join();
      expect(contents, contains('"sample":20'));
      expect(contents, contains('"sample":19'));
      expect(contents, isNot(contains('"sample":0,')));
    });

    test('clear fences queued old writes and preserves unrelated files', () async {
      final store = PerformanceLogStore(root);
      final unrelated = File('${root.path}/unrelated.txt')..writeAsStringSync('retained');
      final writing = store.append(packet(1));
      final clearing = store.clear();
      await writing;
      await clearing;
      expect(await store.snapshot(), isEmpty);
      expect(await unrelated.readAsString(), 'retained');
      await store.append(packet(2));
      final contents = (await store.snapshot()).values.map(utf8.decode).join();
      expect(contents, contains('"sample":2'));
      expect(contents, isNot(contains('"sample":1')));
    });

    test('oversized packets do not defeat the disk bound', () async {
      final store = PerformanceLogStore(root, slots: 2, maxBytes: 128);
      await store.append(Uint8List(1000));
      expect(await store.snapshot(), isEmpty);
    });

    test('disk failures surface to owner and later writes can recover', () async {
      final blocker = File('${root.path}/blocked')..writeAsStringSync('not a directory');
      final store = PerformanceLogStore(Directory(blocker.path));
      await expectLater(store.append(packet(1)), throwsA(isA<FileSystemException>()));
      await blocker.delete();
      await store.append(packet(2));
      expect((await store.snapshot()).values.map(utf8.decode).join(), contains('"sample":2'));
    });
  });
}
