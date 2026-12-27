import 'dart:convert';

import 'package:bluebubbles/database/sqlite/attachment_association_repair.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/backend/sync/sync_windows.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';

/// A native join page, not a text/date-based guess about which old rows lost links.
List<NativeAttachmentAssociations> parseAttachmentAssociationPage(dynamic data, {int? beforeRowId}) {
  if (data is! List) throw StateError('Missing native association page');
  final ids = <int>{}, guids = <String>{};
  return [
    for (final raw in data)
      (() {
        if (raw is! Map || raw['originalROWID'] is! int || raw['guid'] is! String || raw['attachments'] is! List) {
          throw StateError('Incomplete native association evidence');
        }
        final id = raw['originalROWID'] as int;
        final guid = raw['guid'] as String;
        if (id <= 0 ||
            beforeRowId != null && id >= beforeRowId ||
            guid.isEmpty ||
            guid.startsWith('temp-') ||
            !ids.add(id) ||
            !guids.add(guid)) {
          throw StateError('Invalid native association identity or cursor');
        }
        final assets = <String>{};
        for (final asset in raw['attachments'] as List) {
          if (asset is! Map ||
              asset['guid'] is! String ||
              (asset['guid'] as String).isEmpty ||
              (asset['guid'] as String).startsWith('temp-')) {
            throw StateError('Invalid native asset identity');
          }
          assets.add(asset['guid'] as String);
        }
        if (assets.isEmpty) throw StateError('Native join page omitted its associations');
        return NativeAttachmentAssociations(id, guid, assets);
      })(),
  ];
}

class AttachmentAssociationRepair {
  static const pageSize = 100;
  static ({Db db, String scope, HttpService http, Object settings, int revision, Future<int> future})? _active;

  static Future<int> run() {
    if (kIsWeb || !GetIt.I.isRegistered<HttpService>() || !GetIt.I.isRegistered<SettingsService>()) {
      return Future.value(0);
    }
    final http = HttpSvc;
    final settings = SettingsSvc.settings;
    final address = settings.serverAddress.value;
    final auth = settings.guidAuthKey.value;
    final revision = http.originRevision;
    final db = MessagingStore.current.db;
    final scope = sha256.convert(utf8.encode(jsonEncode([address, auth]))).toString();
    final active = _active;
    if (active != null &&
        identical(active.db, db) &&
        active.scope == scope &&
        identical(active.http, http) &&
        identical(active.settings, settings) &&
        active.revision == revision) {
      return active.future;
    }
    bool current() =>
        !syncPausedForBackground &&
        GetIt.I.isRegistered<HttpService>() &&
        identical(HttpSvc, http) &&
        GetIt.I.isRegistered<SettingsService>() &&
        identical(SettingsSvc.settings, settings) &&
        identical(MessagingStore.current.db, db) &&
        http.originRevision == revision &&
        settings.serverAddress.value == address &&
        settings.guidAuthKey.value == auth;
    late final Future<int> work;
    work = _run(AttachmentAssociationRepairRepo(db), http, scope, current).whenComplete(() {
      if (identical(_active?.future, work)) _active = null;
    });
    _active = (db: db, scope: scope, http: http, settings: settings, revision: revision, future: work);
    return work;
  }

  static Future<int> _run(
    AttachmentAssociationRepairRepo repo,
    HttpService http,
    String scope,
    bool Function() current,
  ) async {
    var added = 0;
    try {
      while (current()) {
        final checkpoint = await repo.checkpoint(scope, mayStart: current);
        if (checkpoint.complete || !current()) break;
        final response = await http.message.queryAttachmentAssociations(
          beforeRowId: checkpoint.beforeRowId,
          limit: pageSize,
        );
        if (!current()) break;
        final page = parseAttachmentAssociationPage(response.data['data'], beforeRowId: checkpoint.beforeRowId);
        if (page.length > pageSize) throw StateError('Native association page exceeded its bound');
        final saved = await repo.apply(checkpoint, page, mayApply: current);
        if (saved != null) added += saved;
      }
      if (added != 0) {
        Logger.info('Restored $added cached native attachment associations', tag: 'AttachmentAssociationRepair');
      }
    } on AttachmentRepairInterrupted {
      // The committed cursor resumes after the next foreground sync.
    } catch (error, trace) {
      // Keep the cursor; never log native identifiers, response bodies or credentials.
      Logger.warn(
        'Attachment association repair deferred (${error.runtimeType})',
        trace: trace,
        tag: 'AttachmentAssociationRepair',
      );
    }
    return added;
  }
}
