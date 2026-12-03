import 'dart:io';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_service.dart';
import 'package:bluebubbles/services/backend/notifications/notifications_service.dart';
import 'package:bluebubbles/services/network/method_channel_actions.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Capture extends MethodChannelService {
  final calls = <MethodCall>[];
  @override
  Future<dynamic> invokeMethod(String method, [dynamic arguments]) async {
    calls.add(MethodCall(method, arguments));
  }
}

void main() {
  test('chat deletion caller uses the native notification namespace', () {
    // ChatActions is gated by dart:io Platform on a desktop host. Keep this
    // source contract separate from the actual serialization test below.
    final source = File('lib/services/backend/actions/chat_actions.dart').readAsStringSync();
    final body = source.substring(source.indexOf('static Future<void> clearNotificationForChat'),
        source.indexOf('static Future<void> markAllChatsRead'));
    expect(body, contains('tag: NotificationsService.NEW_MESSAGE_TAG'));
  });
  test('delete action serializes exact message identity and null remains absent', () async {
    final service = _Capture();
    final actions = MethodChannelActions(service);
    await actions.deleteNotification(notificationId: 42, tag: NotificationsService.NEW_MESSAGE_TAG);
    expect(service.calls.single.method, 'delete-notification');
    expect(service.calls.single.arguments, {
      'notification_id': 42,
      'tag': 'com.bluebubbles.messaging.NEW_MESSAGE_NOTIFICATION',
    });
    await actions.deleteNotification(notificationId: 42);
    expect(service.calls.last.arguments, {'notification_id': 42});
  });
}
