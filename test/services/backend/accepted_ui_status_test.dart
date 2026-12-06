import 'dart:io';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/backend/accepted_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import '../../database/store/store_fixture.dart';

void main() {
  storeTests((fixture) {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('accepted-ui-');
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
    });
    tearDown(() async {
      await GetIt.I.unregister<SettingsService>();
      await GetIt.I.unregister<FilesystemService>();
      dir.deleteSync(recursive: true);
    });
    // All directed pairs, including identity, at equal/older/newer creation dates.
    // These are accepted-copy dispatches through the real service, not network ordering.
    const kinds = ['unknown', 'pending', 'sent', 'failed', 'deliveredFlag', 'deliveredDate', 'read'];
    Message copy(String kind, String guid, int time) {
      final m = Message(guid: guid, dateCreated: ms(time), isFromMe: true);
      if (kind == 'pending') m.isSent = false;
      if (kind == 'sent') m.isSent = true;
      if (kind == 'failed') { m.error = 4; m.errorMessage = 'failure'; }
      if (kind == 'deliveredFlag') m.isDelivered = true;
      if (kind == 'deliveredDate') m.dateDelivered = ms(t0 + 10);
      if (kind == 'read') m.dateRead = ms(t0 + 20);
      return m;
    }
    bool confirmed(String kind) => ['deliveredFlag', 'deliveredDate', 'read'].contains(kind);
    for (final before in kinds) {
      for (final after in kinds) {
        for (final delta in [-1, 0, 1]) {
          test('status matrix $before -> $after delta=$delta', () async {
            final chat = await fixture().chat('iMessage;-;matrix');
            final seed = copy(before, 'real-matrix', t0);
            await fixture().message('real-matrix', chat, t0, edit: (m) {
              m.isSent = seed.isSent;
              m.error = seed.error;
              m.errorMessage = seed.errorMessage;
              m.isDelivered = seed.isDelivered;
              m.dateDelivered = seed.dateDelivered;
              m.dateRead = seed.dateRead;
            });
            final current = (await fixture().store.messageByGuid('real-matrix'))!;
            final state = MessageState(current);
            final tile = ChatState(Chat(guid: chat.guid))..updateLatestMessageInternal(current);
            final service = MessagesService(chat.guid)..chat = chat;
            service.struct.addMessages([current]);
            service.messageStates[current.guid!] = state;
            final callbacks = <Message>[];
            service.updateFunc = (Message m, {String? oldGuid}) {
              callbacks.add(m);
              tile.updateLatestMessageInternal(m);
            };
            final incoming = copy(after, 'real-matrix', t0 + delta)
              ..text = 'partial'
              ..metadata = {'partial': true};
            final accepted = await reconcileAcceptedMessage(chat, 'real-matrix', incoming);
            final persisted = (await fixture().store.messageByGuid('real-matrix'))!;
            service.updateMessage(accepted);
            final MessageSendStatus expected;
            if (before == 'read' || after == 'read') {
              expected = MessageSendStatus.read;
            } else if (confirmed(before) || confirmed(after)) {
              expected = MessageSendStatus.delivered;
            } else if (before == 'failed' || after == 'failed') {
              expected = MessageSendStatus.failed;
            } else if (before == 'sent' || after == 'sent') {
              expected = MessageSendStatus.sent;
            } else if (before == 'pending' || after == 'pending') {
              expected = MessageSendStatus.pending;
            } else {
              expected = MessageSendStatus.unknown;
            }
            expect(callbacks, hasLength(1));
            expect(state.isSending.value, expected == MessageSendStatus.pending);
            expect(state.hasError.value, expected == MessageSendStatus.failed);
            expect(state.isSent.value, [MessageSendStatus.sent, MessageSendStatus.delivered,
                MessageSendStatus.read].contains(expected));
            for (final m in [accepted, persisted, service.struct.getMessage('real-matrix')!, state.message,
                tile.latestMessage.value!, callbacks.single]) {
              expect(m.sendStatus, expected);
              expect(m.isSent, persisted.isSent);
              expect(m.text, persisted.text);
              expect(m.dateCreated, ms(t0), reason: 'creation time is not a status revision');
            }
            // Replay the original snapshot after acceptance: it cannot undo evidence.
            final replay = await reconcileAcceptedMessage(chat, 'real-matrix', seed);
            service.updateMessage(replay);
            expect(replay.sendStatus, expected);
            expect((await fixture().store.messageByGuid('real-matrix'))!.sendStatus, expected);
            expect(state.message.sendStatus, expected);
            expect(tile.latestMessage.value!.sendStatus, expected);
            expect(callbacks.last.sendStatus, expected);
          });
        }
      }
    }
    test('failed status does not reject newer sent edit; delayed UI cannot roll it back', () async {
      final chat = await fixture().chat('iMessage;-;independent-edit');
      await fixture().message('real-edit-independent', chat, t0, edit: (m) {
        m.text = 'old';
        m.dateEdited = ms(t0 + 100);
        m.error = 4;
        m.attributedBody = [AttributedBody(string: 'old', runs: [
          Run(range: [0, 3], attributes: Attributes(messagePart: 0, mention: 'old@example.com')),
        ])];
        m.messageSummaryInfo = [MessageSummaryInfo(retractedParts: [1],
            editedContent: {}, originalTextRange: {}, editedParts: [0])];
      });
      final current = (await fixture().store.messageByGuid('real-edit-independent'))!;
      final delayed = (await fixture().store.messageByGuid('real-edit-independent'))!;
      final state = MessageState(current);
      final service = MessagesService(chat.guid)..chat = chat;
      service.struct.addMessages([current]);
      service.messageStates[current.guid!] = state;
      final tile = ChatState(Chat(guid: chat.guid))..updateLatestMessageInternal(current);
      service.updateFunc = (Message m, {String? oldGuid}) => tile.updateLatestMessageInternal(m);
      final accepted = await reconcileAcceptedMessage(chat, current.guid!,
          Message(guid: current.guid, isFromMe: true, isSent: true,
              text: 'new', dateEdited: ms(t0 + 200),
              attributedBody: [AttributedBody(string: 'new', runs: [
                Run(range: [0, 3], attributes: Attributes(messagePart: 0, mention: 'new@example.com')),
              ])],
              messageSummaryInfo: [MessageSummaryInfo(retractedParts: [2],
                  editedContent: {}, originalTextRange: {}, editedParts: [0])]));
      expect(accepted.text, 'new');
      expect(accepted.sendStatus, MessageSendStatus.failed);
      service.updateMessage(accepted);
      service.updateMessage(delayed);
      for (final m in [state.message, tile.latestMessage.value!,
          service.struct.getMessage(current.guid!)!,
          (await fixture().store.messageByGuid(current.guid!))!]) {
        expect(m.text, 'new');
        expect(m.attributedBody.single.string, 'new');
        expect(m.messageSummaryInfo.single.retractedParts, [2]);
        expect(m.dateEdited, ms(t0 + 200));
        expect(m.sendStatus, MessageSendStatus.failed);
      }
    });
    test('direct MessageState refresh rejects delayed edited snapshot', () async {
      final current = Message(guid: 'real-direct', text: 'new', isFromMe: true,
          dateEdited: ms(t0 + 200))..isDelivered = true;
      final state = MessageState(current);
      state.updateFromMessage(Message(guid: 'real-direct', text: 'old', isFromMe: true,
          dateEdited: ms(t0 + 100), error: 4));
      expect(state.message.text, 'new');
      expect(state.message.sendStatus, MessageSendStatus.delivered);
    });
    test('notifyGuidSwap retains accepted identity and drops legacy temp evidence', () {
      final state = MessageState(Message(guid: 'temp-notify', isFromMe: true, isSent: false));
      state.notifyGuidSwap(Message(guid: 'real-notify', isFromMe: true));
      expect(state.message.guid, 'real-notify');
      expect(state.message.isSent, isNull);
    });
    test('reply preview merge keeps selected part text and subject', () {
      final preview = Message(text: 'selected part', subject: 'selected subject');
      preview.mergeForPreview(Message(guid: 'real-preview', text: 'whole message', subject: 'whole subject'));
      expect(preview.text, 'selected part');
      expect(preview.subject, 'selected subject');
    });
    for (final newer in [false, true]) {
      test('content edit ordering is independent of send evidence newer=$newer', () async {
        final chat = await fixture().chat('iMessage;-;content-order');
        await fixture().message('real-edit', chat, t0, edit: (m) {
          m.text = 'current edit';
          m.dateEdited = ms(t0 + 100);
          m.isSent = newer;
        });
        final incoming = Message(guid: 'real-edit', dateCreated: ms(t0), isFromMe: true,
            text: newer ? 'new edit' : 'stale edit', isSent: !newer,
            dateEdited: ms(t0 + (newer ? 200 : 50)));
        final accepted = await reconcileAcceptedMessage(chat, 'real-edit', incoming);
        expect(accepted.isSent, true);
        expect(accepted.text, newer ? 'new edit' : 'current edit');
        expect(accepted.dateEdited, ms(t0 + (newer ? 200 : 100)));
        expect(accepted.dateCreated, ms(t0));
      });
    }
    for (final localSent in <bool?>[null, false, true]) {
      for (final after in kinds) {
        for (final delta in [-1, 0, 1]) {
          test('temporary promotion local=$localSent -> $after delta=$delta', () async {
            final chat = await fixture().chat('iMessage;-;promotion');
            await fixture().message('temp-matrix', chat, t0, edit: (m) => m.isSent = localSent);
            final current = (await fixture().store.messageByGuid('temp-matrix'))!;
            final state = MessageState(current);
            final tile = ChatState(Chat(guid: chat.guid))..updateLatestMessageInternal(current);
            final service = MessagesService(chat.guid)..chat = chat;
            service.struct.addMessages([current]);
            service.messageStates['temp-matrix'] = state;
            final callbacks = <Message>[];
            service.updateFunc = (Message m, {String? oldGuid}) {
              callbacks.add(m);
              tile.updateLatestMessageInternal(m);
            };
            final accepted = await reconcileAcceptedMessage(chat, 'temp-matrix',
                copy(after, 'real-promotion', t0 + delta)..text = 'partial');
            final expected = copy(after, 'real-promotion', t0 + delta).sendStatus;
            service.updateMessage(accepted, oldGuid: 'temp-matrix');
            expect(callbacks, hasLength(1));
            expect(service.messageStates.containsKey('temp-matrix'), false);
            expect(service.struct.getMessage('temp-matrix'), isNull);
            for (final m in [accepted, service.struct.getMessage('real-promotion')!, state.message,
                tile.latestMessage.value!, callbacks.single,
                (await fixture().store.messageByGuid('real-promotion'))!]) {
              expect(m.sendStatus, expected);
              expect(m.isSent, copy(after, 'real-promotion', t0).isSent);
            }
          });
        }
      }
    }
    for (final before in ['failed', 'sent']) {
      test('explicit new temporary attempt clears $before evidence', () async {
        final chat = await fixture().chat('iMessage;-;retry');
        final seed = copy(before, 'real-retry', t0);
        await fixture().message('real-retry', chat, t0, edit: (m) {
          m.error = seed.error;
          m.isSent = seed.isSent;
        });
        final current = (await fixture().store.messageByGuid('real-retry'))!;
        final state = MessageState(current);
        final tile = ChatState(Chat(guid: chat.guid))..updateLatestMessageInternal(current);
        final service = MessagesService(chat.guid)..chat = chat;
        service.struct.addMessages([current]);
        service.messageStates['real-retry'] = state;
        Message? callback;
        service.updateFunc = (Message m, {String? oldGuid}) {
          callback = m;
          tile.updateLatestMessageInternal(m);
        };
        service.updateMessage(copy('unknown', 'temp-retry', t0 + 1), oldGuid: 'real-retry');
        for (final m in [service.struct.getMessage('temp-retry')!, state.message,
            tile.latestMessage.value!, callback!]) {
          expect(m.sendStatus, MessageSendStatus.pending);
          expect(m.error, 0);
          expect(m.isSent, isNull);
        }
      });
    }
    for (final delivered in [false, true]) {
      for (final pending in [false, true]) {
        test('real service late dispatch preserves evidence delivered=$delivered pending=$pending', () async {
          final chat = await fixture().chat('iMessage;-;late-ui');
          await fixture().message(
            'real-late',
            chat,
            t0,
            edit: (m) {
              m.isSent = false;
              if (delivered) {
                m.dateDelivered = ms(t0 + 1);
              } else {
                m.error = 4;
              }
            },
          );
          final current = (await fixture().store.messageByGuid('real-late'))!;
          final state = MessageState(current);
          final tile = ChatState(Chat(guid: chat.guid))..updateLatestMessageInternal(current);
          final service = MessagesService(chat.guid)..chat = chat;
          service.struct.addMessages([current]);
          service.messageStates[current.guid!] = state;
          final statuses = <MessageSendStatus>[];
          service.updateFunc = (Message message, {String? oldGuid}) {
            statuses.add(message.sendStatus);
            tile.updateLatestMessageInternal(message);
          };
          // Controlled post-transaction dispatch inversion, not network arrival proof.
          service.updateMessage(
            Message(guid: current.guid, dateCreated: ms(t0), isFromMe: true, isSent: pending ? false : null),
          );
          final expected = delivered ? MessageSendStatus.delivered : MessageSendStatus.failed;
          expect(state.message.sendStatus, expected);
          expect(tile.latestMessage.value!.sendStatus, expected);
          expect(statuses.every((status) => status == expected), true);
        });
      }
    }
    for (final sent in [false, true]) {
      test('real service missing field preserves real Apple evidence $sent and partial text', () async {
        final chat = await fixture().chat('iMessage;-;partial');
        await fixture().message('real-partial', chat, t0, edit: (m) => m.isSent = sent);
        final current = (await fixture().store.messageByGuid('real-partial'))!;
        final service = MessagesService(chat.guid)..chat = chat;
        service.struct.addMessages([current]);
        service.messageStates[current.guid!] = MessageState(current);
        Message? callback;
        service.updateFunc = (Message message, {String? oldGuid}) => callback = message;
        service.updateMessage(Message(guid: current.guid, dateCreated: ms(t0), isFromMe: true, text: 'partial'));
        expect(callback!.isSent, sent);
        expect(callback!.text, 'partial');
        service.updateMessage(Message(guid: current.guid, dateCreated: ms(t0), isFromMe: true, error: 4));
        expect(callback!.sendStatus, MessageSendStatus.failed);
        service.updateMessage(Message(guid: current.guid, dateCreated: ms(t0), isFromMe: true)..isDelivered = true);
        expect(callback!.sendStatus, MessageSendStatus.delivered);
      });
    }
    test('real MessagesService does not resurrect legacy temporary pending in accepted row', () async {
      final chat = await fixture().chat('iMessage;-;ui');
      await fixture().message('temp-ui', chat, t0, edit: (m) => m.isSent = false);
      final loaded = (await fixture().store.messageByGuid('temp-ui'))!;
      final state = MessageState(loaded);
      final tile = ChatState(Chat(guid: chat.guid))..updateLatestMessageInternal(loaded);
      final service = MessagesService(chat.guid)..chat = chat;
      service.struct.addMessages([loaded]);
      service.messageStates[loaded.guid!] = state;
      Message? callback;
      service.updateFunc = (Message message, {String? oldGuid}) {
        callback = message;
        tile.updateLatestMessageInternal(message);
      };
      final accepted = await reconcileAcceptedMessage(
        chat,
        'temp-ui',
        Message(guid: 'real-ui', dateCreated: ms(t0), isFromMe: true),
      );
      expect(accepted.isSent, isNull);
      service.updateMessage(accepted, oldGuid: 'temp-ui');
      expect(accepted.isSent, isNull, reason: 'UI merge must not mutate accepted evidence');
      expect(state.message.sendStatus, MessageSendStatus.unknown);
      expect(state.isSending.value, false);
      expect(tile.latestMessage.value!.sendStatus, MessageSendStatus.unknown);
      expect(callback!.sendStatus, MessageSendStatus.unknown);
      expect((await fixture().store.messageByGuid('real-ui'))!.isSent, isNull);
    });
  });
}
