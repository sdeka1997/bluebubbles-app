import 'dart:io';

// Native window chrome is unavailable in flutter_tester.
// ignore: depend_on_referenced_packages
import 'package:bitsdojo_window_platform_interface/bitsdojo_window_platform_interface.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/message_popup.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/timestamp/delivered_indicator.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_theme_actions.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';

import '../database/store/store_fixture.dart';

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

void main() {
  for (final (label, skin, sent, evidence, notice) in [
    ('Material updated', Skins.Material, false, true, 'Send status updated.'),
    ('Cupertino unchanged', Skins.iOS, false, false, 'No newer send status is available.'),
    ('Material already sent', Skins.Material, true, true, ''),
    ('SQLite ahead at tap', Skins.Material, false, false, 'Showing the send status already on this device.'),
    ('SQLite receipt during GET', Skins.iOS, false, true, 'Showing the send status already on this device.'),
    ('Optimistic bookmark during GET', Skins.Material, false, true, 'Send status updated.'),
  ]) {
    testWidgets('$label: production message menu and visible status', (tester) async {
      final aheadAtTap = label == 'SQLite ahead at tap';
      final racedReceipt = label == 'SQLite receipt during GET';
      final optimisticBookmark = label == 'Optimistic bookmark during GET';
      final localReceipt = aheadAtTap || racedReceipt;
      final gated = racedReceipt || optimisticBookmark;
      final original = BitsdojoWindowPlatform.instance;
      BitsdojoWindowPlatform.instance = _WindowPlatform();
      Get.testMode = true;
      final fixture = SqliteFixture();
      MessagingStore.use(fixture.store);
      final dir = Directory.systemTemp.createTempSync('refresh-status-menu-');
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = (Settings()..skin.value = skin));
      final prefs = SharedPreferencesService();
      prefs.theme = _ThemePreferences(prefs);
      GetIt.I.registerSingleton<SharedPreferencesService>(prefs);
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
      GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
      GetIt.I.registerSingleton<ThemesService>(ThemesService());
      GetIt.I.registerSingleton<NavigatorService>(NavigatorService());
      GetIt.I.registerSingleton<SocketService>(SocketService());
      GetIt.I.registerSingleton<LifecycleService>(LifecycleService());
      GetIt.I.registerSingleton<OutgoingMessageHandler>(OutgoingMessageHandler());
      final requests = <RequestOptions>[];
      late final Chat chat;
      late final Message current;
      await tester.runAsync(() async {
        chat = await fixture.chat('iMessage;-;menu@example.test');
        final target = await fixture.message(
          'real-menu',
          chat,
          t0,
          appleChatGuid: chat.guid,
          edit: (m) => m.isSent = sent,
        );
        current = (await fixture.store.messageByGuid(target.guid!))!;
      });
      Future<void> persistReceipt() => fixture.db.write(
        (tx) => tx.execute('UPDATE messages SET date_read_us = ? WHERE id = ?', [(t0 + 1) * 1000, current.id]),
      );
      Future<void> forbidRefreshWrites() => fixture.db.write(
        (tx) => tx.execute(
          "CREATE TRIGGER forbid_refresh BEFORE UPDATE ON messages "
          "BEGIN SELECT RAISE(ABORT, 'refresh must not write'); END",
        ),
      );
      void Function()? releaseResponse;
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (request, handler) {
              requests.add(request);
              void respond() => handler.resolve(
                Response(
                  requestOptions: request,
                  statusCode: 200,
                  data: {
                    'status': 200,
                    'data': {
                      'guid': current.guid,
                      'isFromMe': true,
                      'error': 0,
                      'isSent': evidence,
                      'chats': [
                        {'guid': chat.guid},
                      ],
                    },
                  },
                ),
              );
              if (gated) {
                releaseResponse = respond;
              } else {
                respond();
              }
            },
          ),
        );
      final http = HttpService()
        ..originOverride = 'https://example.test'
        ..dio = dio;
      GetIt.I.registerSingleton<HttpService>(http..message = MessageApi(http));
      final controller = ConversationViewController(chat);
      final service = registerMessagesSvc(
        MessagesService(chat.guid)
          ..chat = chat
          ..updateFunc = (_, {oldGuid}) {},
      );
      final bubble = MessageState(current)..buildMessageParts();
      if (!optimisticBookmark) service.struct.addMessages([current]);
      // A distinct thread owner must be updated in place, without erasing its local fields.
      final threadOwner = (await tester.runAsync(() => fixture.store.messageByGuid(current.guid!)))!;
      service.struct.addThreadOriginator(threadOwner);
      service.messageStates[current.guid!] = bubble;
      final tileOwner = (await tester.runAsync(() => fixture.store.messageByGuid(current.guid!)))!;
      final tile = ChatState(Chat(guid: chat.guid, chatIdentifier: 'Fixture'))..updateLatestMessageInternal(tileOwner);
      ChatsSvc.chatStates[chat.guid] = tile;
      try {
        await tester.pumpWidget(
          GetMaterialApp(
            theme: ThemesService.whiteLightTheme,
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: TextButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => MessagePopup(
                          childPosition: const Offset(400, 250),
                          size: const Size(120, 40),
                          part: bubble.parts.first,
                          controller: bubble,
                          cvController: controller,
                          priorFocus: null,
                          serverDetails: const MessagePopupServerDetails(
                            minSierra: false,
                            minBigSur: false,
                            minSequoia: false,
                            supportsOriginalDownload: false,
                          ),
                          sendTapback: ([_, _]) {},
                          widthContext: () => context,
                          child: const Text('Preview'),
                        ),
                      ),
                    ),
                    child: MessageStateScope(messageState: bubble, child: const DeliveredIndicator(forceShow: true)),
                  ),
                ),
              ),
            ),
          ),
        );
        Finder status(String prefix) => find.textContaining(RegExp('^$prefix'), findRichText: true);
        expect(status(sent ? 'Sent ' : 'Sending'), findsOneWidget);
        await tester.tap(status(sent ? 'Sent ' : 'Sending'));
        await tester.pumpAndSettle();
        final more = skin == Skins.iOS ? find.text('More...') : find.byType(PopupMenuButton<int>);
        await tester.tap(more);
        await tester.pumpAndSettle();
        final refresh = find.text('Refresh send status');
        expect(requests, isEmpty);
        if (sent) {
          expect(refresh, findsNothing);
          return;
        }
        expect(refresh, findsOneWidget);
        if (aheadAtTap) {
          await tester.runAsync(() async {
            await persistReceipt();
            await forbidRefreshWrites();
          });
        }
        await tester.tap(refresh);
        Future<void> waitFor(bool Function() condition) async {
          final stopwatch = Stopwatch()..start();
          while (!condition() && stopwatch.elapsed < const Duration(seconds: 15)) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
            await tester.pump(const Duration(milliseconds: 15));
          }
        }

        if (gated) {
          await waitFor(() => releaseResponse != null);
          expect(releaseResponse, isNotNull);
          if (racedReceipt) {
            await tester.runAsync(() async {
              await persistReceipt();
              await forbidRefreshWrites();
            });
          } else {
            // Same synchronous projection as the bookmark action, with its queued
            // persistence still pending while the refresh reads SQLite.
            bubble.updateIsBookmarkedInternal(true);
            threadOwner.dateRead = ms(t0 + 2);
            threadOwner.text = 'local thread content';
            tileOwner.metadata = {'local': 'tile value'};
            expect(bubble.message.isBookmarked, isTrue);
            expect((await tester.runAsync(() => fixture.store.messageByGuid(current.guid!)))!.isBookmarked, isFalse);
          }
          releaseResponse!();
        }
        await waitFor(
          () =>
              find.text(notice).evaluate().isNotEmpty ||
              find.text('No newer send status is available.').evaluate().isNotEmpty,
        );
        if (aheadAtTap) {
          expect(requests, isEmpty);
        } else {
          expect(requests.single.method, 'GET');
          expect(requests.single.uri.path, '/api/v1/message/real-menu');
          expect(requests.single.queryParameters['with'], 'chat');
        }
        final expected = localReceipt
            ? MessageSendStatus.read
            : (evidence ? MessageSendStatus.sent : MessageSendStatus.pending);
        final saved = await tester.runAsync(() => fixture.store.messageByGuid(current.guid!));
        expect(saved!.sendStatus, expected);
        if (localReceipt) expect(status('Read '), findsOneWidget);
        expect(find.text(notice), findsOneWidget);
        if (optimisticBookmark) {
          expect(bubble.message.isBookmarked, isTrue, reason: 'status refresh must not copy the persisted bookmark');
          expect(bubble.isBookmarked.value, isTrue);
          expect(saved.isBookmarked, isFalse);
        }
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pumpAndSettle();
        expect(status(localReceipt ? 'Read ' : (evidence ? 'Sent ' : 'Sending')), findsOneWidget);
        expect(find.byType(MessagePopup), findsNothing);
        expect(bubble.message.sendStatus, expected);
        expect(tile.latestMessage.value, same(tileOwner));
        expect(tile.latestMessage.value!.sendStatus, expected);
        expect(tile.latestMessageStatus.value, tileOwner.indicatorToShow);
        expect(service.struct.existingMessages(current.guid!), contains(same(threadOwner)));
        if (optimisticBookmark) {
          expect(threadOwner.sendStatus, MessageSendStatus.read);
          expect(threadOwner.dateRead, ms(t0 + 2));
          expect(threadOwner.text, 'local thread content');
          expect(tileOwner.metadata, {'local': 'tile value'});
          expect(service.struct.getMessage(current.guid!), isNull, reason: 'thread-only parent must not be inserted');
        } else {
          expect(threadOwner.sendStatus, expected);
        }
      } finally {
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        Get.closeAllSnackbars();
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());
        Get.reset();
        controller.focusNode.dispose();
        controller.textController.dispose();
        await tester.runAsync(() async {
          await fixture.db.close();
          await GetIt.I.reset();
        });
        dio.close(force: true);
        dir.deleteSync(recursive: true);
        BitsdojoWindowPlatform.instance = original;
      }
    });
  }
}
