import 'dart:collection';

/// Closed numeric schema: never supply text, addresses, IDs, paths or payloads.
enum PerformanceEvent { session, lifecycle, frames, loopLag, memory, begin, end, scroll, memoryPressure, health }

enum PerformanceOperation {
  chatOpen,
  chatClose,
  historyChunk,
  historyLocal,
  sendAdmission,
  sendTransport,
  attachmentLookup,
}

class PerformanceDiagnostics {
  static final instance = PerformanceDiagnostics();
  static const capacity = 128;
  static const maxActive = 64;
  final Stopwatch clock = Stopwatch()..start();
  final int Function() wallTime;
  final ListQueue<List<int>> _pending = ListQueue();
  final Map<int, (PerformanceOperation, int)> _active = {};
  bool enabled = false;
  bool _scrolling = false;
  int _sequence = 0, _token = 0, dropped = 0;
  int _frames = 0, _slowBuild = 0, _slowRaster = 0, _severe = 0;
  int _maxBuild = 0, _maxRaster = 0, _maxTotal = 0, _budget = 16667;
  int _maxVsync = 0, _lateStart = 0;

  PerformanceDiagnostics({int Function()? wallTime})
    : wallTime = wallTime ?? (() => DateTime.now().millisecondsSinceEpoch);
  int get pendingCount => _pending.length;
  int get activeCount => _active.length;

  void record(PerformanceEvent event, [List<int> values = const []]) {
    if (!enabled) return;
    if (_pending.length == capacity) {
      _pending.removeFirst();
      dropped++;
    }
    _pending.add([
      ++_sequence,
      wallTime(),
      clock.elapsedMilliseconds,
      event.index,
      ...values.take(16).map((n) => n.clamp(-1, 9007199254740991)),
    ]);
  }

  void setScrolling(bool active) {
    if (_scrolling == active) return;
    _scrolling = active;
    record(PerformanceEvent.scroll, [active ? 1 : 0]);
  }

  PerformanceSpan begin(PerformanceOperation operation) {
    if (!enabled || _active.length >= maxActive) {
      if (enabled) dropped++;
      return PerformanceSpan(null, 0);
    }
    final token = ++_token;
    _active[token] = (operation, clock.elapsedMilliseconds);
    record(PerformanceEvent.begin, [operation.index, token, _active.length]);
    return PerformanceSpan(this, token);
  }

  void _end(int token, int outcome, int count) {
    final entry = _active.remove(token);
    if (entry == null) return;
    record(PerformanceEvent.end, [
      entry.$1.index,
      token,
      clock.elapsedMilliseconds - entry.$2,
      outcome,
      _active.length,
      count,
    ]);
  }

  Future<T> measure<T>(PerformanceOperation operation, Future<T> Function() action) async {
    final span = begin(operation);
    try {
      final result = await action();
      span.finish(count: result is List ? result.length : -1);
      return result;
    } catch (_) {
      span.finish(outcome: 1);
      rethrow;
    }
  }

  /// Arithmetic only; persistence and aggregation happen outside frame delivery.
  void frame({
    required int buildUs,
    required int rasterUs,
    required int totalUs,
    required int budgetUs,
    int vsyncUs = 0,
  }) {
    if (!enabled) return;
    if (vsyncUs > _maxVsync) _maxVsync = vsyncUs;
    if (vsyncUs > budgetUs) _lateStart++;
    _frames++;
    _budget = budgetUs;
    if (buildUs > budgetUs) _slowBuild++;
    if (rasterUs > budgetUs) _slowRaster++;
    if (totalUs >= 100000) _severe++;
    if (buildUs > _maxBuild) _maxBuild = buildUs;
    if (rasterUs > _maxRaster) _maxRaster = rasterUs;
    if (totalUs > _maxTotal) _maxTotal = totalUs;
  }

  List<List<int>> drain() {
    if (_frames > 0) {
      record(PerformanceEvent.frames, [
        _frames,
        _slowBuild,
        _slowRaster,
        _severe,
        _maxBuild,
        _maxRaster,
        _maxTotal,
        _budget,
        _active.length,
        _maxVsync,
        _lateStart,
      ]);
      _maxVsync = _lateStart = 0;
      _frames = _slowBuild = _slowRaster = _severe = _maxBuild = _maxRaster = _maxTotal = 0;
    }
    final rows = _pending.toList(growable: false);
    _pending.clear();
    return rows;
  }

  void clear() {
    _pending.clear();
    _active.clear();
    dropped = 0;
    _scrolling = false;
    _maxVsync = _lateStart = 0;
    _frames = _slowBuild = _slowRaster = _severe = _maxBuild = _maxRaster = _maxTotal = 0;
    // Token/sequence numbers must not be reused by spans surviving a clear.
  }
}

class PerformanceSpan {
  PerformanceDiagnostics? _owner;
  final int _token;
  PerformanceSpan(this._owner, this._token);
  void finish({int outcome = 0, int count = -1}) {
    final owner = _owner;
    _owner = null;
    owner?._end(_token, outcome, count);
  }
}
