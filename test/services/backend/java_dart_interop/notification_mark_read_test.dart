import 'dart:io';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/lifecycle/lifecycle_service.dart';
import 'package:bluebubbles/services/backend/notifications/notifications_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _Delegate implements MethodChannelServiceDelegate {
  _Delegate(this.headless);
  @override
  final bool headless;
  @override
  bool get shouldIgnoreMessage => false;
  @override
  bool isRunning = false;
  @override
  Uint8List? previousArt;
}

class _Lifecycle extends LifecycleService {
  _Lifecycle({required this.isAlive, required this.isForeground});
  @override
  final bool isAlive;
  @override
  final bool isForeground;
}

class _HostNotifications extends NotificationsService {
  @override
  Future<void> clearDesktopNotificationsForChat(String chatGuid) async {}
}

void main() {
  const nativeServices = 'android/app/src/main/kotlin/com/bluebubbles/messaging/services';

  test('Android MarkChatRead queues the tapped identity without dismissing it in the receiver', () {
    final receiver = File('$nativeServices/intents/InternalIntentReceiver.kt').readAsStringSync();
    final branch = RegExp(r'"MarkChatRead", "ArchiveChat" -> \{([\s\S]*?)\n {12}}').firstMatch(receiver)!.group(1)!;
    expect(branch, isNot(contains('deleteNotification')));
    expect(branch, contains('DartWorkManager.createWorker'));
    for (final field in ['chatGuid', 'messageGuid', 'notificationId', 'tag']) {
      expect(branch, contains('"$field" to '));
    }
    expect(branch, contains('put("unreadGeneration", unreadGeneration)'));
    expect(branch, contains('put("readPresentation", readPresentation)'));
  });

  test('Android MarkChatRead holds the broadcast until WorkManager commits the enqueue', () {
    final receiver = File('$nativeServices/intents/InternalIntentReceiver.kt').readAsStringSync();
    final branch = RegExp(r'"MarkChatRead", "ArchiveChat" -> \{([\s\S]*?)\n {12}}').firstMatch(receiver)!.group(1)!;
    const pendingLine = 'val pending = if (method == "MarkChatRead") goAsync() else null';
    const callbackLine = 'onEnqueued = { committed ->';
    const finishLine = 'pending?.finish()';
    final pendingAt = branch.indexOf(pendingLine);
    final callbackAt = branch.indexOf(callbackLine);
    final finishAt = branch.indexOf(finishLine);
    final workerCallbackAt = branch.indexOf('}) { succeeded ->');
    expect(pendingAt, greaterThanOrEqualTo(0));
    expect(callbackAt, greaterThan(pendingAt));
    expect(finishAt, greaterThan(callbackAt));
    expect(
      workerCallbackAt,
      greaterThan(finishAt),
      reason: 'finish belongs to enqueue acknowledgment, not worker completion',
    );
    expect(
      RegExp(RegExp.escape(finishLine)).allMatches(branch),
      hasLength(1),
      reason: 'PendingResult finishes exactly once',
    );
    expect(
      branch.substring(0, callbackAt),
      isNot(contains(finishLine)),
      reason: 'receiver must stay alive before enqueue acknowledgment',
    );

    final manager = File('$nativeServices/backend_ui_interop/DartWorkManager.kt').readAsStringSync();
    expect(manager, contains('onEnqueued: (Boolean) -> Unit = {}'));
    final createWorker = manager.split('fun createWorker(').last.split('private fun buildRequest').first;
    const enqueueCall = 'WorkManager.getInstance(context).enqueue(work).result';
    const listenerOpen = 'enqueueResult.addListener({';
    const listenerClose = '}, { it.run() })';
    final enqueueAt = createWorker.indexOf(enqueueCall);
    final listenerAt = createWorker.indexOf(listenerOpen, enqueueAt);
    final listenerEnd = createWorker.indexOf(listenerClose, listenerAt);
    expect(enqueueAt, greaterThanOrEqualTo(0));
    expect(listenerAt, greaterThan(enqueueAt));
    expect(listenerEnd, greaterThan(listenerAt));

    final listenerBody = createWorker.substring(listenerAt + listenerOpen.length, listenerEnd);
    final getAt = listenerBody.indexOf('enqueueResult.get()');
    final reportAt = listenerBody.indexOf('onEnqueued(committed)');
    expect(getAt, greaterThanOrEqualTo(0));
    expect(reportAt, greaterThan(getAt), reason: 'success is acknowledged only after Operation.result completes');
    expect(RegExp(r'onEnqueued\(').allMatches(listenerBody), hasLength(1));

    final outsideListener = createWorker.replaceRange(listenerAt, listenerEnd + listenerClose.length, '');
    const terminalFailure = 'onEnqueued(false)\n            callback(false)\n            return';
    expect(RegExp(r'onEnqueued\(committed\)').allMatches(outsideListener), isEmpty);
    expect(RegExp(r'onEnqueued\(false\)').allMatches(outsideListener), hasLength(3));
    expect(terminalFailure.allMatches(outsideListener), hasLength(3), reason: 'every pre-commit failure is terminal');
  });

  test('Android Mark as Read uses separate immutable action identities for same-slot presentations', () {
    final producer = File('$nativeServices/notifications/CreateIncomingMessageNotification.kt').readAsStringSync();
    final action = producer.split('val markAsReadIntent = ').last.split('val markAsReadAction').first;
    expect(action, contains('setDataAndType'));
    expect(action, contains('FLAG_IMMUTABLE'));
    expect(action, isNot(contains('FLAG_UPDATE_CURRENT')));
  });

  test('Android worker dismissal requires a positive MarkChatRead acknowledgment', () {
    final worker = File('$nativeServices/backend_ui_interop/DartWorker.kt').readAsStringSync();
    expect(worker, contains('result == false || ((isReply || method == "MarkChatRead") && result != true)'));
    expect(worker, contains('if (result is Result.Success && (method == "ArchiveChat" || method == "MarkChatRead"))'));
  });

  test('Android worker requires matching tag, ID, chat and message, not just the same slot', () {
    final worker = File('$nativeServices/backend_ui_interop/DartWorker.kt').readAsStringSync();
    final matcher = RegExp(r'val matching = manager.activeNotifications.any \{([^}]+)}').firstMatch(worker)!.group(1)!;
    expect(matcher, contains('it.id == notificationId && it.tag == tag &&'));
    expect(matcher, contains('extras.getString("chatGuid") == chatGuid &&'));
    expect(matcher, contains('extras.getString("messageGuid") == messageGuid'));
    expect(
      worker,
      contains(
        'if (isRead && (tag.isNullOrBlank() || generation.isNullOrBlank() || presentation.isNullOrBlank())) return',
      ),
    );
    expect(matcher, contains('extras.getString("unreadGeneration") == generation'));
    expect(matcher, contains('extras.getString("readPresentation") == presentation'));
    expect(worker, contains('if (matching) DeleteNotificationHandler().deleteNotification'));
  });

  storeTests((fixture) {
    Future<Map<String, dynamic>> admit(Chat chat, [String guid = 'previous-incoming']) async {
      final result = await fixture().store.addMessageToChat(
        Message(guid: guid, dateCreated: ms(t0), isFromMe: false, appleChatGuid: chat.guid),
        [],
        chat,
        Message(dateCreated: ms(0)),
        liveOriginGuid: chat.guid,
        checkForMessageText: true,
      );
      expect(result['unreadGeneration'], isNotEmpty);
      return {'chatGuid': chat.guid, 'messageGuid': guid, 'unreadGeneration': result['unreadGeneration']};
    }

    Future<List<Map<String, Object?>>> tokens() => fixture().db.select('SELECT * FROM live_unread_arrivals');

    setUp(() {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      isIsolateOverride = true;
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
      GetIt.I.registerSingleton<NotificationsService>(_HostNotifications());
    });
    tearDown(() async {
      isIsolateOverride = false;
      GetIt.I<ChatsService>().close();
      await GetIt.I.unregister<ChatsService>();
      await GetIt.I.unregister<NotificationsService>();
      await GetIt.I.unregister<LifecycleService>();
    });

    for (final (label, headless, alive, foreground) in [
      ('main alive, foreground', false, true, true),
      ('main alive, background', false, true, false),
      ('main not alive (control)', false, false, false),
      ('headless (control)', true, false, false),
    ]) {
      test('MarkChatRead acknowledgment requires clearing stored unread: $label', () async {
        GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: alive, isForeground: foreground));
        final target = await fixture().chat('iMessage;+;action-target', unread: true);
        final other = await fixture().chat('iMessage;+;other-chat', unread: true);
        // Explicit local-only fixture: no receipt settings lookup or server call.
        await fixture().db.write(
          (tx) => tx.execute('UPDATE chats SET auto_send_read_receipts = 0 WHERE id = ?', [target.id]),
        );
        final before = (await fixture().store.chatByGuid(target.guid))!;
        expect(before.hasUnreadMessage, isTrue);
        expect(before.autoSendReadReceipts, isFalse);

        final handler = MethodChannelHandlers(_Delegate(headless));
        const action = MethodCall('MarkChatRead');
        expect(handler.hasHandlerFor(action.method), isTrue);
        final payload = await admit(target);
        expect(await handler.handle(action, payload), isTrue);
        expect(await tokens(), isEmpty);
        expect(
          (await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage,
          isFalse,
          reason: 'successful explicit notification action must not leave the target unread',
        );
        expect((await fixture().store.chatByGuid(other.guid))!.hasUnreadMessage, isTrue);
      });
    }

    for (final (label, trigger) in [
      ('unread write', 'BEFORE UPDATE OF has_unread_message ON chats'),
      ('token deletion', 'BEFORE DELETE ON live_unread_arrivals'),
    ]) {
      test('a failed $label rolls back the tap and does not acknowledge', () async {
        GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: true, isForeground: true));
        final target = await fixture().chat('iMessage;+;action-target');
        final payload = await admit(target);
        final before = await tokens();
        await fixture().db.write(
          (tx) => tx.execute("CREATE TRIGGER reject_read $trigger BEGIN SELECT RAISE(ABORT, 'reject tap'); END"),
        );
        final handler = MethodChannelHandlers(_Delegate(false));
        const action = MethodCall('MarkChatRead');
        await expectLater(
          handler.handle(action, payload),
          throwsA(predicate((Object e) => e.toString().contains('reject tap'))),
        );
        expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
        expect(await tokens(), before);
        await fixture().db.write((tx) => tx.execute('DROP TRIGGER reject_read'));
        expect(await handler.handle(action, payload), isTrue);
        expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isFalse);
        expect(await tokens(), isEmpty);
      });
    }

    test('legacy, malformed, missing or foreign identity is terminal without changing unread', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: true, isForeground: false));
      final target = await fixture().chat('iMessage;+;action-target');
      final other = await fixture().chat('iMessage;+;other', unread: true);
      final payload = await admit(target);
      final before = await tokens();
      final handler = MethodChannelHandlers(_Delegate(false));
      const action = MethodCall('MarkChatRead');
      for (final invalid in <Map<String, dynamic>?>[
        null,
        {'chatGuid': target.guid, 'messageGuid': payload['messageGuid']},
        {'chatGuid': other.guid},
        {...payload, 'unreadGeneration': 123},
        {...payload, 'unreadGeneration': ''},
        {...payload, 'unreadGeneration': 'wrong-generation'},
        {...payload, 'messageGuid': 'different-guid'},
        {...payload, 'chatGuid': 'iMessage;+;missing'},
        {...payload, 'chatGuid': other.guid},
      ]) {
        expect(await handler.handle(action, invalid), isTrue);
        expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
        expect((await fixture().store.chatByGuid(other.guid))!.hasUnreadMessage, isTrue);
        expect(await tokens(), before);
      }
    });

    test('a deleted tapped message cannot consume an otherwise matching token', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: true, isForeground: true));
      final target = await fixture().chat('iMessage;+;action-target');
      final payload = await admit(target);
      final before = await tokens();
      await fixture().db.write(
        (tx) => tx.execute('UPDATE messages SET date_deleted_us = 1 WHERE guid = ?', [payload['messageGuid']]),
      );
      final handler = MethodChannelHandlers(_Delegate(false));
      expect(await handler.handle(const MethodCall('MarkChatRead'), payload), isTrue);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), before);
    });

    test('a newer incoming message can mark the chat unread after the action completes', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: true, isForeground: false));
      final sender = await fixture().handle('synthetic@example.test', rowId: 1);
      final target = await fixture().chat('iMessage;-;synthetic@example.test', handles: [sender], unread: true);
      final payload = await admit(target);
      await fixture().db.write(
        (tx) => tx.execute('UPDATE chats SET auto_send_read_receipts = 0 WHERE id = ?', [target.id]),
      );

      final handler = MethodChannelHandlers(_Delegate(false));
      expect(await handler.handle(const MethodCall('MarkChatRead'), payload), isTrue);
      final readChat = (await fixture().store.chatByGuid(target.guid))!;
      expect(readChat.hasUnreadMessage, isFalse);

      // Ordered control: the read has already completed before the new message.
      final added = await readChat.addMessage(
        Message(
          guid: 'newer-incoming',
          text: 'synthetic new message',
          dateCreated: ms(t0 + 1000),
          isFromMe: false,
          handleId: sender.originalROWID,
        ),
      );
      expect(added.isNewer, isTrue);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
    });
  });
}
