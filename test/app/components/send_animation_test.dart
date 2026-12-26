import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/send_animation.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart' show BubbleText;
import 'package:bluebubbles/models/models.dart' show MessageReplyContext, ServerDetails;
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

class _Settings extends SettingsService {
  ServerDetails details = const ServerDetails(
    macOSVersion: 15,
    macOSMinorVersion: 0,
    serverVersion: '1.7.0',
    serverVersionCode: 247,
  );

  @override
  ServerDetails get serverDetails => details;
}

void main() {
  late _Outgoing outgoing;
  late _Settings settings;

  setUp(() {
    settings = _Settings()..settings = Settings();
    GetIt.I.registerSingleton<SettingsService>(settings);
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

  for (final authored in ['https://example.com/article\norder test', 'order test\nhttps://example.com/article']) {
    testWidgets('text and URL preserve authored order in one queued send: $authored', (tester) async {
      final c = makeController();
      await tester.pumpWidget(app(c));
      await c.send(SendData(attachments: [], text: authored, subject: ''));
      expect(outgoing.queued, hasLength(1));
      expect(outgoing.queued.single, isA<OutgoingMessage>());
      expect(outgoing.queued.single.message.text, authored);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('a text send uses only the persistent message-row transition', (tester) async {
    final c = makeController();
    await tester.pumpWidget(app(c));

    const flight = SendData(attachments: [], text: "outgoing text", subject: "");
    await c.send(flight);
    await tester.pump();

    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.byType(AnimatedPositioned), findsNothing);
    final source = File('lib/app/layouts/conversation_view/widgets/message/send_animation.dart').readAsStringSync();
    expect(source, isNot(contains('messageListGate')));

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('selected attachments queue one ordered multipart Apple message', (tester) async {
    SettingsSvc.settings.enablePrivateAPI.value = true;
    SettingsSvc.settings.privateAPIAttachmentSend.value = true;
    final c = makeController();
    await tester.pumpWidget(app(c));
    final files = [
      PlatformFile(name: 'one.jpg', size: 1, path: '/one.jpg'),
      PlatformFile(name: 'two.jpg', size: 1, path: '/two.jpg'),
      PlatformFile(name: 'three.jpg', size: 1, path: '/three.jpg'),
    ];

    await c.send(SendData(attachments: files, text: '', subject: ''));

    expect(outgoing.queued, hasLength(1));
    final queued = outgoing.queued.single as OutgoingMultiAttachment;
    expect(queued.message.hasAttachments, isTrue);
    expect(queued.attachments.map((attachment) => attachment.transferName), ['one.jpg', 'two.jpg', 'three.jpg']);
    expect(queued.attachments.map((attachment) => attachment.guid), everyElement(isNull));
    expect(queued.message.metadata, isNull, reason: 'native multipart identity replaces Android-only batch metadata');

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('without Private API selected attachments remain truthful separate Apple messages', (tester) async {
    SettingsSvc.settings.enablePrivateAPI.value = false;
    final c = makeController();
    await tester.pumpWidget(app(c));
    final files = [
      PlatformFile(name: 'one.jpg', size: 1, path: '/one.jpg'),
      PlatformFile(name: 'two.jpg', size: 1, path: '/two.jpg'),
    ];

    await c.send(SendData(attachments: files, text: '', subject: ''));

    expect(outgoing.queued, hasLength(2));
    expect(outgoing.queued, everyElement(isA<OutgoingAttachment>()));
    expect(outgoing.queued.map((item) => (item as OutgoingAttachment).attachment.transferName), ['one.jpg', 'two.jpg']);
    expect(outgoing.queued.every((item) => item.message.metadata == null), isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an older server keeps selected attachments as separate Apple messages', (tester) async {
    SettingsSvc.settings.enablePrivateAPI.value = true;
    SettingsSvc.settings.privateAPIAttachmentSend.value = true;
    settings.details = const ServerDetails(
      macOSVersion: 15,
      macOSMinorVersion: 0,
      serverVersion: '1.6.0',
      serverVersionCode: 246,
    );
    final c = makeController();
    await tester.pumpWidget(app(c));

    await c.send(SendData(attachments: [original, newer], text: '', subject: ''));

    expect(outgoing.queued, hasLength(2));
    expect(outgoing.queued, everyElement(isA<OutgoingAttachment>()));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('disabled Private API attachment sending keeps selected attachments separate', (tester) async {
    SettingsSvc.settings.enablePrivateAPI.value = true;
    SettingsSvc.settings.privateAPIAttachmentSend.value = false;
    final c = makeController();
    await tester.pumpWidget(app(c));

    await c.send(SendData(attachments: [original, newer], text: '', subject: ''));

    expect(outgoing.queued, hasLength(2));
    expect(outgoing.queued, everyElement(isA<OutgoingAttachment>()));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('native attachment composition preserves subject-only content and reply/effect', (tester) async {
    SettingsSvc.settings.enablePrivateAPI.value = true;
    SettingsSvc.settings.privateAPIAttachmentSend.value = true;
    final c = makeController();
    await tester.pumpWidget(app(c));
    await c.send(
      SendData(
        attachments: [original],
        text: '',
        subject: 'Photo subject',
        replyGuid: 'original-message',
        replyPart: 2,
        effectId: 'com.apple.MobileSMS.expressivesend.impact',
      ),
    );
    expect(outgoing.queued, hasLength(1));
    final queued = outgoing.queued.single as OutgoingMultiAttachment;
    expect(queued.message.text, isEmpty);
    expect(queued.message.subject, 'Photo subject');
    expect(queued.message.threadOriginatorGuid, 'original-message');
    expect(queued.message.threadOriginatorPart, '2:0:0');
    expect(queued.message.expressiveSendStyleId, 'com.apple.MobileSMS.expressivesend.impact');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final count in [1, 2]) {
    testWidgets('attachments and caption queue one native operation ($count files)', (tester) async {
      SettingsSvc.settings.enablePrivateAPI.value = true;
      SettingsSvc.settings.privateAPIAttachmentSend.value = true;
      final c = makeController();
      await tester.pumpWidget(app(c));
      final files = [
        PlatformFile(name: 'one.jpg', size: 1, path: '/one.jpg'),
        PlatformFile(name: 'two.jpg', size: 1, path: '/two.jpg'),
      ];

      await c.send(SendData(attachments: files.take(count).toList(), text: 'caption', subject: ''));

      expect(outgoing.queued, hasLength(1));
      final operation = outgoing.queued.single as OutgoingMultiAttachment;
      expect(operation.attachments, hasLength(count));
      expect(operation.message.text, 'caption');

      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
