import 'package:bluebubbles/services/backend/actions/send_message_actions.dart';
import 'package:bluebubbles/helpers/network/network_error_handler.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/interfaces/send_message_interface.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/isolates/isolate_actions.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

Future<HttpService> _http(String? origin) async {
  GetIt.I.registerSingleton(SettingsService()..settings = Settings());
  final http = GetIt.I.registerSingleton(HttpService()..originOverride = origin);
  await http.init();
  // Use real Dio IO and ApiInterceptor, but don't wait the production 315 seconds.
  http.dio.interceptors.insert(
    0,
    InterceptorsWrapper(
      onRequest: (options, handler) {
        options.receiveTimeout = const Duration(milliseconds: 350);
        handler.next(options);
      },
    ),
  );
  return http;
}

Future<void> _sendWorker(List<dynamic> args) async {
  await GlobalIsolate.sharedIsolateEntryPoint(
    args,
    (RootIsolateToken? _) async {
      GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
      await _http(null);
    },
    {
      ...IsolateActons.actions,
      IsolateRequestType.testReturnInput: (origin) async => HttpSvc.originOverride = origin as String,
    },
  );
}

class _SendIsolate extends GlobalIsolate {
  _SendIsolate(this.fixture) : super(idleTimeout: null, taskTimeout: const Duration(seconds: 15));

  final StoreFixture fixture;

  @override
  Function get getIsolateEntryPoint => _sendWorker;

  @override
  Future<T> send<T>(IsolateRequestType type, {dynamic input, Duration? customTimeout}) async {
    // Only the unrelated SQLite replacement stays local, so it uses this test's
    // in-memory database. Sends go through the real request and reply ports.
    if (type == IsolateRequestType.replaceMessage) {
      return await fixture.store.replaceMessage(input['oldGuid'] as String?, Message.fromMap(input['newMessageData']))
          as T;
    }
    return super.send<T>(type, input: input, customTimeout: customTimeout);
  }
}

class _Background extends LifecycleService {
  @override
  bool get isAlive => false;
}

class _Notifications extends NotificationsService {
  final failed = <String>[];

  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async => failed.add(chat.guid);
}

Future<Object> _failure(Future<Object?> call) async {
  try {
    await call;
  } catch (error) {
    return error;
  }
  throw StateError('Expected request to fail');
}

