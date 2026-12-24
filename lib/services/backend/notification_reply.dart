import 'dart:convert';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/backend/accepted_message.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:crypto/crypto.dart';

String _digest(Object value) => sha256.convert(utf8.encode(jsonEncode(value))).toString();
typedef ReplyPreparation = ({String phase, Chat? chat, Message? message});

enum ReplyClaim { claimed, inProgress, accepted, notConfirmed, retryable }

/// First isolated protocol slice: one exact source chat and one text part.
class NotificationReply {
  static final _uuid = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');
  static const _lookup = 'SELECT * FROM notification_replies WHERE gesture_id = ?';

  final String gesture;
  final String work;
  final String epoch;
  final String chatGuid;
  final String fingerprint;
  final String config;

  const NotificationReply(this.gesture, this.work, this.epoch, this.chatGuid, this.fingerprint, this.config);

  static String configIdentity() =>
      requestConfigIdentity(HttpSvc.origin, SettingsSvc.settings.guidAuthKey.value, HttpSvc.headers);

  static String requestConfigIdentity(String origin, String auth, Map<String, String> headers) => _digest([
    origin,
    auth,
    [
      for (final key in headers.keys.toList()..sort()) [key, headers[key]],
    ],
  ]);

  static NotificationReply? fromEnvelope(Map<String, dynamic>? args, String epoch) {
    if (args == null || args['protocolVersion'] is! int || args['protocolVersion'] != 1) return null;
    for (final field in ['gestureId', 'workId', 'presentationToken']) {
      final value = args[field];
      if (value is! String || !_uuid.hasMatch(value)) return null;
    }
    for (final field in ['chatGuid', 'messageGuid', 'tag', 'text']) {
      final value = args[field];
      if (value is! String || value.isEmpty) return null;
    }
    if (args['notificationId'] is! int) return null;
    return NotificationReply(
      args['gestureId'],
      args['workId'],
      epoch,
      args['chatGuid'],
      _digest([
        for (final field in [
          'protocolVersion',
          'gestureId',
          'workId',
          'presentationToken',
          'chatGuid',
          'messageGuid',
          'tag',
          'notificationId',
          'text',
        ])
          args[field],
      ]),
      configIdentity(),
    );
  }

  List<String> toWire() => [gesture, work, epoch, chatGuid, fingerprint, config];

  static NotificationReply fromWire(List<dynamic> wire) =>
      NotificationReply(wire[0], wire[1], wire[2], wire[3], wire[4], wire[5]);

  Future<Map<String, Object?>?> _record(WriteTx tx) async => (await tx.select(_lookup, [gesture])).singleOrNull;

  bool _sameEnvelope(Map<String, Object?> record) => record['envelope_hash'] == fingerprint;

  bool _matchesPreflight(Map<String, Object?> record) => record['config_hash'] == config && config == configIdentity();

  /// Check exact origin and current live filing, not a historically saved chat ID.
  Future<Message?> _liveRow(WriteTx tx, Object? id, Object? guid) async {
    final rows = await tx.select(
      '''
      SELECT m.id FROM messages m
      JOIN chats origin ON origin.guid = m.apple_chat_guid AND origin.date_deleted_us IS NULL
      JOIN chats filed ON filed.id = m.chat_id AND filed.date_deleted_us IS NULL
      WHERE m.id = ? AND m.guid = ? AND m.apple_chat_guid = ? AND m.is_from_me = 1
        AND m.date_deleted_us IS NULL AND (filed.id = origin.id OR filed.thread_key = origin.thread_key)
    ''',
      [id, guid, chatGuid],
    );
    if (rows.isEmpty) return null;
    return MessagingStore.current.messageById(id as int);
  }

  Future<Message?> _preparedRow(WriteTx tx, Map<String, Object?> record) async {
    final row = await _liveRow(tx, record['row_id'], record['temp_guid']);
    if (row == null || _digest([row.text]) != record['part_hash']) return null;
    return row;
  }

  Future<Message?> _claimedRow(WriteTx tx, Map<String, Object?> record) => record['permanent_guid'] == null
      ? _preparedRow(tx, record)
      : _liveRow(tx, record['permanent_row_id'], record['permanent_guid']);

