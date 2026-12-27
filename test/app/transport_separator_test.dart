import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/timestamp/transport_separator.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a group event does not hide a recorded transport change', (tester) async {
    final entries = [
      Message(guid: 'newer', service: 'RCS'),
      Message(guid: 'event', itemType: 2),
      Message(guid: 'older', service: 'iMessage'),
    ];
    final older = TransportSeparator.olderTimelineMessage(entries, 0);
    await tester.pumpWidget(
      MaterialApp(
        home: TransportSeparator(service: entries.first.service, olderService: older?.service),
      ),
    );
    expect(find.text('Text Message · RCS'), findsOneWidget);
    expect(older?.guid, 'older');
  });

  test('an unknown real message is a boundary, not a group event', () {
    final entries = [Message(service: 'RCS'), Message(guid: 'unknown'), Message(service: 'SMS')];
    expect(TransportSeparator.olderTimelineMessage(entries, 0)?.guid, 'unknown');
  });

  testWidgets('timeline announces recorded changes, not repeated or unknown service', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Column(
          children: [
            TransportSeparator(service: 'SMS', olderService: 'iMessage'),
            TransportSeparator(service: 'rcs', olderService: 'SMS'),
            TransportSeparator(service: 'iMessage', olderService: null, startsLoadedHistory: true),
            TransportSeparator(service: 'RCS', olderService: 'rcs'),
            TransportSeparator(service: 'RCS', olderService: null),
            TransportSeparator(service: 'future', olderService: 'SMS'),
            TransportSeparator(service: null, olderService: null, startsLoadedHistory: true),
            TransportSeparator(service: 'future', olderService: null, startsLoadedHistory: true),
          ],
        ),
      ),
    );
    expect(find.text('Text Message · SMS'), findsOneWidget);
    expect(find.text('Text Message · RCS'), findsOneWidget);
    expect(find.text('iMessage'), findsOneWidget);
    expect(find.textContaining('future'), findsNothing);
  });
}
