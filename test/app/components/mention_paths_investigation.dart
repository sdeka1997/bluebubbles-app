// Investigation-only regression probes. Reduced visual trees preserve production
// lifecycle/listeners; these are NOT phone/popup-rendering end-to-end tests.
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/conversation_text_field.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_component.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/helpers/text_field_match_helper.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/actions/message_actions.dart' as actions;
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/message_popup_action_context.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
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
  Widget build(BuildContext context) => TextField(controller: controller.textController, focusNode: controller.focusNode);
}
class _Creator extends TextFieldComponent {
  _Creator(ConversationViewController c) : super(controller: c, textController: c.textController,
    subjectTextController: c.subjectTextController, focusNode: c.focusNode, recorderController: null,
    sendMessage: _send);
  static Future<void> _send({String? effect}) async {}
  @override
  TextFieldComponentState createState() => _CreatorState();
}
class _CreatorState extends TextFieldComponentState {
  @override
  Widget build(BuildContext context) => TextField(controller: textController, focusNode: controller!.focusNode);
}
class _Drafts extends ChatsService {
  @override
  Future<void> setChatTextFieldText(Chat chat, String? value) async {}
  @override
  Future<void> setChatTextFieldAttachments(Chat chat, List<String> value) async {}
}
class _EditContext implements MessagePopupActionContext {
  _EditContext(this.cvController);
  @override
  final ConversationViewController cvController;
  @override
  Message get message => Message(guid: 'synthetic-message');
  @override
  MessagePart get part => MessagePart(part: 0, text: 'original');
  @override
  void Function({bool returnVal}) get popDetails => ({bool returnVal = true}) {};
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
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
    c.textController.dispose(); c.subjectTextController.dispose();
    c.focusNode.dispose(); c.subjectFocusNode.dispose();
    c.scrollController.dispose(); c.emojiScrollController.dispose();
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
  test('real edit menu action creates a mention-capable editing controller', () {
    actions.edit(_EditContext(c));
    expect(c.editing.single.controller, isA<MentionTextEditingController>(),
      reason: 'inline edit must support mention tokens, not only spellcheck');
  });
}
