import 'dart:async';

import 'package:audio_waveforms/audio_waveforms.dart';
import 'package:audio_waveforms/src/base/platform_streams.dart';
import 'package:bluebubbles/helpers/backend/short_sound.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

const channel = MethodChannel('simform_audio_waveforms_plugin/methods');

class SoundLogger implements BaseLogger {
  final errors = <Object?>[];
  @override
  void error(dynamic log, {String? tag, Object? error, StackTrace? trace}) => errors.add(error);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class StopFailingRecorder extends RecorderController {
  @override
  RecorderState get recorderState => RecorderState.recording;
  @override
  Future<String?> stop([bool callReset = true]) async => throw PlatformException(code: 'synthetic-stop-failure');
}

Future<void> event(String method, String key, [Map<String, Object?> extra = const {}]) async {
  final done = Completer<void>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
    channel.name,
    const StandardMethodCodec().encodeMethodCall(
      MethodCall(method, {'playerKey': key, 'finishType': 2, 'message': 'synthetic playback failure', ...extra}),
    ),
    (_) => done.complete(),
  );
  await done.future;
}

Future<void> drain() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  String? fail;
  String mode = 'manual';
  late SoundLogger logger;

  setUp(() {
    fail = null;
    calls.clear();
    mode = 'manual';
    logger = SoundLogger();
    GetIt.I.registerSingleton<BaseLogger>(logger);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == fail) throw PlatformException(code: 'synthetic-failure');
      if (call.method == 'getDuration') return 100;
      if (call.method == 'extractWaveformData') return <double>[0];
      if (call.method == 'preparePlayer' && mode == 'prepare-false') return false;
      if (call.method == 'startPlayer' && mode == 'start-false') return false;
      if (call.method == 'startPlayer' && mode == 'immediate-completion') {
        await event('onDidFinishPlayingAudio', (call.arguments as Map)['playerKey'] as String);
      }
      return true;
    });
  });

  tearDown(() async {
    fail = null;
    for (final player in PlatformStreams.instance.playerControllerFactory.values.toList()) {
      await (player as dynamic).dispose();
    }
    await Future<void>.delayed(Duration.zero);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    await GetIt.I.reset();
  });

  test('controller disposal is awaitable and repeated calls share one cleanup', () async {
    final player = PlayerController();
    final dynamic result = (player as dynamic).dispose();
    expect(result, isA<Future<void>>());
    final dynamic again = (player as dynamic).dispose();
    expect(identical(result, again), isTrue);
    await result;
    expect(PlatformStreams.instance.playerControllerFactory, isEmpty);
    expect(calls.where((call) => call.method == 'releasePlayer'), hasLength(1));
  });

  for (final operation in ['stopPlayer', 'releasePlayer', 'stopExtraction']) {
    test('$operation failure still releases other resources and unregisters controller', () async {
      final player = PlayerController();
      await player.preparePlayer(path: '/synthetic-sound.wav', shouldExtractWaveform: false);
      fail = operation;
      final errors = <Object>[];
      final finished = Completer<void>();
      runZonedGuarded(() async {
        try {
          await (player as dynamic).dispose();
        } catch (error) {
          errors.add(error);
        }
        await Future<void>.delayed(Duration.zero);
        finished.complete();
      }, (error, stack) => errors.add(error));
      await finished.future;
      expect(errors, hasLength(1));
      expect(calls.any((call) => call.method == 'releasePlayer'), isTrue);
      expect(calls.any((call) => call.method == 'stopExtraction'), isTrue);
      expect(PlatformStreams.instance.playerControllerFactory, isEmpty);
    });
  }

  test('50 short sounds complete before start reply without retaining controllers or extracting waveforms', () async {
    mode = 'immediate-completion';
    for (var i = 0; i < 50; i++) {
      await playShortSound(path: '/synthetic-sound.wav', volume: 0.4);
      expect(PlatformStreams.instance.playerControllerFactory, isEmpty);
    }
    expect(calls.where((call) => call.method == 'extractWaveformData'), isEmpty);
    expect(calls.where((call) => call.method == 'releasePlayer'), hasLength(50));
    expect(
      calls.where((call) => call.method == 'preparePlayer').map((call) => (call.arguments as Map)['volume']),
      everyElement(0.4),
    );
    expect(logger.errors, isEmpty);
  });

  for (final failure in ['preparePlayer', 'prepare-false', 'startPlayer', 'start-false']) {
    test('$failure releases sound ownership and contains its failure', () async {
      if (failure.contains('-false')) {
        mode = failure;
      } else {
        fail = failure;
      }
      await playShortSound(path: '/synthetic-sound.wav', volume: 0.5);
      expect(logger.errors, hasLength(1));
      expect(PlatformStreams.instance.playerControllerFactory, isEmpty);
      expect(calls.where((call) => call.method == 'releasePlayer'), hasLength(1));
      expect(calls.where((call) => call.method == 'extractWaveformData'), isEmpty);
    });
  }

  test('overlapping sounds own their errors; finishing either leaves an unrelated reusable player intact', () async {
    final voice = PlayerController();
    await voice.preparePlayer(path: '/synthetic-voice.wav');
    final voiceKey = voice.playerKey;
    final first = playShortSound(path: '/synthetic-send.wav', volume: 0.5);
    final second = playShortSound(path: '/synthetic-receive.wav', volume: 0.5);
    await drain();
    final keys = PlatformStreams.instance.playerControllerFactory.keys.where((key) => key != voiceKey).toList();
    expect(keys, hasLength(2));
    await event('onPlayerError', keys.first);
    await first;
    expect(PlatformStreams.instance.playerControllerFactory.keys, containsAll([voiceKey, keys.last]));
    expect(PlatformStreams.instance.playerControllerFactory, hasLength(2));
    expect(logger.errors, hasLength(1));
    await event('onDidFinishPlayingAudio', keys.last);
    await second;
    expect(PlatformStreams.instance.playerControllerFactory.keys, [voiceKey]);
    expect(PlatformStreams.instance.isInitialised, isTrue);
    // A voice player still receives its own duration/state callbacks and keeps
    // normal waveform extraction. Sounds must not globally stop audio streams.
    expect(calls.where((call) => call.method == 'extractWaveformData'), hasLength(1));
    final state = voice.onPlayerStateChanged.first;
    await voice.startPlayer();
    expect(await state, PlayerState.playing);
    await voice.dispose();
    expect(PlatformStreams.instance.playerControllerFactory, isEmpty);
  });

  test('late and duplicate completion/error events cannot dispose twice', () async {
    final playing = playShortSound(path: '/synthetic-sound.wav', volume: 0.5);
    await drain();
    final key = PlatformStreams.instance.playerControllerFactory.keys.single;
    await event('onDidFinishPlayingAudio', key);
    await event('onDidFinishPlayingAudio', key);
    await event('onPlayerError', key);
    await playing;
    expect(calls.where((call) => call.method == 'releasePlayer'), hasLength(1));
    expect(PlatformStreams.instance.playerControllerFactory, isEmpty);
  });

  test('cleanup failure is logged and does not strand sound ownership', () async {
    mode = 'immediate-completion';
    fail = 'releasePlayer';
    await playShortSound(path: '/synthetic-sound.wav', volume: 0.5);
    expect(logger.errors, hasLength(1));
    expect(PlatformStreams.instance.playerControllerFactory, isEmpty);
  });

  test('last short sound leaves a live recorder duration/waveform channel intact', () async {
    final recorder = RecorderController();
    addTearDown(() async => await (recorder as dynamic).dispose());
    mode = 'immediate-completion';
    await playShortSound(path: '/synthetic-sound.wav', volume: 0.5);
    expect(PlatformStreams.instance.isInitialised, isTrue);
    final duration = recorder.onCurrentDuration.first;
    await event('onAudioChunk', 'unused', {'recordedDuration': 300, 'normalisedRms': 0.2});
    expect(await duration, const Duration(milliseconds: 300));
    expect(recorder.elapsedDuration, const Duration(milliseconds: 300));
    expect(recorder.waveData, [0.2]);
    await (recorder as dynamic).dispose();
    expect(PlatformStreams.instance.isInitialised, isFalse);
  });

  test('closing recorder leaves an active sound channel intact', () async {
    final recorder = RecorderController();
    final sound = playShortSound(path: '/synthetic-sound.wav', volume: 0.5);
    await drain();
    final key = PlatformStreams.instance.playerControllerFactory.keys.single;
    await (recorder as dynamic).dispose();
    expect(PlatformStreams.instance.isInitialised, isTrue);
    await event('onDidFinishPlayingAudio', key);
    await sound;
    expect(PlatformStreams.instance.playerControllerFactory, isEmpty);
    expect(PlatformStreams.instance.isInitialised, isFalse);
  });

  test('recorder stop failure still detaches its subscriptions exactly once', () async {
    final recorder = StopFailingRecorder();
    final disposing = recorder.dispose();
    expect(identical(disposing, recorder.dispose()), isTrue);
    await expectLater(disposing, throwsA(isA<PlatformException>()));
    expect(PlatformStreams.instance.isInitialised, isFalse);
  });

  test('disposing one recorder preserves another recorder channel', () async {
    final first = RecorderController();
    final second = RecorderController();
    await first.dispose();
    expect(PlatformStreams.instance.isInitialised, isTrue);
    final duration = second.onCurrentDuration.first;
    await event('onAudioChunk', 'unused', {'recordedDuration': 400});
    expect(await duration, const Duration(milliseconds: 400));
    await second.dispose();
    expect(PlatformStreams.instance.isInitialised, isFalse);
  });
}
