import 'dart:async';
import 'dart:convert';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/helpers/backend/settings_helpers.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/backend/actions/chat_actions.dart';
import '../notification_reply.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:bluebubbles/utils/startup_presentation.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

import 'method_channel_constants.dart';

/// Whether the FCM copy of a chat read-state event is guaranteed to be a
/// duplicate of the socket copy.
///
/// Android can leave both the background-isolate marker and socket connected
/// flag stale after the activity backgrounds. Only the actual UI lifecycle is
/// strong enough evidence that the foreground socket will deliver the event.
bool shouldDropChatReadPush({required bool headless, required bool isForeground, required bool socketConnected}) =>
    !headless && isForeground && socketConnected;

abstract class MethodChannelServiceDelegate {
  bool get headless;
  bool get shouldIgnoreMessage;
  bool get isRunning;
  set isRunning(bool value);
  Uint8List? get previousArt;
  set previousArt(Uint8List? value);
}

class MethodChannelHandlers {
  static const markReadStale = 'mark-read-stale';
  static const activePresentationValidated = '_activePresentationValidated';
  MethodChannelHandlers(
    this.service, {
    this.replyProcessEpoch,
    this.loadReplyProcessEpoch,
    this.markNotificationChatRead,
  }) {
    _handlers = {
      'opening-started': (_, _) async {
        if (!service.headless) startupPresentation.begin();
        return _ok();
      },
      MethodChannelInboundMethods.newServerUrl: _handleNewServerUrl,
      MethodChannelInboundMethods.newMessage: _handleNewMessage,
      MethodChannelInboundMethods.updatedMessage: _handleUpdatedMessage,
      'message-send-error': _handleUpdatedMessage,
      MethodChannelInboundMethods.groupNameChange: _handleGroupUpdate,
      MethodChannelInboundMethods.participantRemoved: _handleGroupUpdate,
      MethodChannelInboundMethods.participantAdded: _handleGroupUpdate,
      MethodChannelInboundMethods.participantLeft: _handleGroupUpdate,
      MethodChannelInboundMethods.groupIconChanged: _handleGroupIconChanged,
      MethodChannelInboundMethods.scheduledMessageError: _handleScheduledMessageError,
      MethodChannelInboundMethods.replyChat: _handleReplyChat,
      MethodChannelInboundMethods.markChatRead: _handleMarkChatRead,
      MethodChannelInboundMethods.archiveChat: _handleArchiveChat,
      MethodChannelInboundMethods.chatReadStatusChanged: _handleChatReadStatusChanged,
      MethodChannelInboundMethods.chatDeleted: _handleChatDeleted,
      MethodChannelInboundMethods.messageDeleted: _handleRecoverableMessageEvent,
      MethodChannelInboundMethods.messageRestored: _handleRecoverableMessageEvent,
      MethodChannelInboundMethods.mediaColors: _handleMediaColors,
      MethodChannelInboundMethods.incomingFacetime: _handleIncomingFacetime,
      MethodChannelInboundMethods.ftCallStatusChanged: _handleFtCallStatusChanged,
      MethodChannelInboundMethods.answerFacetime: _handleAnswerFacetime,
      MethodChannelInboundMethods.iMessageAliasesRemoved: _handleAliasesRemoved,
      MethodChannelInboundMethods.socketEvent: _handleSocketEvent,
      MethodChannelInboundMethods.unifiedpushSettings: _handleUnifiedPushSettings,
    };
  }

  final MethodChannelServiceDelegate service;

  @visibleForTesting
  final String? replyProcessEpoch;
  final Future<String?> Function()? loadReplyProcessEpoch;
  @visibleForTesting
  final Future<bool> Function(String chatGuid)? markNotificationChatRead;

  late final Map<String, Future<Object?> Function(MethodCall, Map<String, dynamic>?)> _handlers;

  Future<Object?> handle(MethodCall call, Map<String, dynamic>? arguments) async {
    final handler = _handlers[call.method];
    if (handler == null) return _ok();
    return handler(call, arguments);
  }

  /// Whether [method] is claimed by a handler. An unrouted method reports
  /// success and the event is discarded, so this is worth asserting in tests.
  bool hasHandlerFor(String method) => _handlers.containsKey(method);

  static Future<bool> _ok() => Future.value(true);
  static Future<bool> _retry() => Future.value(false);

  Future<bool> _handleNewServerUrl(MethodCall _, Map<String, dynamic>? arguments) async {
    if (arguments == null) return _retry();
    await Database.waitForInit();

    final String address = arguments['server_url'];
    final bool updated = await saveNewServerUrl(address, restartSocket: false);
    if (updated && !service.headless) {
      SocketSvc.restartSocket();
    }
    return _ok();
  }

