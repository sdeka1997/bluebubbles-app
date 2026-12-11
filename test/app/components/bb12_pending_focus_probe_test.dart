import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// The desktop window fake uses the plugin's platform interface.
// ignore: depend_on_referenced_packages
import 'package:bitsdojo_window_platform_interface/bitsdojo_window_platform_interface.dart';
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/message_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/misc/message_edit_field.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/actions/message_actions.dart' as actions;
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/details_menu_action.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/message_popup.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/message_popup_action_context.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/message_popup_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/handlers/keyboard_shortcut_handler.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/models/server_details.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_theme_actions.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:dio/dio.dart';
import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/gestures.dart'
    show kDoubleTapMinTime, kDoubleTapSlop, kDoubleTapTimeout, kLongPressTimeout, kPrimaryMouseButton,
        kSecondaryMouseButton, PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

const _guid = 'mounted-edit-fixture';
const _rich = '👋 李 @plain 李';
const _lee = 'lee@example.test';
const _first = 'first@example.test';
const _second = 'second@example.test';
const _reject = 'Synthetic edit rejected';
const _composerKey = ValueKey('fixture-composer');

final _editor = find.descendant(of: find.byType(MessageEditField), matching: find.byType(TextField));
final _composer = find.byKey(_composerKey);
const _otherInput = ValueKey('fixture-other-input');

class _Settings extends SettingsService {
  @override
  ServerDetails get serverDetails => const ServerDetails(
    macOSVersion: 15,
    macOSMinorVersion: 0,
    serverVersion: 'fixture',
    serverVersionCode: 300,
    privateApiEnabled: true,
  );
}

class _ThemePreferences extends SharedPreferencesThemeActions {
  _ThemePreferences(super.service);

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

class _HeldRequest {
  _HeldRequest(this.options, this.handler);

  final RequestOptions options;
  final RequestInterceptorHandler handler;

  Map<String, dynamic> get body => options.data as Map<String, dynamic>;

  void capability(int version) => handler.resolve(Response(
    requestOptions: options,
    statusCode: 200,
    data: {'data': {'editMentionsVersion': version}},
  ));

  void reject() => handler.resolve(
    Response(
      requestOptions: options,
      statusCode: 400,
      data: {
        'status': 400,
        'error': {'message': _reject},
      },
    ),
  );
}

class _RichRemovalAdapter implements HttpClientAdapter {
  final calls = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream, Future<void>? cancel) async {
    calls.add(options);
    if (stream != null) await stream.drain<void>();
    final code = switch (calls.length) { 1 => 200, 2 => 502, _ => 400 };
    if (code == 502) {
      HttpSvc.originOverride = 'https://other.trycloudflare.test';
      SettingsSvc.settings.guidAuthKey.value = 'other-fixture-auth';
    }
    return ResponseBody.fromString(
      jsonEncode({'status': code, if (code == 200) 'data': {'editMentionsVersion': 1}}),
      code,
      headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
    );
  }

  @override
  void close({bool force = false}) {}
}

class _CloseObserver extends NavigatorObserver {
  TransitionRoute<dynamic>? popup;
  Route<dynamic>? owner;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute == null || route is! TransitionRoute<dynamic>) return;
    popup = route;
    owner = previousRoute;
  }
}

class _RecordingFocusManager extends FocusManager {
  final listeners = <VoidCallback>{};

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    listeners.remove(listener);
  }
}

class _RecordingReactionSink extends OutgoingMessageHandler {
  final items = <OutgoingQueueItem>[];

  @override
  Future<void> queue(OutgoingQueueItem item) async {
    items.add(item);
  }
}

class _Harness {
  _Harness(this.chat, this.message, this.bubble, this.service, this.conversation, this.requests);

  final Chat chat;
  final Message message;
  final MessageState bubble;
  final MessagesService service;
  final ConversationViewController conversation;
  final List<_HeldRequest> requests;
  bool closed = false;

  MessagePart get lastPart => bubble.parts.last;

