import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One UI owner; serialized async I/O. Eight 1 MiB slots survive app restarts.
/// The subdirectory is independent of general log rotation and verbosity.
class PerformanceLogStore {
  final Directory directory;
  final int slots, maxBytes;
  int _epoch = 0, _slot = 0, _size = 0;
  bool _initialized = false;
  Future<void> _tail = Future.value();
  PerformanceLogStore(this.directory, {this.slots = 8, this.maxBytes = 1024 * 1024});
  File _file(int slot) => File('${directory.path}/performance-$slot.jsonl');

  Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> append(Uint8List bytes) {
    final epoch = _epoch;
    return _serial(() async {
      if (epoch != _epoch || bytes.length > maxBytes) return;
      try {
        await directory.create(recursive: true);
        if (!_initialized) {
          final cursor = File('${directory.path}/cursor.json');
          if (await cursor.exists()) {
            try {
              final data = jsonDecode(await cursor.readAsString());
              final slot = data['slot'];
              if (slot is int && slot >= 0 && slot < slots) _slot = slot;
            } catch (_) {
              /* A torn index never prevents reading retained events. */
            }
          }
          final file = _file(_slot);
          _size = await file.exists() ? await file.length() : 0;
          _initialized = true;
        }
        if (epoch != _epoch) return;
        var mode = FileMode.append;
        if (_size + bytes.length > maxBytes) {
          _slot = (_slot + 1) % slots;
          _size = 0;
          mode = FileMode.write;
        }
        await _file(_slot).writeAsBytes(bytes, mode: mode);
        _size += bytes.length;
        final cursor = File('${directory.path}/cursor.next');
        await cursor.writeAsString(jsonEncode({'slot': _slot}));
        await cursor.rename('${directory.path}/cursor.json');
      } catch (_) {
        _initialized = false;
        rethrow;
      }
    });
  }

  Future<Map<String, Uint8List>> snapshot() {
    final epoch = _epoch;
    return _serial(() async {
      final result = <String, Uint8List>{};
      for (var i = 0; i < slots; i++) {
        final file = _file(i);
        if (await file.exists()) result['performance-$i.jsonl'] = await file.readAsBytes();
      }
      if (epoch != _epoch) throw StateError('Performance export invalidated by Clear Logs');
      return result;
    });
  }

  Future<void> clear() {
    _epoch++; // Invalidate queued pre-clear writes and snapshots immediately.
    return _serial(() async {
      for (var i = 0; i < slots; i++) {
        final file = _file(i);
        if (await file.exists()) await file.delete();
      }
      for (final name in ['cursor.json', 'cursor.next']) {
        final file = File('${directory.path}/$name');
        if (await file.exists()) await file.delete();
      }
      _initialized = false;
      _size = 0;
      _slot = 0;
    });
  }
}
