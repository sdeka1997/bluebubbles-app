import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/attachment/video_player.dart' as inline;
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/fullscreen_media/fullscreen_video.dart';
import 'package:bluebubbles/database/models.dart' show Attachment, Chat, PlatformFile, Settings;
import 'package:bluebubbles/helpers/helpers.dart' show BubbleText;
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as video;

class _Logger implements BaseLogger {
  final errors = <Object?>[];
  @override
  void error(dynamic log, {String? tag, Object? error, StackTrace? trace}) => errors.add(error);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakePlayer implements mk.Player {
  final completed = StreamController<bool>.broadcast();
  final playing = StreamController<bool>.broadcast();
  final calls = <String>[];
  Completer<void>? pauseGate;
  Completer<void>? openGate;
  Completer<void>? volumeGate;
  final opened = <mk.Playable>[];
  int disposals = 0;
  @override
  mk.PlatformPlayer? get platform => null;
  @override
  mk.PlayerState get state => const mk.PlayerState();
  @override
  late final stream = mk.PlayerStream(
    const Stream.empty(),
    playing.stream,
    completed.stream,
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
  );
  @override
  Future<void> pause() async {
    calls.add('pause');
    await pauseGate?.future;
  }

  @override
  Future<void> play() async {
    calls.add('play');
  }

  @override
  Future<void> seek(Duration duration) async {
    calls.add('seek');
  }

  @override
  Future<void> setVolume(double volume) async {
    calls.add('volume');
    await volumeGate?.future;
  }

  @override
  Future<void> setPlaylistMode(mk.PlaylistMode mode) async {
    calls.add('mode');
  }

  @override
  Future<void> open(mk.Playable playable, {bool play = true}) async {
    calls.add('open');
    opened.add(playable);
    await openGate?.future;
  }

  @override
  Future<void> dispose() async {
    disposals++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  Future<void> close() async {
    await completed.close();
    await playing.close();
  }
}

class TrackedRect extends ValueNotifier<Rect?> {
  TrackedRect() : super(null);
  bool get hasCallbacks => hasListeners;
}

class FakeVideo implements video.VideoController {
  FakeVideo(this.player);
  @override
  final FakePlayer player;
  @override
  final TrackedRect rect = TrackedRect();
  @override
  final notifier = ValueNotifier<video.PlatformVideoController?>(null);
  final firstFrame = Completer<void>();
  @override
  Future<void> get waitUntilFirstFrameRendered => firstFrame.future;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class HeldDownload extends AttachmentsService {
  HeldDownload(this.owner, this.file);
  final ConversationViewController owner;
  final PlatformFile file;
  final release = Completer<void>();
  @override
  Future<void> redownloadAttachment(
    Attachment attachment, {
    Function(PlatformFile)? onComplete,
    Function()? onError,
  }) async {
    // The real download's controller invalidation is exercised; only the file
    // transfer is substituted at this boundary. No network or private file.
    owner.invalidateVideoPlayer(attachment.guid!);
    await release.future;
    onComplete?.call(file);
  }
}

void main() {
  final players = <FakePlayer>[];
  late ConversationViewController owner;
  late AttachmentsService originalAttachments;
  late _Logger logger;
  final file = PlatformFile(name: 'synthetic.mp4', path: '/synthetic.mp4', size: 1);
  final attachment = Attachment(
    guid: 'synthetic-video',
    transferName: 'synthetic.mp4',
    mimeType: 'video/mp4',
    width: 320,
    height: 180,
  );

  setUp(() {
    Get.testMode = true;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    SettingsSvc.settings.spellcheck.value = false;
    SpellCheckTextEditingController.debugSupportedOverride = false;
    GetIt.I.registerSingleton<NavigatorService>(NavigatorService());
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = Directory.systemTemp);
    logger = _Logger();
    GetIt.I.registerSingleton<BaseLogger>(logger);
    GetIt.I.registerSingleton<EventDispatcher>(EventDispatcher());
    owner = ConversationViewController(Chat(guid: 'synthetic-chat'));
    originalAttachments = AttachmentsSvc;
  });
  tearDown(() async {
    owner.onDelete();
    AttachmentsSvc = originalAttachments;
    EventDispatcherSvc.close();
    for (final player in players) {
      await player.close();
    }
    players.clear();
    await GetIt.I.reset();
    SpellCheckTextEditingController.debugSupportedOverride = null;
  });

  FakeVideo makeVideo() {
    final player = FakePlayer();
    players.add(player);
    return FakeVideo(player);
  }

  Widget app(Widget child) => MaterialApp(
    theme: ThemeData(extensions: const [BubbleText(bubbleText: TextStyle(fontSize: 15))]),
    home: Scaffold(body: SizedBox(width: 400, height: 400, child: child)),
  );
  Widget bubble() => inline.VideoPlayer(file: file, attachment: attachment, controller: owner, isFromMe: true);

  testWidgets('unmounting cached inline video removes its callbacks without disposing the cached player', (
    tester,
  ) async {
    final controller = makeVideo();
    owner.videoPlayers[attachment.guid!] = controller;
    await tester.pumpWidget(app(bubble()));
    await tester.pump();
    expect(controller.rect.hasCallbacks, isTrue);
    expect(controller.player.completed.hasListener, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(controller.rect.hasCallbacks, isFalse);
    expect(controller.player.completed.hasListener, isFalse);
    expect(controller.player.disposals, 0);
  });

  testWidgets('completion after inline unmount cannot operate on cached playback', (tester) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    final controller = makeVideo();
    owner.videoPlayers[attachment.guid!] = controller;
    await tester.pumpWidget(app(bubble()));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    controller.player.calls.clear();
    controller.player.completed.add(true);
    await tester.pump();
    await tester.pump();
    expect(controller.player.calls, isEmpty);
  });

  testWidgets('unmount during completion rewind prevents later seek and pause', (tester) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    final controller = makeVideo();
    owner.videoPlayers[attachment.guid!] = controller;
    await tester.pumpWidget(app(bubble()));
    await tester.pump();
    final held = controller.player.pauseGate = Completer<void>();
    controller.player.calls.clear();
    controller.player.completed.add(true);
    await tester.pump();
    expect(controller.player.calls, ['pause']);
    await tester.pumpWidget(const SizedBox.shrink());
    held.complete();
    await tester.pump();
    await tester.pump();
    expect(controller.player.calls, ['pause']);
  });

  testWidgets('closing fullscreen detaches only its callbacks and preserves borrowed playback', (tester) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    final controller = makeVideo();
    await tester.pumpWidget(
      app(FullscreenVideo(file: file, attachment: attachment, showInteractions: false, videoController: controller)),
    );
    await tester.pump();
    expect(controller.rect.hasCallbacks, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(controller.rect.hasCallbacks, isFalse);
    expect(controller.player.completed.hasListener, isFalse);
    expect(controller.player.playing.hasListener, isFalse);
    expect(controller.player.disposals, 0);
  });

  testWidgets('50 reopen cycles keep exactly the current inline callback owner', (tester) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    final controller = makeVideo();
    owner.videoPlayers[attachment.guid!] = controller;
    for (var i = 0; i < 50; i++) {
      await tester.pumpWidget(app(bubble()));
      await tester.pump();
      controller.player.calls.clear();
      controller.player.completed.add(true);
      await tester.pump();
      await tester.pump();
      expect(controller.player.calls, ['pause', 'seek', 'pause']);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(controller.rect.hasCallbacks, isFalse);
      expect(controller.player.completed.hasListener, isFalse);
    }
    expect(controller.player.disposals, 0);
  });

