import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/send_animation.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart' show BubbleText;
import 'package:bluebubbles/models/models.dart' show MessageReplyContext;
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/ui/chat/send_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

class _Outgoing extends OutgoingMessageHandler {
  final queued = <OutgoingQueueItem>[];
  Future<void>? preparation;

  @override
  Future<void> queue(OutgoingQueueItem item) async {
    queued.add(item);
    await preparation;
  }
}

void main() {
  late _Outgoing outgoing;

  setUp(() {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    SettingsSvc.settings.spellcheck.value = false;
    SettingsSvc.settings.scrollToBottomOnSend.value = false;
    SettingsSvc.settings.sendSoundPath.value = null;
    SpellCheckTextEditingController.debugSupportedOverride = false;
    GetIt.I.registerSingleton<NavigatorService>(NavigatorService());
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService());
    outgoing = _Outgoing();
    GetIt.I.registerSingleton<OutgoingMessageHandler>(outgoing);
  });

  tearDown(() async {
    SpellCheckTextEditingController.debugSupportedOverride = null;
    await GetIt.I.reset();
  });

  ConversationViewController makeController() {
    final c = ConversationViewController(Chat(guid: 'iMessage;+;test-send-animation'));
    addTearDown(() {
      c.textController.dispose();
      c.subjectTextController.dispose();
      c.focusNode.dispose();
      c.subjectFocusNode.dispose();
      c.scrollController.dispose();
      c.emojiScrollController.dispose();
    });
    return c;
  }

  Widget app(ConversationViewController c, {bool showAnimation = true, Key? animationKey, Key? predecessorKey}) =>
      MaterialApp(
        theme: ThemeData(extensions: const [BubbleText(bubbleText: TextStyle(fontSize: 15))]),
        home: Scaffold(
          body: Stack(
            children: [
              TextField(controller: c.textController, focusNode: c.focusNode),
              if (predecessorKey != null) SendAnimation(key: predecessorKey, parentController: c),
              if (showAnimation) SendAnimation(key: animationKey, parentController: c),
            ],
          ),
        ),
      );

  final original = PlatformFile(name: 'original.jpg', size: 1, path: '/original.jpg');
  final newer = PlatformFile(name: 'newer.jpg', size: 1, path: '/newer.jpg');
  final reply = MessageReplyContext(Message(guid: 'new-reply', text: 'reply', isFromMe: false), 0);
  final prequeued = SendData(attachments: [original], text: '', subject: '', replyGuid: 'old-reply', replyPart: 1);

  testWidgets('prequeued send preserves a newer draft typed during startup and queueing', (tester) async {
    final c = makeController()..pendingSend = prequeued;
    final preparation = Completer<void>();
    outgoing.preparation = preparation.future;
    await tester.pumpWidget(app(c));
    c.markMessagesViewReady();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(outgoing.queued, isEmpty);
    await tester.enterText(find.byType(TextField), 'newer draft');
    c.subjectTextController.text = 'new subject';
    c.pickedAttachments.add(newer);
    c.replyToMessage = reply;
    await tester.pump(const Duration(milliseconds: 150));
    final sent = outgoing.queued.single as OutgoingAttachment;
    expect(sent.attachment.transferName, 'original.jpg');
    expect(sent.message.threadOriginatorGuid, 'old-reply');
    expect(sent.message.threadOriginatorPart, '1:0:0');
    c.subjectTextController.text = 'newest subject';
    preparation.complete();
    await tester.pump();

    expect(c.textController.text, 'newer draft');
    expect(c.subjectTextController.text, 'newest subject');
    expect(c.pickedAttachments, [newer]);
    expect(c.replyToMessage, same(reply));
    expect(outgoing.queued, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a callback retained from a disposed SendAnimation does nothing', (tester) async {
    final c = makeController();
    await tester.pumpWidget(app(c));
    final retained = c.sendFunc!;
    await tester.pumpWidget(app(c, showAnimation: false));

    await retained(prequeued);
    expect(outgoing.queued, isEmpty);
    expect(c.sendFunc, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('disposing SendAnimation removes its registration', (tester) async {
    final c = makeController();
    await tester.pumpWidget(app(c));
    expect(c.sendFunc, isNotNull);
    await tester.pumpWidget(app(c, showAnimation: false));
    expect(c.sendFunc, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a started send finishes queueing its text after disposal without animating it', (tester) async {
    final c = makeController();
    final preparation = Completer<void>();
    outgoing.preparation = preparation.future;
    await tester.pumpWidget(app(c));
    final sending = c.send(SendData(attachments: [original], text: 'outgoing text', subject: ''));
    expect(outgoing.queued.single, isA<OutgoingAttachment>());
    await tester.pumpWidget(app(c, showAnimation: false));
    preparation.complete();
    await tester.pump();
    await sending;
    expect(outgoing.queued, hasLength(2));
    expect(outgoing.queued.last.message.text, 'outgoing text');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('replacing SendAnimation preserves the successor registration', (tester) async {
    final c = makeController();
    await tester.pumpWidget(app(c, animationKey: const ValueKey(1)));
    final retained = c.sendFunc!;
    await tester.pumpWidget(app(c, animationKey: const ValueKey(2)));
    final successor = c.sendFunc!;
    expect(successor, isNot(same(retained)));
    await retained(prequeued);
    expect(outgoing.queued, isEmpty);
    await successor(prequeued);
    expect(outgoing.queued, hasLength(1));
    expect(c.sendFunc, same(successor));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a text send uses only the persistent message-row transition', (tester) async {
    final c = makeController();
    await tester.pumpWidget(app(c));

    const flight = SendData(attachments: [], text: "outgoing text", subject: "");
    await c.send(flight);
    await tester.pump();

    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.byType(AnimatedPositioned), findsNothing);
    final source = File(
      'lib/app/layouts/conversation_view/widgets/message/send_animation.dart',
    ).readAsStringSync();
    expect(source, isNot(contains('messageListGate')));

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('selected attachments keep one ordered batch identity', (tester) async {
    final c = makeController();
    await tester.pumpWidget(app(c));
    final files = [
      PlatformFile(name: 'one.jpg', size: 1, path: '/one.jpg'),
      PlatformFile(name: 'two.jpg', size: 1, path: '/two.jpg'),
      PlatformFile(name: 'three.jpg', size: 1, path: '/three.jpg'),
    ];

    await c.send(SendData(attachments: files, text: '', subject: ''));

    final queued = outgoing.queued.cast<OutgoingAttachment>();
    expect(queued.map((item) => item.attachment.transferName), ['one.jpg', 'two.jpg', 'three.jpg']);
    final batches = queued.map((item) => item.message.metadata!['attachmentBatch'] as Map).toList();
    expect(batches.map((batch) => batch['id']).toSet(), hasLength(1));
    expect(batches.map((batch) => batch['index']), [0, 1, 2]);
    expect(batches.map((batch) => batch['count']), [3, 3, 3]);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