  Future<bool> _handleNewMessage(MethodCall _, Map<String, dynamic>? arguments) async {
    await Database.waitForInit();
    Logger.info('Received new message from MethodChannel');

    if (!GetIt.I.isRegistered<IncomingMessageHandler>()) {
      Logger.warn('IncomingMessageHandler not registered yet, requesting method channel retry');
      return _retry();
    }

    try {
      // Only drop the push copy when the socket really is going to deliver this
      // message. `isAlive` is not good enough: it also returns true on a stale
      // `bg_isolate` marker, and dropping then means neither transport delivers and
      // the notification is silently lost.
      if (!service.headless &&
          LifecycleSvc.isForeground &&
          (SocketSvc.socket?.connected ?? false) &&
          SettingsSvc.settings.endpointUnifiedPush.value == '') {
        Logger.debug('App is in the foreground with a connected socket, ignoring new message...');
        return await _ok();
      } else if (!service.headless && !LifecycleSvc.isAlive && SettingsSvc.settings.keepAppAlive.value) {
        Logger.debug('Ignoring FCM message while app is not alive, but keepAppAlive is enabled');
        return await _ok();
      }

      final Map<String, dynamic>? data = arguments;
      if (!isNullOrEmpty(data)) {
        final payload = ServerPayload.fromJson(data!);
        if (payload.data['chats'] == null || payload.data['chats'].isEmpty) {
          // A trimmed push can omit chats. Recover only from explicit message
          // identity, never from text or timestamps shared by unrelated sends.
          Chat? chat;
          for (final guid in [payload.data['guid'], payload.data['tempGuid']]) {
            if (guid is! String || guid.isEmpty) continue;
            chat = (await MessagingStore.current.messageByGuid(guid))?.chat.target;
            if (chat != null) break;
          }
          if (chat == null) return await _retry();
          payload.data['chats'] = [chat.toMap()];
        }
        await IncomingMsgHandler.handle(
          IncomingPayload(
            type: MessageEventType.newMessage,
            source: MessageSource.methodChannel,
            chat: Chat.fromMap(payload.data['chats'].first.cast<String, Object>()),
            message: Message.fromMap(payload.data),
            attachments: ((payload.data['attachments'] as List?) ?? const [])
                .whereType<Map>()
                .map((e) => Attachment.fromMap(e.cast<String, Object>()))
                .toList(),
            tempGuid: payload.data['tempGuid'],
          ),
        );
      }
    } catch (e, s) {
      debugPrint('Error processing new message: $e');
      debugPrint(s.toString());
      Logger.error('Error processing new message: $e', trace: s);
      return Future.error(e, s);
    }

    return _ok();
  }

  Future<bool> _handleUpdatedMessage(MethodCall _, Map<String, dynamic>? arguments) async {
    await Database.waitForInit();
    Logger.info('Received updated message from MethodChannel');

    if (!GetIt.I.isRegistered<IncomingMessageHandler>()) {
      Logger.warn('IncomingMessageHandler not registered yet, requesting method channel retry');
      return _retry();
    }

    if (!service.headless && !LifecycleSvc.isAlive && SettingsSvc.settings.keepAppAlive.value) {
      Logger.debug('Ignoring FCM message while app is not alive, but keepAppAlive is enabled');
      return _ok();
    }

    try {
      final Map<String, dynamic>? data = arguments;
      if (!isNullOrEmpty(data)) {
        final payload = ServerPayload.fromJson(data!);

        if (payload.data['chats'] == null || payload.data['chats'].isEmpty) {
          Logger.info('No chat data found, attempting to find chat from message guid: ${payload.data['guid']}...');
          final existingMsg = await MessagingStore.current.messageByGuid(payload.data['guid']);
          if (existingMsg != null && existingMsg.chat.target != null) {
            Logger.info('Found chat from message guid, adding to payload');
            payload.data['chats'] = [existingMsg.chat.target!.toMap()];
          } else {
            Logger.warn('No chat data found, and unable to find chat from message guid: ${payload.data['guid']}');
            return await _retry();
          }
        }

        await IncomingMsgHandler.handle(
          IncomingPayload(
            type: MessageEventType.updatedMessage,
            source: MessageSource.methodChannel,
            chat: Chat.fromMap(payload.data['chats'].first.cast<String, Object>()),
            message: Message.fromMap(payload.data),
            attachments: ((payload.data['attachments'] as List?) ?? const [])
                .whereType<Map>()
                .map((e) => Attachment.fromMap(e.cast<String, Object>()))
                .toList(),
            tempGuid: payload.data['tempGuid'],
          ),
        );
      }
    } catch (e, s) {
      return Future.error(e, s);
    }

    return _ok();
  }

