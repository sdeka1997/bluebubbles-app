import 'dart:collection';
import 'dart:convert';

/// Separate sparse native-boundary ring; never retains channel payloads or editor objects.
class ComposerEditorDiagnostics {
  static final instance = ComposerEditorDiagnostics();
  final _rows = ListQueue<List<int>>(64);
  void record(List<int> flutter, Object? native) {
    if (flutter.length != 6) return;
    final valid = native is List && native.length == 16 && native.every((v) => v is int);
    final values = valid ? native.cast<int>() : List<int>.filled(16, -1);
    if (_rows.length == 64) _rows.removeFirst();
    _rows.add([...flutter, ...values].map((v) => v.clamp(-1, 2147483647)).toList(growable: false));
  }

  String exportJson() => jsonEncode(_rows.toList(growable: false));
  void clear() => _rows.clear();
}
