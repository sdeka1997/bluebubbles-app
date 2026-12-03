import 'dart:async';
import 'package:bluebubbles/utils/composer_editor_diagnostics.dart';
import 'package:bluebubbles/utils/composer_diagnostics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Event-driven only: no frame scheduling, repaint requests, or persistent callbacks.
class ComposerProbe extends StatefulWidget {
  const ComposerProbe({super.key, required this.controller, required this.focusNode, required this.child});
  final TextEditingController controller;
  final FocusNode? focusNode;
  final Widget child;
  @override
  State<ComposerProbe> createState() => ComposerProbeState();
}

class ComposerProbeState extends State<ComposerProbe> with WidgetsBindingObserver {
  Timer? _nativeTimer;
  int _nativeEpoch = 0;
  int _nativeEvents = 0;
  bool _nativeBusy = false;
  late bool _foreground;

  // Coalesce only explicit boundary events; controller edits never reach this path.
  void acceptedTap() => _queueNative(4);
  void _queueNative(int event) {
    if (!_foreground || kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _nativeEvents |= event;
    _nativeTimer ??= Timer(const Duration(milliseconds: 100), _captureNative);
  }

  Future<void> _captureNative() async {
    _nativeTimer = null;
    if (!mounted || !_foreground || _nativeBusy) return;
    _nativeBusy = true;
    final epoch = _nativeEpoch;
    final events = _nativeEvents;
    _nativeEvents = 0;
    final node = widget.focusNode;
    final flutter = <int>[
      ComposerDiagnostics.instance.clock.elapsedMilliseconds, events,
      node == null ? -1 : (node.hasFocus ? 1 : 0),
      node == null ? -1 : (node.canRequestFocus ? 1 : 0),
      node == null ? -1 : (identical(FocusManager.instance.primaryFocus, node) ? 1 : 0),
      node == null ? -1 : (node.hasPrimaryFocus ? 1 : 0),
    ];
    Object? result;
    try {
      result = await _powerChannel.invokeMethod<Object?>('composer-editor-snapshot').timeout(const Duration(seconds: 2));
    } catch (_) { /* Optional evidence: unknown, never repair the editor. */ }
    if (mounted && _foreground && epoch == _nativeEpoch) {
      ComposerEditorDiagnostics.instance.record(flutter, result);
    }
    _nativeBusy = false;
    if (mounted && _foreground && _nativeEvents != 0) _queueNative(0);
  }

  void _invalidateNative() {
    ++_nativeEpoch;
    _nativeTimer?.cancel();
    _nativeTimer = null;
    _nativeEvents = 0;
  }

  static const _powerChannel = MethodChannel('com.bluebubbles.messaging');
  int _batterySaver = -1;
  int _batteryPercent = -1;
  int _powerAt = -1;
  int _powerEpoch = 0;

  // Snapshot only at mount/resume: never request from input, build, layout or paint.
  Future<void> _refreshPower() async {
    final epoch = ++_powerEpoch;
    _batterySaver = _batteryPercent = _powerAt = -1;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final requestedAt = ComposerDiagnostics.instance.clock.elapsedMilliseconds;
    try {
      final value = await _powerChannel
          .invokeMethod<Object?>('composer-power-snapshot')
          .timeout(const Duration(seconds: 2));
      if (!mounted || epoch != _powerEpoch) return;
      if (value is List && value.length == 2) {
        final saver = value[0];
        final percent = value[1];
        _batterySaver = saver is int && (saver == 0 || saver == 1) ? saver : -1;
        _batteryPercent = percent is int && percent >= 0 && percent <= 100 ? percent : -1;
        if (_batterySaver != -1 || _batteryPercent != -1) _powerAt = requestedAt;
      }
    } catch (_) {
      // Optional evidence only. Missing/older native bridge, failure or timeout stays unknown.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _invalidateNative();
    if (state == AppLifecycleState.resumed) {
      _queueNative(8);
      unawaited(_refreshPower());
    } else {
      ++_powerEpoch;
      _batterySaver = _batteryPercent = _powerAt = -1;
    }
  }

  final _key = GlobalKey();
  Timer? _timer;
  int _events = 0;
  int _changes = 0;
  void _input() => _queue(1);
  void _focus() {
    _queue(2);
    _queueNative(2);
  }
  void _queue(int event) {
    _events |= event;
    _changes = (_changes + 1).clamp(0, 2147483647);
    // Fixed window, not debounce: continuous typing cannot postpone evidence forever.
    _timer ??= Timer(const Duration(milliseconds: 250), _sample);
  }

  @override
  void initState() {
    super.initState();
    // Null means lifecycle is not known yet: wait for an explicit resume.
    _foreground = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshPower());
    _queueNative(1);
    widget.controller.addListener(_input);
    widget.focusNode?.addListener(_focus);
    _queue(8);
  }

  @override
  void didUpdateWidget(ComposerProbe oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller || oldWidget.focusNode != widget.focusNode) {
      _invalidateNative();
      _queueNative(1);
      oldWidget.controller.removeListener(_input);
      oldWidget.focusNode?.removeListener(_focus);
      _timer?.cancel();
      _timer = null;
      _events = 0;
      _changes = 0;
      widget.controller.addListener(_input);
      widget.focusNode?.addListener(_focus);
      _queue(8);
    }
  }