  static Future<_Harness> mount(
    WidgetTester tester,
    SqliteFixture store, {
    Skins skin = Skins.iOS,
    bool rich = false,
    bool widePopupTarget = false,
    bool enableProbe = false,
    HttpClientAdapter? adapter,
    OutgoingMessageHandler? outgoing,
    NavigatorObserver? observer,
  }) async {
    final settings = _Settings()..settings = Settings();
    settings.settings
      ..skin.value = skin
      ..guidAuthKey.value = 'fixture-auth'
      ..spellcheck.value = false
      ..enablePrivateAPI.value = true
      ..editLastSentMessageOnUpArrow.value = true
      ..alwaysShowAvatars.value = false
      ..enableQuickTapback.value = false;
    const wideSuffix = ' a substantially wider message bubble';
    final dir = Directory.systemTemp.createTempSync('mounted-edit-');
    final services = GetIt.I;
    services.registerSingleton<SettingsService>(settings);
    services.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
    services.registerSingleton<NavigatorService>(NavigatorService());
    services.registerSingleton<LifecycleService>(LifecycleService());
    services.registerSingleton<SocketService>(SocketService());
    services.registerSingleton<OutgoingMessageHandler>(outgoing ?? OutgoingMessageHandler());
    services.registerSingleton<ThemesService>(ThemesService());
    services.registerSingleton<ChatsService>(ChatsService());
    services.registerSingleton<HandleService>(HandleService());
    SpellCheckTextEditingController.debugSupportedOverride = false;
    final requests = <_HeldRequest>[];
    final dio = Dio();
    if (adapter == null) {
      dio.interceptors.add(InterceptorsWrapper(onRequest: (r, h) => requests.add(_HeldRequest(r, h))));
    } else {
      dio.httpClientAdapter = adapter;
    }
    final http = HttpService()
      ..originOverride = adapter == null ? 'https://mounted-edit.example.test' : 'https://original.trycloudflare.test'
      ..dio = dio;
    services.registerSingleton<HttpService>(http..message = MessageApi(http));
    addTearDown(() async {
      dio.close(force: true);
      SpellCheckTextEditingController.debugSupportedOverride = null;
      await services.unregister<HttpService>();
      await services.unregister<HandleService>();
      await services.unregister<ChatsService>();
      await services.unregister<ThemesService>();
      await services.unregister<NavigatorService>();
      await services.unregister<LifecycleService>();
      await services.unregister<SocketService>();
      await services.unregister<OutgoingMessageHandler>();
      await services.unregister<FilesystemService>();
      await services.unregister<SettingsService>();
      dir.deleteSync(recursive: true);
    });

    late Chat chat;
    late Message message;
    await tester.runAsync(() async {
      final lee = await store.handle(_lee);
      chat = await store.chat('iMessage;-;mounted-edit', handles: [lee], identifier: _lee);
      final text = rich ? 'other$_rich${widePopupTarget ? wideSuffix : ''}' : 'before';
      await store.message(
        _guid,
        chat,
        DateTime.now().millisecondsSinceEpoch,
        text: text,
        service: 'iMessage',
        appleChatGuid: chat.guid,
        edit: (m) => m.attributedBody = [
          AttributedBody(
            string: text,
            runs: rich
                ? [
                    Run(range: [0, 5], attributes: Attributes(messagePart: 0)),
                    Run(range: [5, 3], attributes: Attributes(messagePart: 4)),
                    Run(range: [8, 1], attributes: Attributes(messagePart: 4, mention: _first)),
                    Run(range: [9, 8 + (widePopupTarget ? wideSuffix.length : 0)], attributes: Attributes(messagePart: 4)),
                    Run(range: [17, 1], attributes: Attributes(messagePart: 4, mention: _second)),
                  ]
                : [Run(range: [0, text.length], attributes: Attributes(messagePart: 0))],
          ),
        ],
      );
      message = (await store.store.messageByGuid(_guid))!;
    });
    final bubble = MessageState(message)..buildMessageParts();
    final service = registerMessagesSvc(
      MessagesService(chat.guid)
        ..chat = chat
        ..updateFunc = (_, {oldGuid}) {},
    );
    service.struct.addMessages([message]);
    service.messageStates[_guid] = bubble;
    addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));

    // Reuse the production editor and key handler. A bare composer avoids
    // starting native keyboard visibility, typing and draft services.
    final conversation = ConversationViewController(chat)..debugEnableMentionEditProbe = enableProbe;
    final harness = _Harness(chat, message, bubble, service, conversation, requests);
    addTearDown(() {
      if (!harness.closed) conversation.onClose();
    });
    final keys = KeyboardShortcutHandler(
      controller: conversation,
      sendMessage: ({effect}) async => fail('Composer must not send while editing'),
      subjectTextController: conversation.subjectTextController,
      messageTextController: conversation.textController,
      isChatCreator: false,
    );
    await tester.pumpWidget(
      GetMaterialApp(
        navigatorObservers: [?observer],
        theme: ThemeData(extensions: const [
          BubbleText(bubbleText: TextStyle(fontSize: 15, color: Colors.black, fontWeight: FontWeight.normal)),
          BubbleColors(),
        ]),
        home: Scaffold(
          body: ChatStateScope(
            chatState: ChatState(chat),
            child: Column(
              children: [
                MessageHolder(cvController: conversation, message: message),
                Focus(
                  onKeyEvent: (_, event) => keys.handleKeyEvent(event),
                  child: TextField(
                    key: _composerKey,
                    controller: conversation.textController,
                    focusNode: conversation.focusNode,
                  ),
                ),
                if (observer != null)
                  TextField(
                    key: const ValueKey('subjectInput'),
                    controller: conversation.subjectTextController,
                    focusNode: conversation.subjectFocusNode,
                  ),
                const TextField(key: _otherInput),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    return harness;
  }

  // Use the production Edit action without opening a popup.
  void editAction(WidgetTester tester) {
    final context = tester.element(find.byType(MessageHolder));
    var popped = 0;
    actions.edit(MessagePopupActionContext(
      context: context,
      widthContext: context,
      cvController: conversation,
      messageState: bubble,
      message: message,
      part: lastPart,
      chat: chat,
      service: service,
      serverDetails: const MessagePopupServerDetails(
        minSierra: true,
        minBigSur: true,
        minSequoia: true,
        supportsOriginalDownload: true,
      ),
      action: DetailsMenuAction.Edit,
      popDetails: ({returnVal = true}) {
        popped++;
      },
      showSnack: (_, _, {type = SnackbarType.success}) => fail('Unexpected Edit action snack'),
      dmChat: null,
      isEmbeddedMedia: false,
    ));
    expect(popped, 1);
  }

  Future<void> tapSubmit(WidgetTester tester) => tester.tap(find.descendant(
    of: find.byType(MessageEditField),
    matching: find.byIcon(SettingsSvc.settings.skin.value == Skins.iOS
        ? CupertinoIcons.checkmark_alt_circle_fill
        : Icons.check_circle),
  ));

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    conversation.onClose();
    closed = true;
    await tester.pump();
    expect(tester.takeException(), isNull);
  }
}

// Pump bounded fake time: the Dio interceptor holds every request, so no
// socket or external service can be reached. Never settle a busy animation.
Future<void> _flush(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 20));
  await tester.pump();
}

Future<_Harness> _mountRealPopup(
  WidgetTester tester,
  SqliteFixture fixture,
  _CloseObserver nav, {
  bool widePopupTarget = false,
  OutgoingMessageHandler? outgoing,
}) async {
  final previousWindow = BitsdojoWindowPlatform.instance;
  BitsdojoWindowPlatform.instance = _WindowPlatform();
  final prefs = SharedPreferencesService();
  prefs.theme = _ThemePreferences(prefs);
  GetIt.I.registerSingleton<SharedPreferencesService>(prefs);
  addTearDown(() async {
    BitsdojoWindowPlatform.instance = previousWindow;
    await GetIt.I.unregister<SharedPreferencesService>();
  });
  return _Harness.mount(tester, fixture, rich: true, widePopupTarget: widePopupTarget, observer: nav, outgoing: outgoing);
}

Future<Finder> _openRealPopup(WidgetTester tester, _Harness h, _CloseObserver nav) async {
  final target = find.byWidgetPredicate((w) => w is MessagePopupHolder && identical(w.part, h.lastPart));
  await tester.tap(target, buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
  await tester.pumpAndSettle();
  final popup = find.byType(MessagePopup, skipOffstage: false);
  expect(popup, findsOneWidget);
  expect(nav.owner, isNotNull);
  expect(nav.popup, isNot(same(nav.owner)));
  expect(nav.popup?.isCurrent, isTrue);
  expect(h.conversation.showingOverlays, isTrue);
  return popup;
}

Future<void> _completeRealPopup(WidgetTester tester, _CloseObserver nav) async {
  var completed = false;
  nav.popup!.completed.then((_) => completed = true);
  await tester.pump(nav.popup!.reverseTransitionDuration + const Duration(milliseconds: 20));
  await tester.pump();
  expect(completed, isTrue);
  expect(find.byType(MessagePopup, skipOffstage: false), findsNothing);
}

Future<void> _openPendingPopupEdit(WidgetTester tester, _Harness h, _CloseObserver nav) async {
  await tester.tap(_composer);
  await tester.pump();
  final popup = await _openRealPopup(tester, h, nav);
  await tester.tap(find.descendant(of: popup, matching: find.text('Edit')));
  await _flush(tester);
  await _completeRealPopup(tester, nav);
}

void main() {
  storeTests((fixture) {
    for (final skin in [Skins.iOS, Skins.Material]) {
      testWidgets('default-off Edit and Up share one entry and send literal @ on $skin', (tester) async {
        final h = await _Harness.mount(tester, fixture(), skin: skin);
        h.editAction(tester);
        await tester.pump();
        final entry = h.conversation.editing.single;
        await tester.tap(_composer);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        expect(h.conversation.editing.single, same(entry));
        expect(entry.focus.hasFocus, isTrue, reason: 'Up must enter and focus the real editor');
        expect(_editor, findsOneWidget);
        expect(entry.controller, isNot(isA<MentionTextEditingController>()));
        expect(tester.widget<TextField>(_editor).controller, same(entry.controller));

        await tester.enterText(_editor, '@Lee');
        await tester.pump();
        expect(find.byType(ActionChip), findsNothing);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await _flush(tester);
        expect(h.requests, hasLength(1));
        final request = h.requests.single;
        expect(request.options.method, 'POST');
        expect(request.options.path, endsWith('/message/$_guid/edit'));
        expect(request.body['editedMessage'], '@Lee');
        expect(request.body['partIndex'], 0);
        expect(request.body, isNot(contains('mentionRanges')));
        expect(tester.widget<TextField>(_editor).readOnly, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await _flush(tester);
        expect(h.requests, hasLength(1), reason: 'Enter while held must not enqueue another edit');
        request.reject();
        await _flush(tester);
        expect(find.text(_reject), findsOneWidget);
        expect(entry.controller.text, '@Lee');
        expect(tester.widget<TextField>(_editor).readOnly, isFalse);
        expect(h.conversation.textController.text, isEmpty);
        expect(h.lastPart.text, 'before', reason: 'rejection restores the bubble, not the editor draft');

        entry.focus.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(_editor, findsNothing);
        expect(h.conversation.editing, isEmpty);
        expect(h.conversation.focusNode.hasFocus, isTrue);
        expect(h.requests, hasLength(1));
        expect(tester.takeException(), isNull);
        await h.unmount(tester);
      });
    }

    testWidgets('default-off stored mentions block a changed draft without a write', (tester) async {
      final h = await _Harness.mount(tester, fixture(), rich: true);
      expect(h.lastPart.part, 4);
      expect(h.lastPart.mentions, hasLength(2));
      h.editAction(tester);
      await tester.pump();
      expect(h.conversation.editing.single.controller.text, _rich);
      await tester.enterText(_editor, '@Lee replacement');
      await h.tapSubmit(tester);
      await _flush(tester);
      expect(h.requests, isEmpty);
      expect(find.byType(ActionChip), findsNothing);
      expect(find.textContaining('Editing mentions is unavailable'), findsOneWidget);
      expect(h.conversation.editing.single.controller.text, '@Lee replacement');
      expect(h.lastPart.text, _rich);
      await h.unmount(tester);
    });

    for (final scenario in ['positive', 'stale origin', 'composer changed']) {
      testWidgets('Up capability reply: $scenario', (tester) async {
        final h = await _Harness.mount(tester, fixture(), rich: true, enableProbe: true);
        await tester.tap(_composer);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await _flush(tester);
        expect(h.conversation.editing, isEmpty);
        final probe = h.requests.single;
        if (scenario == 'stale origin') HttpSvc.originOverride = 'https://other.example.test';
        if (scenario == 'composer changed') await tester.enterText(_composer, 'new draft');
        probe.capability(1);
        await _flush(tester);
        if (scenario == 'composer changed') {
          expect(h.conversation.editing, isEmpty);
          expect(h.conversation.focusNode.hasFocus, isTrue);
          expect(h.conversation.textController.text, 'new draft');
        } else {
          final entry = h.conversation.editing.single;
          expect(entry.focus.hasFocus, isTrue);
          expect(entry.controller is MentionTextEditingController, scenario == 'positive');
          h.editAction(tester);
          await _flush(tester);
          expect(h.conversation.editing.single, same(entry));
          if (scenario == 'stale origin') {
            await tester.enterText(_editor, 'changed');
            await h.tapSubmit(tester);
            await _flush(tester);
          }
        }
        expect(h.requests, hasLength(1));
        await h.unmount(tester);
      });
    }

    testWidgets('popup Edit focuses the editor after dismissal and a held capability reply', (tester) async {
      final nav = _CloseObserver();
      final h = await _mountRealPopup(tester, fixture(), nav);
      h.conversation.debugEnableMentionEditProbe = true;
      await _openPendingPopupEdit(tester, h, nav);
      h.requests.single.capability(1);
      await _flush(tester);
      expect(_editor, findsOneWidget);
      expect(h.conversation.editing.single.focus.hasPrimaryFocus, isTrue);
      expect(h.conversation.focusNode.hasFocus, isFalse);
      await h.unmount(tester);
    });

    for (final resumedWork in ['type', 'type then clear', 'focus elsewhere', 'focus away then back']) {
      testWidgets('pending popup Edit respects newer composer work: $resumedWork', (tester) async {
        final nav = _CloseObserver();
        final h = await _mountRealPopup(tester, fixture(), nav);
        h.conversation.debugEnableMentionEditProbe = true;
        await _openPendingPopupEdit(tester, h, nav);
        final typing = resumedWork.startsWith('type');
        final other = find.byKey(_otherInput);
        if (typing) {
          await tester.enterText(_composer, 'new composer draft');
          if (resumedWork == 'type then clear') await tester.enterText(_composer, '');
        } else {
          await tester.tap(other);
          await tester.pump();
          if (resumedWork == 'focus away then back') await tester.tap(_composer);
        }
        await tester.pump();
        final focus = FocusManager.instance.primaryFocus;
        expect(focus, isNotNull);
        expect(focus == h.conversation.focusNode, resumedWork != 'focus elsewhere');
        h.requests.single.capability(1);
        await _flush(tester);
        expect(_editor, findsNothing);
        expect(h.conversation.editing, isEmpty);
        expect(FocusManager.instance.primaryFocus, same(focus));
        expect(h.conversation.textController.text, resumedWork == 'type' ? 'new composer draft' : '');
        expect(h.requests.map((request) => request.options.method), ['GET']);
        await h.unmount(tester);
      });
    }

    testWidgets('BB12 default-off desktop Edit waits for the real popup to exit', (tester) async {
      final nav = _CloseObserver();
      final h = await _mountRealPopup(tester, fixture(), nav);
      final c = h.conversation;
      expect(c.debugEnableMentionEditProbe, isFalse);
      await tester.tap(_composer);
      await tester.pump();
      final popup = await _openRealPopup(tester, h, nav);
      await tester.tap(find.descendant(of: popup, matching: find.text('Edit')));
      await _flush(tester);

      expect(nav.owner?.isCurrent, isTrue);
      expect(popup, findsOneWidget, reason: 'Edit was tapped during the real reverse transition');
      expect(c.editing, isEmpty);
      expect(find.byType(MessageEditField, skipOffstage: false), findsNothing);
      expect(h.requests, isEmpty);

      await _completeRealPopup(tester, nav);
      expect(c.editing, hasLength(1));
      expect(c.editing.single.part, same(h.lastPart));
      expect(find.byType(MessageEditField, skipOffstage: false), findsOneWidget);
      expect(tester.widget<TextField>(_editor).focusNode, same(c.editing.single.focus));
      expect(c.editing.single.focus.hasPrimaryFocus, isTrue);
      await tester.pump(const Duration(milliseconds: 500));
      expect(c.editing.single.focus.hasPrimaryFocus, isTrue);
      expect(h.requests, isEmpty);
      await h.unmount(tester);
    });

    for (final doubleClick in [false, true]) {
      final gesture = doubleClick ? 'double-click' : 'long-press';
      testWidgets('BB12 primary desktop $gesture popup restores composer focus', (tester) async {
        final nav = _CloseObserver();
        final h = await _mountRealPopup(tester, fixture(), nav);
        final c = h.conversation;
        SettingsSvc.settings.doubleTapForDetails.value = doubleClick;
        await tester.pump();
        const draft = 'unsent composer draft';
        await tester.enterText(_composer, draft);
        await tester.pump();
        expect(c.focusNode.hasPrimaryFocus, isTrue);

        final target = find.byWidgetPredicate((w) => w is MessagePopupHolder && identical(w.part, h.lastPart));
        expect(target.hitTestable(), findsOneWidget);
        final center = tester.getCenter(target);
        final mouse = await tester.startGesture(center, buttons: kPrimaryMouseButton, kind: PointerDeviceKind.mouse);
        // Flush the pointer-down focus change before the recognizer opens the route.
        await tester.pump();
        expect(nav.popup, isNull);
        if (doubleClick) {
          await mouse.up();
          await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 1));
          expect(nav.popup, isNull, reason: 'One normal click must not open the popup');
          await tester.tapAt(center, buttons: kPrimaryMouseButton, kind: PointerDeviceKind.mouse);
        } else {
          await tester.pump(kLongPressTimeout + const Duration(milliseconds: 1));
          expect(nav.popup?.isCurrent, isTrue, reason: 'The hold must open the popup before release');
          await mouse.up();
        }
        await tester.pumpAndSettle();
        expect(find.byType(MessagePopup), findsOneWidget);
        expect(nav.owner, isNotNull);
        expect(nav.popup, isNot(same(nav.owner)));
        expect(nav.popup?.isCurrent, isTrue);
        expect(c.showingOverlays, isTrue);

        nav.popup!.navigator!.pop();
        await _flush(tester);
        await _completeRealPopup(tester, nav);
        expect(nav.owner?.isCurrent, isTrue);
        expect(c.showingOverlays, isFalse);
        expect(c.textController.text, draft);
        expect(c.editing, isEmpty);
        expect(h.requests, isEmpty);
        expect(FocusManager.instance.primaryFocus, same(c.focusNode), reason: 'Dismissal must restore the prior composer');
        await tester.pump(const Duration(milliseconds: 500));
        expect(c.focusNode.hasPrimaryFocus, isTrue);
        await h.unmount(tester);
      }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));
    }

    testWidgets('BB12 double-click bookkeeping preserves the first click across a distant click', (tester) async {
      final nav = _CloseObserver();
      final h = await _mountRealPopup(tester, fixture(), nav, widePopupTarget: true);
      final c = h.conversation;
      SettingsSvc.settings.doubleTapForDetails.value = true;
      await tester.pump();
      await tester.enterText(_composer, 'keep this draft');
      await tester.pump();
      expect(c.focusNode.hasPrimaryFocus, isTrue);

      final target = find.byWidgetPredicate((w) => w is MessagePopupHolder && identical(w.part, h.lastPart));
      final bounds = tester.getRect(target);
      final listener = find.descendant(
        of: target,
        matching: find.byWidgetPredicate((w) => w is Listener && w.onPointerCancel != null),
      ).first;
      final renderListener = tester.renderObject(listener);
      final a = bounds.centerLeft + const Offset(24, 0);
      final b = bounds.centerRight - const Offset(24, 0);
      expect((a - b).distance, greaterThan(kDoubleTapSlop));
      for (final point in [a, b]) {
        expect(tester.hitTestOnBinding(point).path.any((e) => identical(e.target, renderListener)), isTrue,
            reason: '$point must hit the same popup holder listener within $bounds');
      }
      Future<void> click(Offset point) async {
        final mouse = await tester.startGesture(point, buttons: kPrimaryMouseButton, kind: PointerDeviceKind.mouse);
        await tester.pump();
        await mouse.up();
        await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 1));
      }

      await click(a);
      expect(c.focusNode.hasPrimaryFocus, isFalse);
      await click(b);
      expect(nav.popup, isNull, reason: 'Flutter ignores the distant second click');
      await click(a);
      await tester.pumpAndSettle();
      expect(nav.popup?.isCurrent, isTrue, reason: 'Flutter still recognizes the original nearby pair');
      nav.popup!.navigator!.pop();
      await _flush(tester);
      await _completeRealPopup(tester, nav);
      expect(FocusManager.instance.primaryFocus, same(c.focusNode));
      expect(c.textController.text, 'keep this draft');
      await h.unmount(tester);
    }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

    testWidgets('BB12 double-click bookkeeping releases focus tracking when a single click expires', (tester) async {
      final owner = tester.binding.buildOwner!;
      final original = owner.focusManager;
      final manager = _RecordingFocusManager();
      owner.focusManager = manager;
      try {
        final nav = _CloseObserver();
        final h = await _mountRealPopup(tester, fixture(), nav);
        SettingsSvc.settings.doubleTapForDetails.value = true;
        await tester.pump();
        await tester.enterText(_composer, 'keep this draft');
        await tester.pump();
        expect(h.conversation.focusNode.hasPrimaryFocus, isTrue);
        final before = manager.listeners.toSet();
        final target = find.byWidgetPredicate((w) => w is MessagePopupHolder && identical(w.part, h.lastPart));
        final mouse = await tester.startGesture(tester.getCenter(target), kind: PointerDeviceKind.mouse);
        await tester.pump();
        await mouse.up();
        await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 1));
        expect(nav.popup, isNull);
        expect(h.conversation.focusNode.hasPrimaryFocus, isFalse, reason: 'A single click must not restore focus');
        expect(manager.listeners.difference(before), isEmpty, reason: 'An expired click must release its focus listener');
        await h.unmount(tester);
      } finally {
        // Unmount here even when an assertion fails, while the test focus
        // manager is still the manager used by the holder.
        await tester.pumpWidget(const SizedBox.shrink());
        owner.focusManager = original;
        manager.dispose();
      }
    }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

    for (final startsPending in [false, true]) {
      testWidgets('BB12 quick Tapback releases focus tracking (startsPending=$startsPending)', (tester) async {
        final owner = tester.binding.buildOwner!;
        final original = owner.focusManager;
        final manager = _RecordingFocusManager();
        owner.focusManager = manager;
        try {
          final nav = _CloseObserver();
          final sink = _RecordingReactionSink();
          final h = await _mountRealPopup(tester, fixture(), nav, outgoing: sink);
          final settings = SettingsSvc.settings;
          settings.doubleTapForDetails.value = false;
          settings.enableQuickTapback.value = true;
          void setSent(bool sent) {
            // Supply synthetic Apple send evidence at the real state-update seam.
            h.message.isFromMe = true;
            h.message.isSent = sent;
            h.bubble.updateFromMessage(h.message);
            expect(h.message.sendStatus, sent ? MessageSendStatus.sent : MessageSendStatus.pending);
            expect(h.bubble.isSending.value, !sent);
          }

          setSent(!startsPending);
          await tester.pump();
          await tester.enterText(_composer, 'keep this draft');
          await tester.pump();
          expect(manager.primaryFocus, same(h.conversation.focusNode));
          final before = manager.listeners.toSet();
          final target = find.byWidgetPredicate((w) => w is MessagePopupHolder && identical(w.part, h.lastPart));
          expect(target.hitTestable(), findsOneWidget);
          final state = tester.state(target);
          final center = tester.getCenter(target);
          final first = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
          await tester.pump();
          await first.up();
          await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 1));
          expect(nav.popup, isNull);
          expect(sink.items, isEmpty);
          final second = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
          await tester.pump();
          expect(sink.items, isEmpty, reason: 'The second button is still down');
          expect(nav.popup, isNull);
          if (startsPending) {
            expect(manager.listeners.difference(before), hasLength(1));
            setSent(true);
            await tester.pump();
            expect(tester.state(target), same(state), reason: 'Keep the same mounted popup holder across confirmation');
          }
          final afterBlur = manager.primaryFocus;
          expect(afterBlur, isNot(same(h.conversation.focusNode)));
          await second.up();
          await tester.pump();
          await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 1));
          expect(nav.popup, isNull, reason: 'Release must take the Tapback branch, not Details');
          expect(sink.items, hasLength(1));
          final reaction = sink.items.single as OutgoingReaction;
          expect(reaction.message.associatedMessageGuid, h.message.guid);
          expect(reaction.message.associatedMessagePart, h.lastPart.part);
          expect(reaction.reaction, settings.quickTapbackType.value);
          expect(manager.primaryFocus, same(afterBlur), reason: 'Quick Tapback must not grab focus');
          expect(h.conversation.textController.text, 'keep this draft');
          expect(manager.listeners.difference(before), isEmpty, reason: 'Quick Tapback must release the Details focus listener');
          await h.unmount(tester);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          owner.focusManager = original;
          manager.dispose();
        }
      }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));
    }

    testWidgets('BB12 double-click bookkeeping does not restore an older input after focus changes', (tester) async {
      final nav = _CloseObserver();
      final h = await _mountRealPopup(tester, fixture(), nav);
      final c = h.conversation;
      SettingsSvc.settings.doubleTapForDetails.value = true;
      await tester.pump();
      await tester.enterText(_composer, 'keep this draft');
      await tester.pump();
      final target = find.byWidgetPredicate((w) => w is MessagePopupHolder && identical(w.part, h.lastPart));
      final center = tester.getCenter(target);
      final first = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await first.up();
      c.subjectFocusNode.requestFocus();
      await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 1));
      expect(c.subjectFocusNode.hasPrimaryFocus, isTrue);
      final second = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await second.up();
      await tester.pumpAndSettle();
      expect(nav.popup?.isCurrent, isTrue);
      nav.popup!.navigator!.pop();
      await _flush(tester);
      await _completeRealPopup(tester, nav);
      expect(FocusManager.instance.primaryFocus, same(c.subjectFocusNode));
      expect(c.textController.text, 'keep this draft');
      await h.unmount(tester);
    }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

    testWidgets('BB12 double-click bookkeeping leaves mobile double-tap details working', (tester) async {
      final nav = _CloseObserver();
      final h = await _mountRealPopup(tester, fixture(), nav);
      SettingsSvc.settings.doubleTapForDetails.value = true;
      await tester.pump();
      final target = find.byWidgetPredicate((w) => w is MessagePopupHolder && identical(w.part, h.lastPart));
      await tester.tap(target);
      await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 1));
      expect(nav.popup, isNull);
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(nav.popup?.isCurrent, isTrue);
      nav.popup!.navigator!.pop();
      await _flush(tester);
      await _completeRealPopup(tester, nav);
      await h.unmount(tester);
    }, variant: const TargetPlatformVariant({TargetPlatform.android}));

    for (final priorInput in ['inline edit', 'composer', 'subject', 'no input']) {
      testWidgets('BB12 real popup dismissal respects prior focus: $priorInput', (tester) async {
        final nav = _CloseObserver();
        final h = await _mountRealPopup(tester, fixture(), nav);
        final c = h.conversation;
        final old = (await c.beginMessageEdit(h.message, h.bubble.parts.first,
            isCurrent: () => true, requestFocus: true))!;
        await tester.pumpAndSettle();
        await tester.enterText(_editor, 'unsent inline draft');
        switch (priorInput) {
          case 'composer':
            await tester.tap(_composer);
          case 'subject':
            await tester.tap(find.byKey(const ValueKey('subjectInput')));
          case 'no input':
            old.focus.unfocus();
        }
        await tester.pump();
        final prior = FocusManager.instance.primaryFocus;
        expect(prior, switch (priorInput) {
          'composer' => same(c.focusNode),
          'subject' => same(c.subjectFocusNode),
          'no input' => isA<FocusScopeNode>(),
          _ => same(old.focus),
        });
        await _openRealPopup(tester, h, nav);
        nav.popup!.navigator!.pop();
        await _flush(tester);
        await _completeRealPopup(tester, nav);
        expect(FocusManager.instance.primaryFocus, same(prior));
        await tester.pump(const Duration(milliseconds: 500));
        expect(FocusManager.instance.primaryFocus, same(prior));
        expect(c.editing, [same(old)]);
        expect(old.controller.text, 'unsent inline draft');
        expect(h.requests, isEmpty);
        await h.unmount(tester);
      });
    }

    for (final scenario in [
      'empty',
      'idle',
      'prior composer with an existing edit',
      'early reply',
      'elsewhere',
      'focus away then back',
      'cancel',
      'type then undo',
    ]) {
      testWidgets('BB12 actual desktop close: $scenario', (tester) async {
        final nav = _CloseObserver();
        final h = await _mountRealPopup(tester, fixture(), nav);
        final c = h.conversation;
        final old = scenario == 'empty'
            ? null
            : (await c.beginMessageEdit(h.message, h.bubble.parts.first, isCurrent: () => true, requestFocus: true))!;
        await tester.pumpAndSettle();
        const draft = 'existing unsent edit';
        if (old != null) {
          await tester.enterText(_editor, draft);
          expect(old.focus.hasPrimaryFocus, isTrue);
        } else {
          await tester.tap(_composer);
          await tester.pump();
        }
        if (scenario == 'prior composer with an existing edit') {
          await tester.tap(_composer);
          await tester.pump();
          expect(c.focusNode.hasPrimaryFocus, isTrue);
        }
        c.debugEnableMentionEditProbe = true;
        final elsewhere = find.byKey(_otherInput);
        final other = tester.widget<EditableText>(find.descendant(of: elsewhere, matching: find.byType(EditableText)))
            .focusNode;
        final popup = await _openRealPopup(tester, h, nav);
        expect(find.descendant(of: popup, matching: _editor), findsNothing);
        await tester.tap(find.descendant(of: popup, matching: find.text('Edit')));
        await _flush(tester);
        expect(nav.owner?.isCurrent, isTrue);
        expect(c.showingOverlays, isFalse);
        expect(h.requests.map((r) => r.options.method), ['GET']);

        if (scenario == 'early reply') {
          // A fast reply must not mount the editor into the still-visible
          // popup, or it can lose focus when the duplicate is disposed.
          expect(find.byType(MessagePopup, skipOffstage: false), findsOneWidget);
          h.requests.single.capability(1);
          await _flush(tester);
          expect(c.editing, [same(old)]);
        }
        await _completeRealPopup(tester, nav);
        if (scenario == 'idle' || scenario == 'empty' || scenario == 'prior composer with an existing edit') {
          final prior = scenario == 'idle' ? old!.focus : c.focusNode;
          expect(FocusManager.instance.primaryFocus, same(prior));
        }
        if (scenario == 'elsewhere' || scenario == 'focus away then back') {
          await tester.tap(elsewhere);
          await tester.pump();
          expect(other.hasPrimaryFocus, isTrue);
          if (scenario == 'focus away then back') {
            await tester.tap(_editor);
            await tester.pump();
            expect(old!.focus.hasPrimaryFocus, isTrue);
          }
        } else if (scenario == 'cancel') {
          await tester.tap(_editor);
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pump();
          expect(c.editing, isEmpty);
        } else if (scenario == 'type then undo') {
          await tester.enterText(_editor, 'later draft');
          await tester.enterText(_editor, draft);
        }
        final focus = FocusManager.instance.primaryFocus;
        // Cross the old timer's deadline before releasing the held request.
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.takeException(), isNull);
        if (scenario == 'elsewhere') expect(other.hasPrimaryFocus, isTrue);
        if (scenario != 'early reply') {
          h.requests.single.capability(1);
          await _flush(tester);
        }
        switch (scenario) {
          case 'empty':
          case 'idle':
          case 'prior composer with an existing edit':
          case 'early reply':
            expect(c.editing, hasLength(old == null ? 1 : 2));
            expect(c.editing.last.part, same(h.lastPart));
            expect(c.editing.last.focus.hasPrimaryFocus, isTrue);
          case 'cancel':
            expect(c.editing, isEmpty);
            expect(FocusManager.instance.primaryFocus, same(focus));
          default:
            expect(c.editing, [same(old)]);
            expect(FocusManager.instance.primaryFocus, same(focus));
        }
        if (old != null && scenario != 'cancel') expect(old.controller.text, draft);
        expect(h.requests.map((r) => r.options.method), ['GET']);
        await h.unmount(tester);
      });
    }

    testWidgets('removing all mentions sends plain JSON once despite a 502 and connection switch', (tester) async {
      final adapter = _RichRemovalAdapter();
      final h = await _Harness.mount(tester, fixture(), rich: true, enableProbe: true, adapter: adapter);
      h.editAction(tester);
      await _flush(tester);
      final entry = h.conversation.editing.single;
      expect(entry.project().runs.where((run) => run.hasMention), hasLength(2));
      await tester.enterText(_editor, 'replacement without mentions');
      expect(entry.project().runs.where((run) => run.hasMention), isEmpty);
      await h.tapSubmit(tester);
      await _flush(tester);
      expect(adapter.calls.map((call) => call.method), ['GET', 'POST']);
      final post = adapter.calls.last;
      expect(post.uri.origin, 'https://original.trycloudflare.test');
      expect(post.uri.path, '/api/v1/message/$_guid/edit');
      expect(post.uri.queryParameters, {'guid': 'fixture-auth'});
      expect(post.followRedirects, isFalse);
      expect(post.data, containsPair('editedMessage', 'replacement without mentions'));
      expect(post.data, isNot(contains('mentionRanges')));
      expect(h.conversation.editing.single, same(entry));
      expect(entry.controller.text, 'replacement without mentions');
      expect(entry.error.value, isNotNull);
      expect(h.lastPart.text, _rich);
      await h.unmount(tester);
    });

    for (final change in ['origin', 'auth']) {
      testWidgets('rich editor retains its draft without a POST after $change changes', (tester) async {
        final h = await _Harness.mount(tester, fixture(), rich: true, enableProbe: true);
        h.editAction(tester);
        await _flush(tester);
        h.requests.single.capability(1);
        await _flush(tester);
        final entry = h.conversation.editing.single;
        await tester.showKeyboard(_editor);
        final edited = '${entry.controller.text} more';
        await tester.enterText(_editor, edited);
        if (change == 'origin') {
          HttpSvc.originOverride = 'https://other.example.test';
        } else {
          SettingsSvc.settings.guidAuthKey.value = 'other-fixture-auth';
        }
        expect(entry.focus.hasPrimaryFocus, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await _flush(tester);
        expect(h.requests.map((request) => request.options.method), ['GET']);
        expect(h.conversation.editing.single, same(entry));
        expect(entry.focus.hasPrimaryFocus, isTrue);
        expect(entry.controller.text, edited);
        expect(tester.widget<TextField>(_editor).readOnly, isFalse);
        expect(entry.error.value, isNotNull);
        expect(h.lastPart.text, _rich);
        await h.unmount(tester);
      });
    }

    testWidgets('ordinary edit still posts legacy JSON after an auth change', (tester) async {
      final h = await _Harness.mount(tester, fixture());
      h.editAction(tester);
      await _flush(tester);
      SettingsSvc.settings.guidAuthKey.value = 'other-fixture-auth';
      await tester.enterText(_editor, 'literal @Lee');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _flush(tester);
      final request = h.requests.single;
      expect(request.options.method, 'POST');
      expect(request.options.path, endsWith('/message/$_guid/edit'));
      expect(request.options.queryParameters, {'guid': 'other-fixture-auth'});
      expect(request.body['editedMessage'], 'literal @Lee');
      expect(request.body, isNot(contains('mentionRanges')));
      request.reject();
      await _flush(tester);
      await h.unmount(tester);
    });

    testWidgets('Edit action probes, confirms one picker hit and retains the rich draft on rejection', (tester) async {
      final h = await _Harness.mount(tester, fixture(), rich: true, enableProbe: true);
      h.conversation.textController.text = 'independent composer draft';
      h.editAction(tester);
      await _flush(tester);
      expect(_editor, findsNothing);
      final probe = h.requests.single;
      expect(probe.options.method, 'GET');
      expect(probe.options.path, 'https://mounted-edit.example.test/api/v1/message/edit-with-mentions-v1/capability');
      expect(probe.options.queryParameters, {'guid': 'fixture-auth'});
      expect(probe.options.followRedirects, isFalse);
      probe.capability(1);
      await _flush(tester);
      final entry = h.conversation.editing.single;
      expect(entry.project().string, _rich);
      expect(entry.project().runs.where((r) => r.hasMention).map((r) => r.range), [[3, 1], [12, 1]]);
      expect(h.bubble.parts.first.text, 'other');

      // Append via the IME path, keeping the two existing encoded tokens in
      // place. Merely typing the new query must not add another mention.
      await tester.showKeyboard(_editor);
      final query = '${entry.controller.text} @Lee';
      tester.testTextInput.updateEditingValue(TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
        composing: TextRange(start: query.length - 4, end: query.length),
      ));
      await tester.pump();
      expect(find.byType(ActionChip), findsNothing, reason: 'no picker during active composition');
      tester.testTextInput.updateEditingValue(TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      ));
      await tester.pump();
      expect(entry.project().runs.where((r) => r.hasMention), hasLength(2));
      final hit = find.widgetWithText(ActionChip, _lee);
      expect(hit, findsOneWidget);
      await tester.tap(hit);
      await tester.pump();
      final submittedText = '$_rich $_lee ';
      expect(entry.project().string, submittedText);
      await h.tapSubmit(tester);
      await _flush(tester);
      expect(h.requests.map((request) => request.options.method), ['GET', 'POST']);
      final request = h.requests.last;
      expect(request.options.path, endsWith('/message/$_guid/edit-with-mentions-v1'));
      expect(request.body['partIndex'], 4);
      expect(request.body['editedMessage'], submittedText);
      expect(request.body['mentionRanges'], [
        {'location': 3, 'length': 1, 'mention': _first},
        {'location': 12, 'length': 1, 'mention': _second},
        {'location': _rich.length + 1, 'length': _lee.length, 'mention': _lee},
      ]);
      expect(h.lastPart.text, _rich, reason: 'do not preview text over old mention attributes');
      request.reject();
      await _flush(tester);
      expect(find.text(_reject), findsOneWidget);
      expect(h.conversation.editing.single, same(entry));
      expect(entry.project().string, submittedText);
      expect(tester.widget<TextField>(_editor).readOnly, isFalse);
      expect(h.lastPart.text, _rich);
      expect(h.bubble.error.value, 0);
      expect(h.conversation.textController.text, 'independent composer draft');
      expect(h.bubble.parts.first.text, 'other');
      await h.unmount(tester);
    });
  });
}
