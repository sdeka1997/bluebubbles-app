import 'dart:io';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import '../../database/store/store_fixture.dart';

void main() {
  storeTests((fixture) {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('parts-cache-');
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
    });
    tearDown(() async {
      await GetIt.I.unregister<SettingsService>();
      await GetIt.I.unregister<FilesystemService>();
      dir.deleteSync(recursive: true);
    });
    for (final direct in [false, true]) {
      test('real parts refresh accepted tied content direct=$direct', () async {
        final chat = await fixture().chat('iMessage;-;parts');
        await fixture().message('parts', chat, t0, edit: (m) => m.text = 'trimmed');
        final current = (await fixture().store.messageByGuid('parts'))!;
        final state = MessageState(current)..buildMessageParts();
        final service = MessagesService(chat.guid)..chat = chat;
        service.updateFunc = (Message m, {String? oldGuid}) {};
        service.struct.addMessages([current]);
        service.messageStates[current.guid!] = state;
        void update(Message m) {
          if (direct) {
            state.updateFromMessage(m);
          } else {
            service.updateMessage(m);
          }
        }

        expect(state.parts.single.displayText, 'trimmed');
        update(Message(guid: 'parts', text: 'full text', isFromMe: true, dateCreated: ms(t0)));
        expect(state.parts.single.displayText, 'full text');
        final part = state.parts.single;
        update(Message(guid: 'parts', isFromMe: true, dateRead: ms(t0 + 1)));
        expect(state.parts.single, same(part), reason: 'receipts retain cached parts');
        update(Message(guid: 'parts', text: 'edited', isFromMe: true, dateEdited: ms(t0 + 20)));
        expect(state.parts.single.displayText, 'edited');
        update(Message(guid: 'parts', text: 'stale', isFromMe: true, dateEdited: ms(t0 + 10)));
        expect(state.parts.single.displayText, 'edited');
        final withAttachment = Message(guid: 'parts', isFromMe: true)
          ..dbAttachments.add(Attachment(guid: 'image-part', mimeType: 'image/png'));
        update(withAttachment);
        expect(state.parts.first.attachments.single.guid, 'image-part');
        expect(state.parts.last.displayText, 'edited');
        final attachmentPart = state.parts.first;
        update(Message(guid: 'parts', isFromMe: true, dateRead: ms(t0 + 30)));
        expect(state.parts.first, same(attachmentPart));
      });
      test('real parts refresh existing formatting and history direct=$direct', () async {
        final chat = await fixture().chat('iMessage;-;formatted-parts');
        Message formatted(String mention, int retracted) => Message(
          guid: 'formatted',
          text: 'hello',
          subject: mention,
          isFromMe: true,
          dateCreated: ms(t0),
          dateEdited: ms(t0 + 1),
          attributedBody: [
            AttributedBody(
              string: 'hello',
              runs: [
                Run(
                  range: [0, 5],
                  attributes: Attributes(messagePart: 0, mention: mention),
                ),
              ],
            ),
          ],
          messageSummaryInfo: [
            MessageSummaryInfo(retractedParts: [retracted], editedContent: {}, originalTextRange: {}, editedParts: []),
          ],
        );
        final current = formatted('old@example.com', 1);
        final state = MessageState(current)..buildMessageParts();
        final service = MessagesService(chat.guid)..chat = chat;
        service.updateFunc = (Message m, {String? oldGuid}) {};
        service.struct.addMessages([current]);
        service.messageStates[current.guid!] = state;
        expect(state.parts.first.mentions.single.mentionedAddress, 'old@example.com');
        final updated = formatted('new@example.com', 2);
        if (direct) {
          state.updateFromMessage(updated);
        } else {
          service.updateMessage(updated);
        }
        expect(state.parts.first.mentions.single.mentionedAddress, 'new@example.com');
        expect(state.parts.first.displaySubject, 'new@example.com');
        expect(state.retractedParts, [2]);
        final part = state.parts.first;
        final sameContent = formatted('new@example.com', 2)..dateRead = ms(t0 + 3);
        if (direct) {
          state.updateFromMessage(sameContent);
        } else {
          service.updateMessage(sameContent);
        }
        expect(state.parts.first, same(part), reason: 'equal deep content is not invalidated');
      });
    }
  });
}
