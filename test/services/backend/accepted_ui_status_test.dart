import 'dart:io';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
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
    test('refreshed read receipt on shared timeline state becomes visible without reopening', () async {
      final chat = await fixture().chat('iMessage;-;live-receipt');
      final existing = await fixture().message('real-live-receipt', chat, t0,
        appleChatGuid: chat.guid, edit: (m) { m.isFromMe = true; m.isSent = true; });
      final service = MessagesService(chat.guid)..chat = chat;
      final state = MessageState(existing);
      service.struct.addMessages([existing]);
      service.messageStates[existing.guid!] = state;
      final refreshed = (await fixture().store.messageByGuid(existing.guid!))!;
      refreshed.isSent = true;
      refreshed.dateDelivered = ms(t0 + 100);
      refreshed.dateRead = ms(t0 + 200);
      expect(refreshed.id, existing.id);
      expect(refreshed.chat.targetId, existing.chat.targetId);
      expect(refreshed.appleChatGuid, existing.appleChatGuid);
      service.applyRefreshedSendStatus(refreshed);
      expect(state.dateRead.value, ms(t0 + 200));
      expect(state.showReadIndicator.value, isTrue,
        reason: 'A live read receipt must be visible without reloading the conversation');
    });

    test('state created after live read update inherits current receipt ownership', () async {
      final chat = await fixture().chat('iMessage;-;late-receipt-state');
      final message = await fixture().message('real-late-receipt-state', chat, t0,
        appleChatGuid: chat.guid, edit: (m) => m.isSent = true);
      final service = MessagesService(chat.guid)..chat = chat;
      service.struct.addMessages([message]);
      service.updateFunc = (Message message, {String? oldGuid}) {};
      final update = (await fixture().store.messageByGuid(message.guid!))!;
      update.dateDelivered = ms(t0 + 100);
      update.dateRead = ms(t0 + 200);
      service.updateMessage(update);
      final state = service.getOrCreateState(service.struct.getMessage(message.guid!)!);
      expect(state.dateRead.value, ms(t0 + 200));
      expect(state.showReadIndicator.value, isTrue,
        reason: 'A newly rendered row must inherit receipt ownership established before its state existed');
    });

    test('GUID lookup state created after delivery inherits delivered ownership', () async {
      final chat = await fixture().chat('iMessage;-;late-delivered-state');
      final message = await fixture().message('real-late-delivered-state', chat, t0,
        appleChatGuid: chat.guid, edit: (m) => m.isSent = true);
      final service = MessagesService(chat.guid)..chat = chat;
      service.struct.addMessages([message]);
      service.updateFunc = (Message message, {String? oldGuid}) {};
      final update = (await fixture().store.messageByGuid(message.guid!))!;
      update.dateDelivered = ms(t0 + 100);
      service.updateMessage(update);
      final state = service.getOrCreateMessageState(message.guid!);
      expect(state.showDeliveredIndicator.value, isTrue);
      expect(state.showReadIndicator.value, isFalse);
    });

    test('late-created delivered row stays suppressed by a newer read owner', () async {
      final chat = await fixture().chat('iMessage;-;late-receipt-tiers');
      final delivered = await fixture().message('real-older-delivered', chat, t0,
        appleChatGuid: chat.guid, deliveredMs: t0 + 100, edit: (m) => m.isSent = true);
      final read = await fixture().message('real-newer-read', chat, t0 + 200,
        appleChatGuid: chat.guid, deliveredMs: t0 + 300,
        edit: (m) { m.isSent = true; m.dateRead = ms(t0 + 400); });
      final service = MessagesService(chat.guid)..chat = chat;
      service.struct.addMessages([delivered, read]);
      service.updateFunc = (Message message, {String? oldGuid}) {};
      service.updateMessage(delivered);
      service.updateMessage(read);
      final olderState = service.getOrCreateState(delivered);
      final newerState = service.getOrCreateState(read);
      expect(olderState.showDeliveredIndicator.value, isFalse);
      expect(olderState.showReadIndicator.value, isFalse);
      expect(newerState.showReadIndicator.value, isTrue);
    });

    test('Apple-generated URL attachments do not block delivered status after HTTP acceptance', () async {
      final chat = await fixture().chat('iMessage;-;generated-preview');
      await fixture().message('real-generated-preview', chat, t0, edit: (m) {
        m.isSent = false;
        m.text = 'https://example.com/article';
        m.balloonBundleId = 'com.apple.messages.URLBalloonProvider';
      });
      final existing = (await fixture().store.messageByGuid('real-generated-preview'))!;
      expect(existing.dbAttachments, isEmpty);
      final service = MessagesService(chat.guid)..chat = chat;
      final state = MessageState(existing);
      service.struct.addMessages([existing]);
      service.messageStates[existing.guid!] = state;
      service.updateFunc = (Message message, {String? oldGuid}) {};
      final generated = List.generate(4, (index) => Attachment(
        guid: 'native-preview-part-$index', transferName: 'preview-$index.png',
        mimeType: 'image/png', totalBytes: 32,
      ));
      final update = Message(guid: existing.guid, dateCreated: ms(t0), isFromMe: true,
        isSent: true, dateDelivered: ms(t0 + 200), dateRead: ms(t0 + 300),
        balloonBundleId: 'com.apple.messages.URLBalloonProvider', hasAttachments: true);
      await IncomingMessageHandler().debugReplaceAttachments(chat, existing.guid!, existing, update, generated);
      final persisted = (await fixture().store.messageByGuid(existing.guid!))!;
      expect(persisted.dbAttachments.map((a) => a.guid), unorderedEquals(generated.map((a) => a.guid)));
      service.updateMessage(persisted);
      expect(persisted.sendStatus, MessageSendStatus.read);
      expect(state.isSending.value, isFalse);
      expect(state.message.sendStatus, MessageSendStatus.read);
    });

    for (final guids in <List<String?>>[[null], [''], ['temp-preview'], ['duplicate', 'duplicate']]) {
      test('generated attachment snapshot rejects invalid identities $guids atomically', () async {
        final chat = await fixture().chat('iMessage;-;invalid-snapshot');
        final parent = await fixture().message('real-invalid-snapshot', chat, t0,
          edit: (m) => m.isSent = false);
        final parts = guids.map((g) => Attachment(guid: g, transferName: 'preview.png')).toList();
        await expectLater(reconcileAcceptedAttachmentSnapshot(chat, parent.guid!,
          Message(guid: parent.guid, isFromMe: true, isSent: true), parts), throwsStateError);
        final saved = (await fixture().store.messageByGuid(parent.guid!))!;
        expect(saved.isSent, isFalse);
        expect(saved.dbAttachments, isEmpty);
      });
    }

    test('generated native attachment snapshot adds a link without taking another parent attachment', () async {
      final chat = await fixture().chat('iMessage;-;snapshot-ownership');
      final parent = await fixture().message('real-snapshot-owner', chat, t0,
        edit: (m) => m.isSent = false);
      final other = await fixture().message('real-other-owner', chat, t0);
      await fixture().attachment('foreign-preview', other);
      await reconcileAcceptedAttachmentSnapshot(chat, parent.guid!,
        Message(guid: parent.guid, isFromMe: true, isSent: true),
        [Attachment(guid: 'foreign-preview', transferName: 'preview.png')]);
      final accepted = (await fixture().store.messageByGuid(parent.guid!))!;
      expect(accepted.isSent, isTrue);
      expect(accepted.dbAttachments.single.guid, 'foreign-preview');
      expect(accepted.dbAttachments.single.storedMessageIds, {parent.id, other.id});
      expect((await fixture().store.messageByGuid(other.guid!))!.dbAttachments.single.guid, 'foreign-preview');
    });

    test('generated attachment failure rolls back parent status and earlier children', () async {
      final chat = await fixture().chat('iMessage;-;snapshot-rollback');
      final parent = await fixture().message('real-snapshot-rollback', chat, t0,
        edit: (m) => m.isSent = false);
      await fixture().db.write((tx) => tx.execute('''
        CREATE TRIGGER fail_generated_child BEFORE INSERT ON attachments
        WHEN NEW.guid = 'generated-part-1'
        BEGIN SELECT RAISE(ABORT, 'forced generated attachment failure'); END
      '''));
      await expectLater(reconcileAcceptedAttachmentSnapshot(chat, parent.guid!,
        Message(guid: parent.guid, isFromMe: true, isSent: true),
        [Attachment(guid: 'generated-part-0'), Attachment(guid: 'generated-part-1')]), throwsA(anything));
      final saved = (await fixture().store.messageByGuid(parent.guid!))!;
      expect(saved.isSent, isFalse);
      expect(saved.dbAttachments, isEmpty);
      expect(await fixture().store.findAttachmentId('generated-part-0'), isNull);
    });

    test('generated snapshot never bypasses outstanding local upload slots', () async {
      final chat = await fixture().chat('iMessage;-;snapshot-upload-guard');
      final parent = await fixture().message('real-upload-guard', chat, t0,
        edit: (m) => m.isSent = false);
      await fixture().attachment('temp-upload-slot', parent);
      await expectLater(reconcileAcceptedAttachmentSnapshot(chat, parent.guid!,
        Message(guid: parent.guid, isFromMe: true, isSent: true),
        [Attachment(guid: 'generated-preview')]), throwsStateError);
      final saved = (await fixture().store.messageByGuid(parent.guid!))!;
      expect(saved.isSent, isFalse);
      expect(saved.dbAttachments.single.guid, 'temp-upload-slot');
    });

    test('generated snapshot supports later native parts without index remapping', () async {
      final chat = await fixture().chat('iMessage;-;snapshot-expansion');
      final parent = await fixture().message('real-native-expansion', chat, t0);
      final original = await fixture().attachment('native-existing-part', parent);
      await reconcileAcceptedAttachmentSnapshot(chat, parent.guid!,
        Message(guid: parent.guid, isFromMe: true, isSent: true),
        [Attachment(guid: 'native-new-part'), Attachment(guid: original.guid)]);
      final saved = (await fixture().store.messageByGuid(parent.guid!))!;
      expect(saved.dbAttachments.map((a) => a.guid), unorderedEquals(['native-existing-part', 'native-new-part']));
      expect(await fixture().store.findAttachmentId(original.guid!), original.id);
      await IncomingMessageHandler().debugReplaceAttachments(chat, parent.guid!, saved,
        Message(guid: parent.guid, isFromMe: true, dateRead: ms(t0 + 1)), []);
      expect((await fixture().store.messageByGuid(parent.guid!))!.dbAttachments, hasLength(2));
    });

    test('new native attachment never adopts an unrelated local numeric ID', () async {
      final chat = await fixture().chat('iMessage;-;snapshot-id-provenance');
      final parent = await fixture().message('real-native-id-target', chat, t0);
      final other = await fixture().message('real-protected-parent', chat, t0);
      final protected = await fixture().attachment('protected-local-guid', other);
      final incoming = Attachment.fromMap(<String, Object>{
        'guid': 'new-native-guid', 'ROWID': protected.id!, 'transferName': 'native-preview.png',
      });
      await reconcileAcceptedAttachmentSnapshot(chat, parent.guid!,
        Message(guid: parent.guid, isFromMe: true, isSent: true), [incoming]);
      final unchanged = (await fixture().store.attachmentById(protected.id!))!;
      expect(unchanged.guid, 'protected-local-guid');
      expect(unchanged.message.targetId, other.id);
      final inserted = (await fixture().store.messageByGuid(parent.guid!))!.dbAttachments.single;
      expect(inserted.guid, 'new-native-guid');
      expect(inserted.id, isNot(protected.id));
      expect(inserted.message.targetId, parent.id);
    });

    test('sparse native snapshot retains downloaded attachment local fields', () async {
      final chat = await fixture().chat('iMessage;-;snapshot-local-fields');
      final parent = await fixture().message('real-native-local-fields', chat, t0);
      final existing = await fixture().attachment('known-native-guid', parent, edit: (a) {
        a.isDownloaded = true;
        a.metadata = {'local': true};
        a.exif = {'orientation': 1};
        a.width = 640;
        a.height = 480;
        a.webUrl = 'https://example.com/cached-image';
      });
      await reconcileAcceptedAttachmentSnapshot(chat, parent.guid!,
        Message(guid: parent.guid, isFromMe: true, isSent: true),
        [Attachment(guid: existing.guid, metadata: {'server': true})]);
      final saved = (await fixture().store.attachmentById(existing.id!))!;
      expect(saved.isDownloaded, isTrue);
      expect(saved.metadata, {'local': true, 'server': true});
      expect(saved.exif, {'orientation': 1});
      expect(saved.width, 640);
      expect(saved.height, 480);
      expect(saved.webUrl, 'https://example.com/cached-image');
      expect(saved.message.targetId, parent.id);
    });

    test('HTTP promotion preserves Apple preview identity through persistence and UI', () async {
      final chat = await fixture().chat('iMessage;-;preview-contract');
      await fixture().message('temp-preview-contract', chat, t0,
          edit: (m) => m.text = 'order test https://example.com/article');
      final pending = (await fixture().store.messageByGuid('temp-preview-contract'))!;
      final state = MessageState(pending);
      final service = MessagesService(chat.guid)..chat = chat;
      service.struct.addMessages([pending]);
      service.messageStates[pending.guid!] = state;
      service.updateFunc = (Message message, {String? oldGuid}) {};
      final accepted = await reconcileAcceptedMessage(chat, pending.guid!, Message(
        guid: 'real-preview-contract',
        text: 'https://example.com/article',
        dateCreated: ms(t0),
        isFromMe: true,
        isSent: true,
        originalROWID: 812360,
        balloonBundleId: 'com.apple.messages.URLBalloonProvider',
        hasDdResults: true,
        hasApplePayloadData: true,
      ));
      service.updateMessage(accepted, oldGuid: 'temp-preview-contract');
      for (final message in [accepted,
        (await fixture().store.messageByGuid('real-preview-contract'))!,
        service.struct.getMessage('real-preview-contract')!, state.message]) {
        expect(message.originalROWID, 812360);
        expect(message.balloonBundleId, 'com.apple.messages.URLBalloonProvider');
        expect(message.hasDdResults, isTrue);
        expect(message.hasApplePayloadData, isTrue);
        expect(message.sendStatus, MessageSendStatus.sent);
      }
      expect(await fixture().store.messageByGuid('temp-preview-contract'), isNull);
    });

    for (final socketFirst in [false, true]) {
      for (final confirmPreview in [false, true]) {
        for (final textFirst in [false, true]) {
          test('split Apple rows retain identity socket=$socketFirst preview=$confirmPreview textFirst=$textFirst', () async {
            final chat = await fixture().chat('iMessage;-;split-contract');
            const url = 'https://example.com/article';
            const text = 'order test';
            await fixture().message('temp-compound', chat, t0 + 100,
                edit: (m) { m.text = textFirst ? '$text\n$url' : '$url\n$text'; m.isSent = false; });
            final pending = (await fixture().store.messageByGuid('temp-compound'))!;
            final service = MessagesService(chat.guid)..chat = chat;
            service.updateFunc = (Message message, {String? oldGuid}) {};
            service.struct.addMessages([pending]);
            service.messageStates[pending.guid!] = MessageState(pending);
            final selected = confirmPreview ? 'out-url' : 'out-text';
            final dates = {'out-text': t0 + (textFirst ? 0 : 1), 'out-url': t0 + (textFirst ? 1 : 0)};
            for (final guid in ['out-text', 'out-url', 'in-text', 'in-url']) {
              if (!socketFirst && guid == selected) continue;
              final isUrl = guid.endsWith('url');
              await fixture().message(guid, chat, dates[isUrl ? 'out-url' : 'out-text']!, edit: (m) {
                m.text = isUrl ? url : text;
                m.isFromMe = guid.startsWith('out-');
                m.isSent = guid.startsWith('out-') ? true : null;
              });
              final loaded = (await fixture().store.messageByGuid(guid))!;
              service.struct.addMessages([loaded]);
              service.messageStates[guid] = MessageState(loaded);
            }
            final accepted = await reconcileAcceptedMessage(chat, pending.guid!, Message(
              guid: selected, text: confirmPreview ? url : text,
              dateCreated: ms(dates[selected]!), isFromMe: true, isSent: true,
            ));
            service.updateMessage(accepted, oldGuid: 'temp-compound');
            expect(await fixture().store.messageByGuid('temp-compound'), isNull);
            for (final guid in ['out-text', 'out-url', 'in-text', 'in-url']) {
              final stored = (await fixture().store.messageByGuid(guid))!;
              final shown = service.struct.getMessage(guid)!;
              expect(shown.guid, guid);
              expect(shown.text, guid.endsWith('url') ? url : text);
              expect(shown.isFromMe, guid.startsWith('out-'));
              expect(shown.dateCreated, stored.dateCreated);
            }
            final receipt = await reconcileAcceptedMessage(chat, selected, Message(
              guid: selected, isFromMe: true, dateRead: ms(t0 + 200),
            ));
            service.updateMessage(receipt);
            expect(service.messageStates[selected]!.message.sendStatus, MessageSendStatus.read);
            final sibling = confirmPreview ? 'out-text' : 'out-url';
            expect(service.messageStates[sibling]!.message.sendStatus, MessageSendStatus.sent);
            final outgoing = [service.struct.getMessage('out-text')!, service.struct.getMessage('out-url')!]..sort(Message.sort);
            expect(outgoing.first.guid, textFirst ? 'out-url' : 'out-text');
          });
        }
      }
    }

    test('finalized Apple timestamp corrects permanent URL order without stale replay', () async {
      final chat = await fixture().chat('iMessage;-;finalized-chronology');
      await fixture().message('real-finalized-url', chat, t0, edit: (m) {
        m.originalROWID = 1002;
        m.text = 'https://example.com/article';
        m.isSent = false;
      });
      await fixture().message('real-first-text', chat, t0 + 100, edit: (m) {
        m.originalROWID = 1001;
        m.text = 'text before URL';
        m.isSent = true;
      });
      final initial = (await fixture().store.messageByGuid('real-finalized-url'))!;
      final text = (await fixture().store.messageByGuid('real-first-text'))!;
      final state = MessageState(initial);
      final service = MessagesService(chat.guid)..chat = chat;
      service.updateFunc = (Message message, {String? oldGuid}) {};
      service.struct.addMessages([initial, text]);
      service.messageStates[initial.guid!] = state;
      final finalized = Message(guid: initial.guid, originalROWID: 1002,
        dateCreated: ms(t0 + 6000), dateRead: ms(t0 + 8000),
        isFromMe: true, isSent: true, text: initial.text);
      final accepted = await reconcileAcceptedMessage(chat, initial.guid!, finalized);
      service.updateMessage(accepted);
      for (final m in [accepted, state.message, service.struct.getMessage(initial.guid!)!,
        (await fixture().store.messageByGuid(initial.guid!))!]) {
        expect(m.dateCreated, ms(t0 + 6000));
        expect(m.sendStatus, MessageSendStatus.read);
      }
      final ordered = [state.message, text]..sort(Message.sort);
      expect(ordered.map((m) => m.guid), ['real-finalized-url', 'real-first-text']);
      final replayed = await reconcileAcceptedMessage(chat, initial.guid!, Message(
        guid: initial.guid, originalROWID: 1002, dateCreated: ms(t0), isFromMe: true, isSent: false));
      service.updateMessage(replayed);
      expect(replayed.dateCreated, ms(t0 + 6000));
      expect(state.message.dateCreated, ms(t0 + 6000));
      expect(state.message.sendStatus, MessageSendStatus.read);
    });

    test('finalized chronology passes sync gating with unchanged read evidence', () {
      final stored = Message(guid: 'real-final-date', originalROWID: 1002,
        dateCreated: ms(t0), dateRead: ms(t0 + 8000), isFromMe: true, isSent: true);
      final updated = Message(guid: stored.guid, originalROWID: 1002,
        dateCreated: ms(t0 + 6000), dateRead: stored.dateRead, isFromMe: true, isSent: true);
      expect(updated.supersedes(stored), isTrue);
      expect(stored.hasNewerAppleCreationDateThan(updated), isFalse);
      expect(Message.merge(stored, updated).dateCreated, ms(t0 + 6000));
    });

    test('sync upsert preserves finalized chronology against older exact-row replay', () async {
      final chat = await fixture().chat('iMessage;-;sync-final-date');
      await fixture().message('real-sync-final-date', chat, t0,
        edit: (m) { m.originalROWID = 1002; m.isSent = false; });
      final update = Message(guid: 'real-sync-final-date', originalROWID: 1002,
        dateCreated: ms(t0 + 6000), dateRead: ms(t0 + 8000), isFromMe: true, isSent: true);
      await fixture().db.write((tx) => MessageRepo(tx).upsert(tx, [update]));
      expect((await fixture().store.messageByGuid(update.guid!))!.dateCreated, ms(t0 + 6000));
      final stale = Message(guid: update.guid, originalROWID: 1002,
        dateCreated: ms(t0), isFromMe: true, isSent: false);
      await fixture().db.write((tx) => MessageRepo(tx).upsert(tx, [stale]));
      final saved = (await fixture().store.messageByGuid(update.guid!))!;
      expect(saved.dateCreated, ms(t0 + 6000));
      expect(saved.sendStatus, MessageSendStatus.read);
    });

    test('chronology correction requires corroborating permanent Apple identity', () {
      for (final (guid, row) in <(String?, int?)>[
        ('real-other', 1002), ('real-identity', 1003), ('real-identity', null),
        ('real-identity', 0), ('temp-local', 1002), (null, 1002),
      ]) {
        final stored = Message(guid: 'real-identity', originalROWID: 1002, dateCreated: ms(t0));
        final incoming = Message(guid: guid, originalROWID: row, dateCreated: ms(t0 + 6000));
        expect(incoming.hasNewerAppleCreationDateThan(stored), isFalse);
        Message.reconcileCreationDate(stored, incoming);
        expect(stored.dateCreated, ms(t0));
      }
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
              expect(m.dateCreated, ms(t0 + delta),
                  reason: 'temp promotion must adopt Apple chronology');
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
    test('multipart acceptance rolls back parent and first child when second child replacement fails', () async {
      final chat = await fixture().chat('iMessage;-;multipart-rollback-child');
      final parent = await fixture().message('temp-multipart-parent', chat, t0);
      await fixture().attachment('temp-multipart-part-0', parent);
      await fixture().attachment('temp-multipart-part-1', parent);
      await fixture().db.write((tx) => tx.execute('''
        CREATE TRIGGER fail_second_multipart_child BEFORE UPDATE OF guid ON attachments
        WHEN OLD.guid = 'temp-multipart-part-1'
        BEGIN SELECT RAISE(ABORT, 'forced second child failure'); END
      '''));

      await expectLater(
        reconcileAcceptedMultipart(
          chat,
          'temp-multipart-parent',
          Message(guid: 'real-multipart-parent', dateCreated: ms(t0), isFromMe: true),
          const ['temp-multipart-part-0', 'temp-multipart-part-1'],
          [Attachment(guid: 'real-multipart-part-0'), Attachment(guid: 'real-multipart-part-1')],
        ),
        throwsA(anything),
      );

      expect(await fixture().store.messageByGuid('temp-multipart-parent'), isNotNull);
      expect(await fixture().store.messageByGuid('real-multipart-parent'), isNull);
      expect(await fixture().store.findAttachmentId('temp-multipart-part-0'), isNotNull);
      expect(await fixture().store.findAttachmentId('temp-multipart-part-1'), isNotNull);
      expect(await fixture().store.findAttachmentId('real-multipart-part-0'), isNull);
      expect(await fixture().store.findAttachmentId('real-multipart-part-1'), isNull);
    });
    test('multipart acceptance leaves every child temporary when parent replacement fails', () async {
      final chat = await fixture().chat('iMessage;-;multipart-rollback-parent');
      final parent = await fixture().message('temp-multipart-parent-fail', chat, t0);
      await fixture().attachment('temp-multipart-parent-fail-part-0', parent);
      await fixture().attachment('temp-multipart-parent-fail-part-1', parent);
      await fixture().db.write((tx) => tx.execute('''
        CREATE TRIGGER fail_multipart_parent BEFORE UPDATE OF guid ON messages
        WHEN OLD.guid = 'temp-multipart-parent-fail'
        BEGIN SELECT RAISE(ABORT, 'forced parent failure'); END
      '''));

      await expectLater(
        reconcileAcceptedMultipart(
          chat,
          'temp-multipart-parent-fail',
          Message(guid: 'real-multipart-parent-fail', dateCreated: ms(t0), isFromMe: true),
          const ['temp-multipart-parent-fail-part-0', 'temp-multipart-parent-fail-part-1'],
          [Attachment(guid: 'real-multipart-parent-fail-part-0'), Attachment(guid: 'real-multipart-parent-fail-part-1')],
        ),
        throwsA(anything),
      );

      expect(await fixture().store.messageByGuid('temp-multipart-parent-fail'), isNotNull);
      expect(await fixture().store.messageByGuid('real-multipart-parent-fail'), isNull);
      expect(await fixture().store.findAttachmentId('temp-multipart-parent-fail-part-0'), isNotNull);
      expect(await fixture().store.findAttachmentId('temp-multipart-parent-fail-part-1'), isNotNull);
      expect(await fixture().store.findAttachmentId('real-multipart-parent-fail-part-0'), isNull);
      expect(await fixture().store.findAttachmentId('real-multipart-parent-fail-part-1'), isNull);
    });
    test('multipart acceptance rejects duplicate permanent child identities without mutation', () async {
      final chat = await fixture().chat('iMessage;-;multipart-duplicate-child');
      final parent = await fixture().message('temp-multipart-duplicate-parent', chat, t0);
      await fixture().attachment('temp-multipart-duplicate-part-0', parent);
      await fixture().attachment('temp-multipart-duplicate-part-1', parent);

      await expectLater(
        reconcileAcceptedMultipart(
          chat,
          'temp-multipart-duplicate-parent',
          Message(guid: 'real-multipart-duplicate-parent', dateCreated: ms(t0), isFromMe: true),
          const ['temp-multipart-duplicate-part-0', 'temp-multipart-duplicate-part-1'],
          [Attachment(guid: 'real-duplicate-child'), Attachment(guid: 'real-duplicate-child')],
        ),
        throwsA(anything),
      );

      expect(await fixture().store.messageByGuid('temp-multipart-duplicate-parent'), isNotNull);
      expect(await fixture().store.messageByGuid('real-multipart-duplicate-parent'), isNull);
      expect(await fixture().store.findAttachmentId('temp-multipart-duplicate-part-0'), isNotNull);
      expect(await fixture().store.findAttachmentId('temp-multipart-duplicate-part-1'), isNotNull);
      expect(await fixture().store.findAttachmentId('real-duplicate-child'), isNull);
    });
    test('multipart acceptance preserves another native message sharing the permanent child identity', () async {
      final chat = await fixture().chat('iMessage;-;multipart-owner');
      final tempParent = await fixture().message('temp-multipart-owner-parent', chat, t0);
      await fixture().attachment('temp-multipart-owner-part', tempParent);
      final unrelatedParent = await fixture().message('real-unrelated-parent', chat, t0 + 1);
      final unrelated = await fixture().attachment('real-colliding-child', unrelatedParent);

      final accepted = await reconcileAcceptedMultipart(
          chat,
          tempParent.guid!,
          Message(guid: 'real-multipart-owner-parent', dateCreated: ms(t0), isFromMe: true),
          const ['temp-multipart-owner-part'],
          [Attachment(guid: 'real-colliding-child')],
      );
      expect(await fixture().store.messageByGuid('temp-multipart-owner-parent'), isNull);
      expect(accepted.guid, 'real-multipart-owner-parent');
      expect(accepted.dbAttachments.single.guid, 'real-colliding-child');
      expect(accepted.dbAttachments.single.storedMessageIds, {accepted.id, unrelatedParent.id});
      expect(await fixture().store.findAttachmentId('temp-multipart-owner-part'), isNull);
      final untouched = await fixture().store.attachmentById(unrelated.id!);
      expect(untouched?.guid, 'real-colliding-child');
      expect(untouched?.message.targetId, unrelatedParent.id);
      expect((await fixture().store.messageByGuid(unrelatedParent.guid!))!.dbAttachments.single.id, unrelated.id);
    });
    test('a missing upload slot cannot borrow a native asset from a different message', () async {
      final chat = await fixture().chat('iMessage;-;missing-shared-source');
      final temporary = await fixture().message('temp-missing-shared-source', chat, t0);
      final other = await fixture().message('real-other-shared-source', chat, t0 + 1);
      await fixture().attachment('real-shared-source-asset', other);
      await expectLater(reconcileAcceptedMultipart(
        chat,
        temporary.guid!,
        Message(guid: 'real-missing-shared-source', dateCreated: ms(t0), isFromMe: true),
        const ['temp-deleted-upload-slot'],
        [Attachment(guid: 'real-shared-source-asset')],
      ), throwsStateError);
      expect(await fixture().store.messageByGuid(temporary.guid!), isNotNull);
      expect(await fixture().store.messageByGuid('real-missing-shared-source'), isNull);
      expect((await fixture().store.messageByGuid(other.guid!))!.dbAttachments.single.storedMessageIds, {other.id});
    });

    test('multipart acceptance allows a socket-won permanent child after temporary rows are gone', () async {
      final chat = await fixture().chat('iMessage;-;multipart-owner-race');
      final permanentParent = await fixture().message('real-multipart-owner-race-parent', chat, t0);
      await fixture().attachment('real-owner-race-child', permanentParent);

      final accepted = await reconcileAcceptedMultipart(
        chat,
        'temp-multipart-owner-race-parent',
        Message(guid: permanentParent.guid, dateCreated: ms(t0), isFromMe: true, isSent: true),
        const ['temp-multipart-owner-race-part'],
        [Attachment(guid: 'real-owner-race-child')],
      );

      expect(accepted.guid, permanentParent.guid);
      final childId = await fixture().store.findAttachmentId('real-owner-race-child');
      expect(childId, isNotNull);
      expect((await fixture().store.attachmentById(childId!))?.message.targetId, permanentParent.id);
    });
    for (final invalidGuid in [' ', 'temp-still-local']) {
      test('multipart acceptance rejects invalid permanent parent identity "$invalidGuid"', () async {
        final chat = await fixture().chat('iMessage;-;multipart-invalid-parent-$invalidGuid');
        final parent = await fixture().message('temp-multipart-invalid-parent-$invalidGuid', chat, t0);
        await fixture().attachment('temp-multipart-invalid-child-$invalidGuid', parent);

        await expectLater(
          reconcileAcceptedMultipart(
            chat,
            parent.guid!,
            Message(guid: invalidGuid, dateCreated: ms(t0), isFromMe: true),
            ['temp-multipart-invalid-child-$invalidGuid'],
            [Attachment(guid: 'real-multipart-invalid-child-$invalidGuid')],
          ),
          throwsA(anything),
        );

        expect(await fixture().store.messageByGuid(parent.guid!), isNotNull);
        expect(await fixture().store.findAttachmentId('temp-multipart-invalid-child-$invalidGuid'), isNotNull);
      });
    }
    test('multipart acceptance rejects a colliding permanent parent row', () async {
      final chat = await fixture().chat('iMessage;-;multipart-parent-collision');
      final tempParent = await fixture().message('temp-multipart-parent-collision', chat, t0);
      await fixture().attachment('temp-multipart-parent-collision-child', tempParent);
      final unrelated = await fixture().message('real-multipart-parent-collision', chat, t0 + 1);

      await expectLater(
        reconcileAcceptedMultipart(
          chat,
          tempParent.guid!,
          Message(guid: unrelated.guid, dateCreated: ms(t0), isFromMe: true),
          const ['temp-multipart-parent-collision-child'],
          [Attachment(guid: 'real-multipart-parent-collision-child')],
        ),
        throwsA(anything),
      );

      expect(await fixture().store.messageByGuid(tempParent.guid!), isNotNull);
      expect((await fixture().store.messageByGuid(unrelated.guid!))?.dateCreated, unrelated.dateCreated);
      expect(await fixture().store.findAttachmentId('temp-multipart-parent-collision-child'), isNotNull);
    });
    test('multipart acceptance rejects a source slot owned by another message', () async {
      final chat = await fixture().chat('iMessage;-;multipart-source-owner');
      final tempParent = await fixture().message('temp-multipart-source-owner', chat, t0);
      final unrelated = await fixture().message('real-multipart-source-unrelated', chat, t0 + 1);
      final source = await fixture().attachment('temp-multipart-source-slot', unrelated);

      await expectLater(
        reconcileAcceptedMultipart(
          chat,
          tempParent.guid!,
          Message(guid: 'real-multipart-source-owner', dateCreated: ms(t0), isFromMe: true),
          [source.guid!],
          [Attachment(guid: 'real-multipart-source-child')],
        ),
        throwsA(anything),
      );

      expect(await fixture().store.messageByGuid(tempParent.guid!), isNotNull);
      expect((await fixture().store.attachmentById(source.id!))?.message.targetId, unrelated.id);
      expect(await fixture().store.findAttachmentId('real-multipart-source-child'), isNull);
    });
    test('multipart acceptance never treats a permanent source parent as a temporary alias', () async {
      final chat = await fixture().chat('iMessage;-;multipart-permanent-source');
      final source = await fixture().message('real-multipart-source-parent', chat, t0, edit: (message) {
        message.isFromMe = true;
        message.text = 'same outgoing body';
      });
      await fixture().attachment('real-multipart-source-parent-child', source);
      final destination = await fixture().message('real-multipart-destination-parent', chat, t0, edit: (message) {
        message.isFromMe = true;
        message.text = 'same outgoing body';
      });

      await expectLater(
        reconcileAcceptedMultipart(
          chat,
          source.guid!,
          Message(guid: destination.guid, dateCreated: ms(t0), isFromMe: true),
          const ['real-multipart-source-parent-child'],
          [Attachment(guid: 'real-multipart-destination-child')],
        ),
        throwsA(anything),
      );

      expect(await fixture().store.messageByGuid(source.guid!), isNotNull);
      expect(await fixture().store.messageByGuid(destination.guid!), isNotNull);
      expect(await fixture().store.findAttachmentId('real-multipart-source-parent-child'), isNotNull);
      expect(await fixture().store.findAttachmentId('real-multipart-destination-child'), isNull);
    });
  });
}
