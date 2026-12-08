import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:bluebubbles/helpers/ui/ui_helpers.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:bluebubbles/utils/target_message_export.dart';
import 'package:bluebubbles/utils/target_message_runtime.dart';

/// UI-isolate, process-lifetime evidence only. No disk write until log export.
/// Phase 1 = explicit in-chat capture; never a claim about export-time UI.
class TargetMessageCapture {
  static int _epoch = 0;
  static bool _busy = false;
  static final busy = ValueNotifier<bool>(false);
  static Map<int, Map<String, Object?>> _pending = {};
  static String? _config;
  static final _saved = <int, Map<String, Object?>>{};

  static List<dynamic> _targets(String config) {
    try {
      if (config.isEmpty || config.length > 2048) return [];
      final value = jsonDecode(config);
      if (value is! List || value.isEmpty || value.length > 2) return [];
      final uuid = RegExp(r'^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$');
      for (final t in value) {
        if (t is! Map ||
            t['guid'] is! String ||
            !uuid.hasMatch(t['guid']) ||
            t['chat'] is! String ||
            (t['chat'] as String).isEmpty ||
            (t['chat'] as String).length > 256)
          return [];
      }
      return value;
    } catch (_) {
      return [];
    }
  }

  static List<PopupMenuItem<int>> menuItems(
    String chat, {
    String config = TargetMessageExport.configured,
    void Function(int)? feedback,
  }) {
    if (_targets(config).isEmpty) return [];
    return [
      PopupMenuItem<int>(
        value: 81,
        enabled: !_busy,
        onTap: () {
          unawaited(capture(chat, config: config, feedback: feedback ?? _feedback));
        },
        child: const Text('Capture message diagnostics'),
      ),
    ];
  }

  // Deliberately synchronous until all UI state has been copied. No controller,
  // service, MessageState, or BuildContext is retained across an async boundary.
  static Future<void> capture(
    String chat, {
    String config = TargetMessageExport.configured,
    void Function(int)? feedback,
  }) {
    final targets = _targets(config);
    if (targets.isEmpty || _busy) return Future.value();
    if (_config != config) {
      clear();
      _config = config;
    }
    final runtime = <int, Map<String, Object?>>{};
    for (var i = 0; i < targets.length; i++) {
      runtime[i] = {
        'active_chat_matches': targets[i]['chat'] == chat ? 1 : 0,
        'runtime_at_us': DateTime.now().microsecondsSinceEpoch,
        'runtime': targetMessageRuntime(targets[i]['guid'], maybeFindMessagesSvc(chat)),
      };
    }
    _pending = runtime;
    _busy = true;
    busy.value = true;
    return _finish(config, runtime, _epoch, feedback);
  }

  static Future<void> _finish(
    String config,
    Map<int, Map<String, Object?>> runtime,
    int epoch,
    void Function(int)? feedback,
  ) async {
    var status = 0;
    try {
      final rows = await TargetMessageExport.capture(
        config,
        MessagingStore.current.db,
        retainedRuntime: runtime,
      ).timeout(const Duration(seconds: 5));
      if (epoch != _epoch) return;
      status = rows.any((row) => row['capture_error'] == 1) ? 1 : 0;
      for (final slot in runtime.keys) {
        _saved[slot] = {...rows[slot], ...runtime[slot]!, 'target_slot': slot, 'phase': 1};
      }
    } catch (_) {
      status = 1;
      if (epoch != _epoch) return;
      for (final slot in runtime.keys) {
        _saved[slot] = {...runtime[slot]!, 'target_slot': slot, 'phase': 1, 'capture_error': 1};
      }
    } finally {
      if (epoch == _epoch) {
        _pending = {};
        _busy = false;
        busy.value = false;
        feedback?.call(status);
      }
    }
  }

  static Map<String, Object?> export(String config) => {
    'schema': 2,
    'exported_at_us': DateTime.now().microsecondsSinceEpoch,
    'pending': config == _config && _busy ? 1 : 0,
    'pending_captures': config == _config
        ? _pending.entries.map((e) => <String, Object?>{...e.value, 'target_slot': e.key, 'phase': 1}).toList()
        : <Object?>[],
    'captures': config == _config ? _saved.values.toList() : <Object?>[],
  };

  static void _feedback(int status) {
    showSnackbar(
      'Message diagnostics',
      status == 0
          ? 'Capture saved (status 0). You can export logs now.'
          : 'Runtime saved; database capture failed (status 1). You can export logs now.',
    );
  }

  static void clear() {
    _epoch++;
    _pending = {};
    busy.value = false;
    _busy = false;
    _config = null;
    _saved.clear();
  }
}

/// Diagnostic-only control: Cupertino has no pre-existing overflow menu.
/// Captures both compiled targets against the active view, even for merged GUIDs.
class TargetMessageCaptureButton extends StatelessWidget {
  const TargetMessageCaptureButton({
    super.key,
    required this.chat,
    this.config = TargetMessageExport.configured,
    this.feedback,
  });
  final String chat;
  final String config;
  final void Function(int)? feedback;
  @override
  Widget build(BuildContext context) {
    if (TargetMessageCapture._targets(config).isEmpty) return const SizedBox.shrink();
    return ValueListenableBuilder<bool>(
      valueListenable: TargetMessageCapture.busy,
      builder: (context, busy, _) => PopupMenuButton<int>(
        tooltip: busy ? 'Capturing message diagnostics' : 'Message diagnostics',
        enabled: !busy,
        icon: busy ? const CupertinoActivityIndicator() : const Icon(CupertinoIcons.ellipsis_circle),
        itemBuilder: (_) => TargetMessageCapture.menuItems(chat, config: config, feedback: feedback),
      ),
    );
  }
}