  Future<ReplyPreparation?> _replay({void Function(String guid)? onPreparedGuid}) async {
    final store = MessagingStore.current;
    return store.db.writeSendOutcome((tx) async {
      final record = await _record(tx);
      if (record == null) return null;
      if (!_sameEnvelope(record)) return (phase: 'invalid', chat: null, message: null);
      final phase = record['phase'] as String;
      if (phase != 'prepared') {
        if (phase == 'dispatching' && record['owner_epoch'] != epoch) {
          final settlement = await _settleFailure(tx, record);
          return (
            phase: settlement.disposition == ReplyClaim.accepted ? 'accepted' : 'unconfirmed',
            chat: null,
            message: null,
          );
        }
        return (phase: phase, chat: null, message: null);
      }
      final tempGuid = record['temp_guid'];
      if (tempGuid is String) onPreparedGuid?.call(tempGuid);
      final existing = await _preparedRow(tx, record);
      final chat = await store.chatByGuid(chatGuid);
      if (!_matchesPreflight(record) || existing == null || chat == null || existing.error != 0) {
        await _settlePreparedRejection(tx, existing);
        return (phase: 'unconfirmed', chat: null, message: null);
      }
      return (phase: phase, chat: chat, message: existing);
    });
  }

  Future<ReplyPreparation> prepare(Message? Function(Chat) build, {void Function(String guid)? onPreparedGuid}) async {
    final existing = await _replay(onPreparedGuid: onPreparedGuid);
    if (existing != null) return existing;
    final store = MessagingStore.current;
    final created = await store.db.write<ReplyPreparation?>((tx) async {
      // Another engine may have prepared it since the first read.
      if (await _record(tx) != null) return null;
      if (config != configIdentity() ||
          (await tx.select('SELECT 1 FROM storage_meta WHERE key = ?', ['notification_reply:$work'])).isNotEmpty ||
          (await tx.select('SELECT 1 FROM notification_replies WHERE work_id = ?', [work])).isNotEmpty) {
        return (phase: 'invalid', chat: null, message: null);
      }
      final chat = await store.chatByGuid(chatGuid);
      final message = chat == null || chat.dateDeleted != null ? null : build(chat);
      if (message == null || chat == null) return (phase: 'invalid', chat: null, message: null);
      final saved = await store.addMessageToChat(message, [], chat, message, checkForMessageText: false);
      final rowId = saved['messageId'];
      if (rowId is! int) throw StateError('Notification reply row not persisted');
      final partHash = _digest([message.text]);
      final hydrated = await _preparedRow(tx, {'row_id': rowId, 'temp_guid': message.guid, 'part_hash': partHash});
      if (hydrated == null || hydrated.text != message.text || hydrated.error != 0) {
        throw StateError('Notification reply row did not read back');
      }
      await tx.execute(
        '''
        INSERT INTO notification_replies (gesture_id, work_id, envelope_hash, config_hash, part_hash, temp_guid, row_id, phase)
        VALUES (?, ?, ?, ?, ?, ?, ?, 'prepared')
      ''',
        [gesture, work, fingerprint, config, partHash, hydrated.guid, hydrated.id],
      );
      return (phase: 'prepared', chat: chat, message: hydrated);
    });
    return created ?? (await _replay(onPreparedGuid: onPreparedGuid))!;
  }

  /// At the transport boundary; a losing duplicate never enters Dio.
  Future<ReplyClaim> claim(String target, String tempGuid, String text, String requestConfig) {
    return MessagingStore.current.db.writeSendOutcome((tx) async {
      final record = await _record(tx);
      if (record == null || !_sameEnvelope(record) || record['temp_guid'] != tempGuid) {
        return ReplyClaim.notConfirmed;
      }
      switch (record['phase']) {
        case 'accepted':
          return ReplyClaim.accepted;
        case 'dispatching':
          if (record['owner_epoch'] == epoch) return ReplyClaim.inProgress;
          return (await _settleFailure(tx, record)).disposition;
        case 'prepared':
          break;
        default:
          return ReplyClaim.notConfirmed;
      }
      final row = await _preparedRow(tx, record);
      if (target != chatGuid ||
          requestConfig != config ||
          !_matchesPreflight(record) ||
          row == null ||
          row.text != text ||
          row.error != 0) {
        await _settlePreparedRejection(tx, row);
        return ReplyClaim.notConfirmed;
      }
      await tx.execute(
        '''
        UPDATE notification_replies SET phase = 'dispatching', owner_epoch = ?, claimed_origin_guid = ?
        WHERE gesture_id = ? AND phase = 'prepared'
      ''',
        [epoch, chatGuid, gesture],
      );
      return ReplyClaim.claimed;
    });
  }

  // Once dispatch was claimed, settings changes cannot invalidate its outcome.
  // Match the exact persisted attempt, not the current destination credentials.
  bool _owns(Map<String, Object?>? record) =>
      record != null &&
      _sameEnvelope(record) &&
      record['config_hash'] == config &&
      record['phase'] == 'dispatching' &&
      record['owner_epoch'] == epoch;

