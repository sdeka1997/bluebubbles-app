import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/models/app_update_info.dart';
import 'package:bluebubbles/services/backend/filesystem/filesystem_service.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:github/github.dart';

class _TestFilesystem extends FilesystemService {
  Directory? tempOverride;

  @override
  Directory get appTemp => tempOverride ?? super.appTemp;
}

// Delegate to a real directory, but delay the scan's first result until explicitly released.
class _SuspendedListing implements Directory {
  _SuspendedListing(this.directory);

  final Directory directory;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<bool> exists() => directory.exists();

  @override
  Stream<FileSystemEntity> list({bool recursive = false, bool followLinks = true}) async* {
    entered.complete();
    await release.future;
    yield* directory.list(recursive: recursive, followLinks: followLinks);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory root;
  late _TestFilesystem filesystem;
  late HttpServer server;
  late SettingsService settings;
  late List<String> installedPaths;
  late List<List<int>> installedBytes;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('app-update-test-');
    filesystem = _TestFilesystem()..appDocDir = root;
    GetIt.I.registerSingleton<FilesystemService>(filesystem);
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    settings = SettingsService();
    installedPaths = [];
    installedBytes = [];
  });

  tearDown(() async {
    await server.close(force: true);
    await GetIt.I.reset();
    await root.delete(recursive: true);
  });

  Future<void> attempt({
    int? assetSize = 4,
    Duration idle = const Duration(milliseconds: 350),
    Future<void> Function(String)? installer,
  }) {
    final update = AppUpdateInfo(
      available: true,
      latestRelease: Release(
        assets: [
          ReleaseAsset(
            name: 'update.apk',
            browserDownloadUrl: 'http://127.0.0.1:${server.port}/update.apk',
            size: assetSize,
          ),
        ],
      ),
      isDesktopRelease: false,
      version: '2.1.2',
      code: '80000001',
      buildNumber: '1',
    );
    return settings.installAndroidUpdate(
      update,
      receiveTimeout: idle,
      install:
          installer ??
          (path) async {
            installedPaths.add(path);
            installedBytes.add(await File(path).readAsBytes());
          },
    );
  }

  void serveUpdate() {
    server.listen((request) async {
      request.response
        ..contentLength = 4
        ..add([1, 2, 3, 4]);
      await request.response.close();
    });
  }

  test('a cleanup suspended before an attempt cannot delete its handed-off APK', () async {
    serveUpdate();
    final temp = await filesystem.appTemp.create();
    final listing = _SuspendedListing(temp);
    filesystem.tempOverride = listing;
    final cleanup = settings.cleanupDownloadedUpdates();
    final oldTimestamp = DateTime.now().subtract(const Duration(days: 3));
    late String handedOffPath;
    final oldFile = File('${temp.path}/BubbleBeam-update-old.apk');
    try {
      await listing.entered.future.timeout(const Duration(seconds: 2));
      filesystem.tempOverride = null;
      await attempt(
        installer: (path) async {
          handedOffPath = path;
          await oldFile.writeAsBytes([42]);
          await oldFile.setLastModified(oldTimestamp);
        },
      );
      expect(settings.updateProgress.value, isNull);
      expect(settings.updateFailed.value, isFalse);
      expect(await File(handedOffPath).exists(), isTrue);
    } finally {
      filesystem.tempOverride = null;
      listing.release.complete();
      await cleanup;
    }
    expect(await File(handedOffPath).exists(), isTrue);
    // This would be eligible for a new scan, so retention alone cannot make this test pass.
    expect(await oldFile.exists(), isTrue);
  });

  test('fresh cleanup retains a recent APK across service restart but removes old artifacts', () async {
    serveUpdate();
    await attempt();
    final handedOff = File(installedPaths.single);
    final temp = filesystem.appTemp;
    final oldAttempt = await temp.createTemp('BubbleBeam-update-attempt-');
    final oldApk = await File('${oldAttempt.path}/update.apk').writeAsBytes([42]);
    final oldTimestamp = DateTime.now().subtract(const Duration(days: 3));
    await oldApk.setLastModified(oldTimestamp);
    final oldLegacyApk = File('${temp.path}/BubbleBeam-update-old.apk');
    await oldLegacyApk.writeAsBytes([42]);
    await oldLegacyApk.setLastModified(oldTimestamp);
    final abandoned = await temp.createTemp('BubbleBeam-update-attempt-');
    await File('${abandoned.path}/update.apk.part').writeAsBytes([42]);
    final unrelated = await File('${temp.path}/unrelated.png').writeAsBytes([42]);

    await SettingsService().cleanupDownloadedUpdates();

    expect(await handedOff.exists(), isTrue);
    expect(await handedOff.readAsBytes(), [1, 2, 3, 4]);
    expect(await oldAttempt.exists(), isFalse);
    expect(await oldLegacyApk.exists(), isFalse);
    expect(await abandoned.exists(), isFalse);
    expect(await unrelated.readAsBytes(), [42]);
  });

  test('a body stalled after bytes clears progress and can be retried from scratch', () async {
    final bytesObserved = Completer<void>();
    final progress = settings.updateProgress.listen((value) {
      if (value == 0.25 && !bytesObserved.isCompleted) bytesObserved.complete();
    });
    addTearDown(progress.cancel);
    int requests = 0;
    server.listen((request) async {
      requests++;
      expect(request.headers.value(HttpHeaders.rangeHeader), isNull);
      final response = request.response
        ..contentLength = 4
        ..bufferOutput = false;
      if (requests == 1) {
        response.add([1]);
        await response.flush();
        // Leave the connection open. Only the client's inactivity deadline can end this attempt.
        return;
      }
      response.add([2, 3, 4, 5]);
      await response.close();
    });

    final temp = await filesystem.appTemp.create();
    final unrelated = await File('${temp.path}/unrelated.png').writeAsBytes([42]);
    final stalled = attempt();
    late final List<FileSystemEntity> inFlightFiles;
    try {
      await bytesObserved.future.timeout(const Duration(seconds: 2));
      inFlightFiles = await temp.list(recursive: true).where((entity) => entity is File).toList();
      await attempt(); // Ignore an overlapping tap while the first attempt owns the transfer.
      expect(requests, 1);
      await stalled.timeout(
        const Duration(seconds: 2),
        onTimeout: () {
          fail('The stalled Android download still holds progress at ${settings.updateProgress.value}');
        },
      );
    } finally {
      if (settings.updateProgress.value != null) {
        await server.close(force: true);
        await stalled;
      }
    }
    expect(settings.updateProgress.value, isNull);
    expect(settings.updateFailed.value, isTrue);
    expect(installedPaths, isEmpty);
    expect(inFlightFiles.where((entity) => entity.path != unrelated.path).single.path, endsWith('.apk.part'));
    expect(await temp.list(recursive: true).map((entity) => entity.path).toList(), [unrelated.path]);
    expect(await unrelated.readAsBytes(), [42]);

    await attempt();
    expect(requests, 2);
    expect(settings.updateProgress.value, isNull);
    expect(settings.updateFailed.value, isFalse);
    expect(installedBytes, [
      [2, 3, 4, 5],
    ]);
    expect(installedPaths.single, endsWith('.apk'));
  });

  test('a server that accepts the request but sends no headers times out', () async {
    final requestReceived = Completer<void>();
    server.listen((_) => requestReceived.complete());
    final stalled = attempt();
    try {
      await requestReceived.future.timeout(const Duration(seconds: 2));
      await stalled.timeout(const Duration(seconds: 2));
    } finally {
      await server.close(force: true);
      await stalled;
    }
    expect(settings.updateProgress.value, isNull);
    expect(settings.updateFailed.value, isTrue);
    expect(installedPaths, isEmpty);
    expect(await filesystem.appTemp.list().toList(), isEmpty);
  });

  test('headers without a first body byte time out without invoking the installer', () async {
    final headersSent = Completer<Socket>();
    server.listen((request) async {
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.write('HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\n');
      await socket.flush();
      headersSent.complete(socket);
    });
    final stalled = attempt();
    final socket = await headersSent.future.timeout(const Duration(seconds: 2));
    try {
      await stalled.timeout(const Duration(seconds: 2));
    } finally {
      socket.destroy();
      await stalled;
    }
    expect(settings.updateProgress.value, isNull);
    expect(settings.updateFailed.value, isTrue);
    expect(installedPaths, isEmpty);
    expect(await filesystem.appTemp.list().toList(), isEmpty);
  });

  test('a steady transfer can take longer than the inactivity deadline', () async {
    server.listen((request) async {
      final response = request.response
        ..contentLength = 4
        ..bufferOutput = false;
      for (var byte = 1; byte <= 4; byte++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        response.add([byte]);
        await response.flush();
      }
      await response.close();
    });
    await attempt(idle: const Duration(milliseconds: 600));
    expect(settings.updateProgress.value, isNull);
    expect(settings.updateFailed.value, isFalse);
    expect(installedBytes, [
      [1, 2, 3, 4],
    ]);
  });

  test('a complete HTTP response of the wrong release asset size is not installed', () async {
    server.listen((request) async {
      request.response
        ..contentLength = 3
        ..add([1, 2, 3]);
      await request.response.close();
    });
    await attempt();
    expect(settings.updateProgress.value, isNull);
    expect(settings.updateFailed.value, isTrue);
    expect(installedPaths, isEmpty);
    expect(await filesystem.appTemp.list().toList(), isEmpty);
  });

  test('an unsolicited HTTP partial response is not installed even without an asset size', () async {
    server.listen((request) async {
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 1-3/4')
        ..contentLength = 3
        ..add([2, 3, 4]);
      await request.response.close();
    });
    await attempt(assetSize: null);
    expect(settings.updateProgress.value, isNull);
    expect(settings.updateFailed.value, isTrue);
    expect(installedPaths, isEmpty);
    expect(await filesystem.appTemp.list().toList(), isEmpty);
  });
}
