// Reduced editor trees retain production lifecycle; picker tests use the real holder.
// These are host-widget tests, not phone/IME end-to-end tests.
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/conversation_text_field.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/helpers/text_field_match_helper.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/picked_attachments_holder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

class _Normal extends ConversationTextField {
  const _Normal({required super.parentController});
  @override
  ConversationTextFieldState createState() => _NormalState();
}

class _NormalState extends ConversationTextFieldState {
  @override
  Widget build(BuildContext context) =>
      TextField(controller: controller.textController, focusNode: controller.focusNode);
}

class _Creator extends TextFieldComponent {
  _Creator(ConversationViewController c, {super.key})
    : super(
        controller: c,
        textController: c.textController,
        subjectTextController: c.subjectTextController,
        focusNode: c.focusNode,
        recorderController: null,
        sendMessage: _send,
      );
  static Future<void> _send({String? effect}) async {}
  @override
  TextFieldComponentState createState() => _CreatorState();
}

class _CreatorState extends TextFieldComponentState {
  @override
  Widget build(BuildContext context) => TextField(
    controller: controller?.textController ?? textController,
    focusNode: controller?.focusNode ?? focusNode,
  );
}

class _Drafts extends ChatsService {
  @override
  Future<void> setChatTextFieldText(Chat chat, String? value) async {}
  @override
  Future<void> setChatTextFieldAttachments(Chat chat, List<String> value) async {}
}

void main() {
  late ConversationViewController c;
  setUp(() {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    SettingsSvc.settings.spellcheck.value = false;
    SettingsSvc.settings.enablePrivateAPI.value = true;
    SettingsSvc.settings.privateSendTypingIndicators.value = false;
    SettingsSvc.settings.autoOpenKeyboard.value = false;
    SpellCheckTextEditingController.debugSupportedOverride = false;
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService());
    GetIt.I.registerSingleton<ThemesService>(ThemesService());
    GetIt.I.registerSingleton<ChatsService>(_Drafts());
    final chat = Chat(guid: 'iMessage;+;synthetic-existing-group');
    chat.handles.addAll([Handle(address: 'sameer@example.test'), Handle(address: 'other@example.test')]);
    c = ConversationViewController(chat);
    // Same initialization as CVC.onInit, excluding native keyboard plugin.
    c.textController.mentionables = c.mentionables;
    expect(c.mentionables.length, 2);
  });
  tearDown(() async {
    for (final entry in c.editing) {
      entry.controller.dispose();
      entry.controller.focusNode?.dispose();
    }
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
  Future<void> probe(WidgetTester tester, Widget widget) async {
    await tester.pumpWidget(GetMaterialApp(home: Scaffold(body: widget)));
    await tester.enterText(find.byType(TextField), '@Sameer');
    await tester.pump(const Duration(milliseconds: 200));
    final actual = c.mentionMatches.map((m) => m.address).toList();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 600));
    expect(actual, ['sameer@example.test'], reason: 'typing in this composer must populate mention suggestions');
  }

  testWidgets('normal group composer discovers Sameer after typing', (tester) async {
    await probe(tester, _Normal(parentController: c));
  });
  testWidgets('existing group selected in New Message discovers Sameer before first send', (tester) async {
    await probe(tester, _Creator(c));
  });
  test('existing-group candidates and matcher work without the missing listener', () {
    c.textController.value = const TextEditingValue(text: '@Sameer', selection: TextSelection.collapsed(offset: 7));
    TextFieldMatchHelper.processMentionMatches(c, c.textController, false);
    expect(c.mentionMatches.map((m) => m.address), ['sameer@example.test']);
  });

  testWidgets('normal subject typing dismisses message mention suggestions', (tester) async {
    await tester.pumpWidget(GetMaterialApp(home: Scaffold(body: _Normal(parentController: c))));
    await tester.enterText(find.byType(TextField), '@Sameer');
    await tester.pump(const Duration(milliseconds: 200));
    expect(c.mentionMatches, isNotEmpty);
    c.subjectTextController.text = 'subject';
    await tester.pump(const Duration(milliseconds: 200));
    final matches = c.mentionMatches.toList();
    await tester.pumpWidget(const SizedBox());
    expect(matches, isEmpty);
  });

  testWidgets('creator disposal cancels pending search and removes listeners', (tester) async {
    await tester.pumpWidget(GetMaterialApp(home: Scaffold(body: _Creator(c))));
    await tester.enterText(find.byType(TextField), '@Sameer');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 200));
    expect(c.mentionMatches, isEmpty);
    // ignore: invalid_use_of_protected_member
    expect(c.textController.hasListeners, isFalse);
    c.textController.value = const TextEditingValue(text: '@other', selection: TextSelection.collapsed(offset: 6));
    await tester.pump(const Duration(milliseconds: 200));
    expect(c.mentionMatches, isEmpty);
  });

  testWidgets('creator remount discovers an already typed mention', (tester) async {
    c.textController.value = const TextEditingValue(text: '@Sameer', selection: TextSelection.collapsed(offset: 7));
    await tester.pumpWidget(GetMaterialApp(home: Scaffold(body: _Creator(c))));
    await tester.pump(const Duration(milliseconds: 200));
    expect(c.mentionMatches.map((m) => m.address), ['sameer@example.test']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('creator rebind cancels old search and keyboard selects new editor', (tester) async {
    final other = ConversationViewController(
      Chat(guid: 'iMessage;+;other-group')..handles.add(Handle(address: 'new@example.test')),
    );
    other.textController.mentionables = other.mentionables;
    final key = GlobalKey<TextFieldComponentState>();
    await tester.pumpWidget(
      GetMaterialApp(
        home: Scaffold(body: _Creator(c, key: key)),
      ),
    );
    await tester.enterText(find.byType(TextField), '@Sameer');
    await tester.pumpWidget(
      GetMaterialApp(
        home: Scaffold(body: _Creator(other, key: key)),
      ),
    );
    await tester.enterText(find.byType(TextField), '@new');
    await tester.pump(const Duration(milliseconds: 200));
    expect(c.mentionMatches, isEmpty);
    expect(other.mentionMatches.map((m) => m.address), ['new@example.test']);
    key.currentState!.handleKey(
      other.focusNode,
      const KeyDownEvent(
        logicalKey: LogicalKeyboardKey.enter,
        physicalKey: PhysicalKeyboardKey.enter,
        timeStamp: Duration.zero,
      ),
      key.currentContext!,
      true,
    );
    expect(other.textController.text, isNot(contains('@new')));
    expect(c.textController.text, '@Sameer');
    await tester.pumpWidget(const SizedBox());
    other.textController.dispose();
    other.subjectTextController.dispose();
    other.focusNode.dispose();
    other.subjectFocusNode.dispose();
    other.scrollController.dispose();
    other.emojiScrollController.dispose();
  });

  testWidgets('creator real picker inserts the selected mention token', (tester) async {
    await tester.pumpWidget(
      GetMaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              _Creator(c),
              PickedAttachmentsHolder(controller: c, textController: c.textController),
            ],
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), '@Sameer');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(find.text('sameer@example.test'), findsOneWidget);
    await tester.tap(find.text('sameer@example.test'));
    await tester.pump();
    expect(MentionTextEditingController.escapingRegex.hasMatch(c.textController.text), isTrue);
    expect(c.mentionMatches, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
}
