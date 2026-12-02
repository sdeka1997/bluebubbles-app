// Host rendering audit: real production component/field/suffix, synthetic input.
// Does not emulate Android InputConnection/Gboard or the complete send/network path.
import 'dart:ui' as ui;
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_component.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_suffix.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/send_button.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/reply_holder.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/models/models.dart' show MessageReplyContext;
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

class _AuditThemes extends ThemesService {
  @override
  bool get isAnyMaterialYouSelected => false;
}

void main() {
  late ConversationViewController c;
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (call) async => null,
    );
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    SettingsSvc.settings.spellcheck.value = false;
    SettingsSvc.settings.enablePrivateAPI.value = true;
    SettingsSvc.settings.privateSubjectLine.value = false;
    SettingsSvc.settings.sendDelay.value = 0;
    SettingsSvc.settings.skin.value = Skins.iOS;
    SpellCheckTextEditingController.debugSupportedOverride = false;
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    GetIt.I.registerSingleton<ThemesService>(_AuditThemes());
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService());
    GetIt.I.registerSingleton<ChatsService>(ChatsService());
    c = ConversationViewController(Chat(guid: 'iMessage;+;render-audit', displayName: 'Synthetic'));
  });
  tearDown(() async {
    c.textController.dispose();
    c.subjectTextController.dispose();
    c.focusNode.dispose();
    c.subjectFocusNode.dispose();
    c.scrollController.dispose();
    c.emojiScrollController.dispose();
    SpellCheckTextEditingController.debugSupportedOverride = null;
    Get.reset();
    await GetIt.I.reset();
  });

  // Count bright glyph pixels within the FIRST character's actual selection box.
  // Suffix, hint, reply text and caret at end cannot satisfy this assertion.
  Future<int> glyphPixels(WidgetTester tester, GlobalKey boundaryKey) async {
    final render = tester.state<EditableTextState>(find.byType(EditableText)).renderEditable;
    final boxes = render.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 1));
    expect(boxes, isNotEmpty);
    final boundary = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final rect = boxes.first.toRect().shift(render.localToGlobal(Offset.zero, ancestor: boundary));
    expect(rect.width, greaterThan(0));
    expect(rect.height, greaterThan(0));
    expect((Offset.zero & boundary.size).overlaps(rect), isTrue);
    final image = (await tester.runAsync(() => boundary.toImage(pixelRatio: 1)))!;
    final data = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    var count = 0;
    for (var y = rect.top.ceil(); y < rect.bottom.floor(); y++) {
      for (var x = rect.left.ceil(); x < rect.right.floor(); x++) {
        if (x < 0 || y < 0 || x >= image.width || y >= image.height) continue;
        final i = (y * image.width + x) * 4;
        if (data.getUint8(i) > 180 && data.getUint8(i + 1) > 180 && data.getUint8(i + 2) > 180) count++;
      }
    }
    image.dispose();
    return count;
  }

  for (final stock in [false, true]) {
    for (final reply in [false, true]) {
      testWidgets('${stock ? "stock control" : "production"} composing clear retype reply=$reply', (tester) async {
        final boundary = GlobalKey();
        final stockController = TextEditingController();
        final text = stock ? stockController : c.textController;
        var sends = 0;
        Future<void> send({String? effect}) async {
          sends++;
          text.clear();
        }

        if (reply) c.replyToMessage = MessageReplyContext(Message(text: 'Synthetic reply', isFromMe: true), 0);
        Widget app(Widget child) => GetMaterialApp(
          theme: ThemesService.oledDarkTheme,
          home: Scaffold(
            body: Center(
              child: RepaintBoundary(
                key: boundary,
                child: SizedBox(width: 360, child: child),
              ),
            ),
          ),
        );
        final component = TextFieldComponent(
          textController: c.textController,
          subjectTextController: c.subjectTextController,
          controller: c,
          recorderController: null,
          sendMessage: send,
        );
        await tester.pumpWidget(app(component));
        await tester.pumpAndSettle();
        if (stock) {
          // Copy the resolved production field's layout/style into a stock-controller
          // control. Production suffix remains real and bound to that stock controller.
          final original = tester.widget<TextField>(find.byType(TextField));
          await tester.pumpWidget(
            app(
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ReplyHolder(controller: c),
                  TextField(
                    controller: stockController,
                    focusNode: c.focusNode,
                    style: original.style,
                    maxLines: original.maxLines,
                    minLines: original.minLines,
                    cursorColor: original.cursorColor,
                    cursorHeight: original.cursorHeight,
                    decoration: original.decoration!.copyWith(
                      suffixIcon: TextFieldSuffix(
                        subjectTextController: c.subjectTextController,
                        textController: stockController,
                        controller: c,
                        recorderController: null,
                        sendMessage: send,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
          await tester.pumpAndSettle();
        }
        final field = tester.widget<TextField>(find.byType(TextField));
        final suffix = tester.widget<TextFieldSuffix>(find.byType(TextFieldSuffix));
        expect(identical(field.controller, suffix.textController), isTrue);
        await tester.showKeyboard(find.byType(TextField));
        Future<void> input(String value, {bool composing = true}) async {
          tester.testTextInput.updateEditingValue(
            TextEditingValue(
              text: value,
              selection: TextSelection.collapsed(offset: value.length),
              composing: composing ? TextRange(start: 0, end: value.length) : TextRange.empty,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 450));
          expect(text.text, value);
          final editable = tester.state<EditableTextState>(find.byType(EditableText)).renderEditable;
          expect(editable.text!.toPlainText(), value);
          expect(
            text
                .buildTextSpan(context: tester.element(find.byType(TextField)), style: field.style, withComposing: true)
                .toPlainText(),
            value,
          );
          expect(editable.size.width, greaterThan(100));
          // Opt-in negative control: same text/layout, deliberately invisible paint.
          if (const bool.fromEnvironment('AUDIT_HIDE_TEXT')) {
            editable.text = TextSpan(
              text: value,
              style: field.style!.copyWith(color: Colors.transparent),
            );
            await tester.pump();
          }
          expect(
            await glyphPixels(tester, boundary),
            greaterThan(3),
            reason: 'nonempty editor must paint first glyph, not only send affordance',
          );
          final crossFade = tester.widget<AnimatedCrossFade>(
            find.descendant(of: find.byType(TextFieldSuffix), matching: find.byType(AnimatedCrossFade)),
          );
          expect(crossFade.crossFadeState, CrossFadeState.showSecond);
          expect(tester.takeException(), isNull);
        }

        await input('H');
        await input('Hello');
        await input('Hello', composing: false);
        await tester.tap(find.descendant(of: find.byType(SendButton), matching: find.byType(TextButton)));
        await tester.pumpAndSettle();
        expect(sends, 1);
        expect(text.text, isEmpty);
        await input('Retype');
        // Clear with composing still active, then feed a fresh IME value.
        text.clear();
        await tester.pump();
        await input('Fresh');
        await input('Fresh\nsecond line', composing: false);
        await tester.pumpWidget(const SizedBox());
        stockController.dispose();
      });
    }
  }
}
