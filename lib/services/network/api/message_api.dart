import 'dart:async';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/network/api/base_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart' hide Response, FormData, MultipartFile;

/// The connection that admitted a rich edit. This does not authorize the
/// mutation; the server must still check its current helper when writing.
class MentionEditSession {
  MentionEditSession._(this._http, this._settings)
    : _origin = _http.origin,
      _originRevision = _http.originRevision,
      _auth = _settings.guidAuthKey.value,
      _address = _settings.serverAddress.value;

  final HttpService _http;
  final Settings _settings;
  final String _origin;
  final int _originRevision;
  final String _auth;
  final String _address;

  bool get isCurrent =>
      identical(_http, HttpSvc) &&
      identical(_settings, SettingsSvc.settings) &&
      _originRevision == _http.originRevision &&
      _auth == _settings.guidAuthKey.value &&
      _address == _settings.serverAddress.value &&
      _origin == _http.origin;
}

class MessageApi {
  final BaseApi _svc;

  MessageApi(this._svc);

  /// Existing native attachment parents, newest ROWID first. The inner keyset
  /// selects at most [limit] identities before the normal date-sorted serializer
  /// runs, so mutable native dates cannot skip a repair page. No media conversion.
  Future<Response> queryAttachmentAssociations({int? beforeRowId, int limit = 100}) {
    if (limit <= 0 || beforeRowId != null && beforeRowId <= 0) {
      throw ArgumentError('Invalid native association page bounds');
    }
    return query(withQuery: const ['attachments'], limit: limit, convertAttachments: false, where: [{
      'statement': 'message.ROWID IN (SELECT DISTINCT maj.message_id FROM message_attachment_join maj '
          'JOIN message repair_parent ON repair_parent.ROWID = maj.message_id '
          'JOIN attachment repair_asset ON repair_asset.ROWID = maj.attachment_id '
          '${beforeRowId == null ? '' : 'WHERE maj.message_id < :repairBefore '}'
          'ORDER BY maj.message_id DESC LIMIT :repairLimit)',
      'args': {'repairLimit': limit, 'repairBefore': ?beforeRowId},
    }]);
  }

  /// How long to wait on a route that answers only once iMessage has acted: v2 cuts them off at 300s, 1.x worst
  /// case is ~3 min. `chat/new` (which sends the first message) waits the same way.
  static const awaitsIMessageTimeout = Duration(minutes: 5, seconds: 15);

  Options get _awaitsIMessage => Options(receiveTimeout: awaitsIMessageTimeout);

  Options get _sendOptions => _awaitsIMessage.copyWith(extra: const {ApiInterceptor.preserveSendTransportError: true});