  testWidgets('fullscreen return preserves the still-mounted inline binding', (tester) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    final controller = makeVideo();
    owner.videoPlayers[attachment.guid!] = controller;
    Widget page(bool full) => app(
      Column(
        children: [
          Expanded(child: bubble()),
          if (full)
            Expanded(
              child: FullscreenVideo(
                file: file,
                attachment: attachment,
                showInteractions: false,
                videoController: controller,
              ),
            ),
        ],
      ),
    );
    await tester.pumpWidget(page(true));
    await tester.pump();
    await tester.pumpWidget(page(false));
    await tester.pump();
    controller.player.calls.clear();
    controller.player.completed.add(true);
    await tester.pump();
    await tester.pump();
    expect(controller.player.calls, ['pause', 'seek', 'pause']);
    expect(controller.rect.hasCallbacks, isTrue);
    expect(controller.player.disposals, 0);
  });

  for (final full in [false, true]) {
    testWidgets('late initialization cannot retain or publish player after ${full ? "fullscreen" : "inline"} closes', (
      tester,
    ) async {
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      final controller = makeVideo();
      final opened = controller.player.openGate = Completer<void>();
      final widget = full
          ? FullscreenVideo(
              file: file,
              attachment: attachment,
              showInteractions: false,
              createController: () => controller,
            )
          : inline.VideoPlayer(
              file: file,
              attachment: attachment,
              controller: owner,
              isFromMe: true,
              createController: () => controller,
            );
      await tester.pumpWidget(app(widget));
      await tester.pump();
      expect(controller.player.calls, ['mode', 'open']);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(controller.player.disposals, 1);
      opened.complete();
      await tester.pump();
      await tester.pump();
      expect(controller.player.calls, ['mode', 'open']);
      expect(controller.player.disposals, 1);
      expect(controller.rect.hasCallbacks, isFalse);
      expect(owner.videoPlayers, isEmpty);
    });
  }

  testWidgets('closing during borrowed initialization leaves the borrowed player alive', (tester) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    final controller = makeVideo();
    final volume = controller.player.volumeGate = Completer<void>();
    await tester.pumpWidget(
      app(FullscreenVideo(file: file, attachment: attachment, showInteractions: false, videoController: controller)),
    );
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    volume.complete();
    await tester.pump();
    await tester.pump();
    expect(controller.player.disposals, 0);
    expect(controller.rect.hasCallbacks, isFalse);
    expect(controller.player.completed.hasListener, isFalse);
  });

  testWidgets('targeted cache invalidation removes only that controller and fences its old first frame', (
    tester,
  ) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    final old = makeVideo();
    final other = makeVideo();
    final replacement = makeVideo();
    final otherAttachment = Attachment(guid: 'other-video', mimeType: 'video/mp4');
    owner.videoPlayers.addAll({attachment.guid!: old, otherAttachment.guid!: other});
    await tester.pumpWidget(
      app(
        Column(
          children: [
            Expanded(
              child: inline.VideoPlayer(
                file: file,
                attachment: attachment,
                controller: owner,
                isFromMe: true,
                createController: () => replacement,
              ),
            ),
            Expanded(
              child: inline.VideoPlayer(file: file, attachment: otherAttachment, controller: owner, isFromMe: true),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    final dynamic state = tester.state(find.byType(inline.VideoPlayer).first);
    old.firstFrame.complete();
    await tester.pump();
    owner.invalidateVideoPlayer(attachment.guid!);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(old.player.disposals, 1);
    expect(old.rect.hasCallbacks, isFalse);
    expect(old.player.completed.hasListener, isFalse);
    expect(old.player.playing.hasListener, isFalse, reason: 'media_kit Video must also rebind its own subscriptions');
    expect(state.firstFrameReady.value, isFalse);
    expect(owner.videoPlayers[attachment.guid!], same(replacement));
    expect(owner.videoPlayers[otherAttachment.guid!], same(other));
    expect(other.player.disposals, 0);
    expect(other.rect.hasCallbacks, isTrue);
  });

  testWidgets('cache eviction makes fullscreen borrower explicitly reload without reviving disposed player', (
    tester,
  ) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    final old = makeVideo();
    final replacement = makeVideo();
    var creations = 0;
    owner.videoPlayers[attachment.guid!] = old;
    await tester.pumpWidget(
      app(
        FullscreenVideo(
          file: file,
          attachment: attachment,
          showInteractions: false,
          videoController: old,
          createController: () {
            creations++;
            return replacement;
          },
        ),
      ),
    );
    await tester.pump();
    expect(owner.disposeVideoPlayers(), 1);
    await tester.pump();
    await tester.pump();
    expect(find.text('Video playback is unavailable.'), findsOneWidget);
    expect(old.rect.hasCallbacks, isFalse);
    expect(creations, 0);
    await tester.tap(find.text('Reload video'));
    await tester.pump();
    await tester.pump();
    expect(creations, 1);
    expect(replacement.rect.hasCallbacks, isTrue);
    expect(owner.videoPlayers, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(old.player.disposals, 1);
    expect(replacement.player.disposals, 1);
  });

  for (final closeEarly in [false, true]) {
    testWidgets(
      'redownload invalidates the real cache owner and ${closeEarly ? "drops late completion" : "uses returned file with a fresh owned player"}',
      (tester) async {
        addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
        final old = makeVideo();
        final replacement = makeVideo();
        var creations = 0;
        final downloaded = PlatformFile(name: 'refreshed.mp4', path: '/refreshed.mp4', size: 2);
        final download = HeldDownload(owner, downloaded);
        AttachmentsSvc = download;
        owner.videoPlayers[attachment.guid!] = old;
        await tester.pumpWidget(
          app(
            FullscreenVideo(
              file: file,
              attachment: attachment,
              showInteractions: false,
              videoController: old,
              createController: () {
                creations++;
                return replacement;
              },
            ),
          ),
        );
        await tester.pump();
        final dynamic state = tester.state(find.byType(FullscreenVideo));
        final Future<void> refreshing = state.refreshAttachment();
        await tester.pump();
        expect(old.player.disposals, 1);
        expect(old.rect.hasCallbacks, isFalse);
        if (closeEarly) await tester.pumpWidget(const SizedBox.shrink());
        download.release.complete();
        await tester.pump();
        await tester.pump();
        await refreshing;
        expect(creations, closeEarly ? 0 : 1);
        if (!closeEarly) {
          expect((replacement.player.opened.single as mk.Media).uri, contains('refreshed.mp4'));
          expect(replacement.rect.hasCallbacks, isTrue);
          await tester.pumpWidget(const SizedBox.shrink());
          expect(replacement.player.disposals, 1);
        }
        expect(old.player.disposals, 1);
      },
    );
  }

  testWidgets(
    'concurrent views of one attachment reuse the published cache owner and release the losing initialization',
    (tester) async {
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      final first = makeVideo();
      final second = makeVideo();
      final firstOpen = first.player.openGate = Completer<void>();
      final secondOpen = second.player.openGate = Completer<void>();
      await tester.pumpWidget(
        app(
          Column(
            children: [
              Expanded(
                child: inline.VideoPlayer(
                  file: file,
                  attachment: attachment,
                  controller: owner,
                  isFromMe: true,
                  createController: () => first,
                ),
              ),
              Expanded(
                child: inline.VideoPlayer(
                  file: file,
                  attachment: attachment,
                  controller: owner,
                  isFromMe: true,
                  createController: () => second,
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      secondOpen.complete();
      await tester.pump();
      await tester.pump();
      expect(owner.videoPlayers[attachment.guid!], same(second));
      firstOpen.complete();
      await tester.pump();
      await tester.pump();
      expect(first.player.disposals, 1);
      expect(second.player.disposals, 0);
      for (final element in find.byType(inline.VideoPlayer).evaluate()) {
        final dynamic state = (element as StatefulElement).state;
        expect(state.videoController, same(second));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      expect(second.rect.hasCallbacks, isFalse);
      expect(second.player.disposals, 0);
    },
  );

  testWidgets('conversation closure during held initialization cannot repopulate its cache', (tester) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    final controller = makeVideo();
    final opened = controller.player.openGate = Completer<void>();
    await tester.pumpWidget(
      app(
        inline.VideoPlayer(
          file: file,
          attachment: attachment,
          controller: owner,
          isFromMe: true,
          createController: () => controller,
        ),
      ),
    );
    await tester.pump();
    owner.onDelete();
    opened.complete();
    await tester.pump();
    await tester.pump();
    expect(owner.videoPlayers, isEmpty);
    expect(controller.player.calls, ['mode', 'open']);
    expect(controller.player.disposals, 1);
    expect(controller.rect.hasCallbacks, isFalse);
  });

  for (final full in [false, true]) {
    testWidgets('failed ${full ? "fullscreen" : "inline"} initialization releases its unowned native player', (
      tester,
    ) async {
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      final controller = makeVideo();
      final opened = controller.player.openGate = Completer<void>();
      final widget = full
          ? FullscreenVideo(
              file: file,
              attachment: attachment,
              showInteractions: false,
              createController: () => controller,
            )
          : inline.VideoPlayer(
              file: file,
              attachment: attachment,
              controller: owner,
              isFromMe: true,
              createController: () => controller,
            );
      await tester.pumpWidget(app(widget));
      await tester.pump();
      opened.completeError(StateError('synthetic open failure'));
      await tester.pump();
      await tester.pump();
      expect(controller.player.disposals, 1);
      expect(owner.videoPlayers, isEmpty);
      expect(controller.rect.hasCallbacks, isFalse);
      expect(logger.errors, hasLength(1));
      if (full) expect(find.text('Video playback is unavailable.'), findsOneWidget);
    });
  }
}
