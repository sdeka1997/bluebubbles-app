import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/models/models.dart' show ServerDetails;
import 'package:bluebubbles/services/network/api/attachment_api.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

class _Settings extends SettingsService {
  @override
  ServerDetails get serverDetails =>
      const ServerDetails(macOSVersion: 15, macOSMinorVersion: 0, serverVersion: '1.7.0', serverVersionCode: 247);
}

class _Background extends LifecycleService {
  @override
  bool get isAlive => false;
}

class _Notifications extends NotificationsService {
  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async {}
}

void main() {
  storeTests((fixture) {
    for (final count in [1, 2]) {
      test('Cancel reaches the actual HTTP token for a $count-file send', () async {
        isIsolateOverride = true;
        final dir = Directory.systemTemp.createTempSync('attachment-cancel-contract-');
        GetIt.I.registerSingleton<SettingsService>(_Settings()..settings = Settings());
        SettingsSvc.settings.enablePrivateAPI.value = true;
        SettingsSvc.settings.privateAPIAttachmentSend.value = true;
        GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
        GetIt.I.registerSingleton<ChatsService>(ChatsService());
        GetIt.I.registerSingleton<LifecycleService>(_Background());
        GetIt.I.registerSingleton<NotificationsService>(_Notifications());
        final request = Completer<RequestOptions>();
        final release = Completer<void>();
        final http = HttpService()..originOverride = 'http://fixture.invalid';
        http.dio = Dio(BaseOptions(sendTimeout: const Duration(seconds: 30)))
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, interceptor) async {
                if (!request.isCompleted) request.complete(options);
                await release.future;
                interceptor.resolve(
                  Response(
                    requestOptions: options,
                    statusCode: 400,
                    data: {'message': 'intentional fixture boundary stop'},
                  ),
                );
              },
            ),
          );
        http.message = MessageApi(http);
        http.attachment = AttachmentApi(http);
        GetIt.I.registerSingleton<HttpService>(http);
        final outgoing = OutgoingMessageHandler();
        Future<void>? settled;
        try {
          final chat = await fixture().chat('iMessage;-;cancel-contract');
          final parent = Message(
            guid: 'temp-cancel-contract',
            text: '',
            dateCreated: ms(t0),
            hasAttachments: true,
            isFromMe: true,
            isSent: false,
          );
          final files = List.generate(
            count,
            (i) => Attachment(
              guid: count == 1 ? parent.guid : '${parent.guid}-part-$i',
              transferName: '$i.bin',
              mimeType: 'application/octet-stream',
              isOutgoing: true,
              totalBytes: 1,
              bytes: Uint8List.fromList([i]),
            ),
          );
          final saved = count == 1
              ? await outgoing.prepAttachment(chat, parent, files.single)
              : await outgoing.prepMultipartAttachments(chat, parent, files);
          final sending = count == 1
              ? outgoing.sendAttachment(chat, saved, false, files.single)
              : outgoing.sendMultipart(chat, saved, null, null, attachments: files);
          settled = expectLater(sending, throwsA(anything));
          final options = await request.future.timeout(const Duration(seconds: 3));
          expect(options.cancelToken, isNotNull, reason: 'the real request must participate in cancellation');
          outgoing.cancelAttachmentSend(parent.guid);
          await Future<void>.delayed(Duration.zero);
          expect(
            options.cancelToken!.isCancelled,
            isTrue,
            reason: 'the UI route must cancel this actual transport token, not a test-injected token',
          );
        } finally {
          release.complete();
          await settled;
          // The queue race may settle before the persistence finalizer. Keep
          // the fixture database alive until the actual operation has finished.
          await Future.doWhile(() async {
            if (!outgoing.hasAnyActiveSend) return false;
            await Future<void>.delayed(Duration.zero);
            return true;
          }).timeout(const Duration(seconds: 3));
          outgoing.dispose();
          http.dio.close(force: true);
          await GetIt.I.unregister<HttpService>();
          await GetIt.I.unregister<NotificationsService>();
          await GetIt.I.unregister<LifecycleService>();
          await GetIt.I.unregister<ChatsService>();
          await GetIt.I.unregister<FilesystemService>();
          await GetIt.I.unregister<SettingsService>();
          isIsolateOverride = false;
          dir.deleteSync(recursive: true);
        }
      });
    }
  });
}
