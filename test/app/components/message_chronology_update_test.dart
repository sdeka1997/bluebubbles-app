import 'dart:io';

// Native window chrome is not available in flutter_tester.
// ignore: depend_on_referenced_packages
import 'package:bitsdojo_window_platform_interface/bitsdojo_window_platform_interface.dart';
import 'package:bluebubbles/app/layouts/conversation_view/pages/messages_view.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/message_holder.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_theme_actions.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';
import '../../database/sqlite/history_recovery_preview_test.dart' show seedMessage;

class _Preferences extends SharedPreferencesThemeActions {
  _Preferences(super.service);
  @override
  String? getSelectedLightTheme() => null;
  @override
  String? getSelectedDarkTheme() => null;
}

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

class _Controller extends ConversationViewController {
  _Controller(super.chat);
  @override
  // Native keyboard subscriptions are not part of this fixture.
  // ignore: must_call_super
  void onInit() {}
  @override
  // Paired with onInit: no native subscriptions were initialized.
  // ignore: must_call_super
  void onClose() {}
}

void main() {
  final original = BitsdojoWindowPlatform.instance;
  setUpAll(() => BitsdojoWindowPlatform.instance = _WindowPlatform());
  tearDownAll(() => BitsdojoWindowPlatform.instance = original);

  for (final scenario in [
    'oldest moves newest',
    'newest moves oldest',
    'shared GUID promotion',
    'retired batch tags',
    'oldest clears expanded header',
    'oldest clears compact header',
    'oldest clears extra-tall header',
    'short history keeps header gap with keyboard',
    'long history stays lazy with keyboard',
  ]) {
    testWidgets('$scenario follows finalized chronology without remounting its holder', (tester) async {
      final layoutCase = scenario.contains('history ');
      final longLayout = scenario.startsWith('long history');
      final withHeader = scenario.startsWith('oldest clears') || layoutCase;
      if (layoutCase) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(800, 1000);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetViewInsets);
      }
      Get.testMode = true;
      isIsolateOverride = true;
      final dir = Directory.systemTemp.createTempSync('timeline-chronology-');
      final db = Db.memory();
      MessagingStore.use(MessagingStore(db));
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      final prefs = SharedPreferencesService();
      prefs.theme = _Preferences(prefs);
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
        for (var i = 1; i <= (longLayout ? 1000 : (scenario.startsWith('oldest clears') ? 20 : 3)); i++) {
          await seedMessage(db, i, {
            'apple_chat_guid': 'shown',
            'text': 'chronology fixture $i',
            'is_from_me': 1,
            'has_dd_results': 0,
            if (layoutCase) 'service': 'iMessage',
            if (layoutCase) 'chat_id': 10,
            'date_created_us': i * 100000000,
            'sort_at_us': i * 100000000,
          });
        }
      });
      final chat = Chat(guid: 'shown', chatIdentifier: 'Fixture conversation', style: 43)..id = 10;
      final state = ChatState(chat);
      ChatsSvc.chatStates[chat.guid] = state;
      final controller = _Controller(chat);
      Get.put<ConversationViewController>(controller, tag: chat.guid);
      final service = registerMessagesSvc(MessagesService(chat.guid)..chat = chat);
      await tester.runAsync(() => service.loadOlderPage(limit: longLayout ? 1000 : 25));
      service.messagesLoaded = true;
      final viewKey = GlobalKey<MessagesViewState>();
      final headerHeight = scenario.contains('compact') ? 56.0 : (scenario.contains('extra-tall') ? 240.0 : 180.0);
      Finder row(String guid) => find.byWidgetPredicate((w) => w is MessageHolder && w.message.guid == guid);
      try {
        await tester.pumpWidget(
          GetMaterialApp(
            theme: ThemesService.whiteLightTheme,
            home: Scaffold(
              extendBodyBehindAppBar: withHeader,
              appBar: withHeader
                  ? PreferredSize(
                      preferredSize: Size.fromHeight(headerHeight),
                      child: Container(key: const ValueKey('fixture-expanded-header'), height: headerHeight),
                    )
                  : null,
              body: ChatStateScope(
                chatState: state,
                child: Column(children: [
                  Expanded(child: MessagesView(key: viewKey, controller: controller, customService: service)),
                  if (layoutCase) const SizedBox(key: ValueKey('fixture-composer'), height: 64),
                ]),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        if (layoutCase) {
          final position = controller.scrollController.position;
          final header = find.byKey(const ValueKey('fixture-expanded-header'));
          final composer = find.byKey(const ValueKey('fixture-composer'));
          if (!longLayout) {
            final retained = tester.element(row('m1'));
            double labelGap() => tester.getTopLeft(find.text('iMessage')).dy - tester.getBottomLeft(header).dy;
            // Match the existing message-to-date-separator spacing requested by the user.
            expect(labelGap(), closeTo(14, 0.01));
            expect(tester.getBottomLeft(row('m3')).dy, lessThan(tester.getTopLeft(composer).dy));
            tester.view.viewInsets = const FakeViewPadding(bottom: 720);
            await tester.pumpAndSettle();
            controller.scrollController.jumpTo(controller.scrollController.position.maxScrollExtent);
            await tester.pumpAndSettle();
            expect(labelGap(), closeTo(14, 0.01));
            expect(tester.element(row('m1')), same(retained));
            tester.view.viewInsets = const FakeViewPadding();
            await tester.pumpAndSettle();
            expect(labelGap(), closeTo(14, 0.01));
            expect(tester.element(row('m1')), same(retained));
            expect(controller.scrollController.position, same(position));
            expect(tester.getBottomLeft(row('m3')).dy, lessThan(tester.getTopLeft(composer).dy));
          } else {
            expect(service.struct.messages, hasLength(1000));
            final retained = tester.element(row('m1000'));
            expect(find.byType(MessageHolder).evaluate().length, lessThan(100),
                reason: 'a bounded viewport must not eagerly build the 1000-message history');
            expect(position.maxScrollExtent, greaterThan(0));
            tester.view.viewInsets = const FakeViewPadding(bottom: 300);
            await tester.pumpAndSettle();
            expect(tester.element(row('m1000')), same(retained));
            expect(controller.scrollController.position, same(position));
            expect(controller.scrollController.offset, 0);
            tester.view.viewInsets = const FakeViewPadding();
            await tester.pumpAndSettle();
            expect(tester.element(row('m1000')), same(retained));
            expect(controller.scrollController.position, same(position));
            expect(controller.scrollController.offset, 0);
            expect(find.byType(MessageHolder).evaluate().length, lessThan(100));
            controller.scrollController.jumpTo(150);
            await tester.pumpAndSettle();
            tester.view.viewInsets = const FakeViewPadding(bottom: 300);
            await tester.pumpAndSettle();
            expect(controller.scrollController.position, same(position));
            expect(controller.scrollController.offset, 150);
            tester.view.viewInsets = const FakeViewPadding();
            await tester.pumpAndSettle();
            expect(controller.scrollController.position, same(position));
            expect(controller.scrollController.offset, 150);
          }
          expect(tester.takeException(), isNull);
          return;
        }
        if (scenario.startsWith('oldest clears')) {
          for (var pass = 0; pass < 3; pass++) {
            controller.scrollController.jumpTo(controller.scrollController.position.maxScrollExtent);
            await tester.pumpAndSettle();
          }
          expect(row('m1'), findsOneWidget);
          final headerBottom = tester.getBottomLeft(find.byKey(const ValueKey('fixture-expanded-header'))).dy;
          expect(tester.getTopLeft(row('m1')).dy, greaterThanOrEqualTo(headerBottom),
            reason: 'At the oldest scroll boundary the first row must clear the actual overlaid header');
          return;
        }
        if (scenario == 'retired batch tags') {
          for (var i = 1; i <= 3; i++) {
            final message = service.struct.getMessage('m$i')!;
            message.metadata = {
              'attachmentBatch': {'id': 'retired-local-tag', 'index': i - 1, 'count': 3},
            };
            await tester.runAsync(() => MessagingStore.current.replaceMessage(message.guid, message));
            viewKey.currentState!.handleUpdatedMessage(message);
          }
          await tester.pumpAndSettle();
          expect(
            find.byType(MessageHolder),
            findsNWidgets(3),
            reason: 'local batch tags must never hide distinct server message rows',
          );
          return;
        }
        final movesOlder = scenario == 'newest moves oldest';
        final guid = movesOlder ? 'm3' : 'm1';
        final otherGuid = movesOlder ? 'm1' : 'm3';
        final promoted = scenario == 'shared GUID promotion';
        final finalGuid = promoted ? 'accepted-row' : guid;
        expect(row(guid), findsOneWidget);
        final retainedElement = tester.element(row(guid));
        final changed = service.struct.getMessage(guid)!;
        // Match the real pipeline: the model may already be mutated before the UI callback.
        changed.dateCreated = DateTime.fromMicrosecondsSinceEpoch(movesOlder ? 50000000 : 400000000);
        if (promoted) {
          service.updateMessage(
            Message(guid: finalGuid, dateCreated: changed.dateCreated, isFromMe: true),
            oldGuid: guid,
          );
        } else {
          service.updateMessage(changed);
        }
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final y = tester.getTopLeft(row(finalGuid)).dy;
        final otherY = tester.getTopLeft(row(otherGuid)).dy;
        expect(
          y,
          movesOlder ? lessThan(otherY) : greaterThan(otherY),
          reason: 'the live list must apply its existing comparator after accepted chronology changes',
        );
        expect(tester.element(row(finalGuid)), same(retainedElement));
        expect(find.byType(MessageHolder), findsNWidgets(3));
      } finally {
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
