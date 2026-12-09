import '../support/recovery_completion.dart';
import 'package:bluebubbles/app/layouts/settings/widgets/layout/settings_section.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/tile/cupertino_conversation_tile.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/tile/conversation_tile.dart';
import 'package:bluebubbles/app/layouts/conversation_list/pages/conversation_list.dart';
import 'package:bluebubbles/app/layouts/conversation_view/pages/messages_view.dart';
import 'package:bluebubbles/env.dart';
import 'dart:io';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_theme_actions.dart';

import 'package:bluebubbles/helpers/types/constants.dart';
// Native window chrome is unavailable in flutter_tester.
// ignore: depend_on_referenced_packages
import 'package:bitsdojo_window_platform_interface/bitsdojo_window_platform_interface.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/header/cupertino_header.dart';

import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/services.dart';
import '../database/sqlite/history_recovery_preview_test.dart' show seedMessage;

import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator, CupertinoListTile, CupertinoThemeData;
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

// Native preference storage excluded; default theme selection only.
class _ThemePreferences extends SharedPreferencesThemeActions {
  _ThemePreferences(super.service);
  @override
  String? getSelectedLightTheme() => null;
  @override
  String? getSelectedDarkTheme() => null;
}

// Host-only network boundary: there is no remote history beyond the SQLite fixture.
class _Chats extends ChatsService {
  @override
  Future<List<dynamic>> getMessages(
    String guid, {
    bool withAttachment = true,
    bool withHandle = true,
    int offset = 0,
    int limit = 25,
    String sort = 'DESC',
    int? after,
    int? before,
  }) async => [];
}

class _WindowPlatform extends BitsdojoWindowPlatform {
  @override
  DesktopWindow get appWindow => _Window();
}

