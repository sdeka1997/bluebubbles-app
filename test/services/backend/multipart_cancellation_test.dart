import 'package:bluebubbles/services/backend/actions/send_message_actions.dart';
import 'package:bluebubbles/services/backend/outgoing_message_handler.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('multipart cancellation request cancels the tracked transport token', () async {
    final token = CancelToken();
    SendMessageActions.debugTrackAttachmentCancellation('temp-cancel-multipart', token);

    await SendMessageActions.cancelAttachmentMessage({'tempGuid': 'temp-cancel-multipart'});

    expect(token.isCancelled, isTrue);
  });

  test('late cancellation after settlement cannot poison a future operation', () async {
    await SendMessageActions.cancelAttachmentMessage({'tempGuid': 'temp-cancel-after-settlement'});
    final token = CancelToken();

    SendMessageActions.debugTrackAttachmentCancellation('temp-cancel-after-settlement', token);

    expect(token.isCancelled, isFalse);
  });

  test('parent-scoped cancellation cannot cancel an overlapping send', () {
    final handler = OutgoingMessageHandler();
    addTearDown(handler.dispose);
    final first = CancelToken();
    final second = CancelToken();
    handler.debugTrackAttachmentCancellation('temp-parent-a', first);
    handler.debugTrackAttachmentCancellation('temp-parent-b', second);

    handler.cancelAttachmentSend('temp-parent-a');

    expect(first.isCancelled, isTrue);
    expect(second.isCancelled, isFalse);
  });
}
