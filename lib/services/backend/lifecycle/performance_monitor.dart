import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bluebubbles/utils/performance_diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'performance_log_store.dart';

/// Main application UI only; never installs UI hooks in a headless/bubble engine.
/// No per-frame disk writes, per-keystroke events, or diagnostic payload strings.
class PerformanceMonitor with WidgetsBindingObserver {
  static final instance = PerformanceMonitor();
  final PerformanceDiagnostics recorder;
  PerformanceLogStore? _store;
  Timer? _timer;
  Future<void>? _writing, _clearing;
  bool _installed = false, _foreground = true;
  int _lastTick = 0, _lastFlush = 0, _lastMemory = -15000;
  int _session = 0, _writeFailures = 0;
  String _version = '';

  PerformanceMonitor({PerformanceDiagnostics? recorder}) : recorder = recorder ?? PerformanceDiagnostics.instance;

  void start({required String logsDirectory, required String version}) {
    if (_installed || kIsWeb) return;
    _installed = true;
    _version = version;
    _session = DateTime.now().microsecondsSinceEpoch;
    _store = PerformanceLogStore(Directory('$logsDirectory/performance'));
    recorder.enabled = true;
    WidgetsBinding.instance.addObserver(this);
    SchedulerBinding.instance.addTimingsCallback(_timings);
    _foreground =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    recorder.record(PerformanceEvent.session, [1]);
    _schedule();
    unawaited(flush());
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    _lastTick = recorder.clock.elapsedMilliseconds;
    if (_foreground) _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  void _timings(List<FrameTiming> timings) {
    if (!_foreground) return;
    final hz = WidgetsBinding.instance.platformDispatcher.implicitView?.display.refreshRate ?? 60;
    final budget = (1000000 / (hz.isFinite && hz > 0 ? hz : 60)).round();
    for (final timing in timings) {
      recorder.frame(
        buildUs: timing.buildDuration.inMicroseconds,
        rasterUs: timing.rasterDuration.inMicroseconds,
        totalUs: timing.totalSpan.inMicroseconds,
        budgetUs: budget,
        vsyncUs: timing.vsyncOverhead.inMicroseconds,
      );
    }
  }

  void _tick() {
    final now = recorder.clock.elapsedMilliseconds;
    final lag = now - _lastTick - 1000;
    _lastTick = now;
    if (lag >= 100) recorder.record(PerformanceEvent.loopLag, [lag, recorder.activeCount]);
    if (now - _lastMemory >= 15000) {
      _lastMemory = now;
      try {
        final cache = PaintingBinding.instance.imageCache;
        recorder.record(PerformanceEvent.memory, [
          ProcessInfo.currentRss,
          ProcessInfo.maxRss,
          cache.currentSizeBytes,
          cache.currentSize,
          cache.liveImageCount,
          cache.pendingImageCount,
        ]);
      } catch (_) {
        /* Optional metrics never interrupt the application. */
      }
    }
    if (lag >= 100 || now - _lastFlush >= 5000) {
      _lastFlush = now;
      unawaited(flush());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    recorder.record(PerformanceEvent.lifecycle, [state.index]);
    _schedule();
    unawaited(flush());
  }

  @override
  void didHaveMemoryPressure() {
    recorder.record(PerformanceEvent.memoryPressure);
    unawaited(flush());
  }

  Future<void> flush() {
    if (_store == null || _clearing != null) return Future.value();
    if (_writing != null) return _writing!; // A slow disk never creates an unbounded write queue.
    recorder.record(PerformanceEvent.health, [recorder.dropped, _writeFailures, recorder.activeCount]);
    final rows = recorder.drain();
    if (rows.isEmpty) return Future.value();
    final packet = Uint8List.fromList(
      utf8.encode('\n${jsonEncode({'schema': 1, 'session': _session, 'app_version': _version, 'events': rows})}\n'),
    );
    _writing = _store!
        .append(packet)
        .catchError((Object _, StackTrace _) {
          _writeFailures++;
        })
        .whenComplete(() {
          _writing = null;
        });
    return _writing!;
  }

  Future<Map<String, Uint8List>> snapshot() async {
    await _clearing;
    await _writing;
    await flush();
    var snapshotFailed = 0;
    Map<String, Uint8List> files;
    try {
      files = await _store?.snapshot() ?? <String, Uint8List>{};
    } catch (_) {
      files = {};
      snapshotFailed = 1;
      _writeFailures++;
    }
    files['schema.json'] = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'schema': 1,
          'event_names': PerformanceEvent.values.map((e) => e.name).toList(),
          'operation_names': PerformanceOperation.values.map((e) => e.name).toList(),
          'row_prefix': ['sequence', 'utc_ms', 'uptime_ms', 'event'],
          'fields': {
            'session': ['started'],
            'lifecycle': ['flutter_state_index'],
            'frames': [
              'count',
              'build_over_budget',
              'raster_over_budget',
              'total_over_100ms',
              'max_build_us',
              'max_raster_us',
              'max_total_us',
              'last_budget_us',
              'active_operations',
              'max_vsync_us',
              'vsync_over_budget',
            ],
            'loopLag': ['delay_ms', 'active_operations'],
            'memory': [
              'rss_bytes',
              'max_rss_bytes',
              'image_cache_bytes',
              'image_count',
              'live_images',
              'pending_images',
            ],
            'begin': ['operation', 'token', 'active_operations'],
            'end': [
              'operation',
              'token',
              'duration_ms',
              'outcome_0_ok_1_error_2_cancel',
              'active_operations',
              'item_count_or_minus1',
            ],
            'scroll': ['active'],
            'memoryPressure': [],
            'health': ['dropped_events', 'write_failures', 'active_operations'],
          },
          'retention': {
            'slots': 8,
            'bytes_per_slot': 1048576,
            'pending_event_capacity': PerformanceDiagnostics.capacity,
          },
          'health': {
            'dropped_events': recorder.dropped,
            'write_failures': _writeFailures,
            'snapshot_failed': snapshotFailed,
            'installed': _installed,
          },
        }),
      ),
    );
    return files;
  }

  Future<void> clear() {
    recorder.clear();
    if (_clearing != null) return _clearing!;
    final store = _store;
    if (store == null) return Future.value();
    _clearing = store
        .clear()
        .catchError((Object _, StackTrace _) {
          _writeFailures++;
        })
        .whenComplete(() {
          _clearing = null;
        });
    return _clearing!;
  }

  Future<void> stop() async {
    if (!_installed) return;
    _timer?.cancel();
    _timer = null;
    SchedulerBinding.instance.removeTimingsCallback(_timings);
    WidgetsBinding.instance.removeObserver(this);
    recorder.record(PerformanceEvent.session, [0]);
    await flush();
    recorder.enabled = false;
    recorder.clear();
    _installed = false;
  }
}