  Future<bool> _handleGroupUpdate(MethodCall call, Map<String, dynamic>? arguments) async {
    await Database.waitForInit();
    Logger.info('Received ${call.method} from MethodChannel');

    if (service.shouldIgnoreMessage) {
      Logger.debug('Ignoring FCM message while app is not alive, but keepAppAlive is enabled');
      return _ok();
    }

    try {
      final Map<String, dynamic>? data = arguments;
      if (!isNullOrEmpty(data)) {
        final payload = ServerPayload.fromJson(data!);
        await MessageHandlerSvc.handleNewOrUpdatedChat(
          Chat.fromMap(payload.data['chats'].first.cast<String, Object>()),
        );
      }
    } catch (e, s) {
      return Future.error(e, s);
    }

    return _ok();
  }

  Future<bool> _handleGroupIconChanged(MethodCall _, Map<String, dynamic>? arguments) async {
    await Database.waitForInit();
    Logger.info('Received group icon change from MethodChannel');

    if (service.shouldIgnoreMessage) {
      Logger.debug('Ignoring FCM message while app is not alive, but keepAppAlive is enabled');
      return _ok();
    }

    try {
      final Map<String, dynamic>? data = arguments;
      if (!isNullOrEmpty(data)) {
        final payload = ServerPayload.fromJson(data!);
        final guid = payload.data['chats'].first['guid'];
        final chat = await MessagingStore.current.chatByGuid(guid);
        if (chat != null) {
          await Chat.getIcon(chat);
        }
      }
    } catch (e, s) {
      return Future.error(e, s);
    }

    return _ok();
  }

  Future<bool> _handleScheduledMessageError(MethodCall _, Map<String, dynamic>? arguments) async {
    Logger.info('Received scheduled message error from FCM');
    if (!GetIt.I.isRegistered<NotificationsService>()) {
      Logger.warn('NotificationsService not registered yet, requesting method channel retry');
      return _retry();
    }

    try {
      await GetIt.I.isReady<NotificationsService>();
      if (arguments == null) return await _ok();
      final payload = ServerPayload.fromJson(arguments);
      final Chat? chat = await MessagingStore.current.chatByGuid(payload.data['payload']['chatGuid']);
      if (chat != null) {
        await NotificationsSvc.createFailedToSend(chat, scheduled: true);
      }
    } catch (e, s) {
      return Future.error(e, s);
    }

    return _ok();
  }

  Future<bool> _handleReplyChat(MethodCall _, Map<String, dynamic>? arguments) async {
    final notConfirmed = PlatformException(code: 'reply-not-confirmed');
    if (arguments?['protocolVersion'] != 1) throw notConfirmed;
    final epoch = replyProcessEpoch ?? await loadReplyProcessEpoch?.call();
    if (epoch == null || epoch.isEmpty) return _retry();
    if (!GetIt.I.isRegistered<OutgoingMessageHandler>() || !GetIt.I.isRegistered<HttpService>()) return _retry();
    final reply = NotificationReply.fromEnvelope(arguments, epoch);
    if (reply == null) throw notConfirmed;
    await Database.waitForInit();
    final prepared = await OutgoingMsgHandler.prepareDurableReply(reply, arguments!['text'] as String);
    switch (prepared.phase) {
      case 'accepted':
        return true;
      case 'dispatching':
        return false;
      case 'prepared':
        final outcome = await OutgoingMsgHandler.queueDurableReply(reply, prepared.chat!, prepared.message!);
        if (outcome == ReplySendOutcome.confirmed) return true;
        if (outcome == ReplySendOutcome.inProgress || outcome == ReplySendOutcome.retryable) return _retry();
    }
    throw notConfirmed;
  }

  Future<bool> _handleArchiveChat(MethodCall _, Map<String, dynamic>? arguments) async {
    final guid = arguments?['chatGuid'];
    if (guid is! String || guid.isEmpty) return _retry();
    await Database.waitForInit();
    final chat = await MessagingStore.current.shownChatByGuid(guid);
    if (chat == null || chat.id == null) return _retry();
    // Same local archive semantics as the chat list: unpin, but do not mark
    // read, send a read receipt, delete messages, or contact the server.
    if (service.headless || !GetIt.I.isRegistered<ChatsService>()) {
      await chat.toggleArchivedAsync(true);
    } else {
      await ChatsSvc.setChatArchived(chat, true);
    }
    return _ok();
  }

