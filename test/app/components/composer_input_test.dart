import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

void main() {
  setUp(() {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    SettingsSvc.settings.spellcheck.value = false;
    SpellCheckTextEditingController.debugSupportedOverride = false;
  });
  tearDown(() async {
    SpellCheckTextEditingController.debugSupportedOverride = null;
    await GetIt.I.reset();
  });
  test('ordinary keyboard update reaches the composer immediately', () {
    final focus = FocusNode();
    final c = MentionTextEditingController(focusNode: focus);
    c.value = const TextEditingValue(text: 'hello', selection: TextSelection.collapsed(offset: 5));
    expect(c.text, 'hello');
    c.dispose();
    focus.dispose();
  });
  test('editing before a later colon token must accept the keyboard update', () {
    final focus = FocusNode();
    final c = MentionTextEditingController(focusNode: focus, text: 'hello :notemoji:');
    addTearDown(() {
      c.dispose();
      focus.dispose();
    });
    c.value = const TextEditingValue(text: 'xhello :notemoji:', selection: TextSelection.collapsed(offset: 1));
    expect(c.text, 'xhello :notemoji:');
  });
  test('shorter IME value after programmatic draft restore must not throw', () {
    final focus = FocusNode();
    final c = MentionTextEditingController(focusNode: focus, text: 'hello');
    addTearDown(() {
      c.dispose();
      focus.dispose();
    });
    c.value = const TextEditingValue(text: 'hell', selection: TextSelection.collapsed(offset: 4));
    expect(c.text, 'hell');
  });

  test('untransformed keyboard update preserves composing range and selection', () {
    final focus = FocusNode();
    final c = MentionTextEditingController(focusNode: focus);
    addTearDown(() {
      c.dispose();
      focus.dispose();
    });
    const value = TextEditingValue(
      text: 'typing',
      selection: TextSelection.collapsed(offset: 6),
      composing: TextRange(start: 0, end: 6),
    );
    c.value = value;
    expect(c.value, value);
  });
  test('emoji token after cursor leaves text and composing range unchanged', () {
    final focus = FocusNode();
    final c = MentionTextEditingController(focusNode: focus);
    addTearDown(() {
      c.dispose();
      focus.dispose();
    });
    const value = TextEditingValue(
      text: 'hi :smile:',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    c.value = value;
    expect(c.value, value);
  });
  test('emoji token before cursor still converts', () {
    final focus = FocusNode();
    final c = MentionTextEditingController(focusNode: focus);
    addTearDown(() {
      c.dispose();
      focus.dispose();
    });
    c.value = const TextEditingValue(text: ':smile:', selection: TextSelection.collapsed(offset: 7));
    expect(c.text, isNot(':smile:'));
    expect(c.text, isNotEmpty);
    expect(c.selection.baseOffset, c.text.length);
  });
  test('draft restore then clear accepts an empty value with no selection', () {
    final focus = FocusNode();
    final c = MentionTextEditingController(focusNode: focus, text: 'draft');
    addTearDown(() {
      c.dispose();
      focus.dispose();
    });
    c.clear();
    expect(c.text, isEmpty);
  });
  test('deleting part of a mention with a valid cursor still removes it atomically', () {
    final focus = FocusNode();
    final c = MentionTextEditingController(focusNode: focus);
    addTearDown(() {
      c.dispose();
      focus.dispose();
    });
    const mark = MentionTextEditingController.escapingChar;
    c.value = const TextEditingValue(text: '${mark}0$mark ', selection: TextSelection.collapsed(offset: 3));
    c.value = const TextEditingValue(text: '${mark}0 ', selection: TextSelection.collapsed(offset: 2));
    expect(c.text, ' ');
    expect(c.selection.baseOffset, 0);
  });
}
