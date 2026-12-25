import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/helpers/network/network_error_handler.dart';
import 'package:bluebubbles/services/backend/interfaces/send_message_interface.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/isolates/isolate_actions.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

Future<void> _sendWorker(List<dynamic> args) => GlobalIsolate.sharedIsolateEntryPoint(
  args,
  (RootIsolateToken? _) async {
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    final http = GetIt.I.registerSingleton<HttpService>(HttpService());
    await http.init();
  },
  {
    ...IsolateActons.actions,
    IsolateRequestType.testReturnInput: (origin) async => HttpSvc.originOverride = origin as String,
  },
);

class _SendIsolate extends GlobalIsolate {
  _SendIsolate() : super(idleTimeout: null, taskTimeout: const Duration(seconds: 15));

  @override
  Function get getIsolateEntryPoint => _sendWorker;
}

class _PushDelegate implements MethodChannelServiceDelegate {
  // Bypass push suppression; processing stays on the UI isolate below.
  @override
  bool get headless => true;
  @override
  bool get shouldIgnoreMessage => false;
  @override
  bool isRunning = false;
  @override
  Uint8List? previousArt;
}

class _Background extends LifecycleService {
  // A false failure would actually request a notification in this state.
  @override
  bool get isAlive => false;
}

class _Notices extends NotificationsService {
  final failures = <String>[];

  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async => failures.add(chat.guid);

