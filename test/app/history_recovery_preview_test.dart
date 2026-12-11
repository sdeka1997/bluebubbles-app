import 'dart:async';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:get_it/get_it.dart';
import '../support/recovery_completion.dart';
import 'dart:io';
import 'package:bluebubbles/app/layouts/conversation_details/widgets/history_recovery_preview.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../database/sqlite/history_recovery_preview_test.dart' show seedMessage;

class DelayedFirstSnapshot implements Db {
  DelayedFirstSnapshot(this.inner, this.release);
  final Db inner;
  final Completer<void> release;
  int snapshots = 0;
  @override
  Future<T> snapshot<T>(Future<T> Function(DbReader) fn) async {
    if (++snapshots == 1) await release.future;
    return inner.snapshot(fn);
  }

  @override
  Future<T> write<T>(Future<T> Function(WriteTx) fn) => inner.write(fn);
  @override
  Future<List<Map<String, Object?>>> select(String sql, [List<Object?> args = const []]) => inner.select(sql, args);
  @override
  Future<void> backupForRecovery(File file) => inner.backupForRecovery(file);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Hold real recovery at the backup and post-commit refresh boundaries.
class _HeldRecoveryDb extends DelayedFirstSnapshot {
  _HeldRecoveryDb(Db inner) : super(inner, Completer<void>()..complete());

  final backupStarted = Completer<void>();
  final finishBackup = Completer<void>();
  final refreshStarted = Completer<void>();
  final finishRefresh = Completer<void>();
  bool _committed = false;

  @override
  Future<void> backupForRecovery(File file) async {
    backupStarted.complete();
    await finishBackup.future;
    await super.backupForRecovery(file);
  }

  @override
  Future<T> recoveryWrite<T>(File backup, Future<T> Function(WriteTx) fn) async {
    final result = await inner.recoveryWrite(backup, fn);
    _committed = true;
    return result;
  }

