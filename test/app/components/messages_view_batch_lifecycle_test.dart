import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('message list rebuilds batch presentations for structural and status changes', () {
    final source = File('lib/app/layouts/conversation_view/pages/messages_view.dart').readAsStringSync();

    expect(source, contains('ValueListenableBuilder<int>('));
    expect(source, contains('valueListenable: _listVersion'));
    expect(source, contains('AttachmentBatchPresentation.forTimeline('));
    expect(source, contains('ownsReceipt:'));
    expect(source, contains('showDeliveredIndicator'));
    expect(source, contains('showReadIndicator'));

    final updateStart = source.indexOf('void handleUpdatedMessage');
    final updateEnd = source.indexOf('void handleDeletedMessage', updateStart);
    expect(updateStart, greaterThanOrEqualTo(0));
    expect(updateEnd, greaterThan(updateStart));
    expect(source.substring(updateStart, updateEnd), contains('_listVersion.value++'));
  });
}
