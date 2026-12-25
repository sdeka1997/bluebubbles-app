import 'dart:io';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:flutter/services.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:get_it/get_it.dart';
import 'package:flutter_test/flutter_test.dart';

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

void main() {
  storeTests((fixture) {
    setUp(() {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      isIsolateOverride = true;
    });
    tearDown(() => isIsolateOverride = false);

    for (final headless in [true, false]) {
      test('archive resolves shown conversation, preserves unread and messages (headless=$headless)', () async {
        final shown = await fixture().chat('iMessage;+;shown', threadKey: 'family', unread: true);
        final copy = await fixture().chat('iMessage;+;copy', threadKey: 'family', unread: true);
        final other = await fixture().chat('iMessage;+;other', unread: true);
        await fixture().message('keep-message', shown, t0);
        await fixture().db.write((tx) => tx.execute('UPDATE chats SET is_pinned = 1 WHERE id = ?', [shown.id]));
        expect((await fixture().store.chatByGuid(shown.guid))!.isPinned, isTrue);
        final chats = ChatsService();
        if (!headless) {
          GetIt.I.registerSingleton<ChatsService>(chats);
          addTearDown(() async {
            chats.close();
            await GetIt.I.unregister<ChatsService>();
          });
        }
        final initialListVersion = chats.chatListVersion.value;
        final handlers = MethodChannelHandlers(_Delegate(headless));
        expect(handlers.hasHandlerFor('ArchiveChat'), isTrue);
        expect(await handlers.handle(const MethodCall('ArchiveChat'), {'chatGuid': copy.guid}), isTrue);
        final saved = (await fixture().store.chatByGuid(shown.guid))!;
        expect(saved.isArchived, isTrue);
        if (!headless) expect(chats.chatListVersion.value, greaterThan(initialListVersion));
        expect(saved.hasUnreadMessage, isTrue);
        expect(saved.isPinned, isFalse);
        expect(saved.dateDeleted, isNull);
        expect(await fixture().store.messageByGuid('keep-message'), isNotNull);
        expect((await fixture().store.chatByGuid(other.guid))!.isArchived, isFalse);
        expect(await handlers.handle(const MethodCall('ArchiveChat'), {'chatGuid': copy.guid}), isTrue);
        expect((await fixture().store.chatByGuid(shown.guid))!.isArchived, isTrue);
      });
    }

    test('invalid or unknown archive target requests retry', () async {
      final handlers = MethodChannelHandlers(_Delegate(true));
      for (final args in [
        null,
        <String, dynamic>{},
        {'chatGuid': ''},
        {'chatGuid': 42},
        {'chatGuid': 'missing'},
      ]) {
        expect(await handlers.handle(const MethodCall('ArchiveChat'), args), isFalse);
      }
    });
  });

  test('durable worker dismisses matching archive notification only after Dart success', () {
    final worker = File(
      'android/app/src/main/kotlin/com/bluebubbles/messaging/services/backend_ui_interop/DartWorker.kt',
    ).readAsStringSync();
    expect(worker, contains('val shouldDismiss = method == "ArchiveChat" ||'));
    expect(worker, contains('if (result is Result.Success && shouldDismiss)'));
    expect(worker, contains('extras.getString("messageGuid") == messageGuid'));
    expect(worker, contains('extras.getString("chatGuid") == chatGuid'));
  });

  test('Android drawer and wearable expose reply, read, archive, not reactions', () {
    final source = File(
      'android/app/src/main/kotlin/com/bluebubbles/messaging/services/notifications/CreateIncomingMessageNotification.kt',
    ).readAsStringSync();
    expect(
      RegExp(
        r'\.addAction\(replyAction\)\s*\.addAction\(markAsReadAction\)\s*\.addAction\(archiveAction\)',
      ).allMatches(source).length,
      2,
    );
    expect(source, contains('NotificationCompat.Action.Builder(0, "Mark read", markAsReadIntent)'));
    expect(source, contains('notificationBuilder.setBubbleMetadata(bubbleMetadata)'));
    expect(source, contains('notificationBuilder.setShortcutId(chatGuid)'));
    expect(source, isNot(contains('LikeMessage')));
    final settings = File('lib/app/layouts/settings/pages/system/notification_panel.dart').readAsStringSync();
    expect(settings, isNot(contains('Quick Reaction from Notifications')));
    expect(settings, contains('Reply · Mark read · Archive'));
  });
}