  Future<Object?> _handleMarkChatRead(MethodCall _, Map<String, dynamic>? arguments) async {
    final chatGuid = arguments?['chatGuid'];
    final messageGuid = arguments?['messageGuid'];
    final generation = arguments?['unreadGeneration'];
    // Legacy or invalid work cannot infer authority. Acknowledge it as a
    // terminal no-op, not as evidence that any chat was marked read.
    if (chatGuid is! String ||
        chatGuid.isEmpty ||
        messageGuid is! String ||
        messageGuid.isEmpty ||
        generation is! String ||
        generation.isEmpty) {
      return markReadStale;
    }

    await Database.waitForInit();
    if (arguments?[activePresentationValidated] == true) {
      final snapshot = await MessagingStore.current.snapshotNotificationRead(chatGuid, messageGuid);
      if (snapshot == null) return markReadStale;
      final serverConfirmed = markNotificationChatRead != null
          ? await markNotificationChatRead!(snapshot.shownChatGuid)
          : await ChatActions.markChatReadOnServer(
              snapshot.shownChatGuid,
              capturedGuids: snapshot.copies.map((copy) => copy.guid).toList(),
            );
      if (!serverConfirmed) return _retry();
      final changedGuid = await MessagingStore.current.consumeNotificationRead(snapshot);
      if (changedGuid == null) return markReadStale;
      if (GetIt.I.isRegistered<ChatsService>()) await ChatsSvc.refreshMountedUnread(changedGuid);
      return _ok();
    }
    final authorizedGuid = await MessagingStore.current.authorizeLiveUnreadArrival(chatGuid, messageGuid, generation);
    if (authorizedGuid == null) return markReadStale;
    final serverConfirmed = await (markNotificationChatRead ?? _markNotificationChatRead)(authorizedGuid);
    if (!serverConfirmed) return _retry();
    final changedGuid = await MessagingStore.current.consumeLiveUnreadArrival(chatGuid, messageGuid, generation);
    // A newer arrival can supersede the action while the server request is in flight.
    // Project only the exact generation that is still authorized after confirmation.
    if (changedGuid != null && GetIt.I.isRegistered<ChatsService>()) {
      await ChatsSvc.refreshMountedUnread(changedGuid);
    }
    return _ok();
  }

  Future<bool> _markNotificationChatRead(String chatGuid) => ChatActions.markChatReadOnServer(chatGuid);

  Future<bool> _handleChatReadStatusChanged(MethodCall _, Map<String, dynamic>? arguments) async {
    // The headless DartWorker never registers SocketService, so check headless
    // before reading the lifecycle or socket state.
    if (!service.headless &&
        shouldDropChatReadPush(
          headless: false,
          isForeground: LifecycleSvc.isForeground,
          socketConnected: SocketSvc.socket?.connected ?? false,
        )) {
      return _ok();
    }
    if (arguments == null) return _retry();
    await Database.waitForInit();
    Logger.info('Received chat status change from FCM');

    try {
      final payload = ServerPayload.fromJson(arguments);
      final data = payload.data;
      if (data['chatGuid'] is! String || (data['read'] != true && data['read'] != false)) {
        return await _retry();
      }

      await MessageHandlerSvc.handleEvent(
        MethodChannelInboundMethods.chatReadStatusChanged,
        data,
        'MethodChannel',
        useQueue: false,
      );
      return await _ok();
    } catch (e, s) {
      Error.throwWithStackTrace(e, s);
    }
  }

  Future<bool> _handleChatDeleted(MethodCall _, Map<String, dynamic>? arguments) async {
    if (arguments == null) return _retry();
    await Database.waitForInit();
    Logger.info('Received chat deletion from push notification');

    try {
      final payload = ServerPayload.fromJson(arguments);
      await MessageHandlerSvc.handleEvent(
        MethodChannelInboundMethods.chatDeleted,
        payload.data,
        'MethodChannel',
        useQueue: false,
      );
      return await _ok();
    } catch (e, s) {
      Error.throwWithStackTrace(e, s);
    }
  }

  /// Apple moved a single message into, or back out of, Recently Deleted.
  ///
  /// Writes straight to the database. The headless DartWorker has no
  /// MessagesService or ChatsService registered, so touching either would
  /// throw `GetIt ... not registered` and the push would retry and be
  /// dropped; when the UI is alive it handles the socket event instead and
  /// this returns early.
  /// Whether this isolate should apply the change itself.
  ///
  /// [headless] is read FIRST and short-circuits: the headless DartWorker has
  /// no LifecycleService in GetIt, so evaluating `LifecycleSvc.isAlive` there
  /// throws "not registered", the push retries five times and is dropped. When
  /// the UI is alive it has already applied the socket event.
  static bool shouldApplyInBackground(bool headless, bool Function() isAlive) => headless || !isAlive();

