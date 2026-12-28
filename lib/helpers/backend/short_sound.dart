import 'dart:async';

import 'package:audio_waveforms/audio_waveforms.dart' as aw;
import 'package:bluebubbles/utils/logger/logger.dart';

/// Owns one mobile sound through completion or failure. Call without awaiting
/// from message dispatch: optional audio must never hold up persistence or sends.
Future<void> playShortSound({required String path, required double volume}) async {
  aw.PlayerController? player;
  StreamSubscription<void>? completion;
  StreamSubscription<Object>? errors;
  final finished = Completer<Object?>();
  void finish([Object? error]) {
    if (!finished.isCompleted) finished.complete(error);
  }

  try {
    final controller = player = aw.PlayerController();
    // Subscribe before prepare/start: a short clip may finish before the
    // platform's start reply reaches Dart. Error ownership is also per player.
    completion = controller.onCompletion.listen(
      (_) => finish(),
      onError: (Object error) => finish(error),
      onDone: () => finish(StateError('Sound completion stream closed')),
    );
    errors = controller.onPlaybackError.listen(finish);
    await controller.preparePlayer(path: path, volume: volume, shouldExtractWaveform: false);
    if (controller.playerState != aw.PlayerState.initialized) {
      throw StateError('Sound preparation did not initialize a player');
    }
    await controller.startPlayer();
    final error = await finished.future;
    if (error != null) throw error;
  } catch (error, stack) {
    Logger.error('Short sound playback failed', tag: 'ShortSound', error: error, trace: stack);
  } finally {
    await completion?.cancel();
    await errors?.cancel();
    try {
      await player?.dispose();
    } catch (error, stack) {
      Logger.error('Short sound cleanup failed', tag: 'ShortSound', error: error, trace: stack);
    }
  }
}
