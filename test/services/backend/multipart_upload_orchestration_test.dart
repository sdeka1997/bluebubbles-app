import 'package:bluebubbles/services/backend/actions/send_message_actions.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('multipart uploads preserve selection order and produce indexed attachment parts', () async {
    final calls = <String>[];
    final parts = await SendMessageActions.uploadMultipartAttachmentParts(
      [
        {'path': '/one.jpg', 'name': 'one.jpg', 'guid': 'part-0'},
        {'path': '/two.jpg', 'name': 'two.jpg', 'guid': 'part-1'},
      ],
      upload: (attachment) async {
        calls.add(attachment['name'] as String);
        return 'server/${attachment['guid']}';
      },
    );

    expect(calls, ['one.jpg', 'two.jpg']);
    expect(parts, [
      {'attachment': 'server/part-0', 'name': 'one.jpg', 'partIndex': 0},
      {'attachment': 'server/part-1', 'name': 'two.jpg', 'partIndex': 1},
    ]);
  });

  test('multipart upload failure aborts before later parts are attempted', () async {
    final calls = <String>[];

    await expectLater(
      SendMessageActions.uploadMultipartAttachmentParts(
        [
          {'path': '/one.jpg', 'name': 'one.jpg', 'guid': 'part-0'},
          {'path': '/two.jpg', 'name': 'two.jpg', 'guid': 'part-1'},
          {'path': '/three.jpg', 'name': 'three.jpg', 'guid': 'part-2'},
        ],
        upload: (attachment) async {
          final name = attachment['name'] as String;
          calls.add(name);
          if (name == 'two.jpg') throw StateError('upload failed');
          return 'server/${attachment['guid']}';
        },
      ),
      throwsStateError,
    );

    expect(calls, ['one.jpg', 'two.jpg']);
  });
}
