import 'dart:async';
import 'dart:convert';
import 'package:bluebubbles/utils/composer_diagnostics.dart';

import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/conversation_text_field.dart';
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:bluebubbles/services/ui/chat/conversation_view_controller.dart';
import 'package:bluebubbles/services/ui/chat/send_data.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

// Run the actual composer send method, without unrelated media-picker widgets.
// Storage and transport are fakes; controller and send orchestration are real.
class _Composer extends ConversationTextFieldState {
  _Composer(this.c);
  final ConversationViewController c;
  bool isMounted = true;
  @override
  bool get mounted => isMounted;
  @override
  ConversationViewController get controller => c;
}

class _Drafts extends ChatsService {
  String? text;
  List<String>? attachments;
  @override
  Future<void> setChatTextFieldText(Chat chat, String? value) async => text = value;
  @override
  Future<void> setChatTextFieldAttachments(Chat chat, List<String> value) async => attachments = value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ConversationViewController c;
  late _Composer state;
  late _Drafts drafts;
  late Completer<void> pending;
  late List<SendData> sent;

  void type(String text) => c.textController.value = TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
  );

  setUp(() {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    SettingsSvc.settings.spellcheck.value = false;
    SettingsSvc.settings.enablePrivateAPI.value = false;
    SpellCheckTextEditingController.debugSupportedOverride = false;
    drafts = _Drafts();
    GetIt.I.registerSingleton<ChatsService>(drafts);
    c = ConversationViewController(Chat(guid: 'test-composer'));
    state = _Composer(c);
    pending = Completer<void>();
    sent = [];
    c.sendFunc = (data) {
      sent.add(data);
      return pending.future;
    };
    type('first');
  });
  test('send records a content-free intent before asynchronous work', () async {
    ComposerDiagnostics.instance.clear();
    final sending = state.sendMessage();
    final rows = jsonDecode(ComposerDiagnostics.instance.exportJson()) as List;
    pending.complete();
    await sending;
    expect(rows.any((r) => r[0] == 16 && r[1] == 5), isTrue);
  });
  tearDown(() async {
    c.textController.dispose();
    c.subjectTextController.dispose();
    c.focusNode.dispose();
    c.subjectFocusNode.dispose();
    c.scrollController.dispose();
    c.emojiScrollController.dispose();
    state.proxyController.dispose();
    state.localController.cancelAllTimers();
    SpellCheckTextEditingController.debugSupportedOverride = null;
    await GetIt.I.reset();
  });

  test('send completion preserves and persists typing during preparation', () async {
    final sending = state.sendMessage();
    expect(sent.single.text, 'first');
    type('first plus more');
    pending.complete();
    await sending;
    expect(c.textController.text, 'first plus more');
    expect(drafts.text, 'first plus more');
  });

  test('unchanged sent draft is cleared', () async {
    final sending = state.sendMessage();
    pending.complete();
    await sending;
    expect(c.textController.text, isEmpty);
    expect(drafts.text, isEmpty);
  });

  test('deleting then retyping identical text is a new edit, not the sent draft', () async {
    final sending = state.sendMessage();
    type('');
    type('first');
    pending.complete();
    await sending;
    expect(c.textController.text, 'first');
  });

  test('cursor movement alone does not retain already sent text', () async {
    final sending = state.sendMessage();
    c.textController.selection = const TextSelection.collapsed(offset: 0);
    pending.complete();
    await sending;
    expect(c.textController.text, isEmpty);
  });

  test('new subject is preserved while unchanged message is cleared', () async {
    c.subjectTextController.text = 'old subject';
    final sending = state.sendMessage();
    c.subjectTextController.text = 'new subject';
    pending.complete();
    await sending;
    expect(sent.single.subject, 'old subject');
    expect(c.subjectTextController.text, 'new subject');
    expect(c.textController.text, isEmpty);
  });

  test('send owns a snapshot of attachments and leaves newly added files', () async {
    final first = PlatformFile(name: 'first.jpg', size: 1, path: '/first.jpg');
    final next = PlatformFile(name: 'next.jpg', size: 1, path: '/next.jpg');
    c.pickedAttachments.add(first);
    final sending = state.sendMessage();
    c.pickedAttachments.add(next);
    expect(sent.single.attachments, [first]);
    pending.complete();
    await sending;
    expect(c.pickedAttachments, [next]);
    expect(drafts.attachments, ['/next.jpg']);
  });

  test('repeat taps during preparation do not send the same draft twice', () async {
    final sending = state.sendMessage();
    final repeated = state.sendMessage();
    pending.complete();
    await Future.wait([sending, repeated]);
    expect(sent, hasLength(1));
  });

  test('failed preparation leaves draft intact and permits retry', () async {
    final sending = state.sendMessage();
    final failure = expectLater(sending, throwsStateError);
    pending.completeError(StateError('preparation failed'));
    await failure;
    expect(c.textController.text, 'first');
    pending = Completer<void>();
    final retry = state.sendMessage();
    pending.complete();
    await retry;
    expect(sent, hasLength(2));
    expect(c.textController.text, isEmpty);
  });

  test('no registered send handler cannot consume a draft', () async {
    c.sendFunc = null;
    await state.sendMessage();
    expect(c.textController.text, 'first');
    expect(drafts.text, isNull);
  });

  test('completion after composer closes cannot clear its persisted draft', () async {
    final sending = state.sendMessage();
    state.isMounted = false;
    pending.complete();
    await sending;
    expect(c.textController.text, 'first');
    expect(drafts.text, isNull);
  });

  test('an empty draft does not invoke send', () async {
    type('');
    pending.complete();
    await state.sendMessage();
    expect(sent, isEmpty);
  });
}
