import 'dart:convert';

import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/cupertino_url_preview.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/url_preview_controller.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reply/reply_bubble.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

const _url = 'https://example.com/post';
const _title = 'Post title';
const _description =
    'A post with enough text to wrap in a narrow preview card. '
    'The card should show a short excerpt without growing indefinitely. '
    'More of the post follows after the first few lines.';

void main() {
  setUp(() => GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings()));
  tearDown(() => GetIt.I.unregister<SettingsService>());

  testWidgets('timeline hero shows a bounded Apple summary under the title', (tester) async {
    final controller = _controller(tester, title: _title, summary: _description);
    controller.content.value = PlatformFile(
      name: 'artwork.png',
      size: 69,
      bytes: base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMImf4AAAMOAcytk7ydAAAAAElFTkSuQmCC',
      ),
    );
    controller.fetchedMetadata.value = const UrlMetadata(description: 'Not the Apple summary');
    await _mount(tester, controller);

    expect(controller.layout, UrlPreviewLayout.hero);
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('Not the Apple summary'), findsNothing);
    final summary = find.text(_description);
    expect(summary, findsOneWidget);
    expect(tester.widget<Text>(summary).maxLines, 3);
    expect(tester.widget<Text>(summary).overflow, TextOverflow.ellipsis);
    expect(tester.getTopLeft(summary).dy, greaterThan(tester.getTopLeft(find.text(_title)).dy));
    expect(tester.getTopLeft(find.text('example.com')).dy, greaterThan(tester.getTopLeft(summary).dy));
  });

  testWidgets('existing bare card shows a fetched description as compact metadata', (tester) async {
    final controller = _controller(tester, summary: '  \n ');
    await _mount(tester, controller);
    expect(controller.layout, UrlPreviewLayout.bare);
    expect(find.text(_url), findsOneWidget);

    controller.fetchedMetadata.value = const UrlMetadata(description: _description);
    await tester.pump();
    expect(controller.layout, UrlPreviewLayout.compact);
    expect(find.text('example.com'), findsOneWidget);
    expect(find.text(_description), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  for (final (label, summary, inReply, timeline, location) in [
    ('metadata without a summary', null, false, true, false),
    ('metadata with a blank summary', ' \n ', false, true, false),
    ('summary repeating the displayed title', '  POST\ntitle  ', false, true, false),
    ('reply preview', _description, true, true, false),
    ('details preview', _description, false, false, false),
    ('location preview', _description, false, true, true),
  ]) {
    testWidgets('$label keeps the title and site without a summary', (tester) async {
      final controller = _controller(tester, title: _title, summary: summary, location: location);
      if (location) controller.dataOverride.value = controller.data;
      await _mount(tester, controller, inReply: inReply, timeline: timeline);

      expect(controller.layout, UrlPreviewLayout.compact);
      expect(find.text(_title), findsOneWidget);
      expect(find.text('example.com'), findsOneWidget);
      expect(find.byType(Text), findsNWidgets(2));
    });
  }
}

UrlPreviewController _controller(WidgetTester tester, {String? title, String? summary, bool location = false}) {
  final controller = UrlPreviewController(
    data: UrlPreviewData(originalUrl: _url, title: title, summary: summary, siteName: 'example.com'),
    file: location ? PlatformFile(name: 'location.vcf', size: 0) : null,
    vsync: tester,
  );
  addTearDown(controller.dispose);
  return controller;
}

// Mount the real skin and scopes. Seed resolved controller state directly so
// the test exercises rendering, not fetch policies, the cache, or downloads.
Future<void> _mount(
  WidgetTester tester,
  UrlPreviewController controller, {
  bool inReply = false,
  bool timeline = true,
}) async {
  Widget card = CupertinoUrlPreview(controller: controller);
  if (timeline) {
    card = MessageStateScope(
      messageState: MessageState(Message(text: _url, isFromMe: true)),
      child: card,
    );
  }
  if (inReply) card = ReplyScope(child: card);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(child: SizedBox(width: 220, child: card)),
      ),
    ),
  );
}