  Future<Message> accept(Chat chat, String tempGuid, Message replacement) {
    final store = MessagingStore.current;
    return store.db.write((tx) async {
      final record = await _record(tx);
      if (!_owns(record) ||
          record!['temp_guid'] != tempGuid ||
          replacement.guid == null ||
          replacement.guid!.startsWith('temp-') ||
          replacement.isFromMe != true ||
          replacement.dateDeleted != null ||
          replacement.error != 0 ||
          (replacement.appleChatGuid != null && replacement.appleChatGuid != chatGuid)) {
        throw StateError('Notification reply lacks exact single-row HTTP acceptance');
      }
      final owner = await _claimedRow(tx, record);
      if (owner == null ||
          (record['permanent_guid'] != null
              ? replacement.guid != owner.guid
              : await store.messageByGuid(replacement.guid!) != null)) {
        throw StateError('Notification reply lacks exact single-row HTTP acceptance');
      }
      final accepted = await reconcileAcceptedMessage(chat, owner.guid!, replacement);
      if (accepted.id != owner.id || accepted.appleChatGuid != chatGuid || accepted.error != 0) {
        throw StateError('Notification reply promotion did not read back');
      }
      await tx.execute('UPDATE notification_replies SET phase = ?, accepted_guid = ? WHERE gesture_id = ?', [
        'accepted',
        accepted.guid,
        gesture,
      ]);
      return accepted;
    });
  }

  /// Return only primitives across the send-isolate boundary, after COMMIT.
  Future<Map<String, dynamic>> settleFailure([Object? error]) => MessagingStore.current.db.writeSendOutcome((tx) async {
    final record = await _record(tx);
    if (record != null && _sameEnvelope(record) && record['phase'] == 'accepted') {
      return {'notificationReplyDisposition': ReplyClaim.accepted.name};
    }
    if (!_owns(record)) return {'notificationReplyDisposition': ReplyClaim.notConfirmed.name};
    final settlement = await _settleFailure(tx, record!, error);
    return {
      'notificationReplyDisposition': settlement.disposition.name,
      if (settlement.updated) 'settledGuid': settlement.message!.guid,
      if (settlement.updated) 'settledId': settlement.message!.id,
      if (settlement.updated) 'settledFailure': settlement.failed,
    };
  });

  // A terminal acknowledgement can be lost. Persist the disposition before
  // returning it so later settings restoration cannot revive this gesture.
  Future<void> _settlePreparedRejection(WriteTx tx, Message? row) async {
    if (row != null && row.error == 0) {
      await tx.execute('UPDATE messages SET error = ?, error_message = ?, is_sent = NULL WHERE id = ?', [
        ClientMessageError.confirmationUnavailable.code,
        'This reply was not sent because its original send could not be validated.',
        row.id,
      ]);
    }
    await tx.execute(
      "UPDATE notification_replies SET phase = 'unconfirmed', owner_epoch = ? WHERE gesture_id = ? AND phase = 'prepared'",
      [epoch, gesture],
    );
  }

  Future<({ReplyClaim disposition, Message? message, bool failed, bool updated})> _settleFailure(
    WriteTx tx,
    Map<String, Object?> record, [
    Object? error,
  ]) async {
    final row = await _claimedRow(tx, record);
    if (row == null) {
      await tx.execute("UPDATE notification_replies SET phase = 'unconfirmed' WHERE gesture_id = ?", [gesture]);
      return (disposition: ReplyClaim.notConfirmed, message: null, failed: false, updated: false);
    }
    // Before promotion retain the conservative original reply disposition. An
    // exact permanent owner can receive explicit HTTP rejection; unknown local
    // failures and a dead dispatcher are only missing confirmation.
    final missingConfirmation = error == null || isUnansweredSend(error);
    final unanswered = record['permanent_guid'] == null || missingConfirmation || httpStatusCodeOf(error) == null;
    final result = await settleSendFailure(
      tx,
      row,
      describeSendFailure(error ?? const SendTransportFailure('Missing reply confirmation'), unanswered: unanswered),
      unanswered: unanswered,
      allowSentEvidence: missingConfirmation,
    );
    final settled = result.message;
    if (settled == null) throw StateError('Notification reply settlement did not read back');
    final accepted = record['permanent_guid'] != null && settled.error == 0;
    await tx.execute('UPDATE notification_replies SET phase = ?, accepted_guid = ? WHERE gesture_id = ?', [
      accepted ? 'accepted' : 'unconfirmed',
      accepted ? settled.guid : null,
      gesture,
    ]);
    return (
      disposition: accepted ? ReplyClaim.accepted : ReplyClaim.notConfirmed,
      message: settled,
      failed: result.failed,
      updated: result.updated,
    );
  }
}
