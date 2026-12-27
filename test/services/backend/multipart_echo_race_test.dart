import 'dart:io';
import 'dart:typed_data';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/models/models.dart' show ServerDetails;
import 'package:bluebubbles/services/network/api/attachment_api.dart';
import 'package:bluebubbles/services/backend/interfaces/sync_interface.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:get/get.dart' hide Response, MultipartFile, FormData;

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
    for (final scenario in ['http first', 'snapshot first', 'wrong request identity', 'missing request identity']) {
      final echoFirst = scenario != 'http first';
      final invalidWitness = scenario.endsWith('request identity');
      test('two-photo confirmation: $scenario', () async {
        isIsolateOverride = true;
        final files = Directory.systemTemp.createTempSync('multipart-echo-race-');
        GetIt.I.registerSingleton<SettingsService>(_Settings()..settings = Settings());
        SettingsSvc.settings.enablePrivateAPI.value = true;
        SettingsSvc.settings.privateAPIAttachmentSend.value = true;
        GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = files);
        GetIt.I.registerSingleton<ChatsService>(ChatsService());
        GetIt.I.registerSingleton<LifecycleService>(_Background());
        GetIt.I.registerSingleton<NotificationsService>(_Notifications());
        final outgoing = OutgoingMessageHandler();
        final requests = <RequestOptions>[];
        final http = HttpService()..originOverride = 'http://multipart-fixture.invalid';
        final chat = await fixture().chat('iMessage;-;multipart-race');
        const temporaryGuid = 'temp-two-photos';
        final parent = Message(
          guid: temporaryGuid,
          text: '',
          dateCreated: ms(t0),
          isFromMe: true,
          isSent: false,
          hasAttachments: true,
        );
        final attachments = List.generate(
          2,
          (index) => Attachment(
            guid: '$temporaryGuid-part-$index',
            transferName: 'photo-$index.jpg',
            mimeType: 'image/jpeg',
            isOutgoing: true,
            totalBytes: 1,
            bytes: Uint8List.fromList([index]),
          ),
        );
        // The native timestamp belongs to Apple; it need not equal the local
        // preparation timestamp. The response echoes the exact request tempGuid
        // (the server messageRouter.sendMultipartMessage producer contract).
        final native = <String, dynamic>{
          'guid': 'native-two-photos',
          'ROWID': 12345,
          'text': '',
          'dateCreated': t0 + 1000,
          'isFromMe': true,
          'isSent': true,
          'hasAttachments': true,
          'error': 0,
          if (scenario != 'missing request identity')
            'tempGuid': scenario == 'wrong request identity' ? 'temp-another-send' : temporaryGuid,
          'attachments': [
            for (var i = 0; i < 2; i++)
              {
                'guid': 'native-photo-$i',
                'transferName': 'photo-$i.jpg',
                'mimeType': 'image/jpeg',
                'totalBytes': 1,
                'isOutgoing': true,
              },
          ],
        };
        http.dio = Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) async {
                requests.add(options);
                if (options.uri.path == '/api/v1/attachment/upload') {
                  handler.resolve(
                    Response(
                      requestOptions: options,
                      statusCode: 200,
                      data: {
                        'data': {'path': 'uploaded/${requests.length}.jpg'},
                      },
                    ),
                  );
                } else if (options.uri.path == '/api/v1/message/multipart') {
                  expect((options.data as Map)['tempGuid'], temporaryGuid);
                  if (echoFirst) {
                    // A separately delivered native snapshot is persisted before the
                    // request returns. Exercise the actual sync interface and store.
                    await SyncInterface.bulkSyncData(
                      chatData: chat.toMap(),
                      messagesData: [Map<String, dynamic>.from(native)..remove('tempGuid')],
                    );
                  }
                  handler.resolve(Response(requestOptions: options, statusCode: 200, data: {'data': native}));
                } else {
                  handler.reject(DioException(requestOptions: options, error: 'Unexpected synthetic request'));
                }
              },
            ),
          );
        http.attachment = AttachmentApi(http);
        http.message = MessageApi(http);
        GetIt.I.registerSingleton<HttpService>(http);
        try {
          final saved = await outgoing.prepMultipartAttachments(chat, parent, attachments);
          final service = registerMessagesSvc(MessagesService(chat.guid)..chat = chat);
          service.updateFunc = (Message message, {String? oldGuid}) {};
          service.struct.addMessages([saved]);
          service.messageStates[saved.guid!] = MessageState(saved);
          await outgoing.sendMultipart(chat, saved, null, null, attachments: attachments);
          // HTTP may return before asynchronous finalization. Its settled send
          // tracker no longer owns dispatch when acceptance has completed.
          for (var i = 0; i < 100 && outgoing.hasActiveSend(temporaryGuid); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(outgoing.hasActiveSend(temporaryGuid), isFalse);
          if (invalidWitness) {
            final unresolved = (await fixture().store.messageByGuid(temporaryGuid))!;
            expect(unresolved.isSendUnconfirmed, isTrue);
            expect(unresolved.dbAttachments.map((a) => a.guid), ['$temporaryGuid-part-0', '$temporaryGuid-part-1']);
            final nativeCopy = (await fixture().store.messageByGuid('native-two-photos'))!;
            expect(nativeCopy.sendStatus, MessageSendStatus.sent);
            expect(nativeCopy.dbAttachments.map((a) => a.guid), ['native-photo-0', 'native-photo-1']);
            return;
          }
          expect(
            await fixture().store.messageByGuid(temporaryGuid),
            isNull,
            reason: 'the exact confirmed attempt must not survive as an Unknown duplicate',
          );
          final accepted = (await fixture().store.messageByGuid('native-two-photos'))!;
          expect(accepted.sendStatus, MessageSendStatus.sent);
          expect(accepted.dateCreated, ms(t0 + 1000));
          expect(accepted.dbAttachments.map((a) => a.guid), ['native-photo-0', 'native-photo-1']);
          expect(service.struct.attachments.map((a) => a.guid), [
            'native-photo-0',
            'native-photo-1',
          ], reason: 'the viewer source must discard promoted temporary attachment slots');
          final rows = await fixture().db.select('SELECT guid FROM messages');
          expect(rows, [
            {'guid': 'native-two-photos'},
          ]);
          expect(requests.where((r) => r.uri.path == '/api/v1/attachment/upload'), hasLength(2));
          expect(requests.where((r) => r.uri.path == '/api/v1/message/multipart'), hasLength(1));
          final snapshot = File('${files.path}/synthetic-reopen.db');
          await fixture().db.backupForRecovery(snapshot);
          final reopened = Db.file(snapshot);
          try {
            final reopenedStore = MessagingStore(reopened);
            expect(await reopenedStore.messageByGuid(temporaryGuid), isNull);
            final persisted = (await reopenedStore.messageByGuid('native-two-photos'))!;
            expect(persisted.sendStatus, MessageSendStatus.sent);
            expect(persisted.dbAttachments.map((a) => a.guid), ['native-photo-0', 'native-photo-1']);
          } finally {
            await reopened.close();
          }
        } finally {
          Get.reset();
          outgoing.dispose();
          http.dio.close(force: true);
          await GetIt.I.unregister<HttpService>();
          await GetIt.I.unregister<NotificationsService>();
          await GetIt.I.unregister<LifecycleService>();
          await GetIt.I.unregister<ChatsService>();
          await GetIt.I.unregister<FilesystemService>();
          await GetIt.I.unregister<SettingsService>();
          isIsolateOverride = false;
          files.deleteSync(recursive: true);
        }
      });
    }
  });
}
