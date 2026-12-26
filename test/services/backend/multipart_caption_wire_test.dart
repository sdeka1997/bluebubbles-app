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
  final finalized = Completer<void>();
  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async {
    if (!finalized.isCompleted) finalized.complete();
  }
}

void main() {
  storeTests((fixture) {
    for (final count in [1, 2]) {
      for (final nativeBody in [false, true]) {
        for (final nativeTextFirst in nativeBody ? [false, true] : [false]) {
          for (final sharedPart in nativeBody ? [false, true] : [false]) {
            test(
              'native multipart HTTP request carries $count files and caption (native: $nativeBody, text first: $nativeTextFirst, shared part: $sharedPart)',
              () async {
                isIsolateOverride = true;
                final dir = Directory.systemTemp.createTempSync('caption-wire-');
                GetIt.I.registerSingleton<SettingsService>(_Settings()..settings = Settings());
                SettingsSvc.settings.enablePrivateAPI.value = true;
                SettingsSvc.settings.privateAPIAttachmentSend.value = true;
                GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
                GetIt.I.registerSingleton<ChatsService>(ChatsService());
                GetIt.I.registerSingleton<LifecycleService>(_Background());
                final notices = _Notifications();
                GetIt.I.registerSingleton<NotificationsService>(notices);
                final requests = <RequestOptions>[];
                var uploads = 0;
                final http = HttpService()..originOverride = 'http://fixture.invalid';
                http.dio = Dio()
                  ..interceptors.add(
                    InterceptorsWrapper(
                      onRequest: (options, handler) {
                        requests.add(options);
                        if (options.uri.path == '/api/v1/attachment/upload') {
                          uploads++;
                          handler.resolve(
                            Response(
                              requestOptions: options,
                              statusCode: 200,
                              data: {
                                'data': {'path': 'staged/$uploads.bin'},
                              },
                            ),
                          );
                        } else {
                          // Inspect the real serialized request without contacting a server or
                          // fabricating a native confirmation. Stop at this deliberate boundary.
                          handler.resolve(
                            Response(
                              requestOptions: options,
                              statusCode: 400,
                              data: {'message': 'intentional fixture boundary stop'},
                            ),
                          );
                        }
                      },
                    ),
                  );
                http.message = MessageApi(http);
                http.attachment = AttachmentApi(http);
                GetIt.I.registerSingleton<HttpService>(http);
                final outgoing = OutgoingMessageHandler();
                try {
                  final chat = await fixture().chat('iMessage;-;caption-wire');
                  final parent = Message(
                    guid: 'temp-caption-wire',
                    text: 'caption',
                    dateCreated: ms(t0),
                    hasAttachments: true,
                    isFromMe: true,
                    isSent: false,
                  );
                  final files = List.generate(
                    count,
                    (i) => Attachment(
                      guid: 'temp-caption-wire-part-$i',
                      transferName: '${i + 1}.bin',
                      mimeType: 'application/octet-stream',
                      isOutgoing: true,
                      totalBytes: 1,
                      bytes: Uint8List.fromList([i + 1]),
                    ),
                  );
                  if (nativeBody) {
                    final encoded = nativeTextFirst ? 'caption${'\uFFFC' * count}' : '${'\uFFFC' * count}caption';
                    parent.text = encoded;
                    final textRun = Run(
                      range: [nativeTextFirst ? 0 : count, 7],
                      attributes: Attributes(messagePart: sharedPart ? 0 : (nativeTextFirst ? 0 : count)),
                    );
                    final fileRuns = [
                      for (var i = 0; i < count; i++)
                        Run(
                          range: [nativeTextFirst ? 7 + i : i, 1],
                          attributes: Attributes(
                            messagePart: sharedPart ? 0 : (nativeTextFirst ? i + 1 : i),
                            attachmentGuid: files[i].guid,
                          ),
                        ),
                    ];
                    parent.attributedBody = [
                      AttributedBody(
                        string: encoded,
                        runs: nativeTextFirst ? [textRun, ...fileRuns] : [...fileRuns, textRun],
                      ),
                    ];
                  }
                  final saved = await outgoing.prepMultipartAttachments(chat, parent, files);
                  await expectLater(
                    outgoing.sendMultipart(chat, saved, null, null, attachments: files),
                    throwsA(anything),
                  );
                  await notices.finalized.future.timeout(const Duration(seconds: 3));
                  expect(uploads, count);
                  final sends = requests.where((r) => r.uri.path == '/api/v1/message/multipart').toList();
                  expect(sends, hasLength(1));
                  final body = Map<String, dynamic>.from(sends.single.data as Map);
                  final parts = (body['parts'] as List).cast<Map>();
                  expect(parts, [
                    if (nativeTextFirst) {'text': 'caption', 'mention': null, 'partIndex': 0},
                    for (var i = 0; i < count; i++)
                      {
                        'attachment': 'staged/${i + 1}.bin',
                        'name': '${i + 1}.bin',
                        'partIndex': sharedPart ? 0 : (nativeTextFirst ? i + 1 : i),
                      },
                    if (!nativeTextFirst)
                      {'text': 'caption', if (nativeBody) 'mention': null, 'partIndex': sharedPart ? 0 : count},
                  ], reason: 'wire parts preserve the visible files-plus-caption composition as one request');
                } finally {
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
              },
            );
          }
        }
      }
    }
  });
}