  @override
  Future<T> snapshot<T>(Future<T> Function(DbReader) fn) async {
    if (_committed) {
      if (!refreshStarted.isCompleted) refreshStarted.complete();
      await finishRefresh.future;
    }
    return super.snapshot(fn);
  }
}

void main() {
  setUp(
    () => GetIt.I.registerSingleton<SettingsService>(
      SettingsService()..settings = (Settings()..skin.value = Skins.Material),
    ),
  );
  tearDown(() => GetIt.I.reset());
  testWidgets('late obsolete rescan cannot replace the displayed selection authority', (tester) async {
    final dir = Directory.systemTemp.createTempSync('restore-epoch');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = Db.memory();
    addTearDown(db.close);
    final release = Completer<void>();
    final gated = DelayedFirstSnapshot(db, release);
    await tester.runAsync(() async {
      await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'text': 'reviewed text'});
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HistoryRecoveryPreviewEntry(chatGuid: 'shown', db: gated, backupDirectory: dir),
        ),
      ),
    );
    await tester.tap(find.text('Review missing history'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump();
    expect(gated.snapshots, 1);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byTooltip('Rescan (clears selection)'));
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    await tester.tap(find.text('reviewed text'));
    await tester.pump();
    await tester.runAsync(() => db.database.customStatement("UPDATE messages SET text = 'unseen edit' WHERE id = 1"));
    release.complete();
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.text('reviewed text'), findsOneWidget);
    await tester.tap(find.text('Restore selected'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm restore'));
    await tester.pump();
    expect(find.text('Restoring messages…'), findsOneWidget);
    await pumpRecoveryUntil(
      tester,
      () =>
          find.textContaining('Restore could not complete.').evaluate().isNotEmpty ||
          find.textContaining('Selected associations restored.').evaluate().isNotEmpty,
    );
    expect(find.textContaining('Restore could not complete.'), findsOneWidget);
    expect(find.textContaining('review is stale'), findsOneWidget);
    expect(find.text('Restoring messages…'), findsNothing);
    final rows = await tester.runAsync(() => db.select('SELECT chat_id FROM messages'));
    expect(rows!.single['chat_id'], isNull);
  });
  testWidgets('complete totals and page selection retain the same review authority', (tester) async {
    final dir = Directory.systemTemp.createTempSync('restore-pages');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = Db.memory();
    addTearDown(db.close);
    await tester.runAsync(() async {
      await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      for (var id = 1; id <= 105; id++) {
        await seedMessage(db, id, {'apple_chat_guid': 'shown', 'text': 'page row $id'});
      }
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HistoryRecoveryPreviewEntry(chatGuid: 'shown', db: db, backupDirectory: dir),
        ),
      ),
    );
    await tester.tap(find.text('Review missing history'));
    await tester.pumpAndSettle();
    expect(find.textContaining('105 possible restores'), findsOneWidget);
    await tester.tap(find.text('page row 1'));
    await tester.pump();
    await tester.tap(find.text('Next page'));
    await tester.pumpAndSettle();
    expect(find.text('Selected for review: 1'), findsOneWidget);
    expect(find.text('page row 101'), findsOneWidget);
    await tester.tap(find.text('page row 101'));
    await tester.pump();
    await tester.tap(find.text('Previous page'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<CheckboxListTile>(find.ancestor(of: find.text('page row 1'), matching: find.byType(CheckboxListTile)))
          .value,
      true,
    );
    expect(find.text('Selected for review: 2'), findsOneWidget);
    await tester.runAsync(() => db.database.customStatement("UPDATE messages SET text = 'changed' WHERE id = 105"));
    await tester.tap(find.text('Next page'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Preview unavailable.'), findsOneWidget);
    expect(find.textContaining('Review is stale'), findsOneWidget);
    final rows = await tester.runAsync(() => db.select('SELECT chat_id FROM messages WHERE id IN (1, 101)'));
    expect(rows!.every((r) => r['chat_id'] == null), true);
  });
  testWidgets('bulk page selection explains the cap and preserves choices across pages', (tester) async {
    final dir = Directory.systemTemp.createTempSync('bulk-restore-cap');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = Db.memory();
    addTearDown(db.close);
    await tester.runAsync(() async {
      await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      for (var id = 1; id <= 102; id++) {
        await seedMessage(db, id, {'apple_chat_guid': 'shown', 'text': 'candidate $id'});
      }
    });
    await tester.pumpWidget(
      MaterialApp(
        home: HistoryRecoveryReviewPage.bulk(db: db, backupDirectory: dir),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    expect(find.text('Page 2 of 2'), findsOneWidget);
    await tester.tap(find.text('candidate 101'));
    await tester.pump();
    await tester.tap(find.byTooltip('Previous page'));
    await tester.pumpAndSettle();
    final selectPage = find.text('Select this page');
    expect(
      tester.widget<TextButton>(find.ancestor(of: selectPage, matching: find.byType(TextButton))).onPressed,
      isNull,
    );
    expect(find.textContaining('Only 99 slots left'), findsOneWidget);
    expect(find.text('1 selected'), findsOneWidget);
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('candidate 101'));
    await tester.pump();
    await tester.tap(find.byTooltip('Previous page'));
    await tester.pumpAndSettle();
    await tester.tap(selectPage);
    await tester.pump();
    expect(find.text('100 selected'), findsOneWidget);
    await tester.tap(find.text('Deselect this page'));
    await tester.pump();
    expect(find.text('0 selected'), findsOneWidget);
    expect(dir.listSync(), isEmpty);
  });

  for (final skin in [Skins.Material, Skins.iOS]) {
    testWidgets('bulk $skin compacts only standalone links and opens full ordinary text', (tester) async {
      SettingsSvc.settings.skin.value = skin;
      final dir = Directory.systemTemp.createTempSync('restore-full-detail');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = Db.memory();
      addTearDown(db.close);
      final prefix = 'https://example.test/article?data=${'x' * 310}';
      final mixed = '$prefix followed by ordinary prose';
      final link = '$prefix#original';
      final ordinary = 'Ordinary message: ${'message body ' * 35}with an identifiable ending.';
      await tester.runAsync(() async {
        await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
        await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
        await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'text': mixed});
        await seedMessage(db, 2, {'apple_chat_guid': 'shown', 'text': link});
        await seedMessage(db, 3, {'apple_chat_guid': 'shown', 'text': ordinary});
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: HistoryRecoveryReviewPage.bulk(db: db, backupDirectory: dir),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('example.test'), findsOneWidget, reason: 'Only the actual standalone link is compacted');
      expect(find.byTooltip('View full link'), findsOneWidget);
      final viewMessage = find.byTooltip('View message');
      expect(viewMessage, findsNWidgets(2));
      expect(find.text(ordinary), findsNothing);
      expect(find.text(mixed), findsNothing);
      await tester.tap(viewMessage.first);
      await tester.pumpAndSettle();
      expect(find.text(mixed), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await tester.tap(viewMessage.last);
      await tester.pumpAndSettle();
      expect(find.text(ordinary), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
      expect(dir.listSync(), isEmpty);
    });

    testWidgets('bulk $skin opens original message after a whitespace-only prefix', (tester) async {
      SettingsSvc.settings.skin.value = skin;
      final dir = Directory.systemTemp.createTempSync('restore-leading-whitespace');
      final db = Db.file(File('${dir.path}/live.sqlite'));
      addTearDown(() async {
        await db.close();
        dir.deleteSync(recursive: true);
      });
      final prose = 'Indented message: ${'body ' * 60}with an identifiable ending.';
      final whitespace = '${' ' * 256}\n\t\u00a0';
      final original = '$whitespace$prose';
      await tester.runAsync(() async {
        await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
        await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
        await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'text': original});
        await seedMessage(db, 2, {'apple_chat_guid': 'shown', 'text': whitespace});
      });
      await tester.pumpWidget(
        MaterialApp(
          home: HistoryRecoveryReviewPage.bulk(db: db, backupDirectory: Directory('${dir.path}/backups')),
        ),
      );
      final textless = find.text('Message without text (local #2)');
      await pumpRecoveryUntil(tester, () => textless.evaluate().isNotEmpty);
      final detail = find.byTooltip('View message');
      expect(detail, findsOneWidget, reason: 'Only the row with prose has a detail action');
      expect(find.text(prose.substring(0, 256)), findsOneWidget);
      expect(find.text('Message without text (local #1)'), findsNothing);
      expect(find.text(original), findsNothing);
      await tester.tap(detail);
      await pumpRecoveryUntil(tester, () => find.text(original).evaluate().isNotEmpty);
      expect(find.text('Original message'), findsOneWidget);
      expect(tester.widget<SelectableText>(find.byType(SelectableText)).data, original);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('bulk $skin refuses an edited link with the same excerpt', (tester) async {
      SettingsSvc.settings.skin.value = skin;
      final dir = Directory.systemTemp.createTempSync('restore-stale-detail');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = Db.memory();
      addTearDown(db.close);
      final prefix = 'https://example.test/article?data=${'x' * 310}';
      final link = '$prefix#original';
      await tester.runAsync(() async {
        await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
        await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
        await seedMessage(db, 2, {'apple_chat_guid': 'shown', 'text': link});
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: HistoryRecoveryReviewPage.bulk(db: db, backupDirectory: dir),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => db.database.customStatement('UPDATE messages SET text = ? WHERE id = 2', ['$prefix#edited']),
      );
      await tester.tap(find.byTooltip('View full link'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Rescan to update the review'), findsOneWidget);
      expect(find.text('$prefix#edited'), findsNothing);
      expect(find.text(link), findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
      expect(dir.listSync(), isEmpty);
    });
  }

  testWidgets('bulk restore failure stays visible above system padding while scrolled', (tester) async {
    tester.view.physicalSize = const Size(393, 450);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(bottom: 34);
    tester.view.viewPadding = tester.view.padding;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('restore-scrolled-failure');
    final db = Db.file(File('${dir.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      dir.deleteSync(recursive: true);
    });
    await tester.runAsync(() async {
      await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      for (var id = 1; id <= 20; id++) {
        await seedMessage(db, id, {'apple_chat_guid': 'shown', 'text': 'history $id'});
      }
    });
    await tester.pumpWidget(
      MaterialApp(
        home: HistoryRecoveryReviewPage.bulk(db: db, backupDirectory: Directory('${dir.path}/backups')),
      ),
    );
    await pumpRecoveryUntil(tester, () => find.text('history 1').evaluate().isNotEmpty);
    await tester.tap(find.text('Select this page'));
    await tester.pump();
    await tester.dragUntilVisible(find.text('history 20'), find.byType(ListView), const Offset(0, -180));
    await tester.pumpAndSettle();
    expect(find.text('history 1').hitTestable(), findsNothing);
    await tester.runAsync(() => db.database.customStatement("UPDATE messages SET text = 'changed' WHERE id = 20"));
    await tester.tap(find.text('Restore selected'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm restore'));
    await tester.pump();
    expect(find.text('Restoring messages…'), findsOneWidget);
    await pumpRecoveryUntil(tester, () => find.text('Restoring messages…').evaluate().isEmpty);
    final failure = find.textContaining('Restore could not complete.');
    expect(failure.hitTestable(), findsOneWidget);
    expect(tester.getBottomLeft(failure).dy, lessThan(416));
    expect(find.text('history 1').hitTestable(), findsNothing);
    final rows = await tester.runAsync(() => db.select('SELECT chat_id FROM messages WHERE chat_id IS NOT NULL'));
    expect(rows, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('confirmed restore blocks dismissal until commit and refresh finish', (tester) async {
    final dir = Directory.systemTemp.createTempSync('restore-ui');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = Db.memory();
    addTearDown(db.close);
    final held = _HeldRecoveryDb(db);
    await tester.runAsync(() async {
      await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'text': 'selected history'});
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HistoryRecoveryPreviewEntry(chatGuid: 'shown', db: held, backupDirectory: dir),
        ),
      ),
    );
    await tester.tap(find.text('Review missing history'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('selected history'));
    await tester.pump();
    expect(find.text('Restore selected'), findsOneWidget);
    await tester.tap(find.text('Restore selected'));
    await tester.pumpAndSettle();
    expect(find.text('Confirm restore'), findsOneWidget);
    final progress = find.text('Restoring messages…');
    expect(progress, findsNothing);
    expect(held.backupStarted.isCompleted, isFalse);
    var rows = await tester.runAsync(() => db.select('SELECT chat_id FROM messages'));
    expect(rows!.single['chat_id'], isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(progress, findsNothing);
    expect(held.backupStarted.isCompleted, isFalse);
    await tester.tap(find.text('Restore selected'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm restore'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(progress, findsOneWidget);
    expect(tester.widget<CircularProgressIndicator>(find.byType(CircularProgressIndicator)).value, isNull);
    await tester.tapAt(const Offset(10, 100));
    await tester.pump();
    expect(progress, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(progress, findsOneWidget);

    Future<void> waitFor(Completer<void> started) async {
      final clock = Stopwatch()..start();
      while (!started.isCompleted) {
        expect(clock.elapsed, lessThan(const Duration(seconds: 30)));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
        await tester.pump();
      }
    }

    await waitFor(held.backupStarted);
    rows = await tester.runAsync(() => db.select('SELECT chat_id FROM messages'));
    expect(rows!.single['chat_id'], isNull);
    held.finishBackup.complete();
    await waitFor(held.refreshStarted);
    rows = await tester.runAsync(() => db.select('SELECT chat_id FROM messages'));
    expect(rows!.single['chat_id'], 10);
    expect(progress, findsOneWidget);
    held.finishRefresh.complete();
    await pumpRecoveryUntil(
      tester,
      () =>
          find.textContaining('Restore could not complete.').evaluate().isNotEmpty ||
          find.textContaining('Selected associations restored.').evaluate().isNotEmpty,
    );
    rows = await tester.runAsync(() => db.select('SELECT chat_id FROM messages'));
    expect(rows!.single['chat_id'], 10);
    expect(find.textContaining('Conversation history refreshed.'), findsOneWidget);
    expect(progress, findsNothing);
  });
  testWidgets('details entry opens read-only review; no preselection or apply; refresh clears selection', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('restore-ui');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = Db.memory();
    addTearDown(db.close);
    await tester.runAsync(() async {
      await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'text': 'Recognizable history'});
      await seedMessage(db, 2, {'apple_chat_guid': 'shown', 'date_deleted_us': 1});
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HistoryRecoveryPreviewEntry(chatGuid: 'shown', db: db, backupDirectory: dir),
        ),
      ),
    );
    expect(find.text('Review missing history'), findsOneWidget);
    await tester.tap(find.text('Review missing history'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('1 possible restore'), findsOneWidget);
    expect(find.textContaining('may have been intentionally deleted'), findsOneWidget);
    expect(find.text('Recognizable history'), findsOneWidget);
    expect(find.text('Selected for review: 0'), findsOneWidget);
    final checks = tester.widgetList<CheckboxListTile>(find.byType(CheckboxListTile)).toList();
    expect(checks.length, 1);
    expect(checks.single.onChanged, isNotNull);
    await tester.tap(find.text('Recognizable history'));
    await tester.pump();
    expect(find.text('Selected for review: 1'), findsOneWidget);
    expect(find.text('Restore'), findsNothing);
    await tester.tap(find.byTooltip('Rescan (clears selection)'));
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
    expect(find.text('Selected for review: 0'), findsOneWidget);
    final rows = await tester.runAsync(() => db.select('SELECT chat_id, date_deleted_us FROM messages ORDER BY id'));
    expect(rows!.first['chat_id'], isNull);
    expect(rows.last['date_deleted_us'], 1);
  });
}
