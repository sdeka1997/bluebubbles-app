import 'dart:async';

import 'package:media_kit_video/media_kit_video.dart';

/// Owns one widget's callbacks, never its borrowed video player.
class VideoWidgetBinding {
  VideoWidgetBinding({
    required this.controller,
    required this.onGeometry,
    required this.onRewound,
    required this.onError,
    void Function(bool)? onPlaying,
    void Function()? onFirstFrame,
    Duration firstFrameDelay = Duration.zero,
  }) {
    controller.rect.addListener(_geometryChanged);
    _completed = controller.player.stream.completed.listen((completed) {
      if (_active && completed) unawaited(_rewind());
    });
    if (onPlaying != null) {
      _playing = controller.player.stream.playing.listen((playing) {
        if (_active) onPlaying(playing);
      });
    }
    if (onFirstFrame != null) {
      // Canceling a stream subscription drops the widget callback even when
      // this cached controller's first-frame Future has not completed yet.
      _firstFrame = controller.waitUntilFirstFrameRendered.asStream().listen(
        (_) {
          if (!_active) return;
          if (firstFrameDelay == Duration.zero) {
            onFirstFrame();
          } else {
            _firstFrameTimer = Timer(firstFrameDelay, () {
              if (_active) onFirstFrame();
            });
          }
        },
        onError: (Object error, StackTrace stack) {
          if (_active) onError(error, stack);
        },
      );
    }
  }

  final VideoController controller;
  final void Function() onGeometry;
  final void Function() onRewound;
  final void Function(Object, StackTrace) onError;
  bool _active = true;
  late final StreamSubscription<bool> _completed;
  StreamSubscription<bool>? _playing;
  StreamSubscription<void>? _firstFrame;
  Timer? _firstFrameTimer;

  void _geometryChanged() {
    if (_active) onGeometry();
  }

  Future<void> _rewind() async {
    try {
      if (!_active) return;
      await controller.player.pause();
      if (!_active) return;
      await controller.player.seek(Duration.zero);
      if (!_active) return;
      await controller.player.pause();
      if (_active) onRewound();
    } catch (error, stack) {
      if (_active) onError(error, stack);
    }
  }

  void dispose() {
    if (!_active) return;
    _active = false;
    controller.rect.removeListener(_geometryChanged);
    _completed.cancel();
    _playing?.cancel();
    _firstFrame?.cancel();
    _firstFrameTimer?.cancel();
  }
}
