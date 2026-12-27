import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/lifecycle/lifecycle_service.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/backend/notifications/notifications_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:bluebubbles/services/network/api/base_api.dart';
import 'package:bluebubbles/services/network/api/chat_api.dart';
import 'package:bluebubbles/services/network/http_service.dart';
import 'package:dio/dio.dart';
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

class _ControlledHttpAdapter implements HttpClientAdapter {
  final request = Completer<RequestOptions>();
  final response = Completer<ResponseBody>();

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) {
    request.complete(options);
    return response.future;
  }

  @override
  void close({bool force = false}) {}
}

class _ControlledApi implements BaseApi {
  _ControlledApi(this.dio);

  @override
  final Dio dio;
  @override
  String get origin => 'http://server';
  @override
  String get apiRoot => 'http://server/api/v1';
  @override
  Map<String, String> get headers => const {};
  @override
  Map<String, dynamic> buildQueryParams([Map<String, dynamic> params = const {}]) => Map.of(params);
  @override
  Future<Response> runApiGuarded(Future<Response> Function() func, {bool checkOrigin = true}) => func();
  @override
  Future<Response> returnSuccessOrError(Response response) =>
      response.statusCode == 200 ? Future.value(response) : Future.error(response);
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

  test('default MarkChatRead acknowledgment requests an awaited server read', () {
    final handlers = File('lib/services/backend/java_dart_interop/method_channel_handlers.dart').readAsStringSync();
    final callback = handlers
        .split('Future<bool> _markNotificationChatRead')
        .last
        .split('Future<bool> _handleChatReadStatusChanged')
        .first;
    expect(callback, contains('ChatActions.markChatReadOnServer'));
    final action = handlers
        .split('Future<bool> _handleMarkChatRead')
        .last
        .split('Future<bool> _markNotificationChatRead')
        .first;
    expect(action.indexOf('authorizeLiveUnreadArrival'), lessThan(action.indexOf('_markNotificationChatRead')));
    expect(action.indexOf('_markNotificationChatRead'), lessThan(action.indexOf('consumeLiveUnreadArrival')));
  });

  test('Android worker dismisses MarkChatRead only after confirmed server read', () {
    final worker = File('$nativeServices/backend_ui_interop/DartWorker.kt').readAsStringSync();
    expect(worker, contains('private const val MARK_READ_STALE = "mark-read-stale"'));
    expect(worker, contains('result == MARK_READ_STALE'));
    expect(worker, contains('"markReadConfirmed" to (result == true)'));
    expect(worker, contains('result.outputData.getBoolean("markReadConfirmed", false)'));
    expect(
      worker,
      isNot(contains('if (result is Result.Success && (method == "ArchiveChat" || method == "MarkChatRead"))')),
    );
  });

  test('Android worker requires matching tag, ID, chat and message, not just the same slot', () {
    final worker = File('$nativeServices/backend_ui_interop/DartWorker.kt').readAsStringSync();
    final matcher = worker
        .split('private fun matchesActiveNotification')
        .last
        .split('private fun dismissAcknowledgedNotification')
        .first;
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
    final dismissal = worker
        .split('private fun dismissAcknowledgedNotification')
        .last
        .split('private suspend fun runWork')
        .first;
    expect(dismissal, contains('if (!matchesActiveNotification(method, payload)) return'));
    expect(dismissal, contains('DeleteNotificationHandler().deleteNotification'));
  });

