import 'package:bluebubbles/app/layouts/conversation_list/pages/conversation_list.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/tile/conversation_tile.dart' as tiles;
import 'package:bluebubbles/app/layouts/conversation_list/widgets/tile/pinned_conversation_tile.dart' as pinned;
import 'dart:async';
import 'dart:io';

// Native desktop chrome is substituted at the platform edge only.
// ignore: depend_on_referenced_packages
import 'package:bitsdojo_window_platform_interface/bitsdojo_window_platform_interface.dart';
import 'package:bluebubbles/app/layouts/conversation_view/pages/messages_view.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_theme_actions.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _Preferences extends SharedPreferencesThemeActions {
  _Preferences(super.service);
  @override
  String? getSelectedLightTheme() => null;
  @override
  String? getSelectedDarkTheme() => null;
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
  // The fixture does not initialize the native keyboard integration.
  // ignore: must_call_super
  void onInit() {}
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

class _HeldService extends MessagesService {
  _HeldService(super.tag);
  final loads = <Completer<bool>>[];
  @override
  Future<bool> loadChunk(ConversationViewController controller, {int limit = 25}) {
    final result = Completer<bool>();
    loads.add(result);
    return result.future;
  }
}

void main() {
  final originalWindow = BitsdojoWindowPlatform.instance;
  setUpAll(() => BitsdojoWindowPlatform.instance = _WindowPlatform());
  tearDownAll(() => BitsdojoWindowPlatform.instance = originalWindow);
  storeTests((fixture) {
    late Directory directory;
    final controllers = <_Controller>[];
    setUp(() {
      Get.testMode = true;
      isIsolateOverride = true;
      directory = Directory.systemTemp.createTempSync('message-view-lifecycle-');
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = (Settings()..skin.value = Skins.iOS));
      final preferences = SharedPreferencesService();
      preferences.theme = _Preferences(preferences);
      GetIt.I.registerSingleton<SharedPreferencesService>(preferences);
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = directory);
      if (!GetIt.I.isRegistered<BaseLogger>()) GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
      GetIt.I.registerSingleton<ChatsService>(_Chats());
      GetIt.I.registerSingleton<ThemesService>(ThemesService());
      GetIt.I.registerSingleton<NavigatorService>(NavigatorService());
      GetIt.I.registerSingleton<HandleService>(HandleService());
      GetIt.I.registerSingleton<OutgoingMessageHandler>(OutgoingMessageHandler());
      GetIt.I.registerSingleton<EventDispatcher>(EventDispatcher());
    });
    tearDown(() async {
      for (final controller in controllers) {
        controller.onDelete();
      }
      controllers.clear();
      ChatsSvc.close();
      Get.reset();
      await GetIt.I.reset();
      isIsolateOverride = false;
      directory.deleteSync(recursive: true);
    });

    _Controller controller(Chat chat) {
      final result = _Controller(chat);
      controllers.add(result);
      return result;
    }

    Widget app(Chat chat, List<Widget> views) => GetMaterialApp(
      theme: ThemesService.whiteLightTheme,
      home: Scaffold(
        body: ChatStateScope(
          chatState: ChatsSvc.getOrCreateChatState(chat),
          child: Column(children: [for (final view in views) Expanded(child: view)]),
        ),
      ),
    );

    for (final isPinned in [false, true]) {
      testWidgets(
        '${isPinned ? 'pinned' : 'normal'} visible rows keep live state and rebind a cached controller after reset',
        (tester) async {
          final (chat, state, participant) = (await tester.runAsync(() async {
            final handle = await fixture().handle('row-$isPinned@example.invalid');
            final chat = await fixture().chat('SMS;-;row-$isPinned', handles: [handle]);
            final state = ChatsSvc.getOrCreateChatState(chat);
            await fixture().store.threadNameOf(chat);
            return (chat, state, HandleSvc.getOrCreateHandleState(handle));
          }))!;
          final list = ConversationListController(showArchivedChats: false, showUnknownSenders: false);
          addTearDown(() {
            list.iosScrollController.dispose();
            list.materialScrollController.dispose();
            list.samsungScrollController.dispose();
          });
          Widget row() => isPinned
              ? pinned.PinnedConversationTile(key: const ValueKey('row'), chat: chat, controller: list, avatarSize: 60)
              : tiles.ConversationTile(key: const ValueKey('row'), chat: chat, controller: list);
          Widget host(Widget row) => GetMaterialApp(
            theme: ThemesService.whiteLightTheme,
            home: Scaffold(
              body: Center(child: SizedBox(width: 400, child: row)),
            ),
          );
          final original = row();
          final tileController = isPinned
              ? (original as pinned.PinnedConversationTile).parentController
              : (original as tiles.ConversationTile).parentController;
          await tester.pumpWidget(host(original));
          ChatsSvc.reset();
          await tester.pump();
          participant.displayName.value = 'Visible participant';
          await tester.pump();
          expect(state.title.value, 'Visible participant');
          expect(participant.displayName.subject.length, 1);
          final replacement = (await tester.runAsync(() async {
            final state = ChatsSvc.getOrCreateChatState(chat);
            await fixture().store.threadNameOf(chat);
            return state;
          }))!;
          await tester.pumpWidget(host(row()));
          await tester.pump();
          expect(tileController.chatState, same(replacement));
          expect(participant.displayName.subject.length, 1);
          final previousTitle = state.title.value;
          participant.displayName.value = 'Replacement participant';
          await tester.pump();
          expect(replacement.title.value, 'Replacement participant');
          expect(state.title.value, previousTitle);
          ChatsSvc.reset();
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
          expect(participant.displayName.subject.length, 0);
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('search-style custom services release registry entries, message state and settings listeners', (
      tester,
    ) async {
      for (var i = 0; i < 3; i++) {
        final chat = (await tester.runAsync(() => fixture().chat('SMS;-;search-$i')))!;
        // Warm the real state lookup outside Flutter's fake clock.
        await tester.runAsync(() async {
          ChatsSvc.getOrCreateChatState(chat);
          await fixture().store.threadNameOf(chat);
        });
        final service = registerMessagesSvc(MessagesService(chat.guid)..messagesLoaded = true);
        final key = GlobalKey<MessagesViewState>();
        final subscriptions = SettingsSvc.settings.redactedMode.subject.length;
        await tester.pumpWidget(
          app(chat, [MessagesView(key: key, controller: controller(chat), customService: service)]),
        );
        await tester.pump();
        expect(service.owner, same(key.currentState));
        expect(SettingsSvc.settings.redactedMode.subject.length, subscriptions! + 1);
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        expect(maybeFindMessagesSvc(chat.guid), isNull);
        expect(service.owner, isNull);
        expect(service.messageStates, isEmpty);
        expect(SettingsSvc.settings.redactedMode.subject.length, subscriptions);
      }
    });

    testWidgets('closing during initial load releases the registered service and ignores late completion', (
      tester,
    ) async {
      final chat = (await tester.runAsync(() => fixture().chat('SMS;-;pending')))!;
      await tester.runAsync(() async {
        ChatsSvc.getOrCreateChatState(chat);
        await fixture().store.threadNameOf(chat);
      });
      final service = registerMessagesSvc(_HeldService(chat.guid)) as _HeldService;
      final key = GlobalKey<MessagesViewState>();
      await tester.pumpWidget(
        app(chat, [MessagesView(key: key, controller: controller(chat), customService: service)]),
      );
      expect(service.loads, hasLength(1));
      expect(service.owner, same(key.currentState));
      await tester.pumpWidget(const SizedBox());
      expect(maybeFindMessagesSvc(chat.guid), isNull);
      service.loads.single.complete(true);
      await tester.pump();
      expect(service.owner, isNull);
      expect(service.messageStates, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('an older pending loader cannot steal the newer view and Back restores its binding', (tester) async {
      final chat = (await tester.runAsync(() => fixture().chat('SMS;-;successor')))!;
      await tester.runAsync(() async {
        ChatsSvc.getOrCreateChatState(chat);
        await fixture().store.threadNameOf(chat);
      });
      final service = registerMessagesSvc(_HeldService(chat.guid)) as _HeldService;
      final first = GlobalKey<MessagesViewState>();
      final second = GlobalKey<MessagesViewState>();
      final a = MessagesView(key: first, controller: controller(chat), customService: service);
      final b = MessagesView(key: second, controller: controller(chat), customService: service);
      await tester.pumpWidget(app(chat, [a]));
      await tester.pumpWidget(app(chat, [a, b]));
      expect(service.loads, hasLength(2));
      service.loads[1].complete(true);
      await tester.pump();
      expect(service.owner, same(second.currentState));
      service.loads[0].complete(true);
      await tester.pump();
      expect(service.owner, same(second.currentState));
      await tester.pumpWidget(app(chat, [a]));
      await tester.pump();
      expect(service.owner, same(first.currentState));
      expect(service.newFunc, first.currentState!.handleNewMessage);
      expect(first.currentState!.handlersInitialized, isTrue);
      await tester.pumpWidget(const SizedBox());
      expect(maybeFindMessagesSvc(chat.guid), isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('borrowed composer handoff keeps the service until the full view closes', (tester) async {
      final chat = (await tester.runAsync(() => fixture().chat('SMS;-;handoff')))!;
      await tester.runAsync(() async {
        ChatsSvc.getOrCreateChatState(chat);
        await fixture().store.threadNameOf(chat);
      });
      final service = registerMessagesSvc(MessagesService(chat.guid)..messagesLoaded = true);
      final sharedController = controller(chat);
      await tester.pumpWidget(
        app(chat, [MessagesView(controller: sharedController, customService: service, keepServiceForTransfer: true)]),
      );
      await tester.pumpWidget(app(chat, []));
      expect(maybeFindMessagesSvc(chat.guid), same(service));
      expect(service.owner, isNull);
      await tester.pumpWidget(app(chat, [MessagesView(controller: sharedController, customService: service)]));
      expect(service.owner, isNotNull);
      await tester.pumpWidget(const SizedBox());
      expect(maybeFindMessagesSvc(chat.guid), isNull);
      expect(tester.takeException(), isNull);
    });
  });
}
