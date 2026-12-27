import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:universal_io/io.dart';

/// Coordinates usable content, its first paint, and native overlay removal.
/// Animation duration never grants or delays readiness. Each Activity opening
/// gets its own completion; stale acknowledgments cannot release a newer one.
class StartupPresentation {
  StartupPresentation({required this.dismiss, required this.afterFrame, this.alreadyDismissed = false}) {
    if (alreadyDismissed) _dismissed.complete();
  }

  final Future<void> Function() dismiss;
  final void Function(VoidCallback) afterFrame;
  final bool alreadyDismissed;
  Completer<void> _dismissed = Completer<void>();
  bool _contentReady = false;
  bool _scheduled = false;
  int _epoch = 0;

  void begin() {
    if (alreadyDismissed) return;
    final previous = _dismissed;
    _dismissed = Completer<void>();
    _epoch++;
    _scheduled = false;
    // Wake existing waiters so they follow the new Activity's completion.
    if (!previous.isCompleted) previous.complete();
    if (_contentReady) _schedule();
  }

  void contentReady() {
    _contentReady = true;
    if (!_dismissed.isCompleted) _schedule();
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    final epoch = _epoch;
    afterFrame(() async {
      if (epoch != _epoch) return;
      try {
        await dismiss();
        if (epoch == _epoch && !_dismissed.isCompleted) _dismissed.complete();
      } catch (error, stack) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stack,
            library: 'startup presentation',
            context: ErrorDescription('removing the native opening'),
          ),
        );
      }
    });
  }

  Future<void> waitUntilDismissed() async {
    while (true) {
      final epoch = _epoch;
      await _dismissed.future;
      if (epoch == _epoch) return;
    }
  }
}

final startupPresentation = StartupPresentation(
  alreadyDismissed: kIsWeb || !Platform.isAndroid,
  dismiss: () async {
    if (!kIsWeb && Platform.isAndroid) {
      await const MethodChannel('com.bluebubbles.messaging').invokeMethod<void>('opening-done');
    }
  },
  afterFrame: (callback) {
    SchedulerBinding.instance.addPostFrameCallback((_) => callback());
    SchedulerBinding.instance.ensureVisualUpdate();
  },
);