class _Window implements DesktopWindow {
  @override
  double get titleBarHeight => 0;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Exclude unrelated native keyboard subscriptions, not header build or capture.
class _Controller extends ConversationViewController {
  _Controller(super.chat);
  @override
  // Header-only fixture: deliberately exclude native keyboard initialization.
  // ignore: must_call_super
  void onInit() {}
  @override
  // Paired with the empty onInit: native subscriptions were never initialized.
  // ignore: must_call_super
  void onClose() {}
}

void main() {
  final original = BitsdojoWindowPlatform.instance;
  setUpAll(() => BitsdojoWindowPlatform.instance = _WindowPlatform());
  tearDownAll(() => BitsdojoWindowPlatform.instance = original);
  for (final leaveDuringApply in [false, true]) {
    testWidgets('Cupertino title to Details real restore (leave during apply: $leaveDuringApply)', (tester) async {
      Get.testMode = true;
      isIsolateOverride = true;
      final dir = Directory.systemTemp.createTempSync('header-recovery-');
      final db = Db.memory();
      MessagingStore.use(MessagingStore(db));
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      final prefs = SharedPreferencesService();
      prefs.theme = _ThemePreferences(prefs);
      GetIt.I.registerSingleton<SharedPreferencesService>(prefs);
      SettingsSvc.settings.skin.value = Skins.iOS;
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
      GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
      GetIt.I.registerSingleton<ChatsService>(_Chats());
      GetIt.I.registerSingleton<ThemesService>(ThemesService());
      GetIt.I.registerSingleton<NavigatorService>(NavigatorService());
      GetIt.I.registerSingleton<HandleService>(HandleService());
      GetIt.I.registerSingleton<OutgoingMessageHandler>(OutgoingMessageHandler());
      GetIt.I.registerSingleton<EventDispatcher>(EventDispatcher());
      await tester.runAsync(() async {
        await db.database.customStatement(
          "INSERT INTO chats (id, guid, chat_identifier) VALUES (10, 'shown', 'Fixture conversation')",
        );
        await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
        await seedMessage(db, 100, {
          'apple_chat_guid': 'shown',
          'text': 'older recovered history',
          'is_from_me': 1,
          'has_dd_results': 0,
          'date_created_us': 1000000,
          'sort_at_us': 1000000,
        });
        await seedMessage(db, 1, {
          'apple_chat_guid': 'shown',
          'text': 'selected history',
          'is_from_me': 1,
          'has_dd_results': 0,
          'date_created_us': 200000000,
          'sort_at_us': 200000000,
        });
      });
      await tester.runAsync(() async {
        for (var i = 2; i < 62; i++) {
          await seedMessage(db, i, {
            'chat_id': 10,
            'apple_chat_guid': 'shown',
            'text': 'existing $i',
            'is_from_me': 1,
            'has_dd_results': 0,
            'date_created_us': 1000000 + i * 1000000,
            'sort_at_us': 1000000 + i * 1000000,
          });
        }
      });
      final chat = Chat(guid: 'shown', chatIdentifier: 'Fixture conversation', style: 43)..id = 10;
      final state = ChatState(Chat(guid: 'shown', chatIdentifier: 'Fixture conversation', style: 43));
      ChatsSvc.chatStates[chat.guid] = state;
      final controller = _Controller(chat);
      Get.put<ConversationViewController>(controller, tag: chat.guid);
      final service = registerMessagesSvc(MessagesService(chat.guid)..chat = chat);
      await tester.runAsync(() => service.loadOlderPage());
      service.messagesLoaded = true;
      controller.textController.text = 'retained draft';
      try {
        await tester.pumpWidget(
          GetMaterialApp(
            theme: leaveDuringApply
                ? ThemesService.whiteLightTheme.copyWith(
                    colorScheme: const ColorScheme.dark(surface: Colors.black),
                    scaffoldBackgroundColor: Colors.black,
                    cupertinoOverrideTheme: const CupertinoThemeData(brightness: Brightness.light),
                  )
                : ThemesService.whiteLightTheme,
            home: Scaffold(
              body: ChatStateScope(
                chatState: state,
                child: Column(
                  children: [
                    SizedBox(height: 110, child: CupertinoHeader(controller: controller)),
                    Expanded(
                      child: MessagesView(controller: controller, customService: service),
                    ),
                    CupertinoConversationTile(
                      parentController: ConversationTileController(
                        chatState: state,
                        listController: ConversationListController(showArchivedChats: false, showUnknownSenders: false),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tapAt(tester.getCenter(find.byType(CupertinoHeader)));
        controller.selected.add(service.struct.messages.first);
        final selectedMessage = controller.selected.single;
        final scrollOwner = controller.scrollController;
        final messageOwner = service.owner;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Details'), findsWidgets);
        expect(find.text('0 OTHER MEMBERS'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('Review missing history'),
          250,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Review missing history'));
        await tester.pumpAndSettle();
        final section = find.ancestor(of: find.text('Review missing history'), matching: find.byType(SettingsSection));
        expect(section, findsOneWidget);
        expect(find.descendant(of: section, matching: find.text('Sync Messages')), findsOneWidget);
        await tester.tap(find.text('Review missing history'));
        await tester.pumpAndSettle();
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
        expect(find.text('existing 2'), findsNothing);
        expect(find.text('Next page'), findsNothing);
        expect(tester.widget<Text>(find.text('selected history')).maxLines, greaterThan(1));
        final label = find.text('selected history');
        final rowContext = tester.element(label);
        final surface = Theme.of(rowContext).scaffoldBackgroundColor;
        final titleColor = tester.renderObject<RenderParagraph>(label).text.style!.color!;
        final subtitle = tester
            .widget<CupertinoListTile>(find.ancestor(of: label, matching: find.byType(CupertinoListTile)))
            .subtitle!;
        final dateColor = tester.renderObject<RenderParagraph>(find.byWidget(subtitle)).text.style!.color!;
        double contrast(Color color) {
          final a = Color.alphaBlend(color, surface).computeLuminance();
          final b = surface.computeLuminance();
          return a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05);
        }

        expect(contrast(titleColor), greaterThanOrEqualTo(4.5), reason: 'message excerpt must be readable');
        expect(contrast(dateColor), greaterThanOrEqualTo(4.5), reason: 'message date must be readable');
        await tester.tap(find.text('selected history'));
        await tester.scrollUntilVisible(
          find.text('older recovered history'),
          500,
          scrollable: find.byType(Scrollable).last,
          maxScrolls: 50,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('older recovered history'));
        await tester.pump();
        await tester.tap(find.text('Restore selected'));
        await tester.pumpAndSettle();
        final previewContext = tester.element(find.text('Missing history preview'));
        final navigator = Navigator.of(previewContext);
        final previewRoute = ModalRoute.of(previewContext)!;
        await tester.tap(find.text('Confirm restore'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        final progress = find.text('Restoring messages…', skipOffstage: false);
        expect(progress, findsOneWidget);
        expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
        final progressRoute = ModalRoute.of(tester.element(progress))!;
        await tester.binding.handlePopRoute();
        await tester.pump();
        expect(progress, findsOneWidget);
        if (leaveDuringApply) {
          // User Back is now blocked. Simulate external removal of the review
          // route to retain coverage of committed refresh after its disposal.
          navigator.removeRoute(previewRoute);
          navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('New route'))));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
        }
        await pumpRecoveryUntil(
          tester,
          () => leaveDuringApply
              ? !progressRoute.isActive &&
                    service.struct.getMessage('m1') != null &&
                    state.latestMessage.value?.guid == 'm1'
              : find.textContaining('Selected associations restored.').evaluate().isNotEmpty ||
                    find.textContaining('Restore could not complete.').evaluate().isNotEmpty,
        );
        expect(progress, findsNothing);
        if (leaveDuringApply) {
          expect(find.text('Missing history preview', skipOffstage: false), findsNothing);
          expect(find.text('New route'), findsOneWidget);
          navigator.pop();
          await tester.pumpAndSettle();
        } else {
          expect(find.textContaining('Conversation history refreshed.'), findsOneWidget);
        }
        expect(service.struct.getMessage('m1'), isNotNull);
        expect(state.latestMessage.value?.guid, 'm1');
        expect(state.latestMessage.value?.isSent, isNull);
        if (!leaveDuringApply) {
          Navigator.of(tester.element(find.text('Missing history preview'))).pop();
          await tester.pumpAndSettle();
        }
        Navigator.of(tester.element(find.text('Details').first)).pop();
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: find.byType(MessagesView), matching: find.text('selected history', findRichText: true)),
          findsWidgets,
        );
        expect(
          find.descendant(
            of: find.byType(CupertinoConversationTile),
            matching: find.textContaining('selected history', findRichText: true),
          ),
          findsWidgets,
        );
        expect(service.struct.getMessage('m100'), isNull);
        var jumped = false;
        tester.state<MessagesViewState>(find.byType(MessagesView)).jumpToMessage('m100').then((_) => jumped = true);
        for (var i = 0; i < 80 && !jumped; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump(const Duration(milliseconds: 100));
        }
        await tester.pumpAndSettle();
        expect(jumped, true);
        expect(service.struct.getMessage('m100'), isNotNull);
        expect(
          find.descendant(
            of: find.byType(MessagesView),
            matching: find.text('older recovered history', findRichText: true),
          ),
          findsWidgets,
        );
        expect(controller.textController.text, 'retained draft');
        expect(controller.selected.single, same(selectedMessage));
        expect(controller.scrollController, same(scrollOwner));
        expect(service.owner, same(messageOwner));
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox());
      } finally {
        // Dispose the real route tree while its GetIt dependencies still exist.
        await tester.pumpWidget(const SizedBox());
        state.dispose();
        controller.textController.dispose();
        controller.subjectTextController.dispose();
        controller.focusNode.dispose();
        controller.subjectFocusNode.dispose();
        controller.scrollController.dispose();
        controller.emojiScrollController.dispose();
        Get.reset();
        EventDispatcherSvc.close();
        isIsolateOverride = false;
        MessagingStore.use(null);
        await tester.runAsync(() async {
          await db.close();
          await GetIt.I.reset();
          dir.deleteSync(recursive: true);
        });
      }
    });
  }
}