  Future<bool> _handleRecoverableMessageEvent(MethodCall call, Map<String, dynamic>? arguments) async {
    if (!shouldApplyInBackground(service.headless, () => LifecycleSvc.isAlive)) return _ok();
    await Database.waitForInit();
    Logger.info('Received ${call.method} from FCM');

    try {
      if (isNullOrEmpty(arguments)) return await _retry();
      final payload = ServerPayload.fromJson(arguments!);
      final messageGuid = payload.data['messageGuid'];
      if (messageGuid is! String || messageGuid.isEmpty) return await _retry();
      if (await MessagingStore.current.messageByGuid(messageGuid) == null) return await _ok();

      if (call.method == MethodChannelInboundMethods.messageDeleted) {
        await Message.softDelete(messageGuid);
      } else {
        await Message.restore(messageGuid);
      }
      return await _ok();
    } catch (e, s) {
      return Future.error(e, s);
    }
  }

  Future<bool> _handleMediaColors(MethodCall call, Map<String, dynamic>? _) async {
    await Database.waitForInit();
    if (!SettingsSvc.settings.colorsFromMedia.value) return _ok();

    final Uint8List art = call.arguments['albumArt'];
    if (Get.context != null && (!service.isRunning || art != service.previousArt)) {
      ThemeSvc.updateMusicTheme(Get.context!, art);
      service.isRunning = false;
    }

    return _ok();
  }

  Future<bool> _handleIncomingFacetime(MethodCall _, Map<String, dynamic>? arguments) async {
    await Database.waitForInit();
    Logger.info('Received legacy incoming facetime from FCM');
    try {
      final Map<String, dynamic>? data = arguments;
      if (!isNullOrEmpty(data)) {
        final payload = ServerPayload.fromJson(data!);
        await ActionHandler().handleIncomingFaceTimeCallLegacy(payload.data);
      }
    } catch (e, s) {
      return Future.error(e, s);
    }

    return _ok();
  }

  Future<bool> _handleFtCallStatusChanged(MethodCall _, Map<String, dynamic>? arguments) async {
    if (!service.headless && LifecycleSvc.isAlive) return _ok();
    await Database.waitForInit();
    Logger.info('Received facetime call status change from FCM');

    try {
      final Map<String, dynamic>? data = arguments;
      if (!isNullOrEmpty(data)) {
        final payload = ServerPayload.fromJson(data!);
        await ActionHandler().handleFaceTimeStatusChange(payload.data);
      }
    } catch (e, s) {
      return Future.error(e, s);
    }

    return _ok();
  }

  Future<bool> _handleAnswerFacetime(MethodCall _, Map<String, dynamic>? arguments) async {
    Logger.info('Answering FaceTime call');
    if (arguments == null) return _ok();

    await IntentsSvc.answerFaceTime(arguments['callUuid']);
    return _ok();
  }

  Future<bool> _handleAliasesRemoved(MethodCall _, Map<String, dynamic>? arguments) async {
    if (!GetIt.I.isRegistered<NotificationsService>()) {
      Logger.warn('NotificationsService not registered yet, requesting method channel retry');
      return _retry();
    }
    try {
      await GetIt.I.isReady<NotificationsService>();
      final Map<String, dynamic>? data = arguments;
      if (!isNullOrEmpty(data)) {
        final payload = ServerPayload.fromJson(data!);
        Logger.info('Alias(es) removed ${payload.data['aliases']}');
        await NotificationsSvc.createAliasesRemovedNotification((payload.data['aliases'] as List).cast<String>());
      } else {
        Logger.warn('Aliases removed data empty or null');
      }
    } catch (e, s) {
      return Future.error(e, s);
    }

    return _ok();
  }

  Future<bool> _handleSocketEvent(MethodCall _, Map<String, dynamic>? arguments) async {
    if (arguments == null) return _ok();

    try {
      final Map<String, dynamic> jsonData = jsonDecode(arguments['data']);
      await MessageHandlerSvc.handleEvent(arguments['event'], jsonData, 'MethodChannel', useQueue: false);
    } catch (e, s) {
      return Future.error(e, s);
    }

    return _ok();
  }

  Future<bool> _handleUnifiedPushSettings(MethodCall _, Map<String, dynamic>? arguments) async {
    if (arguments == null) return _retry();

    try {
      final String endpoint = arguments['endpoint'].toString();
      upr.update(endpoint);
    } catch (e, s) {
      return Future.error(e, s);
    }

    return _ok();
  }
}