  test(
    'Android worker validates and mints MarkChatRead trust only after engine readiness immediately before dispatch',
    () {
      final worker = File('$nativeServices/backend_ui_interop/DartWorker.kt').readAsStringSync();
      expect(worker, contains('private const val ACTIVE_PRESENTATION_VALIDATED'));
      final startWork = worker
          .split('override fun startWork()')
          .last
          .split('private fun matchesActiveNotification')
          .first;
      expect(startWork, isNot(contains('payload.remove(ACTIVE_PRESENTATION_VALIDATED)')));
      expect(startWork, isNot(contains('payload[ACTIVE_PRESENTATION_VALIDATED] = true')));
      expect(startWork, isNot(contains('matchesActiveNotification("MarkChatRead", payload)')));

      final runWork = worker.split('private suspend fun runWork').last.split('private suspend fun initNewEngine').first;
      final engineReadyAt = runWork.indexOf('if (engineToUse == null)');
      final removeAt = runWork.indexOf('payload.remove(ACTIVE_PRESENTATION_VALIDATED)');
      final validateAt = runWork.indexOf('matchesActiveNotification("MarkChatRead", payload)');
      final mintAt = runWork.indexOf('payload[ACTIVE_PRESENTATION_VALIDATED] = true');
      final invokeAt = runWork.indexOf('.invokeMethod(method, payload,');
      expect(engineReadyAt, greaterThanOrEqualTo(0));
      expect(
        removeAt,
        greaterThan(engineReadyAt),
        reason: 'serialized trust is stripped only after an engine is ready',
      );
      expect(validateAt, greaterThan(removeAt), reason: 'spoofed trust must be stripped before native validation');
      expect(mintAt, greaterThan(validateAt));
      expect(invokeAt, greaterThan(mintAt));
      final staleBranch = runWork.substring(validateAt, mintAt);
      expect(staleBranch, contains('closeEngineIfNeeded()'));
      final dispatchGap = runWork.substring(mintAt, invokeAt);
      expect(dispatchGap, isNot(contains('withContext(')));
      expect(dispatchGap, isNot(contains('delay(')));

      final matcher = worker
          .split('private fun matchesActiveNotification')
          .last
          .split('private fun dismissAcknowledgedNotification')
          .first;
      for (final identity in [
        'it.id == notificationId',
        'it.tag == tag',
        'extras.getString("chatGuid") == chatGuid',
        'extras.getString("messageGuid") == messageGuid',
        'extras.getString("unreadGeneration") == generation',
        'extras.getString("readPresentation") == presentation',
      ]) {
        expect(matcher, contains(identity));
      }
      final dismissal = worker
          .split('private fun dismissAcknowledgedNotification')
          .last
          .split('private suspend fun runWork')
          .first;
      expect(dismissal, contains('matchesActiveNotification(method, payload)'));
    },
  );

  storeTests((fixture) {
    MethodChannelHandlers handler(bool headless, {Future<bool> Function(String chatGuid)? markNotificationChatRead}) =>
        MethodChannelHandlers(
          _Delegate(headless),
          markNotificationChatRead: markNotificationChatRead ?? (_) async => true,
        );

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
      if (GetIt.I.isRegistered<SettingsService>()) await GetIt.I.unregister<SettingsService>();
      if (GetIt.I.isRegistered<HttpService>()) await GetIt.I.unregister<HttpService>();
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

        final dispatcher = handler(headless);
        const action = MethodCall('MarkChatRead');
        expect(dispatcher.hasHandlerFor(action.method), isTrue);
        final payload = await admit(target);
        expect(await dispatcher.handle(action, payload), isTrue);
        expect(await tokens(), isEmpty);
        expect(
          (await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage,
          isFalse,
          reason: 'successful explicit notification action must not leave the target unread',
        );
        expect((await fixture().store.chatByGuid(other.guid))!.hasUnreadMessage, isTrue);
      });
    }

