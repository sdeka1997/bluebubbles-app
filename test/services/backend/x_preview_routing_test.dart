import 'dart:io';
import 'dart:typed_data';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/stable_preview_layout.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/misc/message_part_content.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/url_preview.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/text/text_bubble.dart';

import 'package:bluebubbles/database/models.dart' hide PayloadType;
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import '../../database/store/store_fixture.dart';

const urls = [
  'https://x.com/PurpyNFL/status/2129790466279243960',
  'https://x.com/ffdataroma/status/2129959719603196184?a=sY7JdhZrTBUfvOJxDwA&s=20',
];

class RecordingFetcher extends UrlMetadataFetcher {
  final calls = <String>[];
  @override
  Future<MetadataFetchResult> fetch(String rawUrl) async {
    calls.add(rawUrl);
    return const MetadataFetchResult.failure(MetadataFetchStatus.invalidUrl);
  }
}

void main() {
  for (final url in [...urls, 'http://x.com:8080/a?q=a,b!&s=20', ' https://x.com/a ']) {
    test('single HTTP URL preview: $url', () {
      final m = Message(text: url, isFromMe: true);
      expect(m.isLegacyUrlPreview, isTrue);
      expect(m.url, url.trim());
    });
  }
  for (final text in [
    'hello',
    'look https://x.com/a',
    'https://x.com/a next',
    'https://x.com/a\nhttps://x.com/b',
    'ftp://example.com/a',
    'javascript:alert(1)',
    'file:///tmp/a',
    'https://',
    'https://x.com/a b',
  ]) {
    test('not a single HTTP URL: $text', () {
      expect(Message(text: text, isFromMe: true).isLegacyUrlPreview, isFalse);
    });
  }
  storeTests((fixture) {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('x-preview-');
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
    });
    tearDown(() async {
      await GetIt.I.unregister<SettingsService>();
      await GetIt.I.unregister<FilesystemService>();
      dir.deleteSync(recursive: true);
    });
    testWidgets('location preview parts do not share timeline URL height memory', (tester) async {
      final state = MessageState(Message(guid: 'location-parts', isFromMe: true));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(extensions: const [BubbleText(bubbleText: TextStyle())]),
          home: Scaffold(
            body: MessageStateScope(
              messageState: state,
              child: Column(
                children: [
                  for (final name in ['first.vcf', 'second.vcf'])
                    UrlPreview(
                      data: UrlPreviewData(title: 'Shared location'),
                      file: PlatformFile(name: name, size: 0, bytes: Uint8List(0)),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(UrlPreview), findsNWidgets(2));
      expect(find.byType(StablePreviewLayout), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('production URL wrapper reacts to refresh and edit identities', (tester) async {
      SettingsSvc.settings.linkPreviewPolicy.value = LinkPreviewPolicy.never;
      MetadataHelper.fetcher = RecordingFetcher();
      final state = MessageState(Message(guid: 'preview-identity', text: 'https://example.com/post', isFromMe: true));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(extensions: const [BubbleText(bubbleText: TextStyle())]),
          home: Scaffold(
            body: MessageStateScope(
              messageState: state,
              child: UrlPreview(
                data: UrlPreviewData(originalUrl: 'https://example.com/post', title: 'Preview'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final original = tester.widget<StablePreviewLayout>(find.byType(StablePreviewLayout));
      expect(original.memory, same(state.previewLayoutMemory));
      state.dateEdited.value = ms(t0);
      await tester.pump();
      final edited = tester.widget<StablePreviewLayout>(find.byType(StablePreviewLayout));
      expect(edited.identity, isNot(original.identity));
      state.previewRefreshKey.value++;
      await tester.pump();
      final refreshed = tester.widget<StablePreviewLayout>(find.byType(StablePreviewLayout));
      expect(refreshed.identity, isNot(edited.identity));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    // Host routing/privacy coverage only: metadata fetch returns a labeled failure,
    // so these assertions do not claim remote metadata or image availability.
    for (final incoming in [false, true]) {
      for (final withPayload in [false, true]) {
        for (final policy in LinkPreviewPolicy.values) {
          testWidgets('mounted privacy incoming=$incoming payload=$withPayload policy=$policy', (tester) async {
            GetIt.I.registerSingleton<NavigatorService>(NavigatorService());
            addTearDown(() => GetIt.I.unregister<NavigatorService>());
            SettingsSvc.settings.linkPreviewPolicy.value = policy;
            final fetcher = RecordingFetcher();
            MetadataHelper.fetcher = fetcher;
            final url = incoming ? 'https://example.com/article?q=one&source=two' : urls.last;
            final current = Message(
              guid: 'privacy-routing',
              text: url,
              isFromMe: !incoming,
              hasDdResults: incoming,
              balloonBundleId: incoming ? 'com.apple.messages.URLBalloonProvider' : null,
              hasApplePayloadData: withPayload,
              payloadData: withPayload
                  ? PayloadData(
                      type: PayloadType.url,
                      urlData: [UrlPreviewData(originalUrl: url)],
                    )
                  : null,
            );
            final state = MessageState(current)..buildMessageParts();
            final chat = Chat(guid: 'iMessage;-;privacy-routing');
            final service = MessagesService(chat.guid)..chat = chat;
            service.updateFunc = (Message m, {String? oldGuid}) {};
            service.struct.addMessages([current]);
            service.messageStates[current.guid!] = state;
            Future<void> mount() async {
              await tester.pumpWidget(
                GetMaterialApp(
                  theme: ThemeData(extensions: const [BubbleText(bubbleText: TextStyle())]),
                  home: Scaffold(
                    body: ChatStateScope(
                      chatState: ChatState(chat),
                      child: MessageStateScope(
                        messageState: state,
                        child: MessagePartContent(messagePart: state.parts.single),
                      ),
                    ),
                  ),
                ),
              );
              await tester.pump();
              expect(find.byType(UrlPreview), findsOneWidget);
              expect(tester.getSize(find.byType(UrlPreview)).height, greaterThan(0));
              expect(tester.widget<UrlPreview>(find.byType(UrlPreview)).data.originalUrl, url);
              expect(tester.takeException(), isNull);
            }

            await mount();
            final mayFetch =
                policy == LinkPreviewPolicy.always || (policy == LinkPreviewPolicy.contactsOnly && !incoming);
            expect(fetcher.calls, mayFetch ? contains(url) : isEmpty);
            expect(fetcher.calls.every((value) => value == url), isTrue);
            service.updateMessage(Message(guid: current.guid, isFromMe: !incoming));
            await mount();
            expect(state.message.hasApplePayloadData, withPayload);
            if (incoming) {
              expect(state.message.balloonBundleId, 'com.apple.messages.URLBalloonProvider');
            }
            if (!mayFetch) expect(fetcher.calls, isEmpty);
            await tester.pumpWidget(const SizedBox());
          });
        }
      }
    }
    for (final text in ['ordinary text', 'ftp://example.com/a', 'look https://x.com/a']) {
      testWidgets('mounted non-preview remains text: $text', (tester) async {
        final state = MessageState(Message(guid: 'text', text: text, isFromMe: true))..buildMessageParts();
        await tester.pumpWidget(
          GetMaterialApp(
            theme: ThemeData(extensions: const [BubbleText(bubbleText: TextStyle())]),
            home: Scaffold(
              body: ChatStateScope(
                chatState: ChatState(Chat(guid: 'iMessage;-;text')),
                child: MessageStateScope(
                  messageState: state,
                  child: MessagePartContent(messagePart: state.parts.single),
                ),
              ),
            ),
          ),
        );
        expect(find.byType(TextBubble), findsOneWidget);
        expect(find.byType(UrlPreview), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      });
    }
    test('temporary URL promotion adopts authoritative Apple chronology', () {
      final appleDate = DateTime.utc(2026, 12, 25, 14, 30, 1, 304);
      final localPendingDate = appleDate.add(const Duration(seconds: 2));
      final followingTextDate = appleDate.add(const Duration(milliseconds: 372));
      final pending = Message(
        guid: 'temp-preview-chronology',
        text: urls.first,
        isFromMe: true,
        dateCreated: localPendingDate,
      );
      final accepted = Message(
        guid: 'real-preview-chronology',
        text: urls.first,
        isFromMe: true,
        dateCreated: appleDate,
      );

      final promoted = Message.merge(pending, accepted);
      final followingText = Message(
        guid: 'real-text-chronology',
        text: 'Merry Christmas!',
        isFromMe: true,
        dateCreated: followingTextDate,
      );

      expect(promoted.guid, 'real-preview-chronology');
      expect(promoted.dateCreated, appleDate);
      final sorted = [promoted, followingText]..sort(Message.sort);
      expect(sorted.map((message) => message.guid), ['real-text-chronology', 'real-preview-chronology']);
    });

    test('authoritative chronology replacement is limited to complete temp promotion', () {
      final retainedDate = DateTime.utc(2026, 12, 25, 14, 30, 3, 304);
      final olderDate = retainedDate.subtract(const Duration(seconds: 2));

      final permanent = Message(guid: 'real-existing', dateCreated: retainedDate);
      Message.merge(permanent, Message(guid: 'real-existing', dateCreated: olderDate));
      expect(permanent.dateCreated, retainedDate);

      final stillTemporary = Message(guid: 'temp-existing', dateCreated: retainedDate);
      Message.merge(stillTemporary, Message(guid: 'temp-replacement', dateCreated: olderDate));
      expect(stillTemporary.dateCreated, retainedDate);

      final promotionWithoutDate = Message(guid: 'temp-no-date', dateCreated: retainedDate);
      Message.merge(promotionWithoutDate, Message(guid: 'real-no-date'));
      expect(promotionWithoutDate.dateCreated, retainedDate);
    });

    test('incoming needs detection; Apple payload and balloon survive sparse copies', () {
      final message = Message(guid: 'incoming', text: urls.first, isFromMe: false);
      expect(message.isLegacyUrlPreview, isFalse);
      final payload = PayloadData(
        type: PayloadType.url,
        urlData: [UrlPreviewData(originalUrl: urls.first)],
      );
      Message.merge(
        message,
        Message(
          guid: 'incoming',
          isFromMe: false,
          balloonBundleId: 'com.apple.messages.URLBalloonProvider',
          hasDdResults: true,
          hasApplePayloadData: true,
          payloadData: payload,
        ),
      );
      expect(message.isLegacyUrlPreview, isTrue);
      Message.merge(message, Message(guid: 'incoming', isFromMe: false));
      expect(message.payloadData, same(payload));
      expect(message.hasApplePayloadData, isTrue);
      expect(message.balloonBundleId, 'com.apple.messages.URLBalloonProvider');
    });
    for (final url in urls) {
      testWidgets('mounted real content routes pending/accepted/balloon $url', (tester) async {
        GetIt.I.registerSingleton<NavigatorService>(NavigatorService());
        addTearDown(() => GetIt.I.unregister<NavigatorService>());
        final fetcher = RecordingFetcher();
        MetadataHelper.fetcher = fetcher;
        final chat = Chat(guid: 'iMessage;-;mounted');
        final current = Message(guid: 'temp-mounted', text: url, isFromMe: true, dateCreated: ms(t0));
        final state = MessageState(current)..buildMessageParts();
        final service = MessagesService(chat.guid)..chat = chat;
        service.updateFunc = (Message m, {String? oldGuid}) {};
        service.struct.addMessages([current]);
        service.messageStates[current.guid!] = state;
        Future<void> mount() async {
          await tester.pumpWidget(
            GetMaterialApp(
              theme: ThemeData(extensions: const [BubbleText(bubbleText: TextStyle())]),
              home: Scaffold(
                body: ChatStateScope(
                  chatState: ChatState(chat),
                  child: MessageStateScope(
                    messageState: state,
                    child: MessagePartContent(messagePart: state.parts.single),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.byType(UrlPreview), findsOneWidget);
          expect(tester.widget<UrlPreview>(find.byType(UrlPreview)).data.originalUrl, url);
          expect(tester.takeException(), isNull);
        }

        await mount();
        expect(fetcher.calls, contains(url));
        service.updateMessage(Message(guid: 'real-mounted', isFromMe: true), oldGuid: 'temp-mounted');
        await mount();
        service.updateMessage(
          Message(
            guid: 'real-mounted',
            isFromMe: true,
            balloonBundleId: 'com.apple.messages.URLBalloonProvider',
            hasDdResults: true,
          ),
        );
        await mount();
        expect(state.message.balloonBundleId, 'com.apple.messages.URLBalloonProvider');
        await tester.pumpWidget(const SizedBox());
      });

      test('real service pending acceptance late balloon: $url', () async {
        final chat = await fixture().chat('iMessage;-;preview');
        await fixture().message('temp-preview', chat, t0, edit: (m) => m.text = url);
        final current = (await fixture().store.messageByGuid('temp-preview'))!;
        final state = MessageState(current)..buildMessageParts();
        final service = MessagesService(chat.guid)..chat = chat;
        service.updateFunc = (Message m, {String? oldGuid}) {};
        service.struct.addMessages([current]);
        service.messageStates[current.guid!] = state;
        service.updateMessage(
          Message(guid: 'real-preview', text: url, isFromMe: true, dateCreated: ms(t0)),
          oldGuid: 'temp-preview',
        );
        service.updateMessage(
          Message(
            guid: 'real-preview',
            isFromMe: true,
            balloonBundleId: 'com.apple.messages.URLBalloonProvider',
            hasDdResults: true,
            hasApplePayloadData: true,
          ),
        );
        for (final m in [state.message, service.struct.getMessage('real-preview')!]) {
          expect(m.balloonBundleId, 'com.apple.messages.URLBalloonProvider');
          expect(m.hasApplePayloadData, isTrue);
          expect(m.isLegacyUrlPreview, isTrue);
        }
        service.updateMessage(Message(guid: 'real-preview', isFromMe: true, dateRead: ms(t0 + 1)));
        expect(state.message.balloonBundleId, 'com.apple.messages.URLBalloonProvider');
        expect(state.message.hasApplePayloadData, isTrue);
        expect(state.message.url, url);
      });
    }
  });
}
