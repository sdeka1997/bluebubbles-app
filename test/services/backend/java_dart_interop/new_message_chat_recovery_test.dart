import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _Headless implements MethodChannelServiceDelegate {
  @override
  bool get headless => true;
  @override
  bool get shouldIgnoreMessage => false;
  @override
  bool isRunning = false;
  @override
  Uint8List? previousArt;
}

// Capture only the downstream boundary; exercise real MethodChannel parsing,
// routing, and SQLite identity lookup, without notification/network side effects.
class _Incoming extends IncomingMessageHandler {
  final received = <IncomingPayload>[];
  @override
  Future<void> handle(IncomingPayload payload, {bool front = false}) async {
    received.add(payload);
  }
}

void main() {
  storeTests((fixture) {
    late _Incoming incoming;
    late MethodChannelHandlers handlers;
    setUp(() {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      incoming = _Incoming();
      GetIt.I.registerSingleton<IncomingMessageHandler>(incoming);
      handlers = MethodChannelHandlers(_Headless());
    });
    tearDown(() async {
      incoming.dispose();
      await GetIt.I.unregister<IncomingMessageHandler>();
    });

    for (final chats in [null, <dynamic>[]]) {
      test('new-message missing chats=$chats recovers by stored real GUID', () async {
        final chat = await fixture().chat('iMessage;-;recovery@example.com');
        await fixture().message('real-recovery', chat, t0);
        expect(
          await handlers.handle(const MethodCall('new-message'), {
            'guid': 'real-recovery',
            'chats': chats,
            'isFromMe': true,
          }),
          isTrue,
        );
        expect(incoming.received.single.chat.guid, chat.guid);
        expect(incoming.received.single.message.guid, 'real-recovery');
      });
    }

    test('new-message empty chats recovers by explicit tempGuid', () async {
      final chat = await fixture().chat('iMessage;-;recovery@example.com');
      await fixture().message('temp-recovery', chat, t0);
      expect(
        await handlers.handle(const MethodCall('new-message'), {
          'guid': 'real-recovery',
          'tempGuid': 'temp-recovery',
          'chats': [],
          'isFromMe': true,
        }),
        isTrue,
      );
      expect(incoming.received.single.chat.guid, chat.guid);
      expect(incoming.received.single.tempGuid, 'temp-recovery');
    });

    test('unresolvable empty chats requests retry without fabricating a chat', () async {
      expect(await handlers.handle(const MethodCall('new-message'), {'guid': 'unknown', 'chats': []}), isFalse);
      expect(incoming.received, isEmpty);
    });

    test('supplied chat still forwards without a stored message', () async {
      expect(
        await handlers.handle(const MethodCall('new-message'), {
          'guid': 'new-real',
          'chats': [
            {'guid': 'iMessage;-;explicit@example.com'},
          ],
        }),
        isTrue,
      );
      expect(incoming.received.single.chat.guid, 'iMessage;-;explicit@example.com');
    });
  });
}
