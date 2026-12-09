import 'dart:io';
import 'package:bluebubbles/database/sqlite/recovery_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('actual filesystem rejects impossible space before creating reservation', () async {
    final directory = Directory.systemTemp.createTempSync('recovery-space');
    addTearDown(() => directory.deleteSync(recursive: true));
    await expectLater(RecoveryStorage().reserve(directory, 1 << 60), throwsStateError);
    expect(directory.listSync(), isEmpty);
  });
  test('reservation allocates real flushed bytes privately', () async {
    final directory = Directory.systemTemp.createTempSync('recovery-reserve');
    addTearDown(() => directory.deleteSync(recursive: true));
    final reserve = await RecoveryStorage().reserve(directory, 8192);
    expect(reserve.lengthSync(), 8192);
    expect(reserve.statSync().mode & 0x1ff, 0x180);
  });
}
