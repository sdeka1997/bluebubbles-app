import 'dart:ui' as ui;
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reaction/reaction.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reaction/reaction_clipper.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reaction/reaction_glyph.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

// Keep all palette colors distinct, including the legacy primary pair.
const _colors = BubbleColors(
  iMessageBubbleColor: Color(0xff1982fc),
  oniMessageBubbleColor: Color(0xfff0f8ff),
  smsBubbleColor: Color(0xff43cc47),
  onSmsBubbleColor: Color(0xff002900),
  receivedBubbleColor: Color(0xffe9e9ea),
  onReceivedBubbleColor: Color(0xff111111),
);
final _theme = ThemeData(extensions: const [_colors]);

Message _reaction(String? service, {bool outgoing = true, bool? sent, String type = 'like'}) => Message(
  guid: 'reaction-guid',
  associatedMessageGuid: 'target-guid',
  associatedMessageType: type,
  isFromMe: outgoing,
  isSent: sent,
  service: service,
);

Future<MessageState> _mount(
  WidgetTester tester,
  Message reaction, {
  String targetService = 'iMessage',
  Skins skin = Skins.iOS,
  bool scoped = true,
  ThemeData? themeOverride,
  GlobalKey? imageKey,
}) async {
  final settings = SettingsService()..settings = Settings();
  settings.settings.skin.value = skin;
  GetIt.I.registerSingleton<SettingsService>(settings);
  addTearDown(() => GetIt.I.unregister<SettingsService>());
  addTearDown(() => Get.reset());

  final chat = Chat(guid: '$targetService;-;fixture');
  final target = Message(guid: 'target-guid', service: targetService, isFromMe: false)..chat.target = chat;
  final state = MessageState(target)..updateAssociatedMessagesInternal([reaction]);
  final service = Get.put(MessagesService(chat.guid), tag: chat.guid);
  service.messageStates[target.guid!] = state;
  final badge = ReactionWidget(reaction: reaction);
  await tester.pumpWidget(
    MaterialApp(
      theme: themeOverride ?? _theme,
      home: Center(
        child: imageKey == null
            ? (scoped ? MessageStateScope(messageState: state, child: badge) : badge)
            : RepaintBoundary(
                key: imageKey,
                child: ColoredBox(
                  color: Colors.white,
                  child: SizedBox(
                    width: 100,
                    height: 100,
                    child: Center(
                      child: MessageStateScope(messageState: state, child: badge),
                    ),
                  ),
                ),
              ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return state;
}

void _expectBadge(WidgetTester tester, Color? fill, Color? ink) {
  final clip = find.byWidgetPredicate((w) => w is ClipPath && w.clipper is ReactionClipper);
  final container = find.descendant(of: clip, matching: find.byType(Container));
  expect(tester.widget<Container>(container).color, fill);
  expect(tester.widget<ReactionGlyph>(find.byType(ReactionGlyph)).color, ink);
}

void main() {
  for (final (service, targetService, fill, ink) in [
    ('iMessage', 'SMS', _colors.iMessageBubbleColor, _colors.oniMessageBubbleColor),
    ('SMS', 'iMessage', _colors.smsBubbleColor, _colors.onSmsBubbleColor),
    ('rcs', 'iMessage', _colors.smsBubbleColor, _colors.onSmsBubbleColor),
    (null, 'RCS', _colors.receivedBubbleColor, _colors.onReceivedBubbleColor),
    ('future-transport', 'iMessage', _colors.receivedBubbleColor, _colors.onReceivedBubbleColor),
  ]) {
    testWidgets('outgoing $service badge uses the Tapback service, not the target', (tester) async {
      await _mount(tester, _reaction(service), targetService: targetService);
      _expectBadge(tester, fill, ink);
    });
  }

  testWidgets('a mounted outgoing badge updates its color as its service is confirmed', (tester) async {
    final state = await _mount(tester, _reaction(null, sent: false));
    _expectBadge(tester, _theme.colorScheme.surfaceContainerHighest, _theme.colorScheme.onSurfaceVariant);
    state.updateAssociatedMessageInternal(_reaction('RCS', sent: true));
    await tester.pumpAndSettle();
    _expectBadge(tester, _colors.smsBubbleColor, _colors.onSmsBubbleColor);
  });

  testWidgets('pending preserves the outgoing fill and love retains its pink glyph', (tester) async {
    await _mount(tester, _reaction('RCS', sent: false, type: 'love'));
    _expectBadge(tester, _colors.smsBubbleColor, Colors.pink);
  });

  testWidgets('an outgoing emoji retains its original colors', (tester) async {
    await _mount(tester, _reaction('SMS', type: '🥪'));
    _expectBadge(tester, _colors.smsBubbleColor, _colors.onSmsBubbleColor);
    expect(tester.widget<Text>(find.text('🥪')).style!.color, isNull);
  });

  testWidgets('incoming badges retain their existing neutral palette', (tester) async {
    await _mount(tester, _reaction('iMessage', outgoing: false));
    _expectBadge(tester, _colors.receivedBubbleColor, _theme.colorScheme.onSurfaceVariant);
  });

  testWidgets('Material keeps its outgoing primary fill', (tester) async {
    await _mount(tester, _reaction('RCS'), skin: Skins.Material);
    final box = tester.widget<Container>(
      find.descendant(of: find.byType(ReactionWidget), matching: find.byType(Container)),
    );
    expect((box.decoration! as BoxDecoration).color, _theme.colorScheme.primary);
  });

  testWidgets('the unscoped settings picker retains its selection style', (tester) async {
    await _mount(tester, _reaction(null), scoped: false);
    _expectBadge(tester, _theme.colorScheme.primary, _theme.colorScheme.onPrimary);
  });

  testWidgets('reaction badge does not paint a black rim over a different conversation backdrop', (tester) async {
    final key = GlobalKey();
    await _mount(
      tester,
      _reaction('iMessage'),
      imageKey: key,
      themeOverride: _theme.copyWith(colorScheme: _theme.colorScheme.copyWith(surface: Colors.black)),
    );
    final clip = find.byWidgetPredicate((widget) => widget is ClipPath && widget.clipper is ReactionClipper);
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final point = tester.getTopLeft(clip) - tester.getTopLeft(find.byKey(key)) + const Offset(28.5, 13.5);
    final image = (await tester.runAsync(() => boundary.toImage()))!;
    final bytes = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    final index = (point.dy.floor() * image.width + point.dx.floor()) * 4;
    expect([bytes.getUint8(index), bytes.getUint8(index + 1), bytes.getUint8(index + 2)], [255, 255, 255]);
    image.dispose();
  });
}
