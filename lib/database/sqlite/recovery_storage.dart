import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

Future<ProcessResult> recoveryDiskSpace(String path) =>
    Process.run('df', ['-Pk', path], environment: {'LC_ALL': 'C'}).timeout(const Duration(seconds: 10));

/// POSIX-only recovery storage. Unsupported hosts fail closed, never degrade to
/// an unflushed or publicly readable backup. No shell is used.
class RecoveryStorage {
  static final _lib = DynamicLibrary.process();
  static final _malloc = _lib.lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc');
  static final _free = _lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('free');
  static final _chmod = _lib.lookupFunction<Int32 Function(Pointer<Uint8>, Uint32), int Function(Pointer<Uint8>, int)>(
    'chmod',
  );
  static final _open = _lib.lookupFunction<Int32 Function(Pointer<Uint8>, Int32), int Function(Pointer<Uint8>, int)>(
    'open',
  );
  static final _fsync = _lib.lookupFunction<Int32 Function(Int32), int Function(int)>('fsync');
  static final _close = _lib.lookupFunction<Int32 Function(Int32), int Function(int)>('close');

  T _path<T>(String path, T Function(Pointer<Uint8>) fn) {
    if (!(Platform.isAndroid || Platform.isLinux || Platform.isMacOS || Platform.isIOS)) {
      throw UnsupportedError('Recovery requires verified POSIX storage');
    }
    final bytes = utf8.encode(path);
    final p = _malloc(bytes.length + 1).cast<Uint8>();
    if (p == nullptr) throw StateError('Recovery path allocation failed');
    try {
      p.asTypedList(bytes.length + 1).setAll(0, [...bytes, 0]);
      return fn(p);
    } finally {
      _free(p.cast<Void>());
    }
  }

  void privateMode(String path, int mode) => _path(path, (p) {
    if (_chmod(p, mode) != 0) throw FileSystemException('Cannot protect recovery storage', path);
  });

  /// fsync errors are fatal before any association changes. This requests OS
  /// durability; it is not proof of hardware/power-loss persistence.
  void syncDirectory(Directory directory) => _path(directory.path, (p) {
    final fd = _open(p, 0); // O_RDONLY on supported POSIX hosts
    if (fd < 0) throw FileSystemException('Cannot open recovery directory', directory.path);
    try {
      if (_fsync(fd) != 0) throw FileSystemException('Cannot sync recovery directory', directory.path);
    } finally {
      _close(fd);
    }
  });

  Future<File> reserve(Directory directory, int bytes) async {
    if (bytes <= 0) throw ArgumentError.value(bytes);
    // Query the actual destination filesystem, not device-wide capacity. A
    // missing/incompatible df fails closed. Allocation below is still required:
    // a free-space reading alone races other writers and ignores quotas.
    final path = directory.absolute.path;
    final result = await Isolate.run(() => recoveryDiskSpace(path));
    final lines = result.stdout.toString().trim().split('\n');
    if (result.exitCode != 0 || lines.length < 2) throw StateError('Cannot check recovery free space');
    final columns = lines.last.trim().split(RegExp(r'\s+'));
    final available = columns.length >= 4 ? int.tryParse(columns[3]) : null;
    if (available == null || (available * 1024 - 64 * 1024 * 1024) ~/ 4 < bytes) {
      throw StateError('Insufficient recovery space. Nothing restored.');
    }
    final owned = await directory.createTemp('.reserve-');
    privateMode(owned.path, 0x1c0);
    final file = File('${owned.path}/space');
    try {
      final handle = await file.open(mode: FileMode.write);
      try {
        privateMode(file.path, 0x180);
        final chunk = List<int>.filled(64 * 1024, 0);
        for (var remaining = bytes; remaining > 0;) {
          final length = remaining < chunk.length ? remaining : chunk.length;
          await handle.writeFrom(chunk, 0, length);
          remaining -= length;
        }
        await handle.flush();
      } finally {
        await handle.close();
      }
      return file;
    } catch (_) {
      await owned.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> prepare(Directory directory) async {
    if (FileSystemEntity.typeSync(directory.path, followLinks: false) == FileSystemEntityType.link) {
      throw FileSystemException('Recovery directory must not be a symlink', directory.path);
    }
    await directory.create(recursive: true);
    privateMode(directory.path, 0x1c0); // 0700, private even with permissive umask
    syncDirectory(directory.parent);
  }
}
