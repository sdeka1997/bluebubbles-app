import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/app/layouts/settings/pages/misc/message_repair_panel.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:dio/dio.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../database/sqlite/history_recovery_preview_test.dart' show seedMessage;
import '../services/backend/refresh_send_status_test.dart' show Loopback;
import '../support/recovery_completion.dart';

class _RecordingApi extends MessageApi {
  _RecordingApi(super.base);
  final requests = <(String, String)>[];

  @override
  Future<Response> fetchOne(String guid, {String withQuery = '', CancelToken? cancelToken}) async {
    requests.add((guid, withQuery));
    return Response(
      requestOptions: RequestOptions(path: ''),
      statusCode: 200,
      data: {
        'status': 200,
        'data': {
          'guid': 'm2',
          'isFromMe': true,
          'isSent': true,
          'error': 0,
          'chats': [
            {'guid': 'shown'},
          ],
        },
      },
    );
  }
}

void main() {
  testWidgets('dark Cupertino scan uses a matched surface and foreground', (tester) async {
    GetIt.I.registerSingleton(SettingsService()..settings = (Settings()..skin.value = Skins.iOS));
    final directory = Directory.systemTemp.createTempSync('repair-contrast-widget');
    final db = Db.file(File('${directory.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      directory.deleteSync(recursive: true);
      await GetIt.I.reset();
    });
    final theme = ThemeData.dark();
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      home: MessageRepairPanel(store: MessagingStore(db)),
    ));
    final button = tester.widget<CupertinoButton>(find.ancestor(
      of: find.text('Scan this device'), matching: find.byType(CupertinoButton),
    ));
    expect(button.color, theme.colorScheme.primary);
    expect(button.foregroundColor, theme.colorScheme.onPrimary);
  });

  testWidgets('repair results use a readable fallback for an unnamed chat', (tester) async {
    GetIt.I.registerSingleton(SettingsService()..settings = (Settings()..skin.value = Skins.iOS));
    final directory = Directory.systemTemp.createTempSync('repair-unnamed-widget');
    final db = Db.file(File('${directory.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      directory.deleteSync(recursive: true);
      await GetIt.I.reset();
    });
    await tester.runAsync(() async {
      await db.database.customStatement(
        "INSERT INTO chats (id, guid, chat_identifier) VALUES (10, 'fixture-group-guid', 'chat123456789')",
      );
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      await seedMessage(db, 1, {'apple_chat_guid': 'fixture-group-guid', 'text': 'Synthetic repair candidate'});
    });
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      builder: (context, child) => CupertinoTheme(
        data: const CupertinoThemeData(brightness: Brightness.dark),
        child: child!,
      ),
      home: MessageRepairPanel(store: MessagingStore(db)),
    ));
    await tester.tap(find.text('Scan this device'));
    await pumpRecoveryUntil(tester, () => find.text('Review across chats').evaluate().isNotEmpty);
    expect(find.text('1 possible restore'), findsOneWidget);
    expect(find.text('chat123456789'), findsNothing);
    expect(find.text('Unnamed conversation'), findsOneWidget);
  });

  testWidgets('repair results use the linked contact name for a direct chat', (tester) async {
    GetIt.I.registerSingleton(SettingsService()..settings = (Settings()..skin.value = Skins.iOS));
    final directory = Directory.systemTemp.createTempSync('repair-contact-widget');
    final db = Db.file(File('${directory.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      directory.deleteSync(recursive: true);
      await GetIt.I.reset();
    });
    await tester.runAsync(() async {
      await db.database.customStatement(
        "INSERT INTO chats (id, guid, chat_identifier) VALUES (10, 'fixture-dm-guid', '+15555550199')",
      );
      await db.database.customStatement("INSERT INTO handles (id, address, unique_address_and_service, service) VALUES (10, '+15555550199', 'fixture-handle', 'iMessage')");
      await db.database.customStatement("INSERT INTO contacts (id, display_name, native_contact_id, addresses_json, is_native) VALUES (10, 'Synthetic Contact', 'fixture-contact', '[]', 1)");
      await db.database.customStatement('INSERT INTO chat_handles VALUES (10, 10)');
      await db.database.customStatement('INSERT INTO contact_handles VALUES (10, 10)');
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      await seedMessage(db, 1, {'apple_chat_guid': 'fixture-dm-guid', 'text': 'Synthetic repair candidate'});
    });
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      builder: (context, child) => CupertinoTheme(
        data: const CupertinoThemeData(brightness: Brightness.dark),
        child: child!,
      ),
      home: MessageRepairPanel(store: MessagingStore(db)),
    ));
    await tester.tap(find.text('Scan this device'));
    await pumpRecoveryUntil(tester, () => find.text('Review across chats').evaluate().isNotEmpty);
    expect(find.text('1 possible restore'), findsOneWidget);
    expect(find.text('+15555550199'), findsNothing);
    expect(find.text('Synthetic Contact'), findsOneWidget);
  });

  testWidgets('bulk review from the hub requires confirmation, then restores across chats', (tester) async {
    tester.view.physicalSize = const Size(393, 750);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(bottom: 34);
    tester.view.viewPadding = tester.view.padding;
    addTearDown(tester.view.reset);
    GetIt.I.registerSingleton(SettingsService()..settings = (Settings()..skin.value = Skins.iOS));
    final directory = Directory.systemTemp.createTempSync('repair-bulk-widget');
    final db = Db.file(File('${directory.path}/live.sqlite'));
    final link = 'https://example.test/article?data=${'x' * 310}#end';
    addTearDown(() async {
      await db.close();
      directory.deleteSync(recursive: true);
      await GetIt.I.reset();
    });
    await tester.runAsync(() async {
      await db.database.customStatement(
        "INSERT INTO chats (id, guid, display_name) VALUES (10, 'first', 'First'), (20, 'second', 'Second')",
      );
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      await seedMessage(db, 1, {'apple_chat_guid': 'first', 'text': 'First message'});
      await seedMessage(db, 2, {'apple_chat_guid': 'second', 'text': 'Second message'});
      await seedMessage(db, 3, {'apple_chat_guid': 'unknown', 'text': 'Unmapped'});
      await seedMessage(db, 4, {'apple_chat_guid': 'first', 'text': link});
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        builder: (context, child) => CupertinoTheme(
          data: const CupertinoThemeData(brightness: Brightness.dark),
          child: child!,
        ),
        home: MessageRepairPanel(store: MessagingStore(db), backupDirectory: Directory('${directory.path}/backups')),
      ),
    );
    await tester.tap(find.text('Scan this device'));
    final action = find.text('Review across chats');
    await pumpRecoveryUntil(tester, () => action.evaluate().isNotEmpty);
    await tester.ensureVisible(action);
    await tester.tap(action);
    await tester.pump(const Duration(milliseconds: 400));
    await pumpRecoveryUntil(tester, () => find.text('Second message').evaluate().isNotEmpty);
    expect(find.text('Unmapped'), findsNothing);
    expect(find.text('First'), findsOneWidget);
    expect(find.text('Second'), findsOneWidget);
    final compactLink = find.text('example.test');
    expect(compactLink, findsOneWidget);
    expect(tester.getTopLeft(compactLink).dy, lessThan(tester.getTopLeft(find.text('Second')).dy));
    expect(find.text(link), findsNothing);
    await tester.tap(find.byTooltip('View full link'));
    await pumpRecoveryUntil(tester, () => find.text(link).evaluate().isNotEmpty);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    await tester.tap(find.byTooltip('Select all eligible messages in First'));
    await pumpRecoveryUntil(tester, () => find.text('2 selected').evaluate().isNotEmpty);
    await tester.tap(find.byTooltip('Deselect messages in First'));
    await tester.pump();
    expect(find.text('0 selected'), findsOneWidget);
    final restore = find.text('Restore selected');
    final reviewList = find.byType(ListView);
    expect(tester.getBottomLeft(reviewList).dy, lessThanOrEqualTo(tester.getTopLeft(restore).dy));
    expect(tester.getBottomLeft(restore).dy, lessThan(716));
    tester.view.physicalSize = const Size(393, 340);
    await tester.pumpAndSettle();
    final footerPosition = tester.getCenter(restore);
    final lastMessage = find.text('Second message');
    expect(lastMessage.hitTestable(), findsNothing);
    await tester.drag(reviewList, const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(lastMessage.hitTestable(), findsOneWidget);
    expect(tester.getBottomLeft(lastMessage).dy, lessThan(tester.getBottomLeft(reviewList).dy));
    expect(tester.getCenter(restore), footerPosition);
    expect(tester.getBottomLeft(restore).dy, lessThan(306));
    tester.view.physicalSize = const Size(393, 750);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select this page'));
    await tester.pump();
    expect(find.text('3 selected'), findsOneWidget);
    await tester.tap(restore);
    await tester.pumpAndSettle();
    expect(find.text('Restore 3 selected messages?'), findsOneWidget);
    final before = await tester.runAsync(() => db.select('SELECT chat_id FROM messages ORDER BY id'));
    expect(before!.map((row) => row['chat_id']), [null, null, null, null]);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(Directory('${directory.path}/backups').existsSync(), isFalse);
    final cancelled = await tester.runAsync(() => db.select('SELECT chat_id FROM messages ORDER BY id'));
    expect(cancelled, before);
    expect(find.text('3 selected'), findsOneWidget);
    await tester.tap(restore);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm restore'));
    await pumpRecoveryUntil(tester, () => find.textContaining('Conversation history refreshed').evaluate().isNotEmpty);
    final after = await tester.runAsync(() => db.select('SELECT chat_id FROM messages ORDER BY id'));
    expect(after!.map((row) => row['chat_id']), [10, 20, null, 10]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('file-backed inventory finishes while the UI connection is occupied', (tester) async {
    GetIt.I.registerSingleton(SettingsService()..settings = (Settings()..skin.value = Skins.Material));
    final dir = Directory.systemTemp.createTempSync('repair-panel-reader');
    final db = Db.file(File('${dir.path}/inventory ?#%.sqlite'));
    Completer<void>? releaseUiConnection;
    Future<void>? occupyingUiConnection;
    addTearDown(() async {
      releaseUiConnection?.complete();
      await occupyingUiConnection;
      await db.close();
      dir.deleteSync(recursive: true);
      await GetIt.I.reset();
    });
    await tester.runAsync(() async {
      await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
      await db.database.customStatement('''WITH RECURSIVE seq(id) AS (
        VALUES(1) UNION ALL SELECT id + 1 FROM seq WHERE id < 100000
      ) INSERT INTO messages (id, guid, date_created_us, sort_at_us, apple_chat_guid,
        has_attachments, has_reactions, error, has_apple_payload_data, was_delivered_quietly,
        did_notify_recipient, is_bookmarked, is_delivered, has_effect_played)
        SELECT id, 'synthetic-' || id, 100, 100, 'shown', 0, 0, 0, 0, 0, 0, 0, 0, 0 FROM seq''');
      final entered = Completer<void>();
      final release = releaseUiConnection = Completer<void>();
      occupyingUiConnection = db.database.exclusively(() {
        entered.complete();
        return release.future;
      });
      await entered.future;
    });
    await tester.pumpWidget(MaterialApp(home: MessageRepairPanel(store: MessagingStore(db))));
    await tester.tap(find.text('Scan this device'));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await pumpRecoveryUntil(tester, () => find.text('100000 possible restores').evaluate().isNotEmpty);
    expect(releaseUiConnection!.isCompleted, isFalse);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final skin in [Skins.Material, Skins.iOS]) {
    testWidgets('$skin: scan is local, history opens actual review, Check all is explicit', (tester) async {
      GetIt.I.registerSingleton(SettingsService()..settings = (Settings()..skin.value = skin));
      final db = Db.memory();
      final dir = Directory.systemTemp.createTempSync('repair-panel');
      final base = Loopback('http://127.0.0.1:42');
      addTearDown(() async {
        base.dio.close(force: true);
        dir.deleteSync(recursive: true);
        await db.close();
        await GetIt.I.reset();
      });
      final api = _RecordingApi(base);
      await tester.runAsync(() async {
        await db.database.customStatement(
          "INSERT INTO chats (id, guid, display_name) VALUES (10, 'shown', 'Example chat')",
        );
        await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
        await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'text': 'Synthetic history'});
        await seedMessage(db, 2, {'apple_chat_guid': 'shown', 'chat_id': 10, 'is_from_me': 1, 'is_sent': 0});
      });
      await tester.pumpWidget(
        MaterialApp(
          home: MessageRepairPanel(store: MessagingStore(db), api: api, backupDirectory: dir),
        ),
      );
      expect(find.text('Example chat'), findsNothing);
      expect(find.text('Check all'), findsNothing);
      await tester.tap(find.text('Scan this device'));
      await pumpRecoveryUntil(tester, () => find.text('Example chat').evaluate().isNotEmpty);
      expect(api.requests, isEmpty);
      await tester.ensureVisible(find.text('Example chat'));
      await tester.tap(find.text('Example chat'));
      await tester.pump(const Duration(milliseconds: 350));
      await pumpRecoveryUntil(tester, () => find.text('Synthetic history').evaluate().isNotEmpty);
      expect(find.text('Missing history preview'), findsOneWidget);
      await tester.tap(find.text('Synthetic history'));
      await tester.pump();
      await tester.tap(find.text('Restore selected'));
      await tester.pumpAndSettle();
      expect(find.text('Confirm restore'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      expect(api.requests, isEmpty);
      expect(await tester.runAsync(() => db.select('SELECT chat_id FROM messages WHERE id = 1')), [
        {'chat_id': null},
      ]);
      await tester.ensureVisible(find.text('Check all'));
      await tester.tap(find.text('Check all'));
      await pumpRecoveryUntil(tester, () => find.text('1 checked').evaluate().isNotEmpty);
      expect(api.requests, [('m2', 'chat')]);
      expect(find.text('1 updated'), findsOneWidget);
      expect(await tester.runAsync(() => db.select('SELECT chat_id, is_sent FROM messages ORDER BY id')), [
        {'chat_id': null, 'is_sent': null},
        {'chat_id': 10, 'is_sent': 1},
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