void main() {
  storeTests((fixture) {
    late HttpServer server;
    late String origin;
    late List<String> requests;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      origin = 'http://127.0.0.1:${server.port}';
      requests = [];
      server.listen((request) async {
        final path = request.uri.path;
        requests.add('${request.method} $path');
        final body = await utf8.decoder.bind(request).join();
        final mode = body.isEmpty ? null : (jsonDecode(body) as Map)['message'];
        if (mode == 'reject') {
          request.response
            ..statusCode = 500
            ..headers.contentType = ContentType.json
            ..write('{"status":500,"error":{"type":"timeout","message":"Failed to receive response from server."}}');
          await request.response.close();
        } else if (['malformed', 'missing-data', 'invalid-json'].contains(mode)) {
          request.response
            ..headers.contentType = ContentType.json
            ..write(mode == 'missing-data' ? '{"data":null}' : (mode == 'invalid-json' ? '{' : '[]'));
          await request.response.close();
        }
        // Otherwise leave headers unsent to cause a real receive timeout in Dio.
      });
      addTearDown(() => server.close(force: true));
    });

    test('real HTTP: text send preserves a no-response timeout, unlike an unrelated JSON request', () async {
      final http = await _http(origin);
      addTearDown(() async {
        http.dio.close(force: true);
        await GetIt.I.unregister<HttpService>();
        await GetIt.I.unregister<SettingsService>();
      });
      final send = await _failure(http.message.sendText('chat', 'temp-one', 'synthetic'));
      final query = await _failure(http.message.getCount());
      expect(requests, ['POST /api/v1/message/text', 'GET /api/v1/message/count']);
      expect(query, isA<Response>().having((r) => r.statusCode, 'legacy synthetic status', 500));
      expect(
        send,
        isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.receiveTimeout)
            .having((e) => e.response, 'HTTP response', isNull),
      );
    });

    for (final body in ['missing-data', 'invalid-json']) {
      test('an unreadable success response is not a rejection ($body)', () async {
        final http = await _http(origin);
        addTearDown(() async {
          http.dio.close(force: true);
          await GetIt.I.unregister<HttpService>();
          await GetIt.I.unregister<SettingsService>();
        });
        await expectLater(
          SendMessageActions.sendTextMessage({'chatGuid': 'chat', 'tempGuid': 'temp-bad-body', 'message': body}),
          throwsA(isA<SendTransportFailure>()),
        );
        expect(requests, ['POST /api/v1/message/text']);
      });
    }

    for (final scenario in [
      'accepted before timeout',
      'real HTTP rejection',
      'unknown send error',
      'acceptance after failure',
    ]) {
      test('real HTTP + isolate + SQLite: $scenario', () async {
        final isolate = _SendIsolate(fixture());
        final notifications = _Notifications();
        GetIt.I.registerSingleton<GlobalIsolate>(isolate);
        GetIt.I.registerSingleton<NotificationsService>(notifications);
        GetIt.I.registerSingleton<LifecycleService>(_Background());
        GetIt.I.registerSingleton<ChatsService>(ChatsService());
        addTearDown(() async {
          await isolate.drainAndStop();
          await GetIt.I.unregister<GlobalIsolate>();
          await GetIt.I.unregister<NotificationsService>();
          await GetIt.I.unregister<LifecycleService>();
          await GetIt.I.unregister<ChatsService>();
        });
        final chat = await fixture().chat('iMessage;-;test@example.com');
        const tempGuid = 'temp-transport';
        const realGuid = 'real-transport';
        final pending = await fixture().message(tempGuid, chat, t0);
        final accepted = Message(guid: realGuid, isSent: true, isFromMe: true);
        final late = scenario == 'acceptance after failure';
        final rejected = scenario == 'real HTTP rejection';
        final unknown = scenario == 'unknown send error';
        if (!late) await fixture().store.replaceMessage(tempGuid, accepted);
        await isolate.send<String>(IsolateRequestType.testReturnInput, input: origin);
        final error = await _failure(
          SendMessageInterface.sendTextMessage(
            chatGuid: chat.guid,
            tempGuid: tempGuid,
            message: rejected ? 'reject' : (unknown ? 'malformed' : 'synthetic'),
          ),
        );
        expect(requests, ['POST /api/v1/message/text']);
        final result = await OutgoingMessageHandler().debugFinalizeOutgoingFailure(chat, pending, tempGuid, error);
        if (late) {
          expect(notifications.failed, isEmpty, reason: 'no response is not a rejection');
          expect(result.sendStatus, MessageSendStatus.unknown);
          expect((await fixture().store.messageById(pending.id!))!.sendStatus, MessageSendStatus.unknown);
          expect(await fixture().store.chatHasFailedMessages(chat.id!), isFalse);
          // A sparse echo of the same attempt cannot erase uncertainty.
          await fixture().store.replaceMessage(tempGuid, Message(guid: tempGuid, isFromMe: true, isSent: false));
          expect((await fixture().store.messageById(pending.id!))!.isSendUnconfirmed, isTrue);
          await fixture().store.replaceMessage(tempGuid, accepted);
        } else if (rejected) {
          expect(error, isA<String>());
          expect(notifications.failed, [chat.guid]);
        } else {
          if (unknown) expect(error, isA<SendTransportFailure>());
          expect(notifications.failed, isEmpty);
          expect(result.guid, realGuid);
          expect(pending.error, 0);
        }
        final stored = (await fixture().store.messageById(pending.id!))!;
        expect(stored.guid, realGuid);
        expect(stored.isSent, isTrue);
        expect(stored.error, rejected ? isNot(0) : 0);
        expect(stored.sendStatus, rejected ? MessageSendStatus.failed : MessageSendStatus.sent);
        expect(stored.isDelivered, isFalse);
        expect(stored.dateRead, isNull);
        expect(notifications.failed, rejected ? [chat.guid] : isEmpty);
        expect(requests, hasLength(1), reason: 'ambiguous send outcomes must not cause another POST');
      });
    }
  });
}