  /// Get the number of messages in the server iMessage DB
  Future<Response> getCount({
    bool updated = false,
    bool onlyMe = false,
    DateTime? after,
    DateTime? before,
    CancelToken? cancelToken,
  }) async {
    // we don't have a query that supports providing updated and onlyMe
    assert(updated != true && onlyMe != true);
    Map<String, dynamic> params = {};
    if (after != null) params['after'] = after.millisecondsSinceEpoch;
    if (before != null) params['before'] = before.millisecondsSinceEpoch;
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.get(
        "${_svc.apiRoot}/message/count${updated ? "/updated" : onlyMe ? "/me" : ""}",
        queryParameters: _svc.buildQueryParams(params),
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Query the messages DB. Use [withQuery] to specify what you would like in
  /// the response or how to query the DB.
  ///
  /// [withQuery] options: `"chats"` / `"chat"`, `"attachment"` / `"attachments"`,
  /// `"handle"`, `"chats.participants"` / `"chat.participants"`,
  /// `"attachment.metadata"`, `"attributedBody"`
  Future<Response> query({
    List<String> withQuery = const [],
    List<dynamic> where = const [],
    String sort = "DESC",
    int? before,
    int? after,
    String? chatGuid,
    int offset = 0,
    int limit = 100,
    bool convertAttachments = true,
    CancelToken? cancelToken,
  }) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.post(
        "${_svc.apiRoot}/message/query",
        queryParameters: _svc.buildQueryParams(),
        data: {
          "with": withQuery,
          "where": where,
          "sort": sort,
          "before": before,
          "after": after,
          "chatGuid": chatGuid,
          "offset": offset,
          "limit": limit,
          "convertAttachments": convertAttachments,
        },
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Get a single message by [guid]. Use [withQuery] to specify what you would
  /// like in the response or how to query the DB.
  ///
  /// [withQuery] options: `"chats"` / `"chat"`, `"attachment"` / `"attachments"`,
  /// `"chats.participants"` / `"chat.participants"`, `"attributedBody"`
  /// (set as one string, comma separated, no spaces)
  Future<Response> fetchOne(String guid, {String withQuery = "", CancelToken? cancelToken}) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.get(
        "${_svc.apiRoot}/message/$guid",
        queryParameters: _svc.buildQueryParams({"with": withQuery}),
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Get embedded media for a single digital touch or handwritten message by [guid]
  Future<Response> downloadEmbeddedMedia(
    String guid, {
    void Function(int, int)? onReceiveProgress,
    CancelToken? cancelToken,
  }) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.get(
        "${_svc.apiRoot}/message/$guid/embedded-media",
        queryParameters: _svc.buildQueryParams(),
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: _svc.dio.options.receiveTimeout! * 12,
          headers: _svc.headers,
        ),
        cancelToken: cancelToken,
        onReceiveProgress: onReceiveProgress,
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Send a message. [chatGuid] specifies the chat, [tempGuid] specifies a
  /// temporary guid to avoid duplicate messages being sent, [message] is the
  /// body of the message. Optionally provide [method] to send via private API,
  /// [effectId] to send with an effect, or [subject] to send with a subject.
  Future<Response> sendText(
    String chatGuid,
    String tempGuid,
    String message, {
    String? method,
    String? effectId,
    String? subject,
    String? selectedMessageGuid,
    int? partIndex,
    bool? ddScan,
    Map<String, dynamic>? chatLookup,
    CancelToken? cancelToken,
    Future<void> Function(String origin, String auth, Map<String, String> headers)? beforeSinglePost,
  }) async {
    Future<Response> post() async {
      Map<String, dynamic> data = {
        "chatGuid": chatGuid,
        "tempGuid": tempGuid,
        "message": message.isEmpty && (subject?.isNotEmpty ?? false) ? " " : message,
        "method": method,
      };

      final privateSends = SettingsSvc.settings.enablePrivateAPI.value && SettingsSvc.settings.privateAPISend.value;
      data.addAllIf(privateSends, {"effectId": effectId, "subject": subject, ...?chatLookup});
      // A reply already forces the Private API method. The default send preference
      // must not strip its original and turn it into a fresh message.
      data.addAllIf(privateSends || (method == 'private-api' && selectedMessageGuid != null), {
        "selectedMessageGuid": selectedMessageGuid,
        "partIndex": partIndex,
      });

      if (SettingsSvc.settings.enablePrivateAPI.value &&
          SettingsSvc.settings.privateAPISend.value &&
          SettingsSvc.serverDetails.isMinVentura) {
        data["ddScan"] = ddScan;
      }

      final url = "${_svc.apiRoot}/message/text";
      final query = _svc.buildQueryParams();
      final dio = _svc.dio;
      if (beforeSinglePost != null) {
        // Construct this request before awaiting the claim. Dio's defaults can
        // still hold removed custom headers, so replace rather than merge them.
        final origin = _svc.origin;
        final headers = Map<String, String>.of(_svc.headers);
        final request = _sendOptions.copyWith(method: 'POST', followRedirects: false).compose(
          dio.options,
          url,
          data: data,
          cancelToken: cancelToken,
        );
        request.headers
          ..clear()
          ..addAll(headers);
        request.queryParameters
          ..clear()
          ..addAll(query);
        await beforeSinglePost(origin, query['guid'] as String, headers);
        return _svc.returnSuccessOrError(await dio.fetch(request));
      }
      return _svc.returnSuccessOrError(await dio.post(
        url,
        queryParameters: query,
        data: data,
        options: _sendOptions,
        cancelToken: cancelToken,
      ));
    }

    // The Cloudflare 502 guard may re-run its closure; this tracked send
    // must issue at most one POST, even when transport reports ambiguity.
    return beforeSinglePost == null ? _svc.runApiGuarded(post) : post();
  }

  /// Send an attachment. [chatGuid] specifies the chat, [tempGuid] specifies a
  /// temporary guid to avoid duplicate messages being sent, [file] is the
  /// body of the message.
  Future<Response> sendAttachment(
    String chatGuid,
    String tempGuid,
    PlatformFile file, {
    void Function(int, int)? onSendProgress,
    String? method,
    String? effectId,
    String? subject,
    String? selectedMessageGuid,
    int? partIndex,
    bool? isAudioMessage,
    Map<String, dynamic>? chatLookup,
    CancelToken? cancelToken,
  }) async {
    return _svc.runApiGuarded(() async {
      final fileName = file.name;
      final formData = FormData.fromMap({
        "attachment": kIsWeb
            ? MultipartFile.fromBytes(file.bytes!, filename: fileName)
            : await MultipartFile.fromFile(file.path!, filename: fileName),
        "chatGuid": chatGuid,
        "tempGuid": tempGuid,
        "name": fileName,
        "method": method,
      });

      final privateSends =
          SettingsSvc.settings.enablePrivateAPI.value && SettingsSvc.settings.privateAPIAttachmentSend.value;
      final usesPrivateApi = privateSends || method == 'private-api';
      if (usesPrivateApi) {
        Map<String, dynamic> papiData = {
          "effectId": effectId,
          "subject": subject,
          "selectedMessageGuid": selectedMessageGuid,
          "partIndex": partIndex,
          "isAudioMessage": isAudioMessage,
          "groupId": chatLookup?["groupId"],
          "service": chatLookup?["service"],
          "createGroup": chatLookup?["createGroup"] == true ? true : null,
        };

        papiData.removeWhere((key, value) => value == null);
        formData.fields.addAll(papiData.entries.map((entry) => MapEntry(entry.key, entry.value.toString())));
        for (final address in chatLookup?["participants"] ?? []) {
          formData.fields.add(MapEntry("participants", address));
        }
      }

      final response = await _svc.dio.post(
        "${_svc.apiRoot}/message/attachment",
        queryParameters: _svc.buildQueryParams(),
        cancelToken: cancelToken,
        data: formData,
        onSendProgress: onSendProgress,
        options: _sendOptions.copyWith(sendTimeout: _svc.dio.options.sendTimeout! * 12, headers: _svc.headers),
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Send a multipart message. [chatGuid] specifies the chat, [tempGuid] specifies a
  /// temporary guid to avoid duplicate messages being sent, [parts] is the list
  /// of message parts.
  Future<Response> sendMultipart(
    String chatGuid,
    String tempGuid,
    List<Map<String, dynamic>> parts, {
    String? effectId,
    String? subject,
    String? selectedMessageGuid,
    int? partIndex,
    bool? ddScan,
    Map<String, dynamic>? chatLookup,
    CancelToken? cancelToken,
  }) async {
    return _svc.runApiGuarded(() async {
      Map<String, dynamic> data = {
        "chatGuid": chatGuid,
        "tempGuid": tempGuid,
        "effectId": effectId,
        "subject": subject,
        "selectedMessageGuid": selectedMessageGuid,
        "partIndex": partIndex,
        "parts": parts,
        ...?chatLookup,
      };

      if (SettingsSvc.serverDetails.isMinVentura) {
        data["ddScan"] = ddScan;
      }

      final response = await _svc.dio.post(
        "${_svc.apiRoot}/message/multipart",
        queryParameters: _svc.buildQueryParams(),
        data: data,
        options: _sendOptions,
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Send a reaction. [chatGuid] specifies the chat, [selectedMessageText]
  /// specifies the text of the message being reacted on, [selectedMessageGuid]
  /// is the guid of the message, and [reaction] is the reaction type.
  Future<Response> sendTapback(
    String chatGuid,
    String selectedMessageText,
    String selectedMessageGuid,
    String reaction, {
    int? partIndex,
    Map<String, dynamic>? chatLookup,
    CancelToken? cancelToken,
  }) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.post(
        "${_svc.apiRoot}/message/react",
        queryParameters: _svc.buildQueryParams(),
        data: {
          "chatGuid": chatGuid,
          "selectedMessageText": selectedMessageText,
          "selectedMessageGuid": selectedMessageGuid,
          "reaction": reaction,
          "partIndex": partIndex,
          ...?chatLookup,
        },
        options: _sendOptions,
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Unsend a message part
  Future<Response> unsend(String selectedMessageGuid, {int? partIndex, CancelToken? cancelToken}) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.post(
        "${_svc.apiRoot}/message/$selectedMessageGuid/unsend",
        queryParameters: _svc.buildQueryParams(),
        data: {"partIndex": partIndex ?? 0},
        options: _awaitsIMessage,
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  // Total editor-admission budget, not the normal write/connection timeout.
  static const _mentionEditProbeBudget = Duration(milliseconds: 750);

  /// Advisory only; the versioned write must still check its current helper.
  Future<MentionEditSession?> probeMentionEditCapability() async {
    final http = _svc;
    // Browser adapters can follow redirects regardless of the Dio option.
    if (kIsWeb || http is! HttpService) return null;
    final cancelToken = CancelToken();
    try {
      final settings = SettingsSvc.settings;
      final session = MentionEditSession._(http, settings);
      final origin = Uri.parse(session._origin);
      if (!{'http', 'https'}.contains(origin.scheme) || origin.origin != session._origin || session._auth.isEmpty) {
        return null;
      }
      final query = http.buildQueryParams();
      var sessionChanged = false;
      final authChanges = settings.guidAuthKey.listen((_) => sessionChanged = true);
      final addressChanges = settings.serverAddress.listen((_) => sessionChanged = true);
      try {
        final response = await http.dio.get(
          '${session._origin}/api/v1/message/edit-with-mentions-v1/capability',
          queryParameters: query,
          options: Options(followRedirects: false, validateStatus: (status) => status == 200),
          cancelToken: cancelToken,
        ).timeout(_mentionEditProbeBudget);
        if (sessionChanged ||
            !session.isCurrent ||
            response.statusCode != 200 ||
            response.redirects.isNotEmpty ||
            response.realUri.origin != session._origin) {
          return null;
        }
        final body = response.data;
        final data = body is Map ? body['data'] : null;
        final version = data is Map ? data['editMentionsVersion'] : null;
        return version is int && version == 1 ? session : null;
      } finally {
        unawaited(authChanges.cancel());
        unawaited(addressChanges.cancel());
      }
    } catch (_) {
      cancelToken.cancel();
      return null;
    }
  }

  /// Edit a sent message
  Future<Response> edit(
    String selectedMessageGuid,
    String edit,
    String backwardsCompatText, {
    int? partIndex,
    List<Run> editRuns = const [],
    MentionEditSession? mentionSession,
    CancelToken? cancelToken,
  }) async {
    final mentionRanges = <Map<String, Object>>[
      for (final run in editRuns.where((run) => run.hasMention))
        {
          "location": run.range[0],
          "length": run.range[1],
          "mention": run.attributes!.mention!,
        },
    ];
    final hasMentions = mentionRanges.isNotEmpty;
    final variant = hasMentions ? "edit-with-mentions-v1" : "edit";
    // Removing all mentions still edits a rich source, even though its plain
    // output needs the legacy payload and endpoint.
    final singleAttempt = hasMentions || mentionSession != null;
    if (mentionSession != null && (!identical(_svc, mentionSession._http) || !mentionSession.isCurrent)) {
      throw StateError('The server connection changed. Your draft has not been sent.');
    }
    Future<Response> submit() async {
      final apiRoot = mentionSession == null ? _svc.apiRoot : '${mentionSession._origin}/api/v1';
      final response = await _svc.dio.post(
        "$apiRoot/message/$selectedMessageGuid/$variant",
        queryParameters: mentionSession == null ? _svc.buildQueryParams() : {'guid': mentionSession._auth},
        data: {
          "editedMessage": edit,
          "backwardsCompatibilityMessage": backwardsCompatText,
          "partIndex": partIndex ?? 0,
          if (hasMentions) "mentionRanges": mentionRanges,
        },
        options: singleAttempt ? _awaitsIMessage.copyWith(followRedirects: false) : _awaitsIMessage,
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    }

    // Never retry a mention mutation through the legacy route, or repeat it on a proxy 502.
    if (!singleAttempt) return _svc.runApiGuarded(submit);
    if (_svc.origin.isEmpty) throw StateError("No server URL!");
    return submit();
  }

  /// Notify (ping) a message
  Future<Response> notify(String selectedMessageGuid, {CancelToken? cancelToken}) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.post(
        "${_svc.apiRoot}/message/$selectedMessageGuid/notify",
        queryParameters: _svc.buildQueryParams(),
        options: _awaitsIMessage,
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Get scheduled messages from server
  Future<Response> getScheduled({CancelToken? cancelToken}) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.get(
        "${_svc.apiRoot}/message/schedule",
        queryParameters: _svc.buildQueryParams(),
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Create a scheduled message
  Future<Response> createScheduled(
    String chatGuid,
    String message,
    DateTime date,
    Map<String, dynamic> schedule, {
    CancelToken? cancelToken,
  }) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.post(
        "${_svc.apiRoot}/message/schedule",
        queryParameters: _svc.buildQueryParams(),
        cancelToken: cancelToken,
        data: {
          "type": "send-message",
          "payload": {
            "chatGuid": chatGuid,
            "message": message,
            "method": SettingsSvc.settings.privateAPISend.value ? 'private-api' : "apple-script",
          },
          "scheduledFor": date.millisecondsSinceEpoch,
          "schedule": schedule,
        },
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Update a scheduled message
  Future<Response> updateScheduled(
    int id,
    String chatGuid,
    String message,
    DateTime date,
    Map<String, dynamic> schedule, {
    CancelToken? cancelToken,
  }) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.put(
        "${_svc.apiRoot}/message/schedule/$id",
        queryParameters: _svc.buildQueryParams(),
        cancelToken: cancelToken,
        data: {
          "type": "send-message",
          "payload": {"chatGuid": chatGuid, "message": message, "method": "apple-script"},
          "scheduledFor": date.millisecondsSinceEpoch,
          "schedule": schedule,
        },
      );
      return _svc.returnSuccessOrError(response);
    });
  }

  /// Delete a scheduled message
  Future<Response> deleteScheduled(int id, {CancelToken? cancelToken}) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.delete(
        "${_svc.apiRoot}/message/schedule/$id",
        queryParameters: _svc.buildQueryParams(),
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }
}
