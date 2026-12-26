import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:bluebubbles/services/ui/message/preview_layout_memory.dart';

/// Reserves an already-measured timeline preview's height while a remounted
/// controller restores its content. Does not keep the row or artwork alive.
class StablePreviewLayout extends StatelessWidget {
  const StablePreviewLayout({super.key, required this.memory, required this.identity, required this.child});
  final PreviewLayoutMemory memory;
  final Object identity;
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final key = (identity, constraints.maxWidth);
      final minimum = memory.heightFor(key);
      return ConstrainedBox(
        constraints: BoxConstraints(minHeight: minimum),
        child: _RecordPreviewHeight(memory: memory, identity: key, child: child),
      );
    },
  );
}

class _RecordPreviewHeight extends SingleChildRenderObjectWidget {
  const _RecordPreviewHeight({required this.memory, required this.identity, required super.child});
  final PreviewLayoutMemory memory;
  final Object identity;
  @override
  RenderObject createRenderObject(BuildContext context) => _PreviewHeightRecorder(memory, identity);
  @override
  void updateRenderObject(BuildContext context, covariant _PreviewHeightRecorder renderObject) {
    if (renderObject.memory != memory || renderObject.identity != identity) {
      renderObject.memory = memory;
      renderObject.identity = identity;
      renderObject.markNeedsLayout();
    }
  }
}

class _PreviewHeightRecorder extends RenderProxyBox {
  _PreviewHeightRecorder(this.memory, this.identity);
  PreviewLayoutMemory memory;
  Object identity;
  @override
  void performLayout() {
    super.performLayout();
    memory.record(identity, size.height);
  }
}
