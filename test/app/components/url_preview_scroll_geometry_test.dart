import 'dart:async';
import 'dart:convert';
import 'package:bluebubbles/services/ui/message/preview_layout_memory.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/stable_preview_layout.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/cupertino_url_preview.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/url_preview_controller.dart';

class CardRow extends StatefulWidget {
  const CardRow({super.key, required this.gate, required this.memory});
  final PreviewLayoutMemory memory;
  final Future<void>? gate;
  @override
  State<CardRow> createState() => CardRowState();
}

class CardRowState extends State<CardRow> with TickerProviderStateMixin {
  late UrlPreviewController controller;
  final state = MessageState(Message(text: 'https://example.com/post', isFromMe: true));
  void artwork() {
    controller.content.value = PlatformFile(
      name: 'art.png',
      size: 69,
      bytes: base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMImf4AAAMOAcytk7ydAAAAAElFTkSuQmCC',
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    controller = UrlPreviewController(
      data: UrlPreviewData(originalUrl: 'https://example.com/post', title: 'Preview title', siteName: 'example.com'),
      file: null,
      vsync: this,
    );
    if (widget.gate == null) {
      artwork();
    } else {
      widget.gate!.then((_) {
        if (mounted) artwork();
      });
    }
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MessageStateScope(
    messageState: state,
    child: StablePreviewLayout(
      memory: widget.memory,
      identity: 'test-preview',
      child: CupertinoUrlPreview(controller: controller),
    ),
  );
}

void main() {
  setUp(() => GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings()));
  tearDown(() => GetIt.I.unregister<SettingsService>());
  testWidgets('measured preview height invalidates for width and content changes', (tester) async {
    final memory = PreviewLayoutMemory();
    Future<void> mount(double width, double height, int revision) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: width,
              child: StablePreviewLayout(
                memory: memory,
                identity: revision,
                child: SizedBox(key: const ValueKey('content'), height: height),
              ),
            ),
          ),
        ),
      ),
    );
    await mount(220, 200, 0);
    expect(tester.getSize(find.byKey(const ValueKey('content'))).height, 200);
    await mount(220, 60, 0);
    expect(tester.getSize(find.byKey(const ValueKey('content'))).height, 200);
    await mount(300, 60, 0);
    expect(tester.getSize(find.byKey(const ValueKey('content'))).height, 60);
    await mount(300, 200, 0);
    await mount(300, 60, 1);
    expect(tester.getSize(find.byKey(const ValueKey('content'))).height, 60);
    await tester.pumpWidget(const SizedBox());
  });
  for (final delayed in [false, true]) {
    testWidgets('real Cupertino card returning delayed=$delayed', (tester) async {
      final scroll = ScrollController();
      final gate = Completer<void>();
      final memory = PreviewLayoutMemory();
      bool returning = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(extensions: const [BubbleText(bubbleText: TextStyle())]),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 220,
                height: 600,
                child: CustomScrollView(
                  controller: scroll,
                  reverse: true,
                  scrollCacheExtent: const ScrollCacheExtent.pixels(500),
                  slivers: [
                    SliverAnimatedList(
                      initialItemCount: 40,
                      itemBuilder: (_, index, animation) => index == 8
                          ? CardRow(
                              key: const ValueKey('preview'),
                              memory: memory,
                              gate: delayed && returning ? gate.future : null,
                            )
                          : SizedBox(height: 100, child: Text('row-$index')),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      scroll.jumpTo(2300);
      await tester.pump();
      expect(find.byType(CardRow), findsNothing);
      returning = true;
      scroll.jumpTo(600);
      await tester.pump();
      await tester.pump();
      expect(find.byType(CardRow), findsOneWidget);
      final before = tester.getTopLeft(find.text('row-9')).dy;
      final heightBefore = tester.getSize(find.byType(CardRow)).height;
      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final after = tester.getTopLeft(find.text('row-9')).dy;
      final heightAfter = tester.getSize(find.byType(CardRow)).height;
      expect(heightBefore, 171);
      expect(heightAfter, heightBefore);
      expect(after, before, reason: 'restoring an evicted preview must not move surrounding messages');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      scroll.dispose();
    });
  }
}
