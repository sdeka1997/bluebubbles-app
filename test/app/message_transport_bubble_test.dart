import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/text/text_bubble.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reply/reply_bubble.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/misc/tail_clipper.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

const _colors = BubbleColors(
  iMessageBubbleColor: Color(0xff1982fc),
  oniMessageBubbleColor: Color(0xfff0f8ff),
  smsBubbleColor: Color(0xff43cc47),
  onSmsBubbleColor: Color(0xff002900),
  receivedBubbleColor: Color(0xffe9e9ea),
  onReceivedBubbleColor: Color(0xff111111),
);

// Keep the real renderer and span builders without subscribing to the host keyboard plugin.
class _RenderOnlyConversation extends ConversationViewController {
  _RenderOnlyConversation(super.chat);

  @override
  // ignore: must_call_super
  void onInit() {}
}

void main() {
  final box = find.descendant(of: find.byType(TextBubble), matching: find.byType(Container));
  final body = find.descendant(of: find.byType(TextBubble), matching: find.byType(RichText));

  Future<MessageState> mount(
    WidgetTester tester, {
    required String? service,
    String filingChat = 'iMessage;-;fixture',
    bool outgoing = true,
    Skins skin = Skins.iOS,
    bool pending = false,
    bool quote = false,
    BubbleColors colors = _colors,
    ColorScheme? scheme,
  }) async {
    final settings = SettingsService()..settings = Settings();
    settings.settings
      ..skin.value = skin
      ..smartReply.value = false
      ..colorfulBubbles.value = false;
    GetIt.I.registerSingleton<SettingsService>(settings);
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService());
    GetIt.I.registerSingleton<ThemesService>(ThemesService());
    addTearDown(() => GetIt.I.unregister<SettingsService>());
    addTearDown(() => GetIt.I.unregister<FilesystemService>());
    addTearDown(() => GetIt.I.unregister<ThemesService>());
    addTearDown(() => Get.reset());

    final chat = Chat(guid: filingChat);
    Get.put<ConversationViewController>(_RenderOnlyConversation(chat), tag: chat.guid);
    addTearDown(() => Get.delete<ConversationViewController>(tag: chat.guid, force: true));
    final message = Message(guid: pending ? 'temp-bubble-fixture' : 'bubble-fixture', text: 'Fixture body', isFromMe: outgoing, service: service,
      isSent: pending ? false : null,
    )
      ..chat.target = chat;
    final state = MessageState(message);
    if (quote) state.buildMessageParts();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: scheme,
          extensions: [
            colors,
            const BubbleText(bubbleText: TextStyle(fontSize: 16)),
          ],
        ),
        home: Center(
          child: MessageStateScope(
            messageState: state,
            child: quote
                ? ReplyBubble(
                    part: 0,
                    showAvatar: false,
                    cvController: Get.find<ConversationViewController>(tag: chat.guid),
                  )
                : TextBubble(message: MessagePart(part: 0, text: message.text)),
          ),
        ),
      ),
    );
    return state;
  }

  void expectInk(WidgetTester tester, Color? color) {
    final inks = <Color?>[];
    tester.widget<RichText>(body).text.visitChildren((span) {
      inks.add(span.style?.color);
      return true;
    });
    expect(inks, isNotEmpty);
    expect(inks, everyElement(color));
  }

  for (final (service, filingChat, fill, ink) in [
    ('iMessage', 'SMS;-;fixture', _colors.iMessageBubbleColor, _colors.oniMessageBubbleColor),
    ('SMS', 'iMessage;-;fixture', _colors.smsBubbleColor, _colors.onSmsBubbleColor),
    ('rcs', 'iMessage;-;fixture', _colors.smsBubbleColor, _colors.onSmsBubbleColor),
    (null, 'iMessage;-;fixture', _colors.receivedBubbleColor, _colors.onReceivedBubbleColor),
    ('future-transport', 'SMS;-;fixture', _colors.receivedBubbleColor, _colors.onReceivedBubbleColor),
  ]) {
    testWidgets('outgoing $service fill and text ignore the filing chat', (tester) async {
      await mount(tester, service: service, filingChat: filingChat);
      expect(tester.widget<Container>(box).color, fill);
      expectInk(tester, ink); // Initial spans.
      await tester.pumpAndSettle();
      expectInk(tester, ink); // Enriched spans.
    });
  }

  testWidgets('an already mounted bubble recolors when a refresh supplies its service', (tester) async {
    final state = await mount(tester, service: null);
    expect(tester.widget<Container>(box).color, _colors.receivedBubbleColor);
    state.updateFromMessage(Message(guid: state.message.guid, service: 'RCS', isFromMe: true));
    await tester.pumpAndSettle();
    expect(tester.widget<Container>(box).color, _colors.smsBubbleColor);
    expectInk(tester, _colors.onSmsBubbleColor);
    // A partial refresh with no service must not erase the recorded transport.
    state.updateFromMessage(Message(guid: state.message.guid, isFromMe: true));
    await tester.pumpAndSettle();
    expect(tester.widget<Container>(box).color, _colors.smsBubbleColor);
    expectInk(tester, _colors.onSmsBubbleColor);
  });

  testWidgets('incoming remains neutral even with a recorded service', (tester) async {
    await mount(tester, service: 'RCS', outgoing: false);
    await tester.pumpAndSettle();
    final gradient = (tester.widget<Container>(box).decoration! as BoxDecoration).gradient!;
    expect(gradient.colors, everyElement(_colors.receivedBubbleColor));
    expectInk(tester, _colors.onReceivedBubbleColor);
  });

  testWidgets('Material keeps its existing filing-chat palette', (tester) async {
    await mount(tester, service: 'RCS', skin: Skins.Material);
    await tester.pumpAndSettle();
    expect(tester.widget<Container>(box).color, _colors.iMessageBubbleColor);
    expectInk(tester, _colors.oniMessageBubbleColor);
  });

  testWidgets('unconfirmed pending transport uses the neutral loading surface, never a black received fill', (
    tester,
  ) async {
    final colors = _colors.copyWith(receivedBubbleColor: Colors.black);
    final scheme = ColorScheme.fromSeed(seedColor: Colors.blue, brightness: Brightness.dark);
    final state = await mount(tester, service: null, pending: true, colors: colors, scheme: scheme);
    expect(tester.widget<Container>(box).color, scheme.surfaceContainerHighest);
    expect(state.service, isNull, reason: 'presentation must not invent a confirmed transport');
  });

  testWidgets('a pending known transport keeps its configured bubble color', (tester) async {
    await mount(tester, service: 'iMessage', pending: true);
    expect(tester.widget<Container>(box).color, _colors.iMessageBubbleColor);
  });

  testWidgets('quoted reply uses the recorded transport palette instead of a black primary', (tester) async {
    final scheme = ColorScheme.fromSeed(seedColor: Colors.blue).copyWith(primary: Colors.black);
    await mount(tester, service: 'iMessage', quote: true, scheme: scheme);
    Color color() => tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((widget) => widget.painter)
        .whereType<TailPainter>()
        .single
        .color;
    expect(color(), _colors.iMessageBubbleColor);
  });

  testWidgets('quoted reply refreshes after previously unknown transport hydrates', (tester) async {
    final state = await mount(tester, service: null, quote: true);
    Color color() => tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((widget) => widget.painter)
        .whereType<TailPainter>()
        .single
        .color;
    expect(color(), _colors.receivedBubbleColor);
    state.updateFromMessage(Message(guid: state.message.guid, service: 'RCS', isFromMe: true));
    await tester.pumpAndSettle();
    expect(color(), _colors.smsBubbleColor);
  });
}
