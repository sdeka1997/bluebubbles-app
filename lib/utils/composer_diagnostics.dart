import 'dart:collection';
import 'dart:convert';

/// Numeric-only, process-local evidence. Never pass content or identifiers here.
class ComposerDiagnostics {
  static final instance = ComposerDiagnostics();
  static const capacity = 128;
  final _rows = ListQueue<List<int>>(capacity);
  final clock = Stopwatch()..start();
  void record({
    required int event,
    required int length,
    int selection = -1,
    int composing = 0,
    int focus = 0,
    int spanLength = -1,
    int width = -1,
    int height = -1,
    int alpha = -1,
    int paintAge = -1,
    int truncated = 0,
    int changes = 0,
    int batterySaver = -1,
    int batteryPercent = -1,
    int powerAge = -1,
  }) {
    if (_rows.length == capacity) _rows.removeFirst();
    _rows.add(
      [
        event,
        length,
        clock.elapsedMilliseconds,
        selection,
        composing,
        focus,
        spanLength,
        width,
        height,
        alpha,
        paintAge,
        truncated,
        changes,
        batterySaver == 0 || batterySaver == 1 ? batterySaver : -1,
        batteryPercent >= 0 && batteryPercent <= 100 ? batteryPercent : -1,
        powerAge,
      ].map((v) => v.clamp(-1, 2147483647)).toList(growable: false),
    );
  }

  String exportJson() => jsonEncode(_rows.toList(growable: false));
  void clear() => _rows.clear();
}
