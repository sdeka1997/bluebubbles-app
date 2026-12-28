import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// Native window chrome is not available in flutter_tester.
// ignore: depend_on_referenced_packages
import 'package:bitsdojo_window_platform_interface/bitsdojo_window_platform_interface.dart';
import 'package:bluebubbles/app/layouts/conversation_view/pages/messages_view.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/message_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/message_holder/reply_bubble_section.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/timestamp/timestamp_separator.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/timestamp/transport_separator.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/timestamp/separator_spacing.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/text/text_bubble.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_theme_actions.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/network/api/chat_api.dart';
import 'package:dio/dio.dart' as dio;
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
  bool realHistoryApi = false;
  Completer<List<dynamic>>? heldResponse;
  Completer<void>? requestStarted;
  int requests = 0;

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
  }) {
    requests++;
    if (realHistoryApi) {
      return super.getMessages(guid, withAttachment: withAttachment, withHandle: withHandle,
          offset: offset, limit: limit, sort: sort, after: after, before: before);
    }
    if (heldResponse == null) return Future.value([]);
    if (!(requestStarted?.isCompleted ?? true)) requestStarted!.complete();
    return heldResponse!.future;
  }
}

class _HistoryAdapter implements dio.HttpClientAdapter {
  final requests = <dio.RequestOptions>[];
  final started = Completer<void>();
  Completer<dio.ResponseBody>? pending = Completer<dio.ResponseBody>();
  List<Map<String, dynamic>>? rows;
  int? maxRows;
  int? failingOffset;

  dio.ResponseBody page(dio.RequestOptions options) {
    final offset = options.queryParameters['offset'] as int;
    final requestedLimit = options.queryParameters['limit'] as int;
    final limit = maxRows ?? requestedLimit;
    if (offset == failingOffset) return response(500);
    final data = rows!.skip(offset).take(limit).toList();
    return dio.ResponseBody.fromString(
      jsonEncode({'status': 200, 'data': data,
        'metadata': {'offset': offset, 'limit': limit, 'count': data.length, 'total': rows!.length}}),
      200, headers: {dio.Headers.contentTypeHeader: [dio.Headers.jsonContentType]},
    );
  }

  static dio.ResponseBody response(int status, {List<Map<String, dynamic>> data = const []}) => dio.ResponseBody.fromString(
    jsonEncode({'status': status, 'data': data, 'metadata': {'count': data.length, 'total': data.length},
      if (status != 200) 'error': {'message': 'Synthetic history failure'}}), status,
    headers: {dio.Headers.contentTypeHeader: [dio.Headers.jsonContentType]},
  );

  @override
  Future<dio.ResponseBody> fetch(dio.RequestOptions options, Stream<Uint8List>? stream,
      Future<void>? cancelFuture) {
    requests.add(options);
    if (!started.isCompleted) started.complete();
    return pending?.future ?? Future.value(rows == null ? response(500) : page(options));
  }

