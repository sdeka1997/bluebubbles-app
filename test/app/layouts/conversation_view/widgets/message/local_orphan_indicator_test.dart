import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/shared/message_error_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('unknown send offers BubbleBeam-only removal', (tester) async {
    var removed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: LocalOrphanIndicator(onRemove: () => removed = true)),
      ),
    );

    await tester.tap(find.byTooltip('Send status unknown'));
    await tester.pumpAndSettle();

    expect(find.text('Not synchronized'), findsOneWidget);
    expect(find.textContaining("couldn't confirm this message reached Apple"), findsOneWidget);
    expect(find.text('Remove from BubbleBeam'), findsOneWidget);
    expect(find.text('Keep'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);

    await tester.tap(find.text('Remove from BubbleBeam'));
    await tester.pumpAndSettle();
    expect(removed, isTrue);
  });
}