    test('active presentation: production server path awaits the real HTTP mark-read confirmation', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final settings = Settings()..enablePrivateAPI.value = true;
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
      final adapter = _ControlledHttpAdapter();
      final api = _ControlledApi(Dio()..httpClientAdapter = adapter);
      GetIt.I.registerSingleton<HttpService>(HttpService()..chat = ChatApi(api));
      final target = await fixture().chat('iMessage;+;production-path', unread: true);
      final payload = await admit(target);
      payload[MethodChannelHandlers.activePresentationValidated] = true;
      final action = MethodChannelHandlers(_Delegate(true)).handle(const MethodCall('MarkChatRead'), payload);

      final request = await adapter.request.future;
      expect(request.method, 'POST');
      expect(request.path, contains('/api/v1/chat/'));
      expect(request.path, endsWith('/read'));
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), isNotEmpty);

      adapter.response.complete(
        ResponseBody.fromString(
          jsonEncode({'status': 200, 'data': {}}),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        ),
      );
      expect(await action, isTrue);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isFalse);
      expect(await tokens(), isEmpty);
    });

    test('active presentation: production server path rejects disabled Private API without consuming unread', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      final target = await fixture().chat('iMessage;+;private-api-disabled', unread: true);
      final payload = await admit(target);
      payload[MethodChannelHandlers.activePresentationValidated] = true;
      final before = await tokens();

      expect(await MethodChannelHandlers(_Delegate(true)).handle(const MethodCall('MarkChatRead'), payload), isFalse);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), before);
    });

    test('active presentation: production HTTP failure preserves unread authority for retry', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final settings = Settings()..enablePrivateAPI.value = true;
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
      final adapter = _ControlledHttpAdapter();
      final api = _ControlledApi(Dio()..httpClientAdapter = adapter);
      GetIt.I.registerSingleton<HttpService>(HttpService()..chat = ChatApi(api));
      final target = await fixture().chat('iMessage;+;http-failure', unread: true);
      final payload = await admit(target);
      payload[MethodChannelHandlers.activePresentationValidated] = true;
      final before = await tokens();
      final action = MethodChannelHandlers(_Delegate(true)).handle(const MethodCall('MarkChatRead'), payload);
      await adapter.request.future;
      adapter.response.complete(ResponseBody.fromString('server error', 500));

      await expectLater(action, throwsA(anything));
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), before);
    });

    test('authorized MarkChatRead awaits server confirmation before acknowledging locally', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final target = await fixture().chat('iMessage;+;action-target', unread: true);
      final payload = await admit(target);
      final serverStarted = Completer<String>();
      final serverConfirmed = Completer<void>();
      final dispatcher = handler(
        true,
        markNotificationChatRead: (chatGuid) async {
          serverStarted.complete(chatGuid);
          await serverConfirmed.future;
          return true;
        },
      );

      final action = dispatcher.handle(const MethodCall('MarkChatRead'), payload);
      expect(await serverStarted.future, target.guid);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), isNotEmpty);

      serverConfirmed.complete();
      expect(await action, isTrue);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isFalse);
      expect(await tokens(), isEmpty);
    });

    test('production server path awaits the real HTTP mark-read confirmation', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final settings = Settings()..enablePrivateAPI.value = true;
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
      final adapter = _ControlledHttpAdapter();
      final api = _ControlledApi(Dio()..httpClientAdapter = adapter);
      GetIt.I.registerSingleton<HttpService>(HttpService()..chat = ChatApi(api));
      final target = await fixture().chat('iMessage;+;production-path', unread: true);
      final payload = await admit(target);
      final action = MethodChannelHandlers(_Delegate(true)).handle(const MethodCall('MarkChatRead'), payload);

      final request = await adapter.request.future;
      expect(request.method, 'POST');
      expect(request.path, contains('/api/v1/chat/'));
      expect(request.path, endsWith('/read'));
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), isNotEmpty);

      adapter.response.complete(
        ResponseBody.fromString(
          jsonEncode({'status': 200, 'data': {}}),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        ),
      );
      expect(await action, isTrue);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isFalse);
      expect(await tokens(), isEmpty);
    });

    test('production server path rejects disabled Private API without consuming unread', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      final target = await fixture().chat('iMessage;+;private-api-disabled', unread: true);
      final payload = await admit(target);
      final before = await tokens();

      expect(await MethodChannelHandlers(_Delegate(true)).handle(const MethodCall('MarkChatRead'), payload), isFalse);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), before);
    });

    test('production HTTP failure preserves unread authority for retry', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final settings = Settings()..enablePrivateAPI.value = true;
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
      final adapter = _ControlledHttpAdapter();
      final api = _ControlledApi(Dio()..httpClientAdapter = adapter);
      GetIt.I.registerSingleton<HttpService>(HttpService()..chat = ChatApi(api));
      final target = await fixture().chat('iMessage;+;http-failure', unread: true);
      final payload = await admit(target);
      final before = await tokens();
      final action = MethodChannelHandlers(_Delegate(true)).handle(const MethodCall('MarkChatRead'), payload);
      await adapter.request.future;
      adapter.response.complete(ResponseBody.fromString('server error', 500));

      await expectLater(action, throwsA(anything));
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), before);
    });

    test('newer unread arriving while server confirmation is pending survives the tap', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final target = await fixture().chat('iMessage;+;in-flight-arrival', unread: true);
      final payload = await admit(target);
      final serverStarted = Completer<void>();
      final serverConfirmed = Completer<void>();
      final dispatcher = handler(
        true,
        markNotificationChatRead: (_) async {
          serverStarted.complete();
          await serverConfirmed.future;
          return true;
        },
      );
      final action = dispatcher.handle(const MethodCall('MarkChatRead'), payload);
      await serverStarted.future;
      final newer = await admit(target, 'newer-incoming-during-server');
      serverConfirmed.complete();

      expect(await action, isTrue);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      final remaining = await tokens();
      expect(remaining, hasLength(1));
      expect(remaining.single['message_guid'], newer['messageGuid']);
      expect(remaining.single['generation'], newer['unreadGeneration']);
    });

    test('failed server MarkChatRead preserves unread authority for retry', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final target = await fixture().chat('iMessage;+;action-target', unread: true);
      final payload = await admit(target);
      final before = await tokens();
      final dispatcher = handler(
        true,
        markNotificationChatRead: (_) => Future<bool>.error(StateError('server unavailable')),
      );

      await expectLater(dispatcher.handle(const MethodCall('MarkChatRead'), payload), throwsA(isA<StateError>()));
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), before);
    });

    test('unconfirmed server MarkChatRead preserves unread authority and requests retry', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final target = await fixture().chat('iMessage;+;action-target', unread: true);
      final payload = await admit(target);
      final before = await tokens();
      final dispatcher = handler(true, markNotificationChatRead: (_) async => false);

      expect(await dispatcher.handle(const MethodCall('MarkChatRead'), payload), isFalse);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), before);
    });

    test('stale MarkChatRead never calls the server', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final target = await fixture().chat('iMessage;+;action-target', unread: true);
      final payload = await admit(target);
      var serverCalls = 0;
      final dispatcher = handler(
        true,
        markNotificationChatRead: (_) async {
          serverCalls++;
          return true;
        },
      );

      expect(
        await dispatcher.handle(const MethodCall('MarkChatRead'), {...payload, 'unreadGeneration': 'stale'}),
        'mark-read-stale',
      );
      expect(serverCalls, 0);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      expect(await tokens(), isNotEmpty);
    });

    test('trusted active presentation authorizes the current frontier after a suppressed arrival', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final target = await fixture().chat('iMessage;+;active-presentation-fallback', unread: true);
      final visibleAction = await admit(target, 'visible-old-message');
      final current = await admit(target, 'suppressed-new-message');
      var serverCalls = 0;
      final dispatcher = handler(
        true,
        markNotificationChatRead: (guid) async {
          serverCalls++;
          expect(guid, target.guid);
          return true;
        },
      );

      expect(
        await dispatcher.handle(const MethodCall('MarkChatRead'), {
          ...visibleAction,
          MethodChannelHandlers.activePresentationValidated: true,
        }),
        isTrue,
      );
      expect(serverCalls, 1);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isFalse);
      expect(await tokens(), isEmpty);
      expect(current['messageGuid'], 'suppressed-new-message');
    });

    test('trusted fallback snapshots and consumes a folded service twin through the shown owner', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final shown = await fixture().chat('iMessage;+;folded-fallback-owner', unread: true);
      final visibleAction = await admit(shown, 'shown-visible-old');
      final copy = await fixture().chat('SMS;+;folded-fallback-copy', identifier: 'folded-fallback-copy');
      final keys = await fixture().db.select('SELECT id, thread_key FROM chats');
      final shownKey = keys.singleWhere((row) => row['id'] == shown.id)['thread_key'];
      expect(shownKey, isNotNull);
      await fixture().db.write((tx) => tx.execute('UPDATE chats SET thread_key = ? WHERE id = ?', [shownKey, copy.id]));
      final current = await admit(copy, 'folded-current');
      final snapshot = await fixture().store.currentLiveUnreadArrival(shown.guid);
      expect(snapshot?.shownChatGuid, shown.guid);
      expect(snapshot?.messageGuid, current['messageGuid']);
      expect(snapshot?.generation, current['unreadGeneration']);
      expect((await fixture().store.messageByGuid('folded-current'))!.appleChatGuid, copy.guid);

      String? serverGuid;
      final dispatcher = handler(
        true,
        markNotificationChatRead: (guid) async {
          serverGuid = guid;
          return true;
        },
      );
      expect(
        await dispatcher.handle(const MethodCall('MarkChatRead'), {
          ...visibleAction,
          MethodChannelHandlers.activePresentationValidated: true,
        }),
        isTrue,
      );
      expect(serverGuid, shown.guid);
      expect((await fixture().store.chatByGuid(shown.guid))!.hasUnreadMessage, isFalse);
      expect((await fixture().store.chatByGuid(copy.guid))!.hasUnreadMessage, isFalse);
      expect(await tokens(), isEmpty);
    });

    test('stale visible action without trusted active presentation remains terminal', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final target = await fixture().chat('iMessage;+;untrusted-stale-presentation', unread: true);
      final visibleAction = await admit(target, 'visible-old-message');
      final current = await admit(target, 'suppressed-new-message');
      var serverCalls = 0;
      final dispatcher = handler(
        true,
        markNotificationChatRead: (_) async {
          serverCalls++;
          return true;
        },
      );

      expect(await dispatcher.handle(const MethodCall('MarkChatRead'), visibleAction), 'mark-read-stale');
      expect(serverCalls, 0);
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      final remaining = await tokens();
      expect(remaining.single['message_guid'], current['messageGuid']);
      expect(remaining.single['generation'], current['unreadGeneration']);
    });

    test('trusted fallback does not confirm when a newer frontier arrives during the server call', () async {
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle(isAlive: false, isForeground: false));
      final target = await fixture().chat('iMessage;+;fallback-in-flight-arrival', unread: true);
      final visibleAction = await admit(target, 'visible-old-message');
      await admit(target, 'suppressed-current-message');
      final serverStarted = Completer<void>();
      final serverConfirmed = Completer<void>();
      final dispatcher = handler(
        true,
        markNotificationChatRead: (_) async {
          serverStarted.complete();
          await serverConfirmed.future;
          return true;
        },
      );

      final action = dispatcher.handle(const MethodCall('MarkChatRead'), {
        ...visibleAction,
        MethodChannelHandlers.activePresentationValidated: true,
      });
      await serverStarted.future;
      final newer = await admit(target, 'newer-during-fallback-server');
      serverConfirmed.complete();

      expect(await action, 'mark-read-stale');
      expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
      final remaining = await tokens();
      expect(remaining.single['message_guid'], newer['messageGuid']);
      expect(remaining.single['generation'], newer['unreadGeneration']);
    });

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
        final dispatcher = handler(false);
        const action = MethodCall('MarkChatRead');
        await expectLater(
          dispatcher.handle(action, payload),
          throwsA(predicate((Object e) => e.toString().contains('reject tap'))),
        );
        expect((await fixture().store.chatByGuid(target.guid))!.hasUnreadMessage, isTrue);
        expect(await tokens(), before);
        await fixture().db.write((tx) => tx.execute('DROP TRIGGER reject_read'));
        expect(await dispatcher.handle(action, payload), isTrue);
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
      final dispatcher = handler(false);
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
        expect(await dispatcher.handle(action, invalid), 'mark-read-stale');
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
      final dispatcher = handler(false);
      expect(await dispatcher.handle(const MethodCall('MarkChatRead'), payload), 'mark-read-stale');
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

      final dispatcher = handler(false);
      expect(await dispatcher.handle(const MethodCall('MarkChatRead'), payload), isTrue);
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