  @override
  void close({bool force = false}) {}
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
    'cached history background paging',
    'history page errors require retry',
    'history page timeout requires retry',
    'history page failure before user scroll',
    'history page stale failure after recovery',
    'history page stale success after recovery',
    'history page successful exhaustion with a hidden native row',
    'history page hidden-only pages continue to uncached history',
    'history page retry after successful progress',
    'history page recovery restarts server scan',
    'late reply parent',
    'transport/date day boundary',
    'transport/date same day gap',
    'transport/date same run',
    'transport/date no date gap',
    'transport/date typography',
    'transport/date 12-hour',
    'transport/date 24-hour',
  ]) {
    testWidgets('$scenario follows finalized chronology without remounting its holder', (tester) async {
      final errorCase = scenario.startsWith('history page');
      final timeoutCase = scenario == 'history page timeout requires retry';
      final quietError = scenario == 'history page failure before user scroll';
      final recoveryProgress = scenario == 'history page recovery restarts server scan';
      final singleRowPages = recoveryProgress || scenario == 'history page hidden-only pages continue to uncached history' ||
          scenario == 'history page retry after successful progress';
      final retryProgress = recoveryProgress || scenario == 'history page retry after successful progress';
      final exhaustionCase = scenario == 'history page successful exhaustion with a hidden native row' || singleRowPages;
      final pagingCase = scenario == 'cached history background paging' || errorCase;
      final headerCase = scenario.startsWith('transport/date');
      final layoutCase = scenario.contains('history ') || headerCase;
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
      SettingsSvc.settings.use24HrFormat.value = scenario == 'transport/date 24-hour';
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
      GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
      final chats = _Chats();
      final history = errorCase ? _HistoryAdapter() : null;
      if (errorCase) {
        chats.realHistoryApi = true;
        final http = HttpService()..originOverride = 'http://history-fixture.invalid';
        http.dio = dio.Dio()..httpClientAdapter = history!;
        http.chat = ChatApi(http);
        GetIt.I.registerSingleton<HttpService>(http);
      }
      if (pagingCase && !errorCase) {
        chats.heldResponse = Completer<List<dynamic>>();
        chats.requestStarted = Completer<void>();
      }
      GetIt.I.registerSingleton<ChatsService>(chats);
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
          final headerGap = scenario == 'transport/date no date gap'
              ? 0
              : (scenario == 'transport/date same day gap'
                    ? const Duration(hours: 1).inMicroseconds
                    : const Duration(days: 1).inMicroseconds);
          final created = headerCase
              ? DateTime(2026, 1, 1, scenario.endsWith('hour') ? 23 : 10).microsecondsSinceEpoch +
                    i * const Duration(minutes: 1).inMicroseconds +
                    (i > 1 ? headerGap : 0)
              : i * 100000000;
          await seedMessage(db, i, {
            'apple_chat_guid': 'shown',
            'text': 'chronology fixture $i',
            'is_from_me': 1,
            if (scenario == 'late reply parent' && i == 3) 'thread_originator_guid': 'late-parent',
            'has_dd_results': 0,
            if (layoutCase)
              'service': headerCase && i == 1 && scenario != 'transport/date same run' ? 'RCS' : 'iMessage',
            if (layoutCase) 'chat_id': 10,
            'date_created_us': created,
            'sort_at_us': created,
          });
        }
        if (exhaustionCase) {
          await seedMessage(db, 100, {
            'apple_chat_guid': 'shown', 'chat_id': 10, 'text': '', 'is_from_me': 1,
            'item_type': 3, 'group_action_type': 3,
            'date_created_us': 150000000, 'sort_at_us': 150000000,
          });
          history!.maxRows = singleRowPages ? 1 : null;
          history.failingOffset = retryProgress ? 1 : null;
          history.rows = [
            for (final (id, date) in [(3, 300000), (2, 200000), (100, 150000), (1, 100000),
              if (singleRowPages) (101, 50000)])
              <String, dynamic>{
                'guid': 'm$id', 'ROWID': id, 'dateCreated': date,
                'text': id == 100 ? '' : 'chronology fixture $id',
                'isFromMe': true, 'attachments': [], 'service': 'iMessage',
                if (id == 100) 'itemType': 3,
                if (id == 100) 'groupActionType': 3,
              },
          ];
        }
      });
      final chat = Chat(guid: 'shown', chatIdentifier: 'Fixture conversation', style: 43)..id = 10;
      final state = ChatState(chat);
      ChatsSvc.chatStates[chat.guid] = state;
      final controller = _Controller(chat);
      Get.put<ConversationViewController>(controller, tag: chat.guid);
      final service = registerMessagesSvc(MessagesService(chat.guid)..chat = chat);
      // The fixture owns this service across intentional screen remounts.
      final fixtureOwner = Object();
      service.retainClient(fixtureOwner);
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
                child: Column(
                  children: [
                    Expanded(
                      child: MessagesView(key: viewKey, controller: controller, customService: service),
                    ),
                    if (layoutCase) const SizedBox(key: ValueKey('fixture-composer'), height: 64),
                  ],
                ),
              ),
            ),
          ),
        );
        if (pagingCase) {
          if (errorCase) {
            for (var i = 0; i < 100 && !history!.started.isCompleted; i++) {
              await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
              await tester.pump(const Duration(milliseconds: 20));
            }
            expect(history!.started.isCompleted, isTrue, reason: 'history calls=${chats.requests}');
          } else {
            await tester.runAsync(() => chats.requestStarted!.future.timeout(const Duration(seconds: 3)));
          }
          await tester.pump();
        } else {
          await tester.pumpAndSettle();
        }
        expect(tester.takeException(), isNull);
        if (scenario == 'late reply parent') {
          final reply = row('m3');
          final quote = find.descendant(of: reply, matching: find.byType(ReplyBubbleSection));
          expect(quote, findsNothing);
          final retained = tester.element(reply);
          final parent = Message(guid: 'late-parent', text: 'late parent context',
              dateCreated: DateTime.fromMillisecondsSinceEpoch(1), isFromMe: true);
          await tester.runAsync(() => MessagingStore.current.saveMessage(parent, chat: chat, updateIsBookmarked: false));
          // Isolate the dependent-row invalidation from list insertion. The
          // actual reply widget must react even without rebuilding its sliver.
          service.newFunc = (_) {};
          await tester.runAsync(() => service.addNewMessage(parent));
          await tester.pumpAndSettle();
          expect(quote, findsOneWidget);
          expect(tester.element(reply), same(retained));
          return;
        }
        if (errorCase) {
          final loader = find.text('Loading more messages...');
          if (exhaustionCase) {
            expect(service.struct.messages, hasLength(3));
            expect(history!.requests.single.queryParameters['offset'], 0);
            await tester.drag(row('m3'), const Offset(0, 80));
            await tester.pump();
            expect(loader, findsOneWidget);
            final first = history.pending!;
            history.pending = null;
            first.complete(history.page(history.requests.single));
            for (var i = 0; i < 20; i++) {
              await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
              await tester.pump(const Duration(milliseconds: 20));
            }
            if (retryProgress) {
              expect(history.requests.map((r) => r.queryParameters['offset']), [0, 1]);
              expect(viewKey.currentState!.noMoreMessages, isFalse);
              expect(find.text('Retry'), findsOneWidget);
              history.failingOffset = null;
              if (recoveryProgress) {
                service.acceptRecoveredAssociations([]);
              } else {
                await tester.tap(find.text('Retry'));
              }
              for (var i = 0; i < 100 && !viewKey.currentState!.noMoreMessages; i++) {
                await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
                await tester.pump(const Duration(milliseconds: 20));
              }
            }
            expect(viewKey.currentState!.noMoreMessages, isTrue,
                reason: 'successful pages at the real history boundary must reach normal exhaustion');
            expect(history.requests.map((r) => r.queryParameters['offset']),
                recoveryProgress ? [0, 1, 0, 1, 2, 3, 4, 5] : retryProgress ? [0, 1, 1, 2, 3, 4, 5] : singleRowPages ? [0, 1, 2, 3, 4, 5] : [0, 4]);
            expect(viewKey.currentState!.fetching, isFalse);
            expect(loader, findsNothing);
            expect(find.text('Retry'), findsNothing, reason: 'history exhaustion is not an error');
            expect(service.struct.messages.map((m) => m.guid),
                unorderedEquals(['m1', 'm2', 'm3', if (singleRowPages) 'm101']));
            return;
          }
          if (scenario == 'history page stale failure after recovery' || scenario == 'history page stale success after recovery') {
            final stale = history!.pending!;
            history.pending = Completer<dio.ResponseBody>();
            service.acceptRecoveredAssociations([]);
            for (var i = 0; i < 100 && history.requests.length < 2; i++) {
              await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
              await tester.pump(const Duration(milliseconds: 20));
            }
            expect(history.requests, hasLength(2));
            stale.complete(scenario == 'history page stale success after recovery'
                ? _HistoryAdapter.response(200, data: [{
                    'guid': 'stale-history-row', 'ROWID': 999, 'dateCreated': 50000,
                    'text': 'superseded synthetic history', 'isFromMe': true,
                    'attachments': [], 'service': 'iMessage',
                  }])
                : _HistoryAdapter.response(500));
            for (var i = 0; i < 8; i++) {
              await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
              await tester.pump(const Duration(milliseconds: 20));
            }
            expect(viewKey.currentState!.fetching, isTrue,
                reason: 'a superseded request cannot settle the refreshed view request');
            expect(find.text('Retry'), findsNothing);
            expect(history.requests.map((r) => r.queryParameters['offset']), [0, 0]);
            expect(await tester.runAsync(() => MessagingStore.current.messageByGuid('stale-history-row')), isNull);
            history.pending!.complete(_HistoryAdapter.response(200));
            await tester.pumpAndSettle();
            expect(viewKey.currentState!.noMoreMessages, isTrue);
            return;
          }
          if (!quietError) {
            await tester.drag(row('m3'), const Offset(0, 80));
            await tester.pump();
          }
          expect(loader, quietError ? findsNothing : findsOneWidget);
          final failed = history!.pending!;
          history.pending = null;
          if (timeoutCase) {
            failed.completeError(dio.DioException(
              requestOptions: history.requests.single,
              type: dio.DioExceptionType.receiveTimeout,
            ));
          } else {
            failed.complete(_HistoryAdapter.response(500));
          }
          for (var i = 0; i < 8; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(history.requests, hasLength(1), reason: 'a failed history request must not loop from build');
          expect(loader, findsNothing);
          expect(viewKey.currentState!.fetching, isFalse);
          expect(viewKey.currentState!.noMoreMessages, isFalse, reason: 'a failed page is not exhaustion');
          expect(find.text('Could not load older messages.'), findsOneWidget);
          expect(find.text('Retry'), findsOneWidget);
          expect(service.struct.messages, hasLength(3));
          expect(history.requests.single.path, endsWith('/chat/shown/message'));
          expect(history.requests.single.queryParameters['offset'], 0);
          history.pending = Completer<dio.ResponseBody>();
          await tester.tap(find.text('Retry'));
          for (var i = 0; i < 100 && history.requests.length < 2; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(history.requests, hasLength(2));
          expect(viewKey.currentState!.fetching, isTrue);
          expect(loader, findsOneWidget);
          // A failed explicit retry remains retryable, without automatic loops.
          final retry = history.pending!;
          history.pending = null;
          retry.complete(_HistoryAdapter.response(500));
          for (var i = 0; i < 8; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(history.requests, hasLength(2));
          expect(viewKey.currentState!.fetching, isFalse);
          expect(viewKey.currentState!.noMoreMessages, isFalse);
          expect(find.text('Retry'), findsOneWidget);
          history.pending = Completer<dio.ResponseBody>();
          await tester.tap(find.text('Retry'));
          for (var i = 0; i < 100 && history.requests.length < 3; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(history.requests, hasLength(3));
          history.pending!.complete(_HistoryAdapter.response(200));
          await tester.pumpAndSettle();
          expect(viewKey.currentState!.noMoreMessages, isTrue);
          expect(loader, findsNothing);
          expect(find.text('Retry'), findsNothing);
          expect(service.struct.messages, hasLength(3));
          return;
        }
        if (headerCase) {
          final target = row('m2');
          final transport = find.descendant(of: target, matching: find.byType(TransportSeparator));
          final date = find.descendant(of: target, matching: find.byType(TimestampSeparator));
          final transportText = find.descendant(of: transport, matching: find.byType(Text));
          final dateText = find.descendant(of: date, matching: find.byType(RichText));
          if (scenario.endsWith('hour')) {
            final text = tester.widget<RichText>(dateText).text.toPlainText();
            expect(text, startsWith('Fri, Jan 2'));
            expect(text, isNot(contains('1/2/2026')));
            if (scenario == 'transport/date 24-hour') {
              expect(text, endsWith('at 23:02'));
              expect(text, isNot(contains('PM')));
            } else {
              expect(text, matches(RegExp(r'at 11:02\s*PM$')));
            }
          }
          if (scenario == 'transport/date same run') {
            expect(transportText, findsNothing);
            expect(dateText, findsOneWidget);
          } else if (scenario == 'transport/date no date gap') {
            expect(transportText, findsOneWidget);
            expect(dateText, findsNothing);
          } else {
            expect(transportText, findsOneWidget);
            expect(dateText, findsOneWidget);
            if (scenario != 'transport/date typography') {
              expect(
                tester.getBottomLeft(transportText).dy,
                lessThan(tester.getTopLeft(dateText).dy),
                reason: 'a recorded transport change precedes the date/time of its first message',
              );
            }
            final transportStyle = tester.widget<Text>(transportText).style!;
            final dateStyle = tester.widget<RichText>(dateText).text.style!;
            expect(transportStyle.color, dateStyle.color);
            expect(transportStyle.fontSize, dateStyle.fontSize);
            expect(transportStyle.fontFamily, dateStyle.fontFamily);
            expect(transportStyle.fontWeight, dateStyle.fontWeight);
            expect(
              tester.getTopLeft(dateText).dy - tester.getBottomLeft(transportText).dy,
              timelineSeparatorPadding.bottom,
              reason: 'adjacent header labels share one gap, not two stacked paddings',
            );
          }
          for (final separator in [transport, date]) {
            final padding = find.descendant(of: separator, matching: find.byType(Padding));
            if (padding.evaluate().isNotEmpty) {
              expect(
                tester.widget<Padding>(padding.first).padding,
                timelineSeparatorInsets(followsSeparator: separator == date && transportText.evaluate().isNotEmpty),
              );
            }
          }
          return;
        }
        if (pagingCase) {
          final loader = find.text('Loading more messages...');
          expect(service.messagesLoaded, isTrue);
          expect(service.struct.messages, hasLength(3));
          expect(chats.requests, 1, reason: 'the real older-page request continues in the background');
          expect(viewKey.currentState!.fetching, isTrue);
          expect(loader, findsNothing, reason: 'a usable cached chat must not flash an older-page loader');
          expect(
            find.text('iMessage'),
            findsOneWidget,
            reason: 'cached recorded transport must render before the pending history request completes',
          );
          final oldestBubble = find.descendant(of: row('m1'), matching: find.byType(TextBubble));
          expect(oldestBubble, findsOneWidget);
          final initialBubbleTop = tester.getTopLeft(oldestBubble).dy;
          final retainedState = service.getMessageStateIfExists('m3');
          tester.view.viewInsets = const FakeViewPadding(bottom: 720);
          await tester.pump();
          expect(controller.scrollController.position.maxScrollExtent, greaterThan(0));
          controller.scrollController.jumpTo(controller.scrollController.position.maxScrollExtent);
          await tester.pump();
          expect(controller.scrollController.offset, greaterThan(0));
          expect(loader, findsNothing, reason: 'real programmatic positioning is not a user waiting for history');
          tester.view.viewInsets = const FakeViewPadding();
          await tester.pumpAndSettle();
          final retained = tester.element(row('m3'));
          await tester.pump();
          expect(tester.element(row('m3')), same(retained));
          await tester.drag(row('m3'), const Offset(0, 80));
          await tester.pump();
          expect(loader, findsOneWidget, reason: 'a user requesting older history still gets actual pending progress');
          // User overscroll may release offscreen rows; its message state survives.
          expect(service.getMessageStateIfExists('m3'), same(retainedState));
          chats.heldResponse!.complete([]);
          await tester.pumpAndSettle();
          expect(loader, findsNothing);
          expect(viewKey.currentState!.noMoreMessages, isTrue);
          expect(find.text('iMessage'), findsOneWidget);
          expect(
            tester.getTopLeft(oldestBubble).dy,
            initialBubbleTop,
            reason: 'history completion must not insert a header and move cached bubbles',
          );
          final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
          await tester.pumpWidget(const SizedBox.shrink());
          chats.heldResponse = Completer<List<dynamic>>();
          chats.requestStarted = Completer<void>();
          await tester.pumpWidget(app);
          await tester.runAsync(() => chats.requestStarted!.future.timeout(const Duration(seconds: 3)));
          await tester.pump();
          expect(chats.requests, 2);
          expect(loader, findsNothing, reason: 'reopening a previously checked chat stays quiet too');
          expect(find.text('iMessage'), findsOneWidget);
          expect(
            tester.getTopLeft(oldestBubble).dy,
            initialBubbleTop,
            reason: 'reopen starts with the same recorded header before its new network response',
          );
          chats.heldResponse!.complete([]);
          await tester.pumpAndSettle();
          expect(viewKey.currentState!.noMoreMessages, isTrue);
          expect(find.byType(MessageHolder), findsNWidgets(3));
          return;
        }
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
            expect(
              find.byType(MessageHolder).evaluate().length,
              lessThan(100),
              reason: 'a bounded viewport must not eagerly build the 1000-message history',
            );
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
          expect(
            tester.getTopLeft(row('m1')).dy,
            greaterThanOrEqualTo(headerBottom),
            reason: 'At the oldest scroll boundary the first row must clear the actual overlaid header',
          );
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
        if (history?.pending != null && !history!.pending!.isCompleted) {
          history.pending!.complete(_HistoryAdapter.response(200));
          await tester.pumpAndSettle();
        }
        if (chats.heldResponse != null && !chats.heldResponse!.isCompleted) {
          chats.heldResponse!.complete([]);
          await tester.pumpAndSettle();
        }
        await tester.pumpWidget(const SizedBox());
        service.releaseClient(fixtureOwner);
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
