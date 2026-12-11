import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/send_target_resolver.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

class _InactiveLifecycle extends LifecycleService {
  @override
  bool get isAlive => false;
}

class _FailureNotices extends NotificationsService {
  final chatGuid = Completer<String>();

  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async => chatGuid.complete(chat.guid);
}

void main() {
  storeTests((fixture) {
    late Chat thread;
    late Chat filing;
    late Chat other;

    setUp(() async {
      final alice = await fixture().handle('alice@example.test');
      final bob = await fixture().handle('bob@example.test');
      thread = await fixture().chat('iMessage;+;canonical', handles: [alice, bob], threadKey: 'group-one');
      filing = await fixture().chat('RCS;+;filing', handles: [alice, bob], threadKey: 'group-one');
      other = await fixture().chat('iMessage;+;other', handles: [alice, bob], threadKey: 'group-two');
      // Seed the already-grouped state; the grouping heuristics are not under test.
      await fixture().db.write((tx) async {
        await tx.execute('UPDATE chats SET thread_key = ? WHERE id IN (?, ?)', ['group-one', thread.id, filing.id]);
        await tx.execute('UPDATE chats SET thread_key = ? WHERE id = ?', ['group-two', other.id]);
      });
    });

    test('an anchored send uses the exact original even when a newer row is filed elsewhere', () async {
      await fixture().message('original', thread, t0, appleChatGuid: filing.guid, text: 'same text');
      await fixture().message('newer', thread, t0 + 1, appleChatGuid: thread.guid, text: 'same text');

      expect((await SendTargetResolver.resolve(thread, anchorGuid: 'original')).guid, filing.guid);
      expect((await SendTargetResolver.resolve(thread)).guid, thread.guid);
    });

    for (final scenario in [
      'missing',
      'deleted',
      'wrong source thread',
      'unknown filing chat',
      'missing local owner',
      'deleted filing chat',
      'missing filing identity',
      'temporary original',
      'deleted source chat',
    ]) {
      test('anchored lookup rejects $scenario', () async {
        final guid = scenario == 'temporary original' ? 'temp-original' : 'original';
        if (scenario == 'deleted filing chat' || scenario == 'deleted source chat') {
          final id = scenario == 'deleted filing chat' ? filing.id : thread.id;
          await fixture().db.write((tx) => tx.execute('UPDATE chats SET date_deleted_us = 1 WHERE id = ?', [id]));
        }
        if (scenario != 'missing') {
          await fixture().message(
            guid,
            switch (scenario) {
              'wrong source thread' => other,
              'missing local owner' => null,
              _ => thread,
            },
            t0,
            deleted: scenario == 'deleted',
            appleChatGuid: switch (scenario) {
              'wrong source thread' => other.guid,
              'unknown filing chat' => 'RCS;+;unregistered-filing',
              'missing filing identity' => '',
              _ => filing.guid,
            },
          );
        }
        await expectLater(SendTargetResolver.resolve(thread, anchorGuid: guid), throwsStateError);
      });
    }

    group('outgoing request boundary', () {
      late List<RequestOptions> requests;
      late _FailureNotices notices;
      late OutgoingMessageHandler handler;

      setUp(() {
        isIsolateOverride = true;
        requests = [];
        notices = GetIt.I.registerSingleton<NotificationsService>(_FailureNotices()) as _FailureNotices;
        GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
        GetIt.I.registerSingleton<LifecycleService>(_InactiveLifecycle());
        GetIt.I.registerSingleton<ChatsService>(ChatsService());
        final http = HttpService()..originOverride = 'http://fixture.invalid';
        http.dio = Dio(BaseOptions(sendTimeout: const Duration(seconds: 1)))
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, interceptor) {
                requests.add(options);
                // Stop all requests at Dio; no socket or real server is used.
                interceptor.resolve(
                  Response(requestOptions: options, statusCode: 400, data: {'message': 'fixture stop'}),
                );
              },
            ),
          );
        http.message = MessageApi(http);
        GetIt.I.registerSingleton<HttpService>(http, dispose: (service) => service.dio.close(force: true));
        handler = OutgoingMessageHandler();
      });

      tearDown(() async {
        isIsolateOverride = false;
        await GetIt.I.unregister<HttpService>();
        await GetIt.I.unregister<ChatsService>();
        await GetIt.I.unregister<LifecycleService>();
        await GetIt.I.unregister<SettingsService>();
        await GetIt.I.unregister<NotificationsService>();
      });

      test('a Tapback without a selected GUID fails as an unresolved original', () async {
        final outgoing = await fixture().message('temp-outgoing', thread, t0);
        await expectLater(handler.sendMessage(thread, outgoing, null, 'love'), throwsA(isA<StateError>()));
        expect(await notices.chatGuid.future.timeout(const Duration(seconds: 3)), thread.guid);
        expect(requests, isEmpty);
      });

      test('an attachment reply retains its exact original and part with default preferences', () async {
        final dir = Directory.systemTemp.createTempSync('bb-issue7-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final file = File('${dir.path}/fixture.txt')..writeAsStringSync('synthetic');
        await expectLater(
          HttpSvc.message.sendAttachment(
            filing.guid,
            'temp-outgoing',
            PlatformFile(name: 'fixture.txt', path: file.path, size: 9),
            method: 'private-api',
            selectedMessageGuid: 'original',
            partIndex: 2,
          ),
          throwsA(anything),
        );
        final fields = Map<String, String>.fromEntries((requests.single.data as FormData).fields);
        expect(fields, containsPair('selectedMessageGuid', 'original'));
        expect(fields, containsPair('partIndex', '2'));
      });

      for (final tapback in [false, true]) {
        final kind = tapback ? 'Tapback' : 'text reply';
        test('$kind sends the exact filing chat and original GUID', () async {
          final original = await fixture().message('original', thread, t0, appleChatGuid: filing.guid);
          final outgoing = await fixture().message(
            'temp-outgoing',
            thread,
            t0 + 1,
            threadOriginator: tapback ? null : original.guid,
            reactsTo: tapback ? original.guid : null,
          );

          await expectLater(
            handler.sendMessage(thread, outgoing, original, tapback ? 'love' : null),
            throwsA(anything),
          );

          expect(requests, hasLength(1));
          final request = requests.single;
          expect(request.method, 'POST');
          expect(request.uri.path, tapback ? '/api/v1/message/react' : '/api/v1/message/text');
          expect(request.data, containsPair('chatGuid', filing.guid));
          expect(request.data, containsPair('selectedMessageGuid', original.guid));
          expect(await notices.chatGuid.future.timeout(const Duration(seconds: 3)), thread.guid);
        });

        test('$kind with a missing original fails visibly without a POST', () async {
          final original = Message(guid: 'missing-original', text: 'same text');
          final outgoing = await fixture().message(
            'temp-outgoing',
            thread,
            t0 + 1,
            threadOriginator: tapback ? null : original.guid,
            reactsTo: tapback ? original.guid : null,
          );

          await expectLater(
            handler.sendMessage(thread, outgoing, original, tapback ? 'love' : null),
            throwsA(anything),
          );

          expect(await notices.chatGuid.future.timeout(const Duration(seconds: 3)), thread.guid);
          expect(requests, isEmpty);
          final persisted = (await fixture().store.messageById(outgoing.id!))!;
          expect(persisted.sendStatus, MessageSendStatus.failed);
          expect(persisted.errorMessage, contains('original message'));
        });
      }
    });
  });
}
