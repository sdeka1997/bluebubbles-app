import 'dart:async';

import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';

import 'text_field_match_helper.dart';

/// One mounted composer's mention search subscription. Does not own the editor,
/// draft persistence, typing indicators, or emoji matching.
class MentionEditorBinding {
  MentionEditorBinding(this.controller) : _editor = controller.textController {
    _editor.addListener(_onChanged);
    _onChanged();
  }

  final ConversationViewController controller;
  final TextEditingController _editor;
  Timer? _timer;

  void _onChanged() {
    _timer?.cancel();
    if (SettingsSvc.settings.enablePrivateAPI.value && _editor.text.contains('@')) {
      _timer = Timer(const Duration(milliseconds: 150), () {
        TextFieldMatchHelper.processMentionMatches(controller, _editor, false);
      });
    } else {
      dismiss();
    }
  }

  void dismiss() {
    _timer?.cancel();
    controller.mentionMatches.clear();
    controller.mentionSelectedIndex.value = 0;
  }

  void dispose() {
    _editor.removeListener(_onChanged);
    _timer?.cancel();
  }
}