  @override
  Future<void> clearFailedToSend(int chatId) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  storeTests((fixture) {
    for (final separate in [false, true]) {
      test(
        'delivered echo then unusable HTTP leaves one outgoing row and timeline entry (separate=$separate)',
        () async {
          final f = fixture();
          final oldName = isolateNameOverride;
          isolateNameOverride = 'main';
          addTearDown(() => isolateNameOverride = oldName);
          if (!Database.initComplete.isCompleted) Database.initComplete.complete();
          final dir = Directory.systemTemp.createTempSync('late-delivery-one-bubble-');
          addTearDown(() => dir.deleteSync(recursive: true));
          T register<T extends Object>(T service) {
            GetIt.I.registerSingleton<T>(service);
            addTearDown(() => GetIt.I.unregister<T>());
            return service;
          }

          final settings = register<SettingsService>(SettingsService()..settings = Settings());
          settings.settings.apiTimeout.value = 12000;
          register<FilesystemService>(FilesystemService()..appDocDir = dir);
          register<LifecycleService>(_Background());
          final notices = _Notices();
          register<NotificationsService>(notices);
          final events = register<EventDispatcher>(EventDispatcher());
          addTearDown(events.close);
          final incoming = register<IncomingMessageHandler>(IncomingMessageHandler());
          addTearDown(incoming.dispose);
          final outgoing = register<OutgoingMessageHandler>(OutgoingMessageHandler());
          final isolate = register<GlobalIsolate>(_SendIsolate());
          addTearDown(isolate.drainAndStop);
          register<ChatsService>(ChatsService());

          final handle = await f.handle('sequence@example.com');
          final seeded = await f.chat('iMessage;-;sequence@example.com', handles: [handle]);
          await f.db.write((tx) => tx.execute('UPDATE chats SET group_id = ? WHERE id = ?', ['fixture', seeded.id]));
          final chat = (await f.store.chatByGuid(seeded.guid))!;
          const tempGuid = 'temp-screenshot-sequence';
          const appleGuid = 'apple-screenshot-sequence';
          const text = 'Synthetic outgoing message';
          final attempt = await f.message(tempGuid, chat, t0, text: text, edit: (m) => m.isSent = false);
          final pending = (await f.store.messageByGuid(tempGuid))!;
          final bubble = MessageState(pending);
          final service = registerMessagesSvc(MessagesService(chat.guid)..chat = chat);
          addTearDown(() => service.close(force: true));
          service.struct.addMessages([pending]);
          service.messageStates[tempGuid] = bubble;
          final statuses = <MessageSendStatus>[];
          var expectedRowId = attempt.id;
          service.updateFunc = (Message message, {String? oldGuid}) => statuses.add(message.sendStatus);
          expect(bubble.isSending.value, isTrue);

          final requests = <({String method, String path, Map<String, dynamic> body})>[];
          final arrived = Completer<void>();
          final releaseResponse = Completer<void>();
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() async {
            if (!releaseResponse.isCompleted) releaseResponse.complete();
            await server.close(force: true);
          });
          server.listen((request) async {
            final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
            requests.add((method: request.method, path: request.uri.path, body: body));
            if (!arrived.isCompleted) arrived.complete();
            await releaseResponse.future;
            request.response
              ..headers.contentType = ContentType.json
              ..write('{"data":null}');
            await request.response.close();
          });
          await isolate.send<String>(IsolateRequestType.testReturnInput, input: 'http://127.0.0.1:${server.port}');

          final finalized = Completer<({Object error, Message message})?>();
          // Observe the real finalizer separately: the echo can unblock the send
          // race before HTTP returns. Waiting on the race alone is a false pass.
          final race = outgoing.debugSendWithRace(
            tempGuid: tempGuid,
            chat: chat,
            httpCall: () =>
                SendMessageInterface.sendTextMessage(chatGuid: chat.guid, tempGuid: tempGuid, message: text),
            onSuccess: (_) async => finalized.complete(null),
            onError: (error, _) async {
              try {
                final result = await outgoing.debugFinalizeOutgoingFailure(chat, attempt, tempGuid, error);
                finalized.complete((error: error, message: result));
              } catch (error, stack) {
                finalized.completeError(error, stack);
              }
            },
          );
          final raceError = race.then<Object?>((_) => null, onError: (Object error, StackTrace _) => error);
          addTearDown(() async {
            // On an early assertion failure, finish the held callback before the
            // store fixture is torn down. Otherwise the diagnostic is obscured by
            // a late callback against a closed SQLite connection.
            if (arrived.isCompleted && !releaseResponse.isCompleted) {
              releaseResponse.complete();
              await finalized.future.timeout(const Duration(seconds: 5));
            }
          });
          await arrived.future.timeout(const Duration(seconds: 5));
          expect(requests.single.method, 'POST');
          expect(requests.single.path, '/api/v1/message/text');
          expect(requests.single.body, containsPair('tempGuid', tempGuid));
          expect(requests.single.body, containsPair('message', text));

          final handler = MethodChannelHandlers(_PushDelegate());
          const updated = MethodCall('updated-message');
          expect(handler.hasHandlerFor(updated.method), isTrue);
          final delivered = Message(
            guid: appleGuid,
            dateCreated: ms(t0),
            dateDelivered: ms(t0 + 1),
            isFromMe: true,
            isSent: true,
            text: text,
          );
          Future<bool> echo({String? alias}) async => (await handler.handle(updated, {
            ...delivered.toMap(),
            'chats': [chat.toMap()],
            'tempGuid': ?alias,
          })) as bool;

          if (separate) {
            // Model an independent import as a fixture, not a second HTTP send.
            // Identical content/time and even a receipt do not establish identity.
            await f.message(appleGuid, chat, t0, text: text, deliveredMs: t0 + 1);
            final imported = (await f.store.messageByGuid(appleGuid))!;
            expect(imported.id, isNot(attempt.id));
            expectedRowId = imported.id;
            service.struct.addMessages([imported]);
            final importedBubble = MessageState(imported);
            service.messageStates[appleGuid] = importedBubble;
            addTearDown(() {
              if (!identical(service.messageStates[appleGuid], importedBubble)) importedBubble.onClose();
            });
            expect(await echo(), isTrue);
            expect(await f.store.allMessageIds(), unorderedEquals([attempt.id, imported.id]));
            expect(service.struct.messages.map((m) => m.guid), unorderedEquals([tempGuid, appleGuid]));
            expect(bubble.isSending.value, isTrue);
          }

          Future<void> expectOneDelivered() async {
            final persisted = (await f.store.messageByGuid(appleGuid))!;
            expect(persisted.id, expectedRowId);
            expect(await f.store.allMessageIds(), [expectedRowId]);
            expect(await f.store.messageByGuid(tempGuid), isNull);
            expect(persisted.chat.targetId, chat.id);
            expect(persisted.isFromMe, isTrue);
            expect(persisted.text, text);
            expect(persisted.sendStatus, MessageSendStatus.delivered);
            expect(persisted.error, 0);
            expect(service.struct.messages.map((m) => m.guid), [appleGuid]);
            expect(service.struct.messages.single.sendStatus, MessageSendStatus.delivered);
            expect(service.messageStates.keys, [appleGuid]);
            expect(service.messageStates[appleGuid]!.message.sendStatus, MessageSendStatus.delivered);
            expect(bubble.message.guid, appleGuid);
            expect(bubble.message.sendStatus, MessageSendStatus.delivered);
            expect(bubble.hasError.value, isFalse);
            expect(bubble.isSending.value, isFalse);
            expect(notices.failures, isEmpty);
            expect(await f.store.chatHasFailedMessages(chat.id!), isFalse);
          }

          expect(await echo(alias: tempGuid), isTrue);
          expect(await raceError.timeout(const Duration(seconds: 5)), isNull);
          expect(finalized.isCompleted, isFalse, reason: 'observe the accepted echo while HTTP is still held');
          await expectOneDelivered();
          final dispatchCount = statuses.length;

          releaseResponse.complete();
          final outcome = await finalized.future.timeout(const Duration(seconds: 5));
          expect(outcome, isNotNull, reason: 'a 200 with no usable message is not a successful acceptance');
          expect(outcome!.error, isA<SendTransportFailure>());
          expect(outcome.message.guid, appleGuid);
          expect(outcome.message.sendStatus, MessageSendStatus.delivered);
          await expectOneDelivered();
          expect(requests, hasLength(1), reason: 'no retry or duplicate dispatch');
          expect(dispatchCount, separate ? 2 : 1);
          expect(statuses, hasLength(dispatchCount), reason: 'late HTTP cannot dispatch another timeline update');
          expect(statuses, everyElement(MessageSendStatus.delivered), reason: 'no transient failure dispatch');
        },
        timeout: const Timeout(Duration(seconds: 35)),
      );
    }
  });
}
