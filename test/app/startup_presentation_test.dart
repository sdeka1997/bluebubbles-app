import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/utils/startup_presentation.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ready content waits only for its paint and actual native removal', () async {
    final frames = <VoidCallback>[];
    final native = Completer<void>();
    var dismissCalls = 0;
    var released = false;
    final gate = StartupPresentation(
      afterFrame: frames.add,
      dismiss: () {
        dismissCalls++;
        return native.future;
      },
    );
    unawaited(gate.waitUntilDismissed().then((_) => released = true));
    expect(frames, isEmpty);
    gate.contentReady();
    gate.contentReady();
    expect(frames, hasLength(1));
    expect(dismissCalls, 0);
    frames.removeAt(0)();
    await Future<void>.delayed(Duration.zero);
    expect(dismissCalls, 1);
    expect(released, isFalse);
    native.complete();
    await Future<void>.delayed(Duration.zero);
    expect(released, isTrue);
  });

  test('a new Activity fences an earlier frame and acknowledgment', () async {
    final frames = <VoidCallback>[];
    final native = <Completer<void>>[];
    final gate = StartupPresentation(
      afterFrame: frames.add,
      dismiss: () {
        final call = Completer<void>();
        native.add(call);
        return call.future;
      },
    );
    var released = false;
    unawaited(gate.waitUntilDismissed().then((_) => released = true));
    gate.contentReady();
    gate.begin();
    expect(frames, hasLength(2));
    frames.removeAt(0)(); // Stale content-frame callback.
    expect(native, isEmpty);
    frames.removeAt(0)();
    expect(native, hasLength(1));
    gate.begin();
    native.single.complete(); // Stale native acknowledgment.
    await Future<void>.delayed(Duration.zero);
    expect(released, isFalse);
    frames.removeAt(0)();
    native.last.complete();
    await Future<void>.delayed(Duration.zero);
    expect(released, isTrue);
  });

  test('a retained usable UI removes each Activity overlay without another chat reload', () async {
    final frames = <VoidCallback>[];
    var calls = 0;
    final gate = StartupPresentation(
      afterFrame: frames.add,
      dismiss: () async {
        calls++;
      },
    );
    gate.contentReady();
    frames.removeAt(0)();
    await gate.waitUntilDismissed();
    gate.begin();
    frames.removeAt(0)();
    await gate.waitUntilDismissed();
    expect(calls, 2);
  });

  test('platforms without the Android overlay do not delay focus', () async {
    final gate = StartupPresentation(
      alreadyDismissed: true,
      afterFrame: (_) => fail('No frame wait on this platform'),
      dismiss: () async => fail('No native overlay on this platform'),
    );
    gate.begin();
    await gate.waitUntilDismissed();
  });

  test('native opening has no animation hold, fade gate, or readiness timeout', () {
    final source = File('android/app/src/main/kotlin/com/bluebubbles/messaging/Opening.kt').readAsStringSync();
    for (final token in ['minimumMs', 'maximumMs', 'fadeMs', 'postDelayed', 'fadeFrom']) {
      expect(source, isNot(contains(token)));
    }
    final native = File('android/app/src/main/kotlin/com/bluebubbles/messaging/MainActivity.kt').readAsStringSync();
    expect(
      native.indexOf('opening?.dispose()', native.indexOf('fun endOpening')),
      lessThan(native.indexOf('onGone()', native.indexOf('fun endOpening'))),
    );
  });
}
