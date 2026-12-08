import 'dart:io';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import '../../../database/store/store_fixture.dart';

void main() {
  storeTests((fixture) {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('existing-cache-');
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
    });
    tearDown(() async {
      await GetIt.I.unregister<SettingsService>();
      await GetIt.I.unregister<FilesystemService>();
      dir.deleteSync(recursive: true);
    });
    test('thread-only accepted status and actual edit history reach existing parts without filing parent', () {
      final service = MessagesService('c')..chat = Chat(id: 1, guid: 'c');
      var callbacks = 0;
      service.updateFunc = (Message m, {String? oldGuid}) {
        callbacks++;
      };
      final original = Message(guid: 'parent', text: 'before', isFromMe: true, isSent: false);
      service.struct.addThreadOriginator(original);
      final state = MessageState(original)..buildMessageParts();
      service.messageStates['parent'] = state;
      AttributedBody body(String text) => AttributedBody(
        string: text,
        runs: [
          Run(range: [0, text.length], attributes: Attributes(messagePart: 0)),
        ],
      );
      service.updateMessage(
        Message(
          guid: 'parent',
          text: 'after',
          isFromMe: true,
          isSent: true,
          dateEdited: DateTime.fromMillisecondsSinceEpoch(1000),
          attributedBody: [body('after')],
          messageSummaryInfo: [
            MessageSummaryInfo(
              retractedParts: [],
              originalTextRange: {},
              editedParts: [0],
              editedContent: {
                '0': [
                  EditedContent(text: Content(values: [body('before')])),
                  EditedContent(text: Content(values: [body('after')])),
                ],
              },
            ),
          ],
        ),
      );
      expect(state.message.isSent, isTrue);
      expect(state.parts.single.displayText, 'after');
      expect(state.parts.single.edits.single.displayText, 'before');
      expect(state.parts.single.isEdited, isTrue);
      expect(service.struct.threads('parent', 0).single.isSent, isTrue);
      expect(service.struct.getMessage('parent'), isNull);
      expect(service.messageStates.length, 1);
      expect(callbacks, 0, reason: 'thread-only refresh must not enter timeline callback');
    });
    test('main temporary reply promotion retains thread routing', () {
      final service = MessagesService('c')..chat = Chat(id: 1, guid: 'c');
      service.updateFunc = (Message m, {String? oldGuid}) {};
      service.struct.addMessages([
        Message(
          guid: 'temp-reply',
          text: 'reply',
          isFromMe: true,
          threadOriginatorGuid: 'parent',
          threadOriginatorPart: '0',
        ),
      ]);
      service.updateMessage(Message(guid: 'real-reply', isFromMe: true, isSent: true), oldGuid: 'temp-reply');
      expect(service.struct.getMessage('temp-reply'), isNull);
      expect(service.struct.getMessage('real-reply')?.isSent, isTrue);
      expect(service.struct.threads('parent', 0).single.guid, 'real-reply');
      expect(service.messageStates, isEmpty);
    });
    test('alias bucket collision retains unique replies and accepted duplicate evidence', () {
      final service = MessagesService('c')..chat = Chat(id: 1, guid: 'c');
      service.updateFunc = (Message m, {String? oldGuid}) {};
      final real = Message(guid: 'real', isFromMe: true, isSent: true);
      final temp = Message(guid: 'temp-parent', isFromMe: true, isSent: false);
      service.struct.addMessages([real, temp]);
      service.struct.addThreadOriginator(real);
      service.struct.addThreadOriginator(temp);
      Message reply(String guid, String parent, {bool delivered = false}) =>
          Message(guid: guid, text: guid, isFromMe: true, threadOriginatorGuid: parent, threadOriginatorPart: '0')
            ..isDelivered = delivered;
      final acceptedReply = reply('duplicate', 'real', delivered: true);
      service.struct.addMessages([
        acceptedReply,
        reply('real-only', 'real'),
        reply('duplicate', 'temp-parent'),
        reply('old-only', 'temp-parent'),
      ]);
      service.updateMessage(Message(guid: 'real', isFromMe: true), oldGuid: 'temp-parent');
      final replies = service.struct.threads('real', 0, returnOriginator: false);
      expect(replies.map((m) => m.guid), unorderedEquals(['duplicate', 'real-only', 'old-only']));
      expect(replies.singleWhere((m) => m.guid == 'duplicate').isDelivered, isTrue);
      expect(replies.every((m) => m.threadOriginatorGuid == 'real'), isTrue);
      expect(service.struct.threads('temp-parent', 0), isEmpty);
      expect(service.struct.messages.length, 4);
      expect(service.messageStates, isEmpty);
    });
    test('new temporary attempt still resets accepted receipts', () {
      final service = MessagesService('c')..chat = Chat(id: 1, guid: 'c');
      service.updateFunc = (Message m, {String? oldGuid}) {};
      final real = Message(guid: 'real', text: 'retry', isFromMe: true, isSent: true)
        ..dateRead = ms(t0)
        ..isDelivered = true;
      service.struct.addMessages([real]);
      final state = MessageState(real);
      service.messageStates['real'] = state;
      service.updateMessage(Message(guid: 'temp-retry', isFromMe: true), oldGuid: 'real');
      expect(state.message.dateRead, isNull);
      expect(state.message.isDelivered, isFalse);
      expect(state.message.isSent, isNull);
      expect(service.messageStates['temp-retry'], same(state));
    });
    for (final status in ['sent', 'delivered', 'read', 'failed']) {
      for (final loaded in [false, true]) {
        test('dual GUID promotion retains $status loaded=$loaded', () {
          final service = MessagesService('c')..chat = Chat(id: 1, guid: 'c');
          service.updateFunc = (Message m, {String? oldGuid}) {};
          final real = Message(
            guid: 'real',
            text: 'accepted',
            subject: 'rich',
            isFromMe: true,
            isSent: true,
            error: status == 'failed' ? 5 : 0,
          );
          if (status == 'delivered' || status == 'read') real.isDelivered = true;
          if (status == 'read') real.dateRead = ms(t0);
          final temp = Message(guid: 'temp-parent', text: 'accepted', isFromMe: true, isSent: false);
          service.struct.addMessages([real, temp]);
          service.struct.addThreadOriginator(real);
          service.struct.addThreadOriginator(temp);
          final realState = loaded ? (MessageState(Message(guid: 'real', isFromMe: true))..buildMessageParts()) : null;
          final tempState = loaded
              ? (MessageState(Message(guid: 'temp-parent', text: 'accepted', isFromMe: true, isSent: false))
                  ..buildMessageParts())
              : null;
          if (loaded) {
            realState!.updateThreadReplyCountInternal(3);
            tempState!.updateThreadReplyCountInternal(3);
            service.messageStates['real'] = realState;
            service.messageStates['temp-parent'] = tempState;
          }
          service.updateMessage(Message(guid: 'real', isFromMe: true), oldGuid: 'temp-parent');
          final accepted = service.struct.getMessage('real')!;
          expect(accepted.isSent, isTrue);
          expect(accepted.isDelivered, status == 'delivered' || status == 'read');
          expect(accepted.dateRead, status == 'read' ? ms(t0) : null);
          expect(accepted.error, status == 'failed' ? 5 : 0);
          expect(accepted.subject, 'rich');
          expect(accepted.text, 'accepted');
          expect(service.struct.getMessage('temp-parent'), isNull);
          expect(service.struct.messages.length, 1);
          expect(service.struct.threads('temp-parent', 0), isEmpty);
          expect(service.struct.threads('real', 0).single, same(accepted));
          expect(service.messageStates.length, loaded ? 1 : 0);
          if (loaded) {
            expect(service.messageStates['real'], same(realState));
            for (final state in [realState!, tempState!]) {
              expect(state.message.guid, 'real');
              expect(state.message.isSent, isTrue);
              expect(state.message.isDelivered, accepted.isDelivered);
              expect(state.message.dateRead, accepted.dateRead);
              expect(state.message.error, accepted.error);
              expect(state.parts.single.displayText, 'accepted');
              expect(state.threadReplyCount.value, 3);
            }
          }
          service.updateMessage(Message(guid: 'real', isFromMe: true));
          expect(accepted.isSent, isTrue);
          expect(accepted.isDelivered, status == 'delivered' || status == 'read');
          expect(accepted.dateRead, status == 'read' ? ms(t0) : null);
          expect(accepted.error, status == 'failed' ? 5 : 0);
        });
      }
    }
    for (final owner in ['main', 'thread', 'shared', 'different', 'state', 'neither']) {
      for (final loaded in [false, true]) {
        test('existing owners $owner loaded=$loaded preserve content, receipts and filing', () {
          final service = MessagesService('c')..chat = Chat(id: 1, guid: 'c');
          var callbacks = 0;
          service.updateFunc = (Message m, {String? oldGuid}) {
            callbacks++;
          };
          final main = Message(
            guid: 'parent',
            text: 'rich',
            subject: 'subject',
            dateCreated: ms(t0),
            isFromMe: true,
            isSent: false,
          );
          final thread = owner == 'shared'
              ? main
              : Message(guid: 'parent', dateCreated: ms(t0), isFromMe: true, isSent: false);
          final hasMain = ['main', 'shared', 'different'].contains(owner);
          final hasThread = ['thread', 'shared', 'different'].contains(owner);
          if (hasMain) service.struct.addMessages([main]);
          if (hasThread) {
            service.struct.addThreadOriginator(thread);
            service.struct.addMessages([
              Message(
                guid: 'reply',
                text: 'reply',
                dateCreated: ms(t0 + 1),
                isFromMe: true,
                threadOriginatorGuid: 'parent',
                threadOriginatorPart: '0',
              ),
            ]);
          }
          final state = loaded && owner != 'neither' ? (MessageState(main)..buildMessageParts()) : null;
          if (state != null) service.messageStates['parent'] = state;
          final count = service.struct.messages.length;
          service.updateMessage(Message(guid: 'parent', isFromMe: true, isSent: true));
          final exists = hasMain || hasThread || state != null;
          for (final cached in [
            if (hasMain) service.struct.getMessage('parent')!,
            if (hasThread) ...service.struct.threads('parent', 0).where((m) => m.guid == 'parent'),
          ]) {
            expect(cached.isSent, isTrue);
          }
          expect(state?.message.isSent, state == null ? isNull : isTrue);
          expect(service.messageStates.length, state == null ? 0 : 1);
          expect(service.struct.messages.length, count);
          expect(service.struct.getMessage('parent') != null, hasMain);
          expect(callbacks, hasMain ? 1 : 0);
          if (hasThread) {
            expect(service.struct.threads('parent', 0).map((m) => m.guid), containsAll(['parent', 'reply']));
            expect(service.struct.getPreviousReply('parent', 0, 'reply')?.guid, 'parent');
          }
          if (hasMain || state != null) {
            expect((service.struct.getMessage('parent') ?? state!.message).text, 'rich');
            expect((service.struct.getMessage('parent') ?? state!.message).subject, 'subject');
          }
          if (!exists) expect(service.messageUpdateTrigger, isEmpty);
          service.updateMessage(Message(guid: 'parent', isFromMe: true, error: 5));
          service.updateMessage(Message(guid: 'parent', isFromMe: true, isSent: true));
          for (final cached in [
            if (hasMain) service.struct.getMessage('parent')!,
            if (hasThread) ...service.struct.threads('parent', 0).where((m) => m.guid == 'parent'),
          ]) {
            expect(cached.error, 5);
          }
          service.updateMessage((Message(guid: 'parent', isFromMe: true, error: 0)..isDelivered = true));
          service.updateMessage(Message(guid: 'parent', isFromMe: true, error: 5));
          for (final cached in [
            if (hasMain) service.struct.getMessage('parent')!,
            if (hasThread) ...service.struct.threads('parent', 0).where((m) => m.guid == 'parent'),
          ]) {
            expect(cached.isDelivered, isTrue);
            expect(cached.error, 0);
          }
        });
      }
    }
  });
}
