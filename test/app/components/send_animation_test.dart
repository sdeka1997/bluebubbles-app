import 'dart:async';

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
      c.messageListGate.dispose();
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
    expect(c.messageListGate.isHeld, isFalse);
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

  const firstAnimation = ValueKey('first');
  const nextAnimation = ValueKey('next');
  const flight = SendData(attachments: [], text: 'outgoing text', subject: '');

  testWidgets('disposing the predecessor leaves the successor flight holding the gate', (tester) async {
    final c = makeController();
    final gate = c.messageListGate;
    await tester.pumpWidget(app(c, animationKey: firstAnimation));
    await c.send(flight);
    expect(gate.isHeld, isTrue);
    await tester.pumpWidget(app(c, predecessorKey: firstAnimation, animationKey: nextAnimation));
    await c.send(flight);
    var replayed = 0;
    gate.run(() => replayed++);
    expect(gate.isHeld, isTrue);
    expect(replayed, 0);

    await tester.pumpWidget(app(c, animationKey: nextAnimation));
    expect(gate.isHeld, isTrue, reason: 'the successor still owns the gate');
    expect(replayed, 0);

    await tester.pumpWidget(app(c, showAnimation: false));
    expect(gate.isHeld, isFalse, reason: 'disposing the sole holder releases the gate');
    expect(replayed, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a delayed animation ending does not release a newer flight', (tester) async {
    final c = makeController();
    final gate = c.messageListGate;
    await tester.pumpWidget(app(c, animationKey: firstAnimation));
    await c.send(flight);
    await tester.pump();

    void finishFlight(Key key) => tester
        .widget<AnimatedPositioned>(find.descendant(of: find.byKey(key), matching: find.byType(AnimatedPositioned)))
        .onEnd!();

    // Enter the real onEnd callback and its 200 ms delay before starting the successor.
    finishFlight(firstAnimation);
    await tester.pumpWidget(app(c, predecessorKey: firstAnimation, animationKey: nextAnimation));
    await c.send(flight);
    var replayed = 0;
    gate.run(() => replayed++);
    await tester.pump(const Duration(milliseconds: 200));
    expect(gate.isHeld, isTrue, reason: 'the old onEnd cannot release the new hold');
    expect(replayed, 0);

    finishFlight(nextAnimation);
    await tester.pump(const Duration(milliseconds: 200));
    expect(gate.isHeld, isFalse);
    expect(replayed, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