  void _sample() {
    _timer = null;
    if (!mounted) return;
    final ring = ComposerDiagnostics.instance;
    final root = _key.currentContext?.findRenderObject();
    RenderEditable? editable;
    var visited = 0;
    void visit(RenderObject node) {
      if (visited >= 64 || editable != null) return;
      visited++;
      if (node is RenderEditable) {
        editable = node;
        return;
      }
      node.visitChildren(visit);
    }

    if (root != null) visit(root);
    final render = editable;
    var spanLength = render == null ? -1 : 0;
    var spans = 0;
    var alpha = -1;
    void span(InlineSpan node, int inheritedAlpha) {
      if (spans >= 128) return;
      spans++;
      final a = node.style?.foreground?.color.a ?? node.style?.color?.a;
      final effective = a == null ? inheritedAlpha : (a * 255).round();
      if (node is TextSpan) {
        spanLength += node.text?.length ?? 0;
        if (node.text?.isNotEmpty ?? false) {
          if (alpha == -1 || effective < alpha) alpha = effective;
        }
        for (final child in node.children ?? const <InlineSpan>[]) {
          if (spans >= 128) break;
          span(child, effective);
        }
      } else {
        spanLength++;
      }
    }

    if (render?.text != null) span(render!.text!, -1);
    int dimension(double? value) => value == null || !value.isFinite ? -1 : value.round().clamp(0, 2147483647);
    final value = widget.controller.value;
    ring.record(
      event: _events,
      length: value.text.length,
      selection: value.selection.isValid ? value.selection.extentOffset : -1,
      composing: value.composing.isValid && !value.composing.isCollapsed ? 1 : 0,
      focus: widget.focusNode?.hasFocus == true ? 1 : 0,
      spanLength: spanLength,
      width: dimension(render?.hasSize == true ? render!.size.width : null),
      height: dimension(render?.hasSize == true ? render!.size.height : null),
      alpha: alpha,
      paintAge: root is _PaintProbe && root.lastPaint >= 0 ? ring.clock.elapsedMilliseconds - root.lastPaint : -1,
      truncated: visited >= 64 || spans >= 128 ? 1 : 0,
      changes: _changes,
      batterySaver: _batterySaver,
      batteryPercent: _batteryPercent,
      powerAge: _powerAt < 0 ? -1 : ring.clock.elapsedMilliseconds - _powerAt,
    );
    _events = 0;
    _changes = 0;
  }

  @override
  void dispose() {
    _invalidateNative();
    ++_powerEpoch;
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    widget.controller.removeListener(_input);
    widget.focusNode?.removeListener(_focus);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => _queue(4),
    child: _PaintObserver(key: _key, child: widget.child),
  );
}

class _PaintObserver extends SingleChildRenderObjectWidget {
  const _PaintObserver({super.key, required super.child});
  @override
  RenderObject createRenderObject(BuildContext context) => _PaintProbe();
}

class _PaintProbe extends RenderProxyBox {
  int lastPaint = -1;
  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    lastPaint = ComposerDiagnostics.instance.clock.elapsedMilliseconds;
  }
}
